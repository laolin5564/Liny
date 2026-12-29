"""Expose private MCP and internal control sockets per turn, locally or over SSH."""

from __future__ import annotations

import copy
import json
import os
import re
import selectors
import socket
import stat
import subprocess
import tempfile
import threading
import time
import uuid
from contextlib import suppress
from dataclasses import dataclass
from typing import Any


_START_TIMEOUT = 15.0
_OVERRIDES = {"clearallforwardings", "controlmaster", "controlpath", "controlpersist"}
CONTROL_PROTOCOL_VERSION = 1
RECEIPT_STATUSES = frozenset({"ok", "waiting", "error", "cancelled", "duplicate"})
_MAX_FRAME_BYTES = 2 * 1024 * 1024
_REMOTE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
_UNSET = object()


class _ForwardRejected(RuntimeError):
    pass


class ControlError(RuntimeError):
    """Structured error raised by a control bridge or transport validator."""

    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code
        self.message = message


def _validate_local_socket(path: str, label: str = "本机桌面工具套接字路径") -> str:
    local = os.fspath(path)
    if (
        not isinstance(local, str)
        or not os.path.isabs(local)
        or any(c in local for c in ":\0\r\n\\")
    ):
        raise ValueError(f"无效的{label}。")
    return local


def _validate_remote_name(name: str) -> str:
    if not isinstance(name, str) or not _REMOTE_NAME.fullmatch(name):
        raise ValueError("无效的远程控制套接字文件名。")
    return name


def _validate_token(
    value: Any,
    label: str,
    *,
    required: bool = True,
    max_len: int = 256,
) -> str:
    if value is None:
        if required:
            raise ValueError(f"缺少{label}。")
        return ""
    if (
        not isinstance(value, str)
        or len(value) > max_len
        or any(c in value for c in "\0\r\n")
    ):
        raise ValueError(f"无效的{label}。")
    if required and not value:
        raise ValueError(f"缺少{label}。")
    return value


def _fingerprint(action: str, args: dict[str, Any]) -> str:
    return json.dumps(
        {"action": action, "args": args},
        sort_keys=True,
        ensure_ascii=False,
        separators=(",", ":"),
    )


def _encode_frame(payload: dict[str, Any]) -> bytes:
    return (
        json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    ).encode("utf-8")


@dataclass(frozen=True)
class ControlBinding:
    """Engine-owned identity binding for one session, task, and attempt."""

    session_id: str
    task_id: str
    attempt_id: str
    project_id: str = ""
    role: str = ""

    def __post_init__(self) -> None:
        _validate_token(self.session_id, "会话标识", required=True)
        _validate_token(self.task_id, "任务标识", required=True)
        _validate_token(self.attempt_id, "尝试标识", required=True)
        _validate_token(self.project_id, "项目标识", required=False)
        _validate_token(self.role, "角色标识", required=False, max_len=64)

    @classmethod
    def coerce(cls, value: ControlBinding | dict[str, Any]) -> ControlBinding:
        if isinstance(value, cls):
            return value
        if not isinstance(value, dict):
            raise ValueError("控制通道身份绑定必须是对象。")
        return cls(
            session_id=value.get("session_id"),
            task_id=value.get("task_id"),
            attempt_id=value.get("attempt_id"),
            project_id=value.get("project_id", "") or "",
            role=value.get("role", "") or "",
        )

    def to_dict(self) -> dict[str, str]:
        return {
            "project_id": self.project_id,
            "session_id": self.session_id,
            "task_id": self.task_id,
            "attempt_id": self.attempt_id,
            "role": self.role,
        }

    def for_call(self, call_id: str) -> dict[str, str]:
        valid_call = _validate_token(call_id, "调用标识", required=True)
        return {
            "project_id": self.project_id,
            "session_id": self.session_id,
            "task_id": self.task_id,
            "attempt_id": self.attempt_id,
            "call_id": valid_call,
            "role": self.role,
        }

    def matches_claimed(self, frame: dict[str, Any]) -> str | None:
        expected = self.to_dict()
        containers: list[dict[str, Any]] = [frame]
        nested = frame.get("binding")
        if nested is not None:
            if not isinstance(nested, dict):
                return "控制请求的身份绑定格式无效。"
            containers.append(nested)
        for source in containers:
            for key, bound in expected.items():
                if key not in source or source[key] is None:
                    continue
                claimed = source[key]
                if not isinstance(claimed, str) or claimed != bound:
                    return f"控制请求的 {key} 与当前任务绑定不匹配。"
        return None


def _make_receipt(
    binding: dict[str, str],
    *,
    status: str,
    result: Any = None,
    error: Any = None,
    **extra: Any,
) -> dict[str, Any]:
    receipt: dict[str, Any] = {
        "version": CONTROL_PROTOCOL_VERSION,
        "type": "receipt",
        "status": status,
        "call_id": binding.get("call_id", ""),
        "result": result,
        "error": error,
        "session_id": binding.get("session_id", ""),
        "task_id": binding.get("task_id", ""),
        "attempt_id": binding.get("attempt_id", ""),
    }
    if extra:
        receipt.update(extra)
    return receipt


def _normalize_receipt(raw: Any, binding: dict[str, str]) -> dict[str, Any]:
    if not isinstance(raw, dict):
        return _make_receipt(
            binding,
            status="error",
            error={"code": "invalid_receipt", "message": "控制桥返回了无效回执。"},
        )
    status = raw.get("status")
    if not isinstance(status, str) or status not in RECEIPT_STATUSES:
        return _make_receipt(
            binding,
            status="error",
            error={
                "code": "invalid_receipt",
                "message": "控制桥返回了不支持的回执状态。",
            },
        )
    raw_call_id = raw.get("call_id")
    if raw_call_id is not None and raw_call_id != binding["call_id"]:
        return _make_receipt(
            binding,
            status="error",
            error={
                "code": "call_id_mismatch",
                "message": "控制桥回执的调用标识不匹配。",
            },
        )
    return _make_receipt(
        binding,
        status=status,
        result=raw.get("result"),
        error=raw.get("error"),
    )


def _dedicated_ssh(base: list[str]) -> list[str]:
    # OpenSSH takes the first setting for most options. Keep the transport's
    # authentication and host checks, but never attach to its existing master.
    args = []
    items = iter(base)
    for item in items:
        if not item.startswith("-o"):
            args.append(item)
            continue
        value = next(items) if item == "-o" else item[2:]
        if value.split("=", 1)[0].split()[0].lower() not in _OVERRIDES:
            args.extend(("-o", value))
    # Keep the user's Host, IdentityFile, Port and ProxyJump configuration.
    # A private client lets the job release its own forward on disconnect.
    return [
        *args,
        "-o",
        "ControlMaster=no",
        "-o",
        "ControlPath=none",
        "-o",
        "ControlPersist=no",
        "-o",
        "ExitOnForwardFailure=yes",
    ]


class Tunnel:
    """Forward a turn's desktop MCP socket and/or internal control socket."""

    def __init__(
        self,
        transport,
        jid: str,
        local_socket: str | None = None,
        *,
        control_socket: str | None = None,
        control_remote_name: str = "control.sock",
    ):
        self._transport = transport
        self._jid = transport._id(jid)
        if local_socket is None and control_socket is None:
            raise ValueError("至少需要提供一个本机套接字路径。")
        local = (
            _validate_local_socket(local_socket, "本机桌面工具套接字路径")
            if local_socket is not None
            else None
        )
        control_local = (
            _validate_local_socket(control_socket, "本机内部控制套接字路径")
            if control_socket is not None
            else None
        )
        remote_name = (
            _validate_remote_name(control_remote_name)
            if control_local is not None
            else ""
        )
        if local is not None and control_local is not None:
            if local == control_local:
                raise ValueError("桌面工具套接字和内部控制套接字不能相同。")
            if remote_name == "mcp.sock":
                raise ValueError("内部控制套接字名称不能与桌面工具套接字冲突。")
        self._local = local
        self._remote = f"/tmp/liny-{self._jid}/mcp.sock" if local is not None else None
        self._control_local = control_local
        self._control_remote = (
            f"/tmp/liny-{self._jid}/{remote_name}"
            if control_local is not None
            else None
        )
        self._on_device = getattr(transport, "local", False) is True
        self._argv = self._build_argv()
        self._proc: subprocess.Popen | None = None
        self._prepared = False
        self._generation = 0
        self._lock = threading.Lock()
        self._closed = threading.Event()

    @property
    def generation(self) -> int:
        with self._lock:
            return self._generation

    @property
    def remote_socket(self) -> str | None:
        return self._remote

    @property
    def control_remote_socket(self) -> str | None:
        return self._control_remote

    @property
    def closed(self) -> bool:
        return self._closed.is_set()

    @property
    def active(self) -> bool:
        with self._lock:
            if self._closed.is_set():
                return False
            if self._on_device:
                return self._prepared
            return self._proc is not None and self._proc.poll() is None

    def _socket_pairs(self) -> list[tuple[str, str]]:
        pairs: list[tuple[str, str]] = []
        if self._remote is not None and self._local is not None:
            pairs.append((self._remote, self._local))
        if self._control_remote is not None and self._control_local is not None:
            pairs.append((self._control_remote, self._control_local))
        return pairs

    def _build_argv(self) -> list[str]:
        if self._on_device:
            return []
        # A pipe ties the remote command to this process, including a local
        # crash. Only the validated job id and socket name enter the command.
        argv = [*_dedicated_ssh(self._transport._SSH)]
        checks: list[str] = []
        for remote, local in self._socket_pairs():
            argv.extend(("-R", f"{remote}:{local}"))
            checks.append(f"test -S {remote}")
        argv.extend(
            (
                self._transport._HOST,
                f"{' && '.join(checks)} && echo ready && exec /bin/cat >/dev/null",
            )
        )
        return argv

    def ensure(self) -> None:
        with self._lock:
            self._ensure_locked(force=False)

    def reconnect(self) -> int:
        """Forcibly replace the active SSH forward or local hard link."""
        with self._lock:
            self._ensure_locked(force=True)
            return self._generation

    def replace_sockets(
        self,
        *,
        local_socket: Any = _UNSET,
        control_socket: Any = _UNSET,
        control_remote_name: Any = _UNSET,
    ) -> int:
        """Update local target socket(s) and rebuild the tunnel forward."""
        with self._lock:
            self._check_open()
            new_local = (
                self._local
                if local_socket is _UNSET
                else (
                    None
                    if local_socket is None
                    else _validate_local_socket(local_socket, "本机桌面工具套接字路径")
                )
            )
            new_control = (
                self._control_local
                if control_socket is _UNSET
                else (
                    None
                    if control_socket is None
                    else _validate_local_socket(
                        control_socket, "本机内部控制套接字路径"
                    )
                )
            )
            if new_local is None and new_control is None:
                raise ValueError("至少需要提供一个本机套接字路径。")
            if control_remote_name is _UNSET:
                new_name = (
                    os.path.basename(self._control_remote)
                    if self._control_remote
                    else "control.sock"
                )
            else:
                new_name = _validate_remote_name(control_remote_name)
            if new_local is not None and new_control is not None:
                if new_local == new_control:
                    raise ValueError("桌面工具套接字和内部控制套接字不能相同。")
                if new_name == "mcp.sock":
                    raise ValueError("内部控制套接字名称不能与桌面工具套接字冲突。")
            if self._on_device and self._control_remote:
                self._unlink_local_socket(self._control_remote)
            self._local = new_local
            self._remote = (
                f"/tmp/liny-{self._jid}/mcp.sock" if new_local is not None else None
            )
            self._control_local = new_control
            self._control_remote = (
                f"/tmp/liny-{self._jid}/{new_name}" if new_control is not None else None
            )
            self._argv = self._build_argv()
            self._ensure_locked(force=True)
            return self._generation

    def _ensure_locked(self, *, force: bool) -> None:
        self._check_open()
        if self._on_device:
            self._link_socket(force=force)
            return
        if not force and self._proc is not None and self._proc.poll() is None:
            return
        # sshd can leave its socket on disk when a link drops. Remove it
        # only after the previous dedicated client has exited.
        first = not self._prepared
        self._stop()
        self._cleanup()
        try:
            self._start()
        except _ForwardRejected:
            # A resumed job after an app crash has no in-memory process,
            # but sshd may still have left its old socket behind.
            if not first and not force:
                raise
            self._cleanup()
            self._start()

    def _check_open(self) -> None:
        if self._closed.is_set():
            raise RuntimeError("本轮桌面工具连接已关闭。")

    @staticmethod
    def _unlink_local_socket(path: str) -> None:
        with suppress(FileNotFoundError):
            info = os.lstat(path)
            if stat.S_ISSOCK(info.st_mode) and info.st_uid == os.getuid():
                os.unlink(path)

    def _link_socket(self, *, force: bool = False) -> None:
        # Both paths are in private subdirectories of /tmp. A hard link to
        # the live socket needs no SSH server, port or extra relay process.
        # Reconnecting after an engine restart must replace the stale inode.
        pairs = self._socket_pairs()
        try:
            sources: list[tuple[str, str, os.stat_result]] = []
            for remote, local in pairs:
                source = os.lstat(local)
                if not stat.S_ISSOCK(source.st_mode) or source.st_uid != os.getuid():
                    raise RuntimeError("本机桌面工具套接字无效。")
                sources.append((remote, local, source))
            if self._prepared and not force:
                all_match = True
                for remote, _, source in sources:
                    try:
                        if not os.path.samestat(source, os.lstat(remote)):
                            all_match = False
                            break
                    except FileNotFoundError:
                        all_match = False
                        break
                if all_match:
                    return
            # The controller checks ownership and removes only this job's
            # old socket, including one left behind by a previous process.
            if self._control_remote:
                self._unlink_local_socket(self._control_remote)
            self._transport._state("mcp_cleanup", self._jid)
            self._prepared = False
            if self._transport._state("mcp_prepare", self._jid) != "ready":
                raise RuntimeError("无法准备本轮桌面工具连接。")
            self._prepared = True
            self._check_open()
            for remote, local, _ in sources:
                os.link(local, remote, follow_symlinks=False)
            self._generation += 1
        except OSError:
            raise RuntimeError("无法连接本机桌面工具。") from None

    def _start(self) -> None:
        self._check_open()
        if self._transport._state("mcp_prepare", self._jid) != "ready":
            raise RuntimeError("目标 Mac 未准备好本轮桌面工具连接。")
        self._prepared = True
        self._check_open()
        try:
            self._proc = subprocess.Popen(
                self._argv,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                bufsize=0,
                start_new_session=True,
                env={**os.environ, "LANG": "en_US.UTF-8", "LC_ALL": "C"},
            )
            self._wait_ready(self._proc)
            self._generation += 1
        except OSError as exc:
            self._stop()
            raise RuntimeError("无法启动桌面工具的 SSH 连接。") from exc
        except BaseException:
            self._stop()
            raise

    def _wait_ready(self, proc: subprocess.Popen) -> None:
        deadline = time.monotonic() + _START_TIMEOUT
        pending = errors = b""
        with selectors.DefaultSelector() as sel:
            sel.register(proc.stdout, selectors.EVENT_READ)
            sel.register(proc.stderr, selectors.EVENT_READ)
            while sel.get_map() and not self._closed.is_set():
                left = deadline - time.monotonic()
                if left <= 0:
                    break
                for key, _ in sel.select(min(left, 0.2)):
                    data = os.read(key.fd, 4096)
                    if not data:
                        sel.unregister(key.fd)
                    elif key.fileobj is proc.stderr:
                        errors = (errors + data)[-8192:]
                    else:
                        *lines, pending = (pending + data).split(b"\n")
                        pending = pending[-4096:]
                        if b"ready" in lines and proc.poll() is None:
                            return
        if b"remote port forwarding failed" in errors.lower():
            raise _ForwardRejected(
                "目标 Mac 无法建立桌面工具连接，请检查 SSH 转发设置。"
            )
        raise self._transport.Offline("桌面工具连接已中断，将重新连接目标 Mac。")

    def _stop(self) -> None:
        proc, self._proc = self._proc, None
        if proc is None:
            return
        with suppress(OSError):
            proc.stdin.close()
        try:
            proc.wait(timeout=0.3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        finally:
            proc.stdout.close()
            proc.stderr.close()

    def _cleanup(self) -> None:
        if self._prepared:
            if self._on_device and self._control_remote:
                self._unlink_local_socket(self._control_remote)
            self._transport._state("mcp_cleanup", self._jid)
            self._prepared = False

    def _finish(self) -> None:
        with self._lock:
            with suppress(Exception):
                self._stop()
            with suppress(Exception):
                self._cleanup()

    def close(self) -> None:
        if self._closed.is_set():
            return
        self._closed.set()
        # A final remote cleanup may outlive the turn when the host is
        # offline. Don't block the engine on a fresh SSH connection timeout.
        with suppress(Exception):
            thread = threading.Thread(target=self._finish, daemon=True)
            thread.start()
            thread.join(timeout=0.8)


class _PeerConnection:
    """One accepted client stream attached to a ControlChannel."""

    def __init__(self, sock: socket.socket, conn_epoch: int, task_epoch: int):
        self.sock = sock
        self.sock.setblocking(False)
        self.conn_epoch = conn_epoch
        self.task_epoch = task_epoch
        self.write_lock = threading.Lock()
        self.closed = threading.Event()

    def send_json(self, payload: dict[str, Any], *, timeout: float = 2.0) -> bool:
        if self.closed.is_set():
            return False
        raw = _encode_frame(payload)
        view = memoryview(raw)
        sent = 0
        deadline = time.monotonic() + timeout
        with self.write_lock:
            if self.closed.is_set():
                return False
            try:
                with selectors.DefaultSelector() as sel:
                    sel.register(self.sock, selectors.EVENT_WRITE)
                    while sent < len(raw):
                        if self.closed.is_set():
                            return False
                        left = deadline - time.monotonic()
                        if left <= 0:
                            self.close()
                            return False
                        events = sel.select(min(left, 0.1))
                        if not events:
                            continue
                        try:
                            written = self.sock.send(view[sent:])
                        except BlockingIOError:
                            continue
                        if written <= 0:
                            self.close()
                            return False
                        sent += written
                return True
            except (OSError, ValueError):
                self.close()
                return False

    def close(self) -> None:
        if self.closed.is_set():
            return
        self.closed.set()
        with suppress(OSError):
            self.sock.shutdown(socket.SHUT_RDWR)
        with suppress(OSError):
            self.sock.close()


class _CallRecord:
    """State and receipt cache for one call_id within a task attempt."""

    def __init__(
        self,
        *,
        call_id: str,
        action: str,
        fingerprint: str | None,
        binding: dict[str, str],
        task_epoch: int,
        target_conn: _PeerConnection | None = None,
    ):
        self.call_id = call_id
        self.action = action
        self.fingerprint = fingerprint
        self.binding = binding
        self.task_epoch = task_epoch
        self.target_conn = target_conn
        self.state = "running"
        self.receipt: dict[str, Any] | None = None
        self.delivered = False
        self.cancel_event = threading.Event()
        self.done = threading.Event()


class ControlChannel:
    """Engine-side Unix socket server for remote internal control requests.

    Binds every request to the engine-owned (project_id, session_id, task_id,
    attempt_id, role) identity plus per-call call_id. Supports connection
    replacement, disconnect/reconnect receipt replay, idempotency conflict
    detection, and cancellation without allowing old connections to mutate a
    new task or attempt.
    """

    def __init__(
        self,
        binding: ControlBinding | dict[str, Any],
        bridge,
        *,
        socket_path: str | None = None,
        max_frame_bytes: int = _MAX_FRAME_BYTES,
    ):
        self._binding = ControlBinding.coerce(binding)
        self._bridge = self._validate_bridge(bridge)
        self._max_frame_bytes = max_frame_bytes
        self._lock = threading.Lock()
        self._closed = False
        self._cancelled = False
        self._cancel_reason = ""
        self._connection_epoch = 0
        self._task_epoch = 1
        self._active_conn: _PeerConnection | None = None
        self._calls: dict[str, _CallRecord] = {}
        self._threads: set[threading.Thread] = set()
        self._temp_dir: tempfile.TemporaryDirectory | None = None
        self._owns_socket_file = False

        if socket_path is None:
            self._temp_dir = tempfile.TemporaryDirectory(
                prefix="lyc-", dir="/tmp", ignore_cleanup_errors=True
            )
            self._socket_path = os.path.join(self._temp_dir.name, "c.sock")
        else:
            self._socket_path = _validate_local_socket(
                socket_path, "本机内部控制套接字路径"
            )
            self._owns_socket_file = True

        self._listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            self._listener.bind(self._socket_path)
            os.chmod(self._socket_path, 0o600)
            self._listener.listen(8)
            self._listener.setblocking(False)
        except BaseException:
            with suppress(OSError):
                self._listener.close()
            if self._temp_dir is not None:
                self._temp_dir.cleanup()
                self._temp_dir = None
            raise

        self._accept_thread = threading.Thread(
            target=self._accept_loop,
            name=f"liny-control-accept-{self._binding.task_id[:8]}",
            daemon=True,
        )
        self._accept_thread.start()

    @staticmethod
    def _validate_bridge(bridge):
        if callable(getattr(bridge, "handle", None)) or callable(bridge):
            return bridge
        raise TypeError("控制桥必须实现 handle(action, args, binding) 或可调用。")

    @property
    def socket_path(self) -> str:
        return self._socket_path

    @property
    def binding(self) -> ControlBinding:
        with self._lock:
            return self._binding

    @property
    def connection_epoch(self) -> int:
        with self._lock:
            return self._connection_epoch

    @property
    def task_epoch(self) -> int:
        with self._lock:
            return self._task_epoch

    @property
    def closed(self) -> bool:
        with self._lock:
            return self._closed

    @property
    def cancelled(self) -> bool:
        with self._lock:
            return self._cancelled

    def __enter__(self) -> ControlChannel:
        return self

    def __exit__(self, *_) -> None:
        self.close()

    def _spawn(self, target, *args) -> None:
        def runner():
            try:
                target(*args)
            finally:
                with self._lock:
                    self._threads.discard(threading.current_thread())

        thread = threading.Thread(target=runner, daemon=True)
        with self._lock:
            if self._closed:
                return
            self._threads.add(thread)
        thread.start()

    def _accept_loop(self) -> None:
        with selectors.DefaultSelector() as sel:
            try:
                sel.register(self._listener, selectors.EVENT_READ)
            except (OSError, ValueError):
                return
            while True:
                with self._lock:
                    if self._closed:
                        return
                try:
                    events = sel.select(0.1)
                except (OSError, ValueError):
                    return
                if not events:
                    continue
                while True:
                    try:
                        client_sock, _ = self._listener.accept()
                    except BlockingIOError:
                        break
                    except OSError:
                        return
                    self._attach_connection(client_sock)

    def _attach_connection(self, client_sock: socket.socket) -> None:
        old_conn: _PeerConnection | None = None
        with self._lock:
            if self._closed:
                with suppress(OSError):
                    client_sock.close()
                return
            self._connection_epoch += 1
            old_conn = self._active_conn
            conn = _PeerConnection(
                client_sock, self._connection_epoch, self._task_epoch
            )
            self._active_conn = conn
        if old_conn is not None:
            old_conn.close()
        self._spawn(self._serve_connection, conn)

    def drop_connection(self) -> int:
        """Invalidate and close the current peer connection without cancelling calls."""
        old_conn: _PeerConnection | None = None
        with self._lock:
            self._connection_epoch += 1
            old_conn = self._active_conn
            self._active_conn = None
            epoch = self._connection_epoch
        if old_conn is not None:
            old_conn.close()
        return epoch

    def replace_binding(
        self,
        binding: ControlBinding | dict[str, Any],
        *,
        bridge=None,
    ) -> int:
        """Switch this endpoint to a new task/attempt and invalidate old connections."""
        next_binding = ControlBinding.coerce(binding)
        next_bridge = self._validate_bridge(bridge) if bridge is not None else None
        old_conn: _PeerConnection | None = None
        to_cancel: list[tuple[_CallRecord, Any]] = []
        with self._lock:
            if self._closed:
                raise RuntimeError("控制通道已关闭。")
            old_bridge = self._bridge
            old_conn = self._active_conn
            self._active_conn = None
            self._connection_epoch += 1
            self._task_epoch += 1
            for rec in self._calls.values():
                if rec.state == "running":
                    rec.state = "done"
                    rec.receipt = _make_receipt(
                        rec.binding,
                        status="cancelled",
                        error={
                            "code": "attempt_replaced",
                            "message": "任务尝试已被替换，旧调用已取消。",
                        },
                    )
                    rec.cancel_event.set()
                    rec.done.set()
                    to_cancel.append((rec, old_bridge))
            self._calls = {}
            self._binding = next_binding
            if next_bridge is not None:
                self._bridge = next_bridge
            self._cancelled = False
            self._cancel_reason = ""
            epoch = self._task_epoch
        if old_conn is not None:
            old_conn.close()
        for rec, br in to_cancel:
            self._notify_bridge_cancel(br, rec.binding)
        return epoch

    def cancel(self, reason: str = "cancelled") -> None:
        """Cancel all in-flight calls and reject future requests on this attempt."""
        reason_text = _validate_token(reason, "取消原因", required=False) or "cancelled"
        active_conn: _PeerConnection | None = None
        to_cancel: list[tuple[_CallRecord, Any, dict[str, Any]]] = []
        with self._lock:
            if self._cancelled:
                return
            self._cancelled = True
            self._cancel_reason = reason_text
            active_conn = self._active_conn
            bridge = self._bridge
            for rec in self._calls.values():
                if rec.state == "running":
                    receipt = _make_receipt(
                        rec.binding,
                        status="cancelled",
                        error={"code": reason_text, "message": "内部控制请求已取消。"},
                    )
                    rec.state = "done"
                    rec.receipt = receipt
                    rec.cancel_event.set()
                    rec.done.set()
                    to_cancel.append((rec, bridge, receipt))
        for rec, br, receipt in to_cancel:
            if (
                active_conn is not None
                and rec.target_conn is active_conn
                and not active_conn.closed.is_set()
            ):
                if active_conn.send_json(
                    {**receipt, "connection_epoch": active_conn.conn_epoch},
                    timeout=0.3,
                ):
                    with self._lock:
                        if rec.task_epoch == self._task_epoch:
                            rec.delivered = True
            self._notify_bridge_cancel(br, rec.binding)

    def close(self) -> None:
        """Cancel in-flight calls, close sockets, join threads, and remove files."""
        with self._lock:
            already_closed = self._closed
        if already_closed:
            return
        self.cancel(reason="closed")
        with self._lock:
            if self._closed:
                return
            self._closed = True
            active_conn = self._active_conn
            self._active_conn = None
            threads = list(self._threads)
        if active_conn is not None:
            active_conn.close()
        with suppress(OSError):
            self._listener.close()
        self._accept_thread.join(timeout=1.0)
        deadline = time.monotonic() + 1.0
        for thread in threads:
            if thread is threading.current_thread():
                continue
            left = max(0.0, deadline - time.monotonic())
            thread.join(timeout=left)
        if self._owns_socket_file:
            with suppress(OSError):
                info = os.lstat(self._socket_path)
                if stat.S_ISSOCK(info.st_mode) and info.st_uid == os.getuid():
                    os.unlink(self._socket_path)
        if self._temp_dir is not None:
            self._temp_dir.cleanup()
            self._temp_dir = None

    def _serve_connection(self, conn: _PeerConnection) -> None:
        buf = bytearray()
        try:
            with selectors.DefaultSelector() as sel:
                sel.register(conn.sock, selectors.EVENT_READ)
                while not conn.closed.is_set():
                    with self._lock:
                        if (
                            self._closed
                            or self._active_conn is not conn
                            or conn.task_epoch != self._task_epoch
                        ):
                            return
                    try:
                        events = sel.select(0.1)
                    except (OSError, ValueError):
                        return
                    if not events:
                        continue
                    try:
                        chunk = conn.sock.recv(65536)
                    except BlockingIOError:
                        continue
                    except OSError:
                        return
                    if not chunk:
                        # Discard any incomplete trailing frame on disconnect.
                        return
                    buf.extend(chunk)
                    while True:
                        nl = buf.find(b"\n")
                        if nl < 0:
                            if len(buf) > self._max_frame_bytes:
                                self._send_protocol_error(
                                    conn,
                                    "frame_too_large",
                                    "控制请求超出最大长度限制。",
                                )
                                return
                            break
                        if nl > self._max_frame_bytes:
                            self._send_protocol_error(
                                conn,
                                "frame_too_large",
                                "控制请求超出最大长度限制。",
                            )
                            return
                        line = bytes(buf[:nl])
                        del buf[: nl + 1]
                        if not line.strip():
                            continue
                        try:
                            frame = json.loads(line.decode("utf-8"))
                        except (UnicodeDecodeError, ValueError):
                            self._send_protocol_error(
                                conn,
                                "invalid_frame",
                                "控制请求不是有效的 JSON。",
                            )
                            continue
                        if not self._handle_frame(conn, frame):
                            return
        finally:
            conn.close()
            with self._lock:
                if self._active_conn is conn:
                    self._active_conn = None

    def _is_conn_current_locked(self, conn: _PeerConnection) -> bool:
        return (
            not self._closed
            and not conn.closed.is_set()
            and self._active_conn is conn
            and conn.conn_epoch == self._connection_epoch
            and conn.task_epoch == self._task_epoch
        )

    def _send_protocol_error(
        self,
        conn: _PeerConnection,
        code: str,
        message: str,
        *,
        call_id: str = "",
    ) -> None:
        with self._lock:
            if not self._is_conn_current_locked(conn):
                return
            binding = {**self._binding.to_dict(), "call_id": call_id}
        conn.send_json(
            _make_receipt(
                binding,
                status="error",
                error={"code": code, "message": message},
                connection_epoch=conn.conn_epoch,
            )
        )

    def _handle_frame(self, conn: _PeerConnection, frame: Any) -> bool:
        with self._lock:
            if not self._is_conn_current_locked(conn):
                return False
            binding = self._binding
        if not isinstance(frame, dict):
            self._send_protocol_error(conn, "invalid_frame", "控制请求必须是 JSON 对象。")
            return True
        raw_call_id = frame.get("call_id") if isinstance(frame.get("call_id"), str) else ""
        if "version" in frame:
            version = frame["version"]
            if isinstance(version, bool) or version != CONTROL_PROTOCOL_VERSION:
                self._send_protocol_error(
                    conn,
                    "unsupported_version",
                    "不支持的控制协议版本。",
                    call_id=raw_call_id,
                )
                return True
        msg_type = frame.get("type")
        if msg_type is None and "action" in frame:
            msg_type = "request"
        if not isinstance(msg_type, str):
            self._send_protocol_error(
                conn,
                "invalid_frame",
                "缺少有效的控制消息类型。",
                call_id=raw_call_id,
            )
            return True

        if msg_type == "ping":
            conn.send_json(
                {
                    "version": CONTROL_PROTOCOL_VERSION,
                    "type": "pong",
                    "id": frame.get("id"),
                    "connection_epoch": conn.conn_epoch,
                }
            )
            return True

        mismatch = binding.matches_claimed(frame)
        if mismatch is not None:
            self._send_protocol_error(
                conn, "identity_mismatch", mismatch, call_id=raw_call_id
            )
            return msg_type != "hello"

        if msg_type == "hello":
            self._handle_hello(conn, frame)
            return True
        if msg_type == "request":
            self._handle_request(conn, frame)
            return True
        if msg_type == "cancel":
            self._handle_cancel(conn, frame)
            return True
        self._send_protocol_error(
            conn, "unknown_type", "不支持的控制消息类型。", call_id=raw_call_id
        )
        return True

    def _handle_hello(self, conn: _PeerConnection, frame: dict[str, Any]) -> None:
        undelivered: list[tuple[_CallRecord, dict[str, Any]]] = []
        with self._lock:
            if not self._is_conn_current_locked(conn):
                return
            ack = {
                "version": CONTROL_PROTOCOL_VERSION,
                "type": "hello_ack",
                "connection_epoch": conn.conn_epoch,
                **self._binding.to_dict(),
            }
            if frame.get("replay_undelivered") is True:
                for rec in self._calls.values():
                    if rec.state == "running":
                        rec.target_conn = conn
                    elif rec.state == "done" and not rec.delivered and rec.receipt:
                        undelivered.append(
                            (
                                rec,
                                {
                                    **rec.receipt,
                                    "replayed": True,
                                    "connection_epoch": conn.conn_epoch,
                                },
                            )
                        )
        if not conn.send_json(ack):
            return
        for rec, payload in undelivered:
            if conn.send_json(payload):
                with self._lock:
                    if rec.task_epoch == self._task_epoch:
                        rec.delivered = True

    def _handle_request(self, conn: _PeerConnection, frame: dict[str, Any]) -> None:
        try:
            call_id = _validate_token(frame.get("call_id"), "调用标识", required=True)
            action = _validate_token(
                frame.get("action"), "控制动作", required=True, max_len=128
            )
        except ValueError as exc:
            raw_call_id = (
                frame.get("call_id") if isinstance(frame.get("call_id"), str) else ""
            )
            self._send_protocol_error(
                conn, "invalid_request", str(exc), call_id=raw_call_id
            )
            return
        args = frame.get("args", {})
        if not isinstance(args, dict):
            self._send_protocol_error(
                conn,
                "invalid_request",
                "控制动作参数必须是对象。",
                call_id=call_id,
            )
            return
        try:
            fp = _fingerprint(action, args)
        except (TypeError, ValueError):
            self._send_protocol_error(
                conn,
                "invalid_request",
                "控制动作参数无法序列化。",
                call_id=call_id,
            )
            return

        reply_payload: dict[str, Any] | None = None
        mark_record: _CallRecord | None = None
        launch: tuple[_CallRecord, Any, int] | None = None

        with self._lock:
            if not self._is_conn_current_locked(conn):
                return
            existing = self._calls.get(call_id)
            if existing is not None:
                if existing.fingerprint is None:
                    # Previously cancelled before request arrived.
                    assert existing.receipt is not None
                    reply_payload = {
                        **existing.receipt,
                        "replayed": True,
                        "connection_epoch": conn.conn_epoch,
                    }
                    if not existing.delivered:
                        mark_record = existing
                elif existing.fingerprint != fp:
                    reply_payload = _make_receipt(
                        self._binding.for_call(call_id),
                        status="error",
                        error={
                            "code": "call_id_conflict",
                            "message": "同一调用标识不能使用不同动作或参数重复提交。",
                        },
                        connection_epoch=conn.conn_epoch,
                    )
                elif existing.state == "running":
                    # Reattach this reconnected peer to the live in-flight call.
                    existing.target_conn = conn
                else:
                    assert existing.receipt is not None
                    if not existing.delivered:
                        reply_payload = {
                            **existing.receipt,
                            "replayed": True,
                            "connection_epoch": conn.conn_epoch,
                        }
                        mark_record = existing
                    elif existing.receipt["status"] == "ok":
                        reply_payload = {
                            **existing.receipt,
                            "status": "duplicate",
                            "original_status": "ok",
                            "replayed": True,
                            "connection_epoch": conn.conn_epoch,
                        }
                    else:
                        reply_payload = {
                            **existing.receipt,
                            "replayed": True,
                            "connection_epoch": conn.conn_epoch,
                        }
            elif self._cancelled:
                call_binding = self._binding.for_call(call_id)
                reply_payload = _make_receipt(
                    call_binding,
                    status="cancelled",
                    error={
                        "code": self._cancel_reason or "cancelled",
                        "message": "当前任务已停止，控制请求已取消。",
                    },
                    connection_epoch=conn.conn_epoch,
                )
            else:
                call_binding = self._binding.for_call(call_id)
                record = _CallRecord(
                    call_id=call_id,
                    action=action,
                    fingerprint=fp,
                    binding=call_binding,
                    task_epoch=self._task_epoch,
                    target_conn=conn,
                )
                self._calls[call_id] = record
                launch = (record, self._bridge, self._task_epoch)

        if reply_payload is not None:
            if conn.send_json(reply_payload) and mark_record is not None:
                with self._lock:
                    if mark_record.task_epoch == self._task_epoch:
                        mark_record.delivered = True
            return

        if launch is not None:
            record, bridge, task_epoch = launch
            self._spawn(self._run_call, record, bridge, action, args, task_epoch)

    def _handle_cancel(self, conn: _PeerConnection, frame: dict[str, Any]) -> None:
        raw_reason = frame.get("reason")
        reason = (
            raw_reason
            if isinstance(raw_reason, str)
            and raw_reason
            and len(raw_reason) <= 128
            and not any(c in raw_reason for c in "\0\r\n")
            else "cancelled"
        )
        scope = frame.get("scope")
        if scope == "attempt" or frame.get("call_id") is None:
            self.cancel(reason=reason)
            with self._lock:
                if not self._is_conn_current_locked(conn):
                    return
                binding = {**self._binding.to_dict(), "call_id": ""}
            conn.send_json(
                _make_receipt(
                    binding,
                    status="cancelled",
                    error={"code": reason, "message": "当前尝试的控制请求已全部取消。"},
                    connection_epoch=conn.conn_epoch,
                )
            )
            return

        try:
            call_id = _validate_token(frame.get("call_id"), "调用标识", required=True)
        except ValueError as exc:
            self._send_protocol_error(conn, "invalid_request", str(exc))
            return

        bridge_to_notify = None
        binding_to_notify: dict[str, str] | None = None
        record_to_mark: _CallRecord | None = None
        reply_payload: dict[str, Any] | None = None

        with self._lock:
            if not self._is_conn_current_locked(conn):
                return
            existing = self._calls.get(call_id)
            if existing is None:
                call_binding = self._binding.for_call(call_id)
                receipt = _make_receipt(
                    call_binding,
                    status="cancelled",
                    error={"code": reason, "message": "内部控制请求已取消。"},
                )
                record = _CallRecord(
                    call_id=call_id,
                    action="",
                    fingerprint=None,
                    binding=call_binding,
                    task_epoch=self._task_epoch,
                    target_conn=conn,
                )
                record.state = "done"
                record.receipt = receipt
                record.cancel_event.set()
                record.done.set()
                self._calls[call_id] = record
                record_to_mark = record
                reply_payload = {**receipt, "connection_epoch": conn.conn_epoch}
            elif existing.state == "running":
                receipt = _make_receipt(
                    existing.binding,
                    status="cancelled",
                    error={"code": reason, "message": "内部控制请求已取消。"},
                )
                existing.state = "done"
                existing.receipt = receipt
                existing.cancel_event.set()
                existing.done.set()
                bridge_to_notify = self._bridge
                binding_to_notify = dict(existing.binding)
                record_to_mark = existing
                reply_payload = {**receipt, "connection_epoch": conn.conn_epoch}
            else:
                assert existing.receipt is not None
                reply_payload = {
                    **existing.receipt,
                    "connection_epoch": conn.conn_epoch,
                }
                if not existing.delivered:
                    record_to_mark = existing

        if bridge_to_notify is not None and binding_to_notify is not None:
            self._notify_bridge_cancel(bridge_to_notify, binding_to_notify)
        if reply_payload is not None and conn.send_json(reply_payload):
            if record_to_mark is not None:
                with self._lock:
                    if record_to_mark.task_epoch == self._task_epoch:
                        record_to_mark.delivered = True

    def _run_call(
        self,
        record: _CallRecord,
        bridge,
        action: str,
        args: dict[str, Any],
        task_epoch: int,
    ) -> None:
        try:
            handler = getattr(bridge, "handle", None)
            if callable(handler):
                raw = handler(action, copy.deepcopy(args), dict(record.binding))
            else:
                raw = bridge(action, copy.deepcopy(args), dict(record.binding))
            receipt = _normalize_receipt(raw, record.binding)
        except ControlError as exc:
            receipt = _make_receipt(
                record.binding,
                status="error",
                error={"code": exc.code, "message": exc.message},
            )
        except Exception:
            receipt = _make_receipt(
                record.binding,
                status="error",
                error={"code": "bridge_error", "message": "内部控制请求执行失败。"},
            )

        target: _PeerConnection | None = None
        with self._lock:
            if self._task_epoch != task_epoch or record.state != "running":
                return
            record.state = "done"
            record.receipt = receipt
            record.done.set()
            if (
                not self._closed
                and record.target_conn is not None
                and record.target_conn is self._active_conn
                and not record.target_conn.closed.is_set()
                and record.target_conn.task_epoch == task_epoch
            ):
                target = record.target_conn

        if target is not None:
            if target.send_json({**receipt, "connection_epoch": target.conn_epoch}):
                with self._lock:
                    if self._task_epoch == task_epoch:
                        record.delivered = True

    @staticmethod
    def _notify_bridge_cancel(bridge, binding: dict[str, str]) -> None:
        cancel_fn = getattr(bridge, "cancel", None)
        if callable(cancel_fn):
            with suppress(Exception):
                cancel_fn(dict(binding))


class ControlTunnel:
    """Combines a ControlChannel with an SSH/local Tunnel for one remote turn.

    Supports both control-only mode (when desktop/browser MCP tools are off)
    and dual-channel mode (preserving the desktop MCP socket over the same
    dedicated SSH connection or local socket directory).
    """

    def __init__(
        self,
        transport,
        jid: str,
        *,
        binding: ControlBinding | dict[str, Any],
        bridge,
        desktop_socket: str | None = None,
        control_socket: str | None = None,
        control_remote_name: str = "control.sock",
        tunnel_factory=None,
    ):
        self._channel = ControlChannel(
            binding=binding,
            bridge=bridge,
            socket_path=control_socket,
        )
        factory = tunnel_factory or Tunnel
        try:
            self._tunnel = factory(
                transport,
                jid,
                desktop_socket,
                control_socket=self._channel.socket_path,
                control_remote_name=control_remote_name,
            )
        except BaseException:
            self._channel.close()
            raise

    @property
    def channel(self) -> ControlChannel:
        return self._channel

    @property
    def tunnel(self) -> Tunnel:
        return self._tunnel

    @property
    def binding(self) -> ControlBinding:
        return self._channel.binding

    @property
    def local_control_socket(self) -> str:
        return self._channel.socket_path

    @property
    def remote_control_socket(self) -> str | None:
        return self._tunnel.control_remote_socket

    @property
    def remote_desktop_socket(self) -> str | None:
        return self._tunnel.remote_socket

    @property
    def generation(self) -> int:
        return self._tunnel.generation

    @property
    def closed(self) -> bool:
        return self._channel.closed and self._tunnel.closed

    def __enter__(self) -> ControlTunnel:
        return self

    def __exit__(self, *_) -> None:
        self.close()

    def ensure(self) -> None:
        self._tunnel.ensure()

    def reconnect(self) -> int:
        """Invalidate any stale peer stream and replace the underlying tunnel."""
        self._channel.drop_connection()
        return self._tunnel.reconnect()

    def replace_attempt(
        self,
        binding: ControlBinding | dict[str, Any],
        *,
        bridge=None,
        reconnect: bool = True,
    ) -> int:
        """Switch to a new task/attempt binding and isolate prior connections."""
        epoch = self._channel.replace_binding(binding, bridge=bridge)
        if reconnect:
            self._tunnel.reconnect()
        return epoch

    def cancel(self, reason: str = "cancelled") -> None:
        self._channel.cancel(reason=reason)

    def close(self) -> None:
        try:
            self._channel.close()
        finally:
            self._tunnel.close()


class ControlClient:
    """Client helper speaking the control tunnel NDJSON protocol over AF_UNIX."""

    def __init__(
        self,
        socket_path: str,
        *,
        binding: ControlBinding | dict[str, Any] | None = None,
        timeout: float = 10.0,
    ):
        self._socket_path = os.fspath(socket_path)
        self._binding = (
            binding.to_dict()
            if isinstance(binding, ControlBinding)
            else (dict(binding) if isinstance(binding, dict) else {})
        )
        self._timeout = timeout
        self._sock: socket.socket | None = None
        self._buf = bytearray()
        self._buffered_frames: list[dict[str, Any]] = []
        self._connection_epoch = 0

    @property
    def connection_epoch(self) -> int:
        return self._connection_epoch

    @property
    def connected(self) -> bool:
        return self._sock is not None

    def __enter__(self) -> ControlClient:
        self.connect()
        return self

    def __exit__(self, *_) -> None:
        self.close()

    def connect(
        self, *, hello: bool = True, replay_undelivered: bool = False
    ) -> dict[str, Any] | None:
        self.close()
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self._timeout)
        try:
            sock.connect(self._socket_path)
        except BaseException:
            sock.close()
            raise
        self._sock = sock
        self._buf.clear()
        if not hello:
            return None
        payload: dict[str, Any] = {
            "version": CONTROL_PROTOCOL_VERSION,
            "type": "hello",
            "replay_undelivered": bool(replay_undelivered),
            **self._binding,
        }
        self.send_raw(payload)
        ack = self.recv_frame()
        if ack.get("type") == "hello_ack":
            self._connection_epoch = int(ack.get("connection_epoch") or 0)
        return ack

    def reconnect(
        self, *, hello: bool = True, replay_undelivered: bool = False
    ) -> dict[str, Any] | None:
        return self.connect(hello=hello, replay_undelivered=replay_undelivered)

    def close(self) -> None:
        sock, self._sock = self._sock, None
        self._buf.clear()
        self._buffered_frames.clear()
        if sock is not None:
            with suppress(OSError):
                sock.shutdown(socket.SHUT_RDWR)
            with suppress(OSError):
                sock.close()

    def send_raw(self, payload: dict[str, Any]) -> None:
        if self._sock is None:
            raise ConnectionError("控制客户端尚未连接。")
        try:
            self._sock.sendall(_encode_frame(payload))
        except OSError as exc:
            self.close()
            raise ConnectionError("控制连接已断开。") from exc

    def send_request(
        self,
        action: str,
        args: dict[str, Any] | None = None,
        *,
        call_id: str | None = None,
        extra: dict[str, Any] | None = None,
    ) -> str:
        cid = call_id if call_id is not None else uuid.uuid4().hex
        payload: dict[str, Any] = {
            "version": CONTROL_PROTOCOL_VERSION,
            "type": "request",
            "call_id": cid,
            "action": action,
            "args": {} if args is None else args,
            **self._binding,
        }
        if extra:
            payload.update(extra)
        self.send_raw(payload)
        return cid

    def recv_frame(self, timeout: float | None = None) -> dict[str, Any]:
        if self._buffered_frames:
            return self._buffered_frames.pop(0)
        return self._read_next(timeout=timeout)

    def _read_next(self, timeout: float | None = None) -> dict[str, Any]:
        if self._sock is None:
            raise ConnectionError("控制客户端尚未连接。")
        limit = self._timeout if timeout is None else timeout
        deadline = time.monotonic() + limit
        while True:
            nl = self._buf.find(b"\n")
            if nl >= 0:
                line = bytes(self._buf[:nl])
                del self._buf[: nl + 1]
                if not line.strip():
                    continue
                return json.loads(line.decode("utf-8"))
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError("等待控制回执超时。")
            try:
                self._sock.settimeout(left)
                chunk = self._sock.recv(65536)
            except TimeoutError as exc:
                raise TimeoutError("等待控制回执超时。") from exc
            except OSError as exc:
                self.close()
                raise ConnectionError("控制连接已断开。") from exc
            if not chunk:
                self.close()
                raise ConnectionError("控制连接已关闭。")
            self._buf.extend(chunk)

    def wait_receipt(
        self, call_id: str, *, timeout: float | None = None
    ) -> dict[str, Any]:
        for idx, frame in enumerate(self._buffered_frames):
            if frame.get("type") == "receipt" and frame.get("call_id") == call_id:
                return self._buffered_frames.pop(idx)
        limit = self._timeout if timeout is None else timeout
        deadline = time.monotonic() + limit
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError("等待指定调用回执超时。")
            frame = self._read_next(timeout=left)
            if frame.get("type") == "receipt" and frame.get("call_id") == call_id:
                return frame
            self._buffered_frames.append(frame)

    def request(
        self,
        action: str,
        args: dict[str, Any] | None = None,
        *,
        call_id: str | None = None,
        retries: int = 0,
        retry_delay: float = 0.05,
        timeout: float | None = None,
    ) -> dict[str, Any]:
        cid = call_id if call_id is not None else uuid.uuid4().hex
        attempts = max(0, int(retries)) + 1
        last_error: Exception | None = None
        for attempt in range(attempts):
            try:
                if self._sock is None:
                    self.connect()
                self.send_request(action, args, call_id=cid)
                return self.wait_receipt(cid, timeout=timeout)
            except ConnectionError as exc:
                last_error = exc
                self.close()
                if attempt + 1 >= attempts:
                    raise
                time.sleep(retry_delay)
        assert last_error is not None
        raise last_error

    def cancel(
        self,
        call_id: str | None = None,
        *,
        reason: str = "cancelled",
        scope: str | None = None,
        timeout: float | None = None,
    ) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "version": CONTROL_PROTOCOL_VERSION,
            "type": "cancel",
            "reason": reason,
            **self._binding,
        }
        if call_id is not None:
            payload["call_id"] = call_id
        if scope is not None:
            payload["scope"] = scope
        self.send_raw(payload)
        target_call = "" if (scope == "attempt" or call_id is None) else call_id
        return self.wait_receipt(target_call, timeout=timeout)

    def ping(self, ping_id: str = "ping", *, timeout: float | None = None) -> dict[str, Any]:
        self.send_raw(
            {
                "version": CONTROL_PROTOCOL_VERSION,
                "type": "ping",
                "id": ping_id,
            }
        )
        limit = self._timeout if timeout is None else timeout
        deadline = time.monotonic() + limit
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError("等待控制心跳超时。")
            frame = self._read_next(timeout=left)
            if frame.get("type") == "pong" and frame.get("id") == ping_id:
                return frame
            self._buffered_frames.append(frame)
