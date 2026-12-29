"""Durable, single-dispatch local agent jobs. No PID from disk is signalled."""

from __future__ import annotations

import contextlib
import control_bridge
import fcntl
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
from uuid import uuid4

import mergekit
import provider_registry as providers

_ACTIVE = {"starting", "running"}
_TERMINAL = {"ok", "cancelled", "interrupted"}
_LEASE_ENV = "MINICODE_LOCAL_LEASE"
_INTERRUPTED = "本机智能体进程已中断，未重复发送任务。"
_FAILED = "本机智能体未能完成任务，请检查登录状态和命令行工具。"
_CANCELLED = "本轮已停止。"
# The CLI adapter has already reduced private/raw events to display blocks.
# Keep the journal scoped to the subset consumed by frames.reduce_frame.
_FIELDS = {
    "question_closed": ("type", "call_id"),
    "control_notice": ("type", "message"),
    "consult": ("type", "id", "question", "model", "answer", "state"),
    "codexApproval": ("type", "card"),
    "steer_ack": ("type", "id", "accepted"),
    "system": ("type", "subtype", "session_id", "model"),
    "assistant": ("type", "uuid", "message"),
    "user": ("type", "message"),
    "stream_event": ("type", "event"),
    "result": (
        "type",
        "subtype",
        "session_id",
        "is_error",
        "result",
        "usage",
        "duration_ms",
        "num_turns",
    ),
}


def _id(s):
    if not isinstance(s, str) or not re.fullmatch("[0-9a-f]{32}", s):
        raise ValueError("无法识别的会话或任务编号。")
    return s


def _directory(path, *, create=False):
    if create:
        path.mkdir(mode=0o700, exist_ok=True)
    if path.is_symlink() or not path.is_dir():
        raise ValueError("任务目录不存在或已被替换。")
    return path


def _check_file(st, *, expected=None):
    if (
        not stat.S_ISREG(st.st_mode)
        or st.st_nlink != 1
        or (expected is not None and not os.path.samestat(st, expected))
    ):
        raise ValueError("任务控制文件已被替换。")


def _fd(path, flags):
    fd = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        _check_file(os.fstat(fd))
    except (OSError, ValueError):
        os.close(fd)
        raise
    return fd


def _encode(data):
    return (
        json.dumps(data, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
        + "\n"
    ).encode()


def _save(path, data):
    tmp = path.with_name("." + uuid4().hex)
    try:
        with os.fdopen(_fd(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL), "wb") as f:
            f.write(_encode(data))
            f.flush()
            os.fsync(f.fileno())
        tmp.replace(path)
    finally:
        tmp.unlink(missing_ok=True)


def _read(path):
    with os.fdopen(_fd(path, os.O_RDONLY), "rb") as f:
        return json.load(f)


@contextlib.contextmanager
def _gate(stage):
    """Serialize claims, state transitions and cleanup, never the CLI run."""
    _directory(stage.parent)
    _directory(stage)
    with os.fdopen(_fd(stage / ".local-lock", os.O_RDWR | os.O_CREAT), "r+b") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        work = stage / ".local"
        if os.path.lexists(work):
            _directory(work)
        yield work


def _try_lock(fd):
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except BlockingIOError:
        return False


def _alive(work):
    try:
        with os.fdopen(_fd(work / "lease", os.O_RDWR), "r+b") as f:
            return not _try_lock(f)
    except FileNotFoundError:
        return False


def _stopped(work):
    return (work / "cancel").exists() or (work.parent / "stop").exists()


def _error(reason):
    return {
        "type": "result",
        "subtype": "error_during_execution",
        "is_error": True,
        "result": reason,
    }


def _finish(work, rec, state, result):
    # The status and the final frame commit together. They form a virtual
    # last JSONL record after the progress stream, even after a force-quit.
    if _stopped(work) or state == "cancelled":
        state, result = "cancelled", _error(_CANCELLED)
    rec.update(state=state, result=result)
    _save(work.parent / ".local.json", rec)
    return rec


def _record(work):
    try:
        rec = _read(work.parent / ".local.json")
    except FileNotFoundError:
        if not work.exists():
            return {"state": "missing"}
        # The claimant died before launch. Never repeat an uncertain dispatch.
        rec = {"state": "starting"}
    if rec.get("state") in _ACTIVE:
        if not _alive(work):
            return _finish(work, rec, "interrupted", _error(_INTERRUPTED))
    elif rec.get("state") not in _TERMINAL:
        raise RuntimeError("本机任务状态记录无效。")
    return rec


def _worker_command(stage):
    if getattr(sys, "frozen", False):
        # Relaunch the installed onefile entry point, never a path in _MEIPASS.
        argv = [sys.executable]
    else:
        argv = [
            sys.executable,
            "-B",
            str(Path(__file__).resolve().with_name("engine.py")),
        ]
    return [*argv, "--local-worker", str(stage)]


def _spawn(work, key=None):
    # Both sides hold the same open file description through exec. A lost
    # launch acknowledgement cannot be mistaken for an unclaimed job.
    with os.fdopen(_fd(work / "lease", os.O_RDWR | os.O_CREAT | os.O_EXCL), "r+b") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        fd = f.fileno()
        if key is not None:
            import deepseek_tools

            env = deepseek_tools.environment()
        else:
            env = os.environ.copy()
        env[_LEASE_ENV] = str(fd)
        if getattr(sys, "frozen", False):
            env["PYINSTALLER_RESET_ENVIRONMENT"] = "1"
        child = subprocess.Popen(
            _worker_command(work.parent),
            cwd=work,
            env=env,
            stdin=subprocess.PIPE if key is not None else subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            pass_fds=(fd,),
        )
    threading.Thread(target=child.wait, daemon=True, name="local-worker-reaper").start()
    if key is not None:
        # Never serialize credentials into the durable request, argv, or child environment.
        # The child takes the stage lock before it reads. Don't block while holding
        # that lock if a large profile exceeds the anonymous pipe buffer.
        def deliver():
            with contextlib.suppress(BrokenPipeError), child.stdin:
                child.stdin.write(key.encode("utf-8"))

        threading.Thread(target=deliver, daemon=True, name="local-worker-config").start()


def _copy_tree(source, dest, cancelled=lambda: False):
    """Copy without dereferencing links or sharing writable inodes with base."""
    source = _directory(source)

    def visit(src, dst):
        dst.mkdir(mode=0o700)
        with os.scandir(src) as entries:
            for entry in entries:
                if cancelled():
                    raise _Stopped
                path, target = Path(entry.path), dst / entry.name
                mode = entry.stat(follow_symlinks=False).st_mode
                if stat.S_ISDIR(mode):
                    visit(path, target)
                elif stat.S_ISLNK(mode):
                    link = os.readlink(path)
                    if os.path.isabs(link) or not path.resolve().is_relative_to(source):
                        raise ValueError("项目中的符号链接指向副本以外。")
                    target.symlink_to(link)
                elif stat.S_ISREG(mode):
                    mergekit._copy(path, target, mode)
                else:
                    raise ValueError("项目副本含有不支持的特殊文件。")

    visit(source, dest)


def _sessions(stage):
    return _directory(stage.parent.parent / "LocalSessions", create=True)


def _session(root, provider, sid, *, removed=False):
    if provider not in providers.local_ids() and not (removed and re.fullmatch("[a-z][a-z0-9_-]*", provider)):
        raise ValueError("本机智能体不受支持。")
    parent = _directory(root / provider, create=True)
    return _directory(parent / _id(sid), create=True)


def _remove_workspace(session, jid):
    owner = session / ".owner"
    if owner.exists() and _read(owner) == jid:
        path = session / "workspace"
        if path.is_symlink():
            path.unlink()
        elif path.exists():
            shutil.rmtree(path)
        owner.unlink()


class Interrupt(threading.Event):
    """Keep Event semantics for every queue, including a local file wait."""

    def __init__(self):
        super().__init__()
        self._guard = threading.Lock()
        self._writer = None

    def set(self):
        with self._guard:
            super().set()
            if self._writer is not None:
                # Nonblocking. A full pipe already guarantees a wakeup.
                with contextlib.suppress(OSError):
                    os.write(self._writer, b"\0")

    def _wait(self, queue, timeout):
        reader, writer = os.pipe()
        try:
            os.set_blocking(writer, False)
            with self._guard:
                if self.is_set():
                    return
                self._writer = writer
            wake = select.kevent(reader, filter=select.KQ_FILTER_READ, flags=select.KQ_EV_ADD)
            ready = queue.control([wake], 1, timeout)
            if any(k.flags & select.KQ_EV_ERROR for k in ready):
                raise OSError("kqueue registration failed")
        finally:
            with self._guard:
                self._writer = None
            try:
                os.close(writer)
            finally:
                os.close(reader)


def _vnode(fd):
    return select.kevent(
        fd, filter=select.KQ_FILTER_VNODE,
        flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
        fflags=select.KQ_NOTE_WRITE | select.KQ_NOTE_DELETE | select.KQ_NOTE_RENAME,
    )


def _unread_line(fd, offset):
    size = os.fstat(fd).st_size
    if size <= offset:
        return False
    if os.pread(fd, 1, size - 1) == b"\n":
        return True
    # A complete event and part of the next one may have arrived between
    # polling and arming the vnode. Do not wait for yet another append.
    while offset < size:
        data = os.pread(fd, min(65536, size - offset), offset)
        if not data:
            break
        if b"\n" in data:
            return True
        offset += len(data)
    return False


def wait_for_progress(stage, offset, batch, interrupt, timeout):
    """Return False to use the engine's normal pause on unsupported filesystems."""
    if not callable(getattr(select, "kqueue", None)) or not isinstance(interrupt, Interrupt):
        return False
    try:
        with contextlib.ExitStack() as stack:
            queue = stack.enter_context(contextlib.closing(select.kqueue()))
            record = stage / ".local.json"
            status = stack.enter_context(os.fdopen(_fd(record, os.O_RDONLY), "rb"))
            changes = [_vnode(status.fileno())]
            # Keep the normal write coalescing interval during token streams.
            # Initialization and message_start can arrive before the first token.
            watch_stream = all(
                frame.get("type") == "system" or (
                    frame.get("type") == "stream_event"
                    and frame.get("event", {}).get("type") == "message_start"
                )
                for frame in batch
            )
            stream = stage / ".local" / "events"
            events = None
            if watch_stream:
                try:
                    events = _fd(stream, os.O_RDONLY)
                except FileNotFoundError:
                    fd = os.open(stream.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
                else:
                    fd = events
                stack.callback(os.close, fd)
                changes.append(_vnode(fd))
            # Arm before rechecking: a replacement or append between poll and
            # registration must also wake this turn. Never spin on a partial line.
            queue.control(changes, 0, 0)
            if (
                os.path.samestat(os.fstat(status.fileno()), record.lstat())
                and json.load(status).get("state") in _ACTIVE
            ):
                if not watch_stream:
                    pending = False
                elif events is None:
                    pending = os.path.lexists(stream)
                else:
                    pending = _unread_line(events, offset)
                if not pending:
                    interrupt._wait(queue, timeout)
    except (OSError, ValueError, AttributeError):
        return False
    interrupt.clear()
    return True


class LocalRunner:
    def __init__(self, root: Path):
        self.deepseek_key = ""
        self.profiles: dict[str, dict] = {}
        self.runs = Path(root).resolve() / "Runs"
        self.control_handler = None
        self.control_defaults: dict[str, str] = {}
        self._control_bridges: dict[str, tuple] = {}
        self._control_guard = threading.Lock()

    def _stage(self, jid):
        stage = self.runs / _id(jid)
        if self.runs.is_symlink() or stage.is_symlink():
            raise ValueError("任务目录已被替换。")
        return stage

    def bind_control(self, handler, *, project_id=None, role=None) -> None:
        """Register the engine dispatcher behind every local control bridge."""
        self.control_handler = handler
        if project_id is not None:
            self.control_defaults["project_id"] = str(project_id)
        if role is not None:
            self.control_defaults["role"] = str(role)

    def _control_dispatch(self, action, args, binding):
        handler = self.control_handler
        if not callable(handler):
            raise control_bridge.ControlError(control_bridge.ERR_NO_HANDLER + "。")
        return handler(action, args, binding)

    def _control_identity(self, jid, sid, options, work):
        directory = work / "control"
        identity = control_bridge.read_identity(directory)
        if identity is not None:
            return identity
        options = options if isinstance(options, dict) else {}
        private = options.get("control_identity")
        private = private if isinstance(private, dict) else {}
        project_id = (
            private.get("project_id")
            or self.control_defaults.get("project_id")
            or self.root_name()
        )
        attempt_id = private.get("attempt_id") or os.urandom(16).hex()
        role = private.get("role") or self.control_defaults.get("role") or "worker"
        base = {
            "project_id": str(project_id),
            "session_id": str(sid),
            "task_id": str(jid),
            "attempt_id": str(attempt_id),
            "role": str(role),
        }
        return control_bridge.create_identity(directory, base)

    def root_name(self):
        return Path(self.runs).parent.name or "local"

    def _start_control(self, jid, work, identity):
        directory = work / "control"
        service = control_bridge.ControlService(
            directory,
            self._control_dispatch,
            attempt_token=identity["token"],
        )
        server = control_bridge.BridgeServer(directory, service, identity).start()
        service.set_connection(server.connection)
        with self._control_guard:
            self._control_bridges[jid] = (service, server)

    def _open_bridge(self, jid, sid, options, work):
        identity = self._control_identity(jid, sid, options, work)
        with self._control_guard:
            pair = self._control_bridges.get(jid)
            if pair is not None and pair[1].running:
                return
            if pair is not None:
                self._control_bridges.pop(jid, None)
                pair[1].stop()
        self._start_control(jid, work, identity)

    def _ensure_bridge(self, jid, work, state):
        # poll owns the job gate. Read the state once so a worker's atomic
        # replacement cannot unlink the record between open and fstat.
        if state not in _ACTIVE:
            self._close_bridge(jid)
            return
        identity = control_bridge.read_identity(work / "control")
        if identity is None:
            self._close_bridge(jid)
            return
        with self._control_guard:
            pair = self._control_bridges.get(jid)
            if pair is not None and pair[1].running:
                return
            if pair is not None:
                self._control_bridges.pop(jid, None)
                pair[1].stop()
        self._start_control(jid, work, identity)

    def _close_bridge(self, jid):
        with self._control_guard:
            pair = self._control_bridges.pop(jid, None)
        if pair is not None:
            pair[1].stop()

    def _cancel_bridge(self, jid, reason=None):
        with self._control_guard:
            pair = self._control_bridges.get(jid)
        if pair is None:
            return
        with contextlib.suppress(control_bridge.ControlError):
            pair[0].cancel_pending(reason=reason)

    def _service_for_binding(self, binding):
        base = control_bridge.validate_binding(binding)
        jid = base["task_id"]
        try:
            stage = self._stage(jid)
        except ValueError as exc:
            raise control_bridge.ControlError("任务标识无效。") from exc
        if not stage.exists():
            raise control_bridge.ControlError("任务不存在或已清理。")
        work = stage / ".local"
        identity = control_bridge.read_identity(work / "control")
        if identity is None:
            raise control_bridge.ControlError("任务不存在或已清理。")
        for field in ("project_id", "session_id", "task_id", "attempt_id"):
            if base[field] != identity[field]:
                raise control_bridge.ControlError("身份绑定与任务不一致。")
        with self._control_guard:
            pair = self._control_bridges.get(jid)
        if pair is not None:
            return pair[0]
        return control_bridge.ControlService(
            work / "control",
            self._control_dispatch,
            attempt_token=identity["token"],
        )

    def handle(self, action, args, binding, *, wait=None):
        """Shared control entry for the API/remote tunnel and local tools."""
        cid = ""
        if isinstance(binding, dict) and isinstance(binding.get("call_id"), str):
            cid = binding["call_id"]
        try:
            service = self._service_for_binding(binding)
        except control_bridge.ControlError as exc:
            return control_bridge.error_receipt(cid, str(exc))
        return service.handle(action, args, binding, wait=wait)

    def complete(self, call_id, result=None, *, binding, status="ok", error=None):
        try:
            service = self._service_for_binding(binding)
        except control_bridge.ControlError as exc:
            return control_bridge.error_receipt(call_id, str(exc))
        return service.complete(
            call_id, binding, status=status, result=result, error=error
        )

    def wait_for(self, call_id, binding, timeout=None):
        try:
            service = self._service_for_binding(binding)
        except control_bridge.ControlError as exc:
            return control_bridge.error_receipt(call_id, str(exc))
        return service.wait(call_id, binding, timeout=timeout)

    def dispatch(
        self, jid: str, sid: str, base: Path, message: dict, options: dict, *, profile=None
    ) -> None:
        stage = self._stage(jid)
        with _gate(stage) as work:
            if _record(work)["state"] != "missing":
                return
            provider = options.get("provider")
            if provider not in providers.local_ids() or options.get("mode") not in providers.get(provider).modes:
                raise ValueError("本机智能体或会话模式无效。")
            rec = {"state": "starting", "sid": _id(sid), "provider": provider}
            payload = self.deepseek_key if provider == "deepseek" else None
            if providers.is_custom(provider):
                if profile is None:
                    profile = self.profiles.get(provider)
                if not profile or profile.get("id") != provider:
                    raise ValueError("请重新启用对应的模型服务。")
                rec["custom"] = True
                # Each worker needs only this request's model, not a potentially large catalog.
                selected = options.get("model") or profile["models"][0]
                payload = json.dumps(dict(profile, models=[selected]), ensure_ascii=False)
            if Path(base).is_symlink() or Path(base).resolve() != stage / "base":
                raise ValueError("项目副本与任务目录不一致。")
            _directory(stage / "base")
            work.mkdir(mode=0o700)
            if _stopped(work):
                _finish(work, rec, "cancelled", _error(_CANCELLED))
                return
            try:
                (work / "tmp").mkdir(mode=0o700)
                if provider == "codex" or options.get("steer"):
                    # Jobs detached by earlier app versions have no live inbox.
                    (work / "steer-open").touch(mode=0o600)
                _save(work / "request", {"message": message, "options": options})
                _save(stage / ".local.json", rec)
                self._open_bridge(jid, sid, options, work)
                _spawn(work, payload)
            except (OSError, ValueError, RuntimeError, TypeError, control_bridge.ControlError):
                self._close_bridge(jid)
                _finish(
                    work,
                    rec,
                    "interrupted",
                    _error("无法启动本机工作进程，任务未重发。"),
                )

    def poll(self, jid: str, offset: int) -> tuple[str, int, list[dict]]:
        stage = self._stage(jid)
        if not isinstance(offset, int) or isinstance(offset, bool) or offset < 0:
            raise ValueError("任务读取位置无效。")
        if not stage.exists():
            self._close_bridge(jid)
            return "missing", offset, []
        with _gate(stage) as work:
            rec = _record(work)
            state = rec["state"]
            self._ensure_bridge(jid, work, state)
            if state == "missing" or rec.get("clean"):
                return state, offset, []
            final = rec.get("result")
            frames = []
            pos = offset
            stream = work / "events"
            try:
                info = stream.lstat()
            except FileNotFoundError:
                size = 0
            else:
                _check_file(info)
                size = info.st_size
            # The worker only appends. An idle poll needs no read descriptor.
            if offset < size:
                with os.fdopen(_fd(stream, os.O_RDONLY), "rb") as f:
                    f.seek(offset)
                    while pos < size:
                        # Do not race an append past the size we sampled.
                        raw = f.readline(size - pos)
                        if not raw.endswith(b"\n"):
                            if not final:
                                return state, pos, frames
                            # A killed writer may have left an incomplete tail.
                            pos = size
                            break
                        frames.append(json.loads(raw))
                        pos += len(raw)
                        if pos < size and pos - offset >= 1024 * 1024:
                            return "running", pos, frames
            tail = len(_encode(final)) if final else 0
            if pos == size and final:
                frames.append(final)
                pos += tail
            elif pos != size + tail:
                raise ValueError("任务读取位置与进度不一致。")
            return state, pos, frames

    def answer(self, jid: str, request_id: str, choice: str) -> bool:
        """A receipt means this exact choice has been durably queued."""
        with _gate(self._stage(jid)) as work:
            path = work / ("decision-" + _id(request_id))
            if path.exists():
                return _read(path) == choice
            record = _record(work)
            if (
                record.get("provider") != "codex"
                or record["state"] != "running"
                or _stopped(work)
            ):
                return False
            _save(path, choice)
            return True

    def steer(self, jid: str, mid: str, message: dict) -> bool:
        """Hand off once to this worker. Only a worker receipt confirms delivery."""
        import provider_cli

        stage = self._stage(jid)
        _id(mid)
        if not stage.exists():
            return False
        with _gate(stage) as work:
            # A replay can arrive after the worker sealed its inbox. The original
            # entry still proves enqueueing, while only steer_ack proves delivery.
            requests = list(work.glob("steer-*-*"))
            if any(p.name.endswith("-" + mid) for p in requests):
                return True
            record = _record(work)
            if (
                record.get("provider") not in providers.local_ids()
                or record["state"] not in _ACTIVE
                or _stopped(work)
                or not (work / "steer-open").is_file()
            ):
                return False
            provider = record["provider"]
            content = message.get("message", {}).get("content")
            if not isinstance(content, list) or not (
                message.get("version") == 1 and message.get("context")
                and (provider == "deepseek" or providers.get(provider).custom)
            ) and not any(
                part.get("type") == "image" or str(part.get("text") or "").strip()
                for part in content
            ):
                return False
            if provider == "grok" and any(p.get("type") == "image" for p in content):
                raise ValueError("Grok 命令行不支持图片，请移除图片后再引导。")
            payload = message
            if provider == "codex":
                folder = _directory(_directory(work / "tmp") / mid, create=True)
                try:
                    prompt, images = provider_cli._contents(message, provider, folder)
                except provider_cli.PublicError:
                    return False
                payload = {"images": [str(p) for p in images]}
                if message.get("version") == 1:
                    payload.update(version=1, user=message["user"])
                else:
                    payload["prompt"] = prompt
            if _stopped(work) or not (work / "steer-open").is_file():
                return False
            _save(work / f"steer-{len(requests)}-{mid}", payload)
            return True

    def cancel(self, jid: str) -> str:
        stage = self._stage(jid)
        if not stage.exists():
            return "missing"
        with _gate(stage) as work:
            rec = _record(work)
            state = rec["state"]
            if state == "missing":
                _save(stage / ".local.json", {"state": "cancelled", "clean": True})
            elif state in _ACTIVE:
                # Only the original worker owns the live CLI process group.
                if not (work / "cancel").is_file(follow_symlinks=False):
                    _save(work / "cancel", True)
                self._cancel_bridge(jid, _CANCELLED)
            else:
                return state
            return "cancelled"

    def download(self, jid: str, dest: Path) -> None:
        stage = self._stage(jid)
        dest = Path(dest)
        with _gate(stage) as work:
            rec = _record(work)
            if (
                rec["state"] != "ok"
                or rec.get("clean")
                or not (work / "output").is_dir()
            ):
                raise RuntimeError("本机任务没有可取回的编辑结果。")
            if os.path.lexists(dest):
                raise ValueError("结果目录已存在，未覆盖原有文件。")
            parent = _directory(dest.parent).resolve()
            if parent.is_relative_to(work) or parent.is_relative_to(stage / "base"):
                raise ValueError("不能将结果写入任务副本。")
            with tempfile.TemporaryDirectory(
                dir=parent, prefix=".local-receive-"
            ) as tmp:
                ready = Path(tmp) / "result"
                _copy_tree(work / "output", ready)
                if os.path.lexists(dest):
                    raise ValueError("结果目录已存在，未覆盖原有文件。")
                ready.rename(dest)

    def cleanup(self, jid: str) -> None:
        stage = self._stage(jid)
        if not stage.exists():
            self._close_bridge(jid)
            return
        self._close_bridge(jid)
        with _gate(stage) as work:
            rec = _record(work)
            state = rec["state"]
            if state in _ACTIVE:
                raise RuntimeError("本机任务尚未结束，已保留工作目录。")
            if state == "missing":
                return
            # A force-quit may have left the fixed working directory behind.
            # Never delete it under the next turn, even for delayed cleanup.
            if rec.get("sid") and rec.get("provider"):
                root, sid = _sessions(stage), _id(rec["sid"])
                with os.fdopen(
                    _fd(root / (sid + ".lock"), os.O_RDWR | os.O_CREAT), "r+b"
                ) as f:
                    if _try_lock(f):
                        _remove_workspace(_session(root, rec["provider"], sid, removed=rec.get("custom")), jid)
            _save(stage / ".local.json", {"state": state, "clean": True})
            if work.exists():
                shutil.rmtree(work)

    def reopen(self, jid: str) -> bool:
        """Release a finished job so a fallback model can dispatch in the same stage."""
        stage = self._stage(jid)
        if not stage.exists():
            self._close_bridge(jid)
            return False
        self._close_bridge(jid)
        with _gate(stage) as work:
            rec = _record(work)
            if rec["state"] in _ACTIVE or rec["state"] == "starting":
                return False
            _save(stage / ".local.json", {"state": "missing", "clean": True})
            if work.exists():
                shutil.rmtree(work)
            return True


class _Stopped(Exception):
    pass


def _execute(stage, work, rec, cancelled):
    import provider_cli

    request = _read(work / "request")
    (work / "request").unlink()
    options, message = request["options"], request["message"]
    if options["provider"] != rec["provider"]:
        raise ValueError("任务与智能体不匹配。")
    profile = None
    if rec.get("custom"):
        # Read before taking the session lock: a large catalog can fill the pipe.
        with sys.stdin.buffer as pipe:
            profiles = providers.prepare_custom([json.load(pipe)])
        if rec["provider"] not in profiles:
            raise ValueError("模型服务与请求不匹配。")
        providers.install_custom(profiles)
        profile = profiles[rec["provider"]]
    root, sid = _sessions(stage), _id(rec["sid"])
    result = None
    stream = work / "events"

    def emit(frame):
        nonlocal result
        if not isinstance(frame, dict) or result is not None:
            raise ValueError("智能体进度格式无效。")
        fields = _FIELDS.get(frame.get("type"))
        if not fields:
            return
        public = {key: frame[key] for key in fields if key in frame}
        if frame["type"] == "result":
            if (
                frame.get("error")
                or frame.get("is_error")
                or frame.get("subtype", "success") != "success"
            ):
                reason = frame.get("result")
                result = _error(
                    reason if isinstance(reason, str) and reason else _FAILED
                )
            elif frame.get("is_error") is False or frame.get("subtype") == "success":
                result = public
            else:
                result = _error("智能体没有返回完整结果，任务未重发。")
            return
        # Keep the per-append link check and immediate visibility to poll().
        _check_file(stream.lstat(), expected=opened)
        events.write(_encode(public))
        events.flush()

    with os.fdopen(_fd(root / (sid + ".lock"), os.O_RDWR | os.O_CREAT), "r+b") as lock:
        while not _try_lock(lock):
            if cancelled():
                raise _Stopped
            time.sleep(0.08)
        if cancelled():
            raise _Stopped
        session = _session(root, rec["provider"], sid)
        workspace = session / "workspace"
        if (session / ".owner").exists():
            _remove_workspace(session, _id(_read(session / ".owner")))
        if os.path.lexists(workspace):
            raise ValueError("本机工作目录的所属任务无法确认。")
        _save(session / ".owner", stage.name)
        try:
            _copy_tree(stage / "base", workspace, cancelled)
            if cancelled():
                raise _Stopped
            try:
                key = ""
                if rec["provider"] == "deepseek":
                    import deepseek

                    with sys.stdin.buffer as pipe:
                        key = pipe.read().decode("utf-8")
                with os.fdopen(
                    _fd(stream, os.O_CREAT | os.O_WRONLY | os.O_APPEND), "ab"
                ) as events:
                    opened = os.fstat(events.fileno())
                    providers.run_local(
                        workspace, stage, message, options, emit, cancelled, key=key,
                        **({"profile": profile} if profile is not None else {}),
                    )
            except provider_cli.PublicError as exc:
                if (
                    rec["provider"] == "deepseek"
                    and isinstance(exc, deepseek.RequestInterrupted)
                    and options["mode"] != "ask"
                    and not cancelled()
                ):
                    _directory(workspace).rename(stage / "interrupted-result")
                result = _error(str(exc) or _FAILED)
            if cancelled():
                raise _Stopped
            if not result:
                return "interrupted", _error("智能体没有返回完整结果，任务未重发。")
            if result.get("is_error") or result.get("subtype", "success") != "success":
                return "interrupted", result
            if options["mode"] != "ask":
                _directory(workspace).rename(work / "output")
            return "ok", result
        finally:
            _remove_workspace(session, stage.name)


def _run_worker(stage, work, rec):
    stopped = False

    def stop(*_):
        # Only assign here. A second signal can interrupt this handler, and
        # Event.set() would then wait forever for the lock its own thread holds.
        nonlocal stopped
        stopped = True

    if threading.current_thread() is threading.main_thread():
        for sig in (signal.SIGINT, signal.SIGTERM):
            signal.signal(sig, stop)

    def cancelled():
        return stopped or _stopped(work)

    try:
        state, result = _execute(stage, work, rec, cancelled)
        _encode(result)
    except _Stopped:
        state, result = "cancelled", _error(_CANCELLED)
    except Exception:  # noqa: BLE001 - never expose argv, paths or raw provider diagnostics
        state, result = "interrupted", _error(_FAILED)
    with _gate(stage):
        if cancelled():
            state = "cancelled"
        _finish(work, rec, state, result)
    return 0 if state == "ok" else 1


def worker(stage: Path) -> int:
    """Entry point for the detached engine. A duplicate entry cannot run a job."""
    stage = Path(stage)
    if not stage.is_absolute() or stage.parent.name != "Runs":
        return 2
    _id(stage.name)
    # A stale command line or saved PID must never adopt a previous attempt.
    raw = os.environ.pop(_LEASE_ENV, "")
    if not raw.isdecimal() or int(raw) < 3:
        return 2
    os.umask(0o077)
    with contextlib.ExitStack() as stack:
        with _gate(stage) as work:
            rec = _read(stage / ".local.json")
            if rec.get("state") != "starting":
                return 2
            lease = work / "lease"
            fd = int(raw)
            if not os.path.samestat(os.fstat(fd), lease.lstat()):
                return 2
            os.set_inheritable(fd, False)
            stack.callback(os.close, fd)
            if not _try_lock(fd):
                return 2
            rec["state"] = "running"
            _save(stage / ".local.json", rec)
            tmp = _directory(work / "tmp")
            os.environ.update(TMPDIR=str(tmp), TEMP=str(tmp), TMP=str(tmp))
            tempfile.tempdir = None
            control_bridge.export_environment(work / "control")
        return _run_worker(stage, work, rec)
