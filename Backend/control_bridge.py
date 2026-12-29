"""Bidirectional control bridge between a detached worker and the Liny engine.

The bridge carries structured control requests (version, action, args and an
engine-bound identity) and receipts (status, call_id, result, error).  The same
entry point is used by the local Unix socket, a remote tunnel and the HTTP API:
``ControlService.handle(action, args, binding)``.

The transport is deliberately independent from any business module.  A worker
process only learns an opaque per-attempt token and a short-lived socket path;
the engine attaches ``project_id``, ``session_id``, ``task_id``, ``attempt_id``
and ``role`` when it accepts a connection.  The model can only supply the
business ``action`` and ``args``.
"""

from __future__ import annotations

import contextlib
import fcntl
import hashlib
import json
import os
import secrets
import shutil
import socket
import stat
import tempfile
import threading
import time
from pathlib import Path

VERSION = 1
STATUSES = ("ok", "waiting", "error", "cancelled", "duplicate")
BINDING_FIELDS = (
    "project_id",
    "session_id",
    "task_id",
    "attempt_id",
    "call_id",
    "role",
)
_BASE_FIELDS = tuple(field for field in BINDING_FIELDS if field != "call_id")
_ENDPOINT = "endpoint.json"
_IDENTITY = "identity.json"
_CALLS = "calls"
_LOCK = "lock"
_MAX_LINE = 4 * 1024 * 1024
_POLL = 0.02

ENV_DIR = "LINY_CONTROL_DIR"
ENV_TOKEN = "LINY_CONTROL_TOKEN"

ERR_STALE_CONNECTION = "连接已失效"
ERR_STALE_ATTEMPT = "任务尝试已失效"
ERR_UNAVAILABLE = "控制桥不可用"
ERR_NO_HANDLER = "控制处理器未绑定"
ERR_BAD_BINDING = "身份绑定无效"
ERR_BOUND_BY_ENGINE = "身份绑定由引擎提供"


class ControlError(Exception):
    """A request or receipt contract violation."""


class Unavailable(ControlError):
    """The bridge endpoint cannot currently be reached."""


# --------------------------------------------------------------------------
# Wire contract


def _json_bytes(data) -> bytes:
    return json.dumps(
        data, ensure_ascii=False, allow_nan=False, separators=(",", ":")
    ).encode("utf-8")


def _canonical(data) -> bytes:
    return _json_bytes(data)


def make_receipt(status: str, call_id: str, result=None, error=None) -> dict:
    if status not in STATUSES:
        raise ControlError("回执状态无效。")
    if not isinstance(call_id, str):
        raise ControlError("回执缺少调用标识。")
    if error is not None and not isinstance(error, str):
        error = str(error)
    return {"status": status, "call_id": call_id, "result": result, "error": error}


def error_receipt(call_id, message) -> dict:
    cid = call_id if isinstance(call_id, str) else ""
    return make_receipt("error", cid, None, str(message))


def validate_binding(binding, *, require_call_id: bool = True) -> dict:
    if not isinstance(binding, dict):
        raise ControlError(ERR_BAD_BINDING + "。")
    extra = set(binding) - set(BINDING_FIELDS)
    if extra:
        raise ControlError(ERR_BAD_BINDING + "。")
    fields = BINDING_FIELDS if require_call_id else _BASE_FIELDS
    for field in fields:
        value = binding.get(field)
        if not isinstance(value, str) or not value.strip():
            raise ControlError(ERR_BAD_BINDING + "。")
    if require_call_id:
        return {field: binding[field] for field in BINDING_FIELDS}
    return {field: binding[field] for field in _BASE_FIELDS}


def validate_request(payload) -> tuple[int, str, dict, dict]:
    if not isinstance(payload, dict):
        raise ControlError("控制请求必须是对象。")
    extra = set(payload) - {"version", "action", "args", "binding"}
    if extra:
        raise ControlError("控制请求包含未知字段。")
    version = payload.get("version")
    if isinstance(version, bool) or not isinstance(version, int):
        raise ControlError("不支持的请求版本。")
    if version != VERSION:
        raise ControlError(f"不支持的请求版本: {version}")
    action = payload.get("action")
    if not isinstance(action, str) or not action.strip():
        raise ControlError("控制动作无效。")
    args = payload.get("args")
    if not isinstance(args, dict):
        raise ControlError("控制参数必须是对象。")
    binding = validate_binding(payload.get("binding"))
    return version, action, args, binding


def decode_receipt(payload) -> dict:
    if not isinstance(payload, dict):
        raise ControlError("回执必须是对象。")
    if set(payload) != {"status", "call_id", "result", "error"}:
        raise ControlError("回执字段无效。")
    status = payload.get("status")
    if status not in STATUSES:
        raise ControlError("回执状态无效。")
    call_id = payload.get("call_id")
    if not isinstance(call_id, str):
        raise ControlError("回执缺少调用标识。")
    error = payload.get("error")
    if error is not None and not isinstance(error, str):
        raise ControlError("回执错误字段无效。")
    return {
        "status": status,
        "call_id": call_id,
        "result": payload.get("result"),
        "error": error,
    }


def request_fingerprint(version: int, action: str, args: dict, binding: dict) -> str:
    identity = {field: binding[field] for field in _BASE_FIELDS}
    try:
        raw = _canonical([version, action, args, identity])
    except (TypeError, ValueError) as exc:
        raise ControlError("控制参数无法编码。") from exc
    return hashlib.sha256(raw).hexdigest()


# --------------------------------------------------------------------------
# Private file helpers


def _ensure_dir(path: Path) -> Path:
    path = Path(path)
    if os.path.lexists(path):
        info = os.lstat(path)
        if not stat.S_ISDIR(info.st_mode):
            raise ControlError("控制目录无效。")
        if info.st_uid != os.geteuid():
            raise ControlError("控制目录归属无效。")
        return path
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(path, 0o700)
    return path


def _read_json(path: Path):
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(info.st_mode):
        raise ControlError("控制文件无效。")
    flags = os.O_RDONLY
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    try:
        fd = os.open(path, flags)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as handle:
        raw = handle.read(_MAX_LINE + 1)
    if len(raw) > _MAX_LINE:
        raise ControlError("控制文件过大。")
    try:
        return json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ControlError("控制文件损坏。") from exc


def _write_json(path: Path, data) -> None:
    path = Path(path)
    _ensure_dir(path.parent)
    raw = _json_bytes(data)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=path.parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as handle:
            handle.write(raw)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise


def _remove(path: Path) -> None:
    with contextlib.suppress(FileNotFoundError):
        os.unlink(path)


def _read_identity(directory: Path):
    data = _read_json(Path(directory) / _IDENTITY)
    if data is None:
        return None
    if not isinstance(data, dict) or data.get("version") != VERSION:
        raise ControlError("身份记录无效。")
    token = data.get("token")
    if not isinstance(token, str) or not token:
        raise ControlError("身份记录无效。")
    try:
        base = validate_binding(
            {field: data.get(field) for field in _BASE_FIELDS},
            require_call_id=False,
        )
    except ControlError as exc:
        raise ControlError("身份记录无效。") from exc
    return {**base, "token": token}


def create_identity(directory: Path, binding: dict, *, attempt_token=None) -> dict:
    base = validate_binding(binding, require_call_id=False)
    directory = _ensure_dir(Path(directory))
    token = attempt_token or secrets.token_hex(16)
    if not isinstance(token, str) or not token:
        raise ControlError("身份令牌无效。")
    identity = {"version": VERSION, **base, "token": token, "created": time.time()}
    _write_json(directory / _IDENTITY, identity)
    return identity


def read_identity(directory: Path):
    return _read_identity(directory)


def read_endpoint(directory: Path):
    return _read_endpoint(directory)


def _read_endpoint(directory: Path):
    data = _read_json(Path(directory) / _ENDPOINT)
    if data is None:
        return None
    if not isinstance(data, dict) or data.get("version") != VERSION:
        raise ControlError("连接端点无效。")
    for field in ("path", "connection"):
        if not isinstance(data.get(field), str) or not data[field]:
            raise ControlError("连接端点无效。")
    generation = data.get("generation")
    if isinstance(generation, bool) or not isinstance(generation, int):
        raise ControlError("连接端点无效。")
    return data


# --------------------------------------------------------------------------
# Transport-neutral control service


class ControlService:
    """Request/receipt entry usable by the local socket, tunnel and API.

    ``dispatcher(action, args, binding)`` is supplied by the engine (or a test
    double).  It returns either a raw JSON result, a receipt dictionary with a
    valid status, or raises an exception.  The service never invents business
    results: a missing dispatcher is an explicit ``error`` receipt.
    """

    def __init__(
        self,
        directory: Path,
        dispatcher=None,
        *,
        attempt_token: str | None = None,
        connection_token: str | None = None,
    ):
        self.directory = _ensure_dir(Path(directory))
        self.dispatcher = dispatcher
        self.attempt_token = attempt_token
        self.connection_token = connection_token
        self._thread_lock = threading.RLock()

    # -- guards ----------------------------------------------------------
    def set_connection(self, connection_token: str | None) -> None:
        self.connection_token = connection_token

    def _guard(self) -> None:
        if self.attempt_token:
            identity = _read_identity(self.directory)
            if identity is not None and identity.get("token") != self.attempt_token:
                raise ControlError(ERR_STALE_ATTEMPT + "。")
        if self.connection_token:
            endpoint = _read_endpoint(self.directory)
            if endpoint is not None and endpoint.get("connection") != self.connection_token:
                raise ControlError(ERR_STALE_CONNECTION + "。")

    @contextlib.contextmanager
    def _locked(self):
        with self._thread_lock:
            path = self.directory / _LOCK
            fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX)
                yield
            finally:
                with contextlib.suppress(OSError):
                    fcntl.flock(fd, fcntl.LOCK_UN)
                os.close(fd)

    def _call_path(self, binding: dict) -> Path:
        # Role is call metadata, not part of the durable call identity: a replay
        # with another role must collide with the original call id.
        scope = {
            field: binding[field]
            for field in ("project_id", "session_id", "task_id", "attempt_id")
        }
        raw = _canonical([scope, binding["call_id"]])
        name = hashlib.sha256(raw).hexdigest() + ".json"
        return self.directory / _CALLS / name

    def _identity_base(self):
        return _read_identity(self.directory)

    # -- public entry ----------------------------------------------------
    def handle(self, action, args, binding, *, wait=None) -> dict:
        """Transport-neutral entry: ``handle(action, args, binding)``."""
        cid = ""
        if isinstance(binding, dict) and isinstance(binding.get("call_id"), str):
            cid = binding["call_id"]
        payload = {
            "version": VERSION,
            "action": action,
            "args": args,
            "binding": binding,
        }
        if not cid:
            return error_receipt("", ERR_BAD_BINDING + "。")
        try:
            validate_request(payload)
        except ControlError as exc:
            return error_receipt(cid, str(exc))
        return self.request(payload, wait=wait)

    def request(self, payload, *, wait=None) -> dict:
        cid_hint = ""
        if isinstance(payload, dict):
            binding_hint = payload.get("binding")
            if isinstance(binding_hint, dict) and isinstance(
                binding_hint.get("call_id"), str
            ):
                cid_hint = binding_hint["call_id"]
        try:
            version, action, args, binding = validate_request(payload)
            self._guard()
            self._check_scope(binding)
            fingerprint = request_fingerprint(version, action, args, binding)
        except ControlError as exc:
            return error_receipt(cid_hint, str(exc))
        call_id = binding["call_id"]
        path = self._call_path(binding)
        with self._locked():
            record = _read_json(path)
            if record is not None:
                if record.get("fingerprint") != fingerprint:
                    return error_receipt(call_id, "call_id 已用于不同请求。")
                duplicate = True
            else:
                duplicate = False
                record = {
                    "version": version,
                    "call_id": call_id,
                    "fingerprint": fingerprint,
                    "action": action,
                    "binding": binding,
                    "phase": "running",
                    "receipt": make_receipt("waiting", call_id, None, None),
                    "created": time.time(),
                    "updated": time.time(),
                }
                _write_json(path, record)
        if duplicate:
            current = record["receipt"]
            if record.get("phase") == "done":
                return make_receipt(
                    "duplicate", call_id, current.get("result"), current.get("error")
                )
            if wait is not None:
                final = self.wait(call_id, binding, timeout=wait)
                if final["status"] != "waiting":
                    return make_receipt(
                        "duplicate", call_id, final.get("result"), final.get("error")
                    )
                return final
            return make_receipt(
                "duplicate", call_id, current.get("result"), current.get("error")
            )

        # First execution.  The handler runs outside the store lock so other
        # jobs/requests and engine polling are never blocked by a waiting call.
        try:
            receipt = self._invoke(action, args, binding)
        except ControlError as exc:
            receipt = error_receipt(call_id, str(exc))
        except Exception as exc:  # noqa: BLE001 - surface a receipt, never crash a worker
            receipt = error_receipt(call_id, f"控制处理失败: {exc}")
        phase = "waiting" if receipt["status"] == "waiting" else "done"
        with self._locked():
            latest = _read_json(path)
            if latest is not None and latest.get("phase") == "done":
                # Cancellation or an explicit completion won the race.
                receipt = latest["receipt"]
            elif latest is not None:
                latest["phase"] = phase
                latest["receipt"] = receipt
                latest["updated"] = time.time()
                _write_json(path, latest)
        if receipt["status"] == "waiting" and wait is not None:
            return self.wait(call_id, binding, timeout=wait)
        return receipt

    def _invoke(self, action: str, args: dict, binding: dict) -> dict:
        handler = self.dispatcher
        if not callable(handler):
            raise ControlError(ERR_NO_HANDLER + "。")
        outcome = handler(action, args, binding)
        if (
            isinstance(outcome, dict)
            and isinstance(outcome.get("status"), str)
            and outcome.get("status") in STATUSES
        ):
            status = outcome["status"]
            if status == "duplicate" and "call_id" not in outcome:
                raise ControlError("duplicate 回执缺少原调用标识。")
            if outcome.get("call_id", binding["call_id"]) != binding["call_id"]:
                raise ControlError("回执身份不匹配。")
            result = outcome.get("result")
            error = outcome.get("error")
            try:
                _canonical(result)
            except (TypeError, ValueError) as exc:
                raise ControlError("控制结果无法编码。") from exc
            return make_receipt(status, binding["call_id"], result, error)
        try:
            _canonical(outcome)
        except (TypeError, ValueError) as exc:
            raise ControlError("控制结果无法编码。") from exc
        return make_receipt("ok", binding["call_id"], outcome, None)

    def _check_scope(self, binding: dict) -> None:
        identity = self._identity_base()
        if identity is None:
            return
        # The engine binds role per call; project/session/task/attempt identify
        # the durable job and must match the persisted identity exactly.
        for field in ("project_id", "session_id", "task_id", "attempt_id"):
            if binding[field] != identity[field]:
                raise ControlError(ERR_BAD_BINDING + "。")

    def wait(self, call_id: str, binding: dict, timeout=None) -> dict:
        """Wait for a live answer; never holds the engine's project lock."""
        try:
            binding = validate_binding(binding)
            self._guard()
            self._check_scope(binding)
            if binding["call_id"] != call_id:
                raise ControlError(ERR_BAD_BINDING + "。")
        except ControlError as exc:
            return error_receipt(call_id, str(exc))
        path = self._call_path(binding)
        deadline = None if timeout is None else time.monotonic() + max(0.0, float(timeout))
        while True:
            with self._locked():
                record = _read_json(path)
                if record is None:
                    return error_receipt(call_id, "未知调用。")
                receipt = record["receipt"]
                phase = record.get("phase")
            if phase == "done" or receipt.get("status") != "waiting":
                return receipt
            remaining = None if deadline is None else deadline - time.monotonic()
            if remaining is not None and remaining <= 0:
                return receipt
            time.sleep(_POLL if remaining is None else min(_POLL, max(0.001, remaining)))

    def resume(self, call_id: str, binding: dict, *, wait=None) -> dict:
        """Return the stored receipt (optionally waiting for completion)."""
        try:
            binding = validate_binding(binding)
            self._guard()
            self._check_scope(binding)
            if binding["call_id"] != call_id:
                raise ControlError(ERR_BAD_BINDING + "。")
        except ControlError as exc:
            return error_receipt(call_id, str(exc))
        path = self._call_path(binding)
        with self._locked():
            record = _read_json(path)
            if record is None:
                return error_receipt(call_id, "未知调用。")
            receipt = record["receipt"]
            phase = record.get("phase")
        if phase == "done" or wait is None:
            return receipt
        return self.wait(call_id, binding, timeout=wait)

    def complete(
        self,
        call_id: str,
        binding: dict,
        *,
        status: str = "ok",
        result=None,
        error=None,
    ) -> dict:
        """Resolve a waiting call; idempotent and never overwrites a final one."""
        if status not in ("ok", "error", "cancelled"):
            return error_receipt(call_id, "完成状态无效。")
        try:
            binding = validate_binding(binding)
            self._guard()
            self._check_scope(binding)
            if binding["call_id"] != call_id:
                raise ControlError(ERR_BAD_BINDING + "。")
            _canonical(result)
        except ControlError as exc:
            return error_receipt(call_id, str(exc))
        path = self._call_path(binding)
        with self._locked():
            record = _read_json(path)
            if record is None:
                return error_receipt(call_id, "未知调用。")
            if record.get("phase") == "done":
                return record["receipt"]
            receipt = make_receipt(status, call_id, result, error)
            record["phase"] = "done"
            record["receipt"] = receipt
            record["updated"] = time.time()
            _write_json(path, record)
            return receipt

    def cancel(self, binding: dict, *, reason=None) -> dict:
        """Cancel one call (used by an explicit client cancellation)."""
        try:
            binding = validate_binding(binding)
            self._guard()
            self._check_scope(binding)
        except ControlError as exc:
            return error_receipt(
                binding.get("call_id") if isinstance(binding, dict) else "", str(exc)
            )
        call_id = binding["call_id"]
        return self._cancel_path(self._call_path(binding), call_id, reason)

    def cancel_pending(self, *, call_id=None, reason=None) -> list[dict]:
        """Cancel every unfinished call of this job/attempt."""
        cancelled: list[dict] = []
        try:
            self._guard()
            identity = self._identity_base()
        except ControlError:
            return cancelled
        calls = self.directory / _CALLS
        if not calls.exists():
            return cancelled
        for path in sorted(calls.glob("*.json")):
            with self._locked():
                record = _read_json(path)
                if record is None or record.get("phase") == "done":
                    continue
                if call_id is not None and record.get("call_id") != call_id:
                    continue
                if identity is not None:
                    binding = record.get("binding")
                    if not isinstance(binding, dict):
                        continue
                    if any(
                        binding.get(f) != identity.get(f)
                        for f in ("project_id", "session_id", "task_id", "attempt_id")
                    ):
                        continue
                receipt = make_receipt(
                    "cancelled", record["call_id"], None, reason or "已取消。"
                )
                record["phase"] = "done"
                record["receipt"] = receipt
                record["updated"] = time.time()
                _write_json(path, record)
                cancelled.append(receipt)
        return cancelled

    def _cancel_path(self, path: Path, call_id: str, reason) -> dict:
        with self._locked():
            record = _read_json(path)
            if record is None:
                return error_receipt(call_id, "未知调用。")
            if record.get("phase") == "done":
                current = record["receipt"]
                return make_receipt(
                    "duplicate", call_id, current.get("result"), current.get("error")
                )
            receipt = make_receipt("cancelled", call_id, None, reason or "已取消。")
            record["phase"] = "done"
            record["receipt"] = receipt
            record["updated"] = time.time()
            _write_json(path, record)
            return receipt


# --------------------------------------------------------------------------
# Local socket transport


def _short_socket_dir() -> Path:
    base = "/tmp" if os.path.isdir("/tmp") and os.access("/tmp", os.W_OK) else None
    path = Path(tempfile.mkdtemp(prefix="liny-ctl-", dir=base))
    os.chmod(path, 0o700)
    return path


class BridgeServer:
    """Per-job Unix socket endpoint backed by a :class:`ControlService`."""

    def __init__(self, control_dir: Path, service: ControlService, identity: dict):
        self.directory = Path(control_dir)
        self.service = service
        self.identity = {
            field: identity[field] for field in _BASE_FIELDS
        }
        self.attempt_token = identity.get("token")
        if not isinstance(self.attempt_token, str) or not self.attempt_token:
            raise ControlError("身份记录无效。")
        self.connection: str | None = None
        self.generation = 0
        self._sock: socket.socket | None = None
        self._sockdir: Path | None = None
        self._path: Path | None = None
        self._accept: threading.Thread | None = None
        self._connections: set[socket.socket] = set()
        self._threads: set[threading.Thread] = set()
        self._guard = threading.Lock()
        self._stop = threading.Event()
        self._started = False

    @property
    def running(self) -> bool:
        return bool(self._started and not self._stop.is_set() and self._is_current())

    # -- lifecycle -------------------------------------------------------
    def start(self) -> "BridgeServer":
        with self._guard:
            if self._started:
                return self
            _ensure_dir(self.directory)
            old = _read_endpoint(self.directory)
            self.generation = (old.get("generation", 0) if old else 0) + 1
            self.connection = secrets.token_hex(16)
            sockdir = _short_socket_dir()
            path = sockdir / "s"
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                listener.bind(str(path))
                os.chmod(path, 0o600)
                listener.listen(16)
                listener.settimeout(0.2)
            except BaseException:
                listener.close()
                shutil.rmtree(sockdir, ignore_errors=True)
                raise
            self._sock = listener
            self._sockdir = sockdir
            self._path = path
            endpoint = {
                "version": VERSION,
                "path": str(path),
                "connection": self.connection,
                "generation": self.generation,
                "pid": os.getpid(),
            }
            _write_json(self.directory / _ENDPOINT, endpoint)
            self.service.set_connection(self.connection)
            self._started = True
            self._accept = threading.Thread(
                target=self._accept_loop, name="liny-control-accept", daemon=True
            )
            self._accept.start()
            return self

    def _current_endpoint(self):
        try:
            endpoint = _read_endpoint(self.directory)
        except ControlError:
            return None
        return endpoint

    def _is_current(self) -> bool:
        if self._stop.is_set() or not self.connection:
            return False
        endpoint = self._current_endpoint()
        return bool(
            endpoint is not None
            and endpoint.get("connection") == self.connection
            and endpoint.get("path") == str(self._path)
        )

    def _accept_loop(self):
        while not self._stop.is_set():
            listener = self._sock
            if listener is None:
                return
            try:
                conn, _ = listener.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            with self._guard:
                self._connections.add(conn)
            thread = threading.Thread(
                target=self._serve,
                args=(conn,),
                name="liny-control-conn",
                daemon=True,
            )
            with self._guard:
                self._threads.add(thread)
            thread.start()

    def stop(self) -> None:
        with self._guard:
            if not self._started:
                return
            self._stop.set()
            self._started = False
            listener = self._sock
            self._sock = None
            connections = list(self._connections)
            threads = list(self._threads)
            accept = self._accept
            sockdir = self._sockdir
            sockpath = self._path
        if listener is not None:
            with contextlib.suppress(OSError):
                listener.close()
        for conn in connections:
            with contextlib.suppress(OSError):
                conn.shutdown(socket.SHUT_RDWR)
            with contextlib.suppress(OSError):
                conn.close()
        current = threading.current_thread()
        if accept is not None and accept is not current:
            accept.join(timeout=1.0)
        for thread in threads:
            if thread is not current:
                thread.join(timeout=1.0)
        # Only remove the endpoint if it still belongs to this server.
        try:
            endpoint = _read_endpoint(self.directory)
        except ControlError:
            endpoint = None
        if endpoint is not None and endpoint.get("connection") == self.connection:
            _remove(self.directory / _ENDPOINT)
        if sockpath is not None:
            _remove(sockpath)
        if sockdir is not None:
            shutil.rmtree(sockdir, ignore_errors=True)
        with self._guard:
            self._connections.clear()
            self._threads.clear()
            self._sockdir = None
            self._path = None
            self._accept = None

    # -- connection handling --------------------------------------------
    def _serve(self, conn: socket.socket):
        buffer = bytearray()
        close_after = False
        try:
            conn.settimeout(0.5)
            handshake = {
                "version": VERSION,
                "connection": self.connection,
                "binding": dict(self.identity),
            }
            self._send(conn, handshake)
            while not self._stop.is_set() and not close_after:
                line = self._read_line(conn, buffer)
                if line is None:
                    break
                if line == b"":
                    continue
                try:
                    envelope = json.loads(line.decode("utf-8"))
                except (UnicodeDecodeError, json.JSONDecodeError):
                    self._send(conn, error_receipt("", "控制信封无法解析。"))
                    break
                receipt, close_after = self._dispatch_envelope(envelope)
                if not self._send(conn, receipt):
                    break
        except (OSError, ControlError):
            pass
        finally:
            with self._guard:
                self._connections.discard(conn)
                self._threads.discard(threading.current_thread())
            with contextlib.suppress(OSError):
                conn.close()

    def _read_line(self, conn: socket.socket, buffer: bytearray):
        while True:
            newline = buffer.find(b"\n")
            if newline >= 0:
                line = bytes(buffer[:newline])
                del buffer[: newline + 1]
                return line
            if len(buffer) > _MAX_LINE:
                raise ControlError("控制请求过大。")
            try:
                chunk = conn.recv(65536)
            except socket.timeout:
                if self._stop.is_set():
                    return None
                continue
            if not chunk:
                return None
            buffer.extend(chunk)

    def _send(self, conn: socket.socket, payload) -> bool:
        try:
            conn.sendall(_json_bytes(payload) + b"\n")
            return True
        except OSError:
            return False

    def _hint_call_id(self, envelope) -> str:
        if not isinstance(envelope, dict):
            return ""
        if isinstance(envelope.get("call_id"), str):
            return envelope["call_id"]
        request = envelope.get("request")
        if isinstance(request, dict) and isinstance(request.get("binding"), dict):
            cid = request["binding"].get("call_id")
            if isinstance(cid, str):
                return cid
        return ""

    def _dispatch_envelope(self, envelope):
        cid = self._hint_call_id(envelope)
        if not isinstance(envelope, dict):
            return error_receipt("", "控制信封无效。"), True
        attempt = envelope.get("attempt")
        if attempt != self.attempt_token:
            return error_receipt(cid, ERR_STALE_ATTEMPT + "。"), True
        if not self._is_current() or envelope.get("conn") != self.connection:
            return error_receipt(cid, ERR_STALE_CONNECTION + "，请重新连接。"), True
        wait_ms = envelope.get("wait_ms", 0)
        if isinstance(wait_ms, bool) or not isinstance(wait_ms, (int, float)):
            return error_receipt(cid, "等待时间无效。"), False
        if wait_ms < 0:
            return error_receipt(cid, "等待时间无效。"), False
        wait = wait_ms / 1000.0 if wait_ms > 0 else None
        op = envelope.get("op", "request")
        try:
            if op == "cancel":
                call_id = envelope.get("call_id")
                if not isinstance(call_id, str) or not call_id:
                    return error_receipt(cid, "缺少调用标识。"), False
                binding = {**self.identity, "call_id": call_id}
                return self.service.cancel(binding, reason=envelope.get("reason")), False
            if op == "resume":
                call_id = envelope.get("call_id")
                if not isinstance(call_id, str) or not call_id:
                    return error_receipt(cid, "缺少调用标识。"), False
                binding = {**self.identity, "call_id": call_id}
                return self.service.resume(call_id, binding, wait=wait), False
            if op != "request":
                return error_receipt(cid, "未知控制操作。"), False
            request = envelope.get("request")
            if not isinstance(request, dict):
                return error_receipt(cid, "控制请求无效。"), False
            payload = {
                "version": request.get("version"),
                "action": request.get("action"),
                "args": request.get("args"),
                "binding": request.get("binding"),
            }
            try:
                version, action, args, binding = validate_request(payload)
            except ControlError as exc:
                return error_receipt(cid, str(exc)), False
            for field in _BASE_FIELDS:
                if binding[field] != self.identity[field]:
                    return error_receipt(binding["call_id"], ERR_BOUND_BY_ENGINE + "。"), False
            canonical = {
                "version": version,
                "action": action,
                "args": args,
                "binding": {**self.identity, "call_id": binding["call_id"]},
            }
            return self.service.request(canonical, wait=wait), False
        except ControlError as exc:
            return error_receipt(cid, str(exc)), False


class WorkerClient:
    """Worker-side client; safe to retry and reconnect after a disconnect."""

    def __init__(
        self,
        control_dir: Path,
        *,
        attempt_token: str | None = None,
        retry: float = 3.0,
        call_id_factory=None,
    ):
        self.directory = Path(control_dir)
        self.retry = max(0.0, float(retry))
        self.call_id_factory = call_id_factory or (lambda: secrets.token_hex(16))
        self.attempt_token = attempt_token
        if self.attempt_token is None:
            self.attempt_token = os.environ.get(ENV_TOKEN)
        if self.attempt_token is None:
            identity = _read_identity(self.directory)
            if identity is not None:
                self.attempt_token = identity.get("token")
        self.connection: str | None = None
        self.base_binding: dict | None = None
        self._sock: socket.socket | None = None
        self._buffer = bytearray()
        self._sent: dict[str, tuple[str, dict]] = {}
        self._guard = threading.Lock()

    @classmethod
    def from_env(cls, *, retry: float = 3.0) -> "WorkerClient":
        directory = os.environ.get(ENV_DIR)
        if not directory:
            raise Unavailable(ERR_UNAVAILABLE + "。")
        return cls(Path(directory), retry=retry)

    @classmethod
    def from_work(cls, work: Path, *, retry: float = 3.0) -> "WorkerClient":
        return cls(Path(work) / "control", retry=retry)

    def close(self) -> None:
        with self._guard:
            sock = self._sock
            self._sock = None
            self.connection = None
            self.base_binding = None
            self._buffer = bytearray()
        if sock is not None:
            with contextlib.suppress(OSError):
                sock.close()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    def _connect(self, deadline: float):
        while True:
            endpoint = _read_endpoint(self.directory)
            if endpoint is not None:
                sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                try:
                    sock.settimeout(1.0)
                    sock.connect(endpoint["path"])
                    handshake = self._recv_line(sock, bytearray())
                    if not isinstance(handshake, dict):
                        raise ControlError("控制桥握手无效。")
                    if handshake.get("version") != VERSION:
                        raise ControlError("控制桥版本不匹配。")
                    if handshake.get("connection") != endpoint["connection"]:
                        raise Unavailable("控制桥连接已更新。")
                    binding = handshake.get("binding")
                    base = validate_binding(binding, require_call_id=False)
                    self._sock = sock
                    conn = handshake["connection"]
                    self.connection = conn if isinstance(conn, str) else None
                    self.base_binding = base
                    self._buffer = bytearray()
                    return
                except (OSError, ControlError, Unavailable):
                    with contextlib.suppress(OSError):
                        sock.close()
            if time.monotonic() >= deadline:
                raise Unavailable(ERR_UNAVAILABLE + "。")
            time.sleep(_POLL)

    def _recv_line(self, sock: socket.socket, buffer: bytearray):
        while True:
            newline = buffer.find(b"\n")
            if newline >= 0:
                line = bytes(buffer[:newline])
                del buffer[: newline + 1]
                if not line:
                    continue
                try:
                    return json.loads(line.decode("utf-8"))
                except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                    raise ControlError("控制桥回执无法解析。") from exc
            if len(buffer) > _MAX_LINE:
                raise ControlError("控制桥回执过大。")
            try:
                chunk = sock.recv(65536)
            except socket.timeout as exc:
                raise Unavailable("控制桥读取超时。") from exc
            if not chunk:
                raise Unavailable("控制桥连接已断开。")
            buffer.extend(chunk)

    def _exchange(self, envelope: dict, deadline: float, timeout: float):
        sock = self._sock
        if sock is None:
            self._connect(deadline)
            sock = self._sock
        assert sock is not None
        sock.settimeout(max(1.0, timeout))
        sock.sendall(_json_bytes(envelope) + b"\n")
        raw = self._recv_line(sock, self._buffer)
        return decode_receipt(raw)

    def _envelope(self, request_payload: dict, wait) -> dict:
        wait_ms = 0
        if wait is not None:
            wait_ms = int(round(max(0.0, float(wait)) * 1000))
        return {
            "conn": self.connection,
            "attempt": self.attempt_token,
            "request": request_payload,
            "wait_ms": wait_ms,
        }

    def _perform(self, build, *, timeout: float, deadline: float):
        last = ERR_UNAVAILABLE
        while True:
            try:
                with self._guard:
                    if self._sock is None or self.base_binding is None:
                        self._connect(deadline)
                    envelope = build()
                    receipt = self._exchange(envelope, deadline, timeout)
                    if (
                        receipt["status"] == "error"
                        and isinstance(receipt.get("error"), str)
                        and receipt["error"].startswith(ERR_STALE_CONNECTION)
                        and time.monotonic() < deadline
                    ):
                        self.close()
                        time.sleep(_POLL)
                        continue
                    return receipt
            except (OSError, Unavailable, ControlError) as exc:
                last = str(exc) or ERR_UNAVAILABLE
                self.close()
                if time.monotonic() >= deadline:
                    return error_receipt("", last)
                time.sleep(_POLL)

    def request(self, action: str, args: dict, *, call_id=None, wait=None) -> dict:
        """Send one control request; returns a receipt for every outcome."""
        cid = call_id if call_id is not None else self.call_id_factory()
        if not isinstance(cid, str) or not cid:
            raise ValueError("调用标识无效。")
        if not isinstance(action, str) or not action:
            raise ValueError("控制动作无效。")
        if not isinstance(args, dict):
            raise ValueError("控制参数必须是对象。")
        self._sent[cid] = (action, dict(args))
        deadline = time.monotonic() + self.retry
        wait_seconds = 0.0 if wait is None else max(0.0, float(wait))
        timeout = wait_seconds + 5.0

        def build():
            base = self.base_binding
            if base is None:
                self._connect(deadline)
                base = self.base_binding
            assert base is not None
            payload = {
                "version": VERSION,
                "action": action,
                "args": args,
                "binding": {**base, "call_id": cid},
            }
            return self._envelope(payload, wait)

        receipt = self._perform(build, timeout=timeout, deadline=deadline)
        if receipt["status"] == "error" and receipt["call_id"] == "":
            receipt = {**receipt, "call_id": cid}
        return receipt

    def resume(self, call_id: str, *, action=None, args=None, wait=None) -> dict:
        if action is None:
            cached = self._sent.get(call_id)
            if cached is not None:
                action, args = cached
            else:
                deadline = time.monotonic() + self.retry
                wait_seconds = 0.0 if wait is None else max(0.0, float(wait))

                def build():
                    if self._sock is None or self.base_binding is None:
                        self._connect(deadline)
                    return {
                        "conn": self.connection,
                        "attempt": self.attempt_token,
                        "op": "resume",
                        "call_id": call_id,
                        "wait_ms": int(round(wait_seconds * 1000)),
                    }

                return self._perform(build, timeout=wait_seconds + 5.0, deadline=deadline)
        if args is None:
            raise ValueError("恢复请求需要参数。")
        return self.request(action, args, call_id=call_id, wait=wait)

    def cancel(self, call_id: str, *, reason=None) -> dict:
        if not isinstance(call_id, str) or not call_id:
            raise ValueError("调用标识无效。")
        deadline = time.monotonic() + self.retry

        def build():
            if self._sock is None or self.base_binding is None:
                self._connect(deadline)
            return {
                "conn": self.connection,
                "attempt": self.attempt_token,
                "op": "cancel",
                "call_id": call_id,
                "reason": reason,
                "wait_ms": 0,
            }

        receipt = self._perform(build, timeout=5.0, deadline=deadline)
        if receipt["status"] == "error" and receipt["call_id"] == "":
            receipt = {**receipt, "call_id": call_id}
        return receipt


def worker_handle(action, args, binding):
    """One client per concurrent invocation. Only the server supplies task identity."""
    with WorkerClient.from_env() as client:
        return client.request(action, args, call_id=binding["call_id"])


def export_environment(control_dir: Path) -> bool:
    """Expose the per-attempt bridge to CLIs and MCP helpers of one worker."""
    directory = Path(control_dir)
    try:
        identity = _read_identity(directory)
    except ControlError:
        identity = None
    if identity is None:
        return False
    os.environ[ENV_DIR] = str(directory)
    os.environ[ENV_TOKEN] = identity["token"]
    return True
