"""Expose one private MCP socket per Claude turn, locally or over SSH."""

from __future__ import annotations

import os
import selectors
import stat
import subprocess
import threading
import time
from contextlib import suppress


_START_TIMEOUT = 15.0
_OVERRIDES = {"clearallforwardings", "controlmaster", "controlpath", "controlpersist"}


class _ForwardRejected(RuntimeError):
    pass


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
    def __init__(self, transport, jid: str, local_socket: str):
        self._transport = transport
        self._jid = transport._id(jid)
        local = os.fspath(local_socket)
        if not os.path.isabs(local) or any(c in local for c in ":\0\r\n\\"):
            raise ValueError("无效的本机桌面工具套接字路径。")
        remote = f"/tmp/liny-{self._jid}/mcp.sock"
        self._local = local
        self._remote = remote
        self._on_device = getattr(transport, "local", False) is True
        # A pipe ties the remote command to this process, including a local
        # crash. Only the validated job id is interpolated in the shell script.
        self._argv = (
            []
            if self._on_device
            else [
                *_dedicated_ssh(transport._SSH),
                "-R",
                f"{remote}:{local}",
                transport._HOST,
                f"test -S {remote} && echo ready && exec /bin/cat >/dev/null",
            ]
        )
        self._proc: subprocess.Popen | None = None
        self._prepared = False
        self._lock = threading.Lock()
        self._closed = threading.Event()

    def ensure(self) -> None:
        with self._lock:
            self._check_open()
            if self._on_device:
                self._link_socket()
                return
            if self._proc is not None and self._proc.poll() is None:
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
                if not first:
                    raise
                self._cleanup()
                self._start()

    def _check_open(self) -> None:
        if self._closed.is_set():
            raise RuntimeError("本轮桌面工具连接已关闭。")

    def _link_socket(self) -> None:
        # Both paths are in private subdirectories of /tmp. A hard link to
        # the live socket needs no SSH server, port or extra relay process.
        # Reconnecting after an engine restart must replace the stale inode.
        try:
            source = os.lstat(self._local)
            if not stat.S_ISSOCK(source.st_mode) or source.st_uid != os.getuid():
                raise RuntimeError("本机桌面工具套接字无效。")
            if self._prepared:
                with suppress(FileNotFoundError):
                    if os.path.samestat(source, os.lstat(self._remote)):
                        return
            # The controller checks ownership and removes only this job's
            # old socket, including one left behind by a previous process.
            self._transport._state("mcp_cleanup", self._jid)
            self._prepared = False
            if self._transport._state("mcp_prepare", self._jid) != "ready":
                raise RuntimeError("无法准备本轮桌面工具连接。")
            self._prepared = True
            self._check_open()
            os.link(self._local, self._remote, follow_symlinks=False)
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
