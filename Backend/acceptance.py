"""Run one user-selected acceptance command inside a disposable candidate copy."""

from __future__ import annotations

import atexit
import codecs
import os
import re
import shlex
import signal
import subprocess
import threading
import time
from collections import defaultdict
from collections.abc import Callable
from contextlib import suppress
from pathlib import Path

READ_BYTES = 64 * 1024
OUTPUT_CHARS = 16_000
POLL_SECONDS = 0.1
REPORT_SECONDS = 0.5
SCAN_SECONDS = 1.0
GRACE_SECONDS = 1.5
KILL_SECONDS = 2.0
OMITTED = "……（前文已省略，完整输出见日志）\n"

_ESCAPES = re.compile(
    r"\x1b\[[0-?]*[ -/]*[@-~]?"  # CSI, including one cut off at the end
    r"|\x1b[\]PX^_][^\x07\x1b\n]*(?:\x07|\x1b\\)?"  # OSC, DCS and similar strings
    r"|\x1b[ -/]*[0-~]?"
)
_CONTROLS = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]")

# Runs happen on daemon threads, which die with the interpreter. The exit hook
# below gives them a chance to stop their commands first.
_closing = threading.Event()
_changed = threading.Condition()
_active: set[subprocess.Popen] = set()


def run(
    work: Path,
    command: str,
    log: Path,
    cancelled: Callable[[], bool],
    progress: Callable[[str], None] | None = None,
) -> dict:
    """Block until the command ends; report every failure in the returned dict."""
    state, code, output, reason = "error", None, "", ""
    try:
        if not isinstance(command, str) or not command.strip():
            raise ValueError("请填写要运行的命令。")
        directory = Path(work).resolve(strict=True)
        log = Path(log)
        log.parent.mkdir(parents=True, exist_ok=True)
        with log.open("w+b") as sink:
            try:
                state, code = _execute(directory, command, sink, cancelled, progress)
            finally:
                output = _tail(sink.fileno())
        if state == "cancelled":
            reason = "命令已取消。"
        elif state == "failed" and not output.strip():
            reason = f"命令没有输出，退出码 {code}。"
    except Exception as exc:  # The caller persists this result; never raise at it.
        state, code, reason = "error", None, f"无法完成命令：{exc}"
    if reason:
        if output and not output.endswith("\n"):
            output += "\n"
        output += reason
    return {"state": state, "exitCode": code, "output": output}


def _environment(directory: Path) -> dict:
    # Inherited GIT_DIR, GIT_INDEX_FILE etc. would redirect Git to another repository.
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith("GIT_") and k != "OLDPWD"
    }
    paths = [
        str(Path.home() / ".local/bin"),
        "/opt/homebrew/bin",
        "/usr/local/bin",
        *env.get("PATH", os.defpath).split(os.pathsep),
    ]
    env.update(
        PATH=os.pathsep.join(dict.fromkeys(paths)),
        PWD=str(directory),
        # A copy without .git must not discover a repository in a parent folder.
        GIT_CEILING_DIRECTORIES=str(directory.parent),
        PYINSTALLER_RESET_ENVIRONMENT="1",
    )
    return env


def _execute(directory, command, sink, cancelled, progress):
    if cancelled():
        return "cancelled", None
    with _changed:
        if _closing.is_set():
            return "cancelled", None
        # Writing straight to the log means no pipe can fill up or be held open
        # by a background child, and no output accumulates in this process.
        # A login profile may change directory. Keep its toolchain, then reset
        # the working directory immediately before running the original script.
        script = f"builtin cd -- {shlex.quote(str(directory))} || exit 1\n" + command
        proc = subprocess.Popen(
            ["/bin/zsh", "-lc", script],
            cwd=directory,
            env=_environment(directory),
            stdin=subprocess.DEVNULL,
            stdout=sink,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        _active.add(proc)
    known = {}
    try:
        shown = 0
        scan_at = 0.0
        report_at = time.monotonic() + REPORT_SECONDS
        while True:
            if cancelled() or _closing.is_set():
                return "cancelled", None
            try:
                code = proc.wait(timeout=POLL_SECONDS)
                if cancelled() or _closing.is_set():
                    return "cancelled", None
                break
            except subprocess.TimeoutExpired:
                pass
            now = time.monotonic()
            if now >= scan_at:
                known = _descendants(proc.pid, known)
                scan_at = now + SCAN_SECONDS
            if progress is not None and now >= report_at:
                report_at = now + REPORT_SECONDS
                size = os.fstat(sink.fileno()).st_size
                if size != shown:
                    shown = size
                    try:
                        progress(_tail(sink.fileno(), final=False))
                    except Exception:  # A display failure must not fail the test.
                        progress = None
        # zsh may exec the last command, so report signals the way a shell does.
        return ("failed", code if code > 0 else 128 - code) if code else ("passed", 0)
    finally:
        try:
            _stop(proc, known)
        finally:
            with _changed:
                _active.discard(proc)
                _changed.notify_all()


def _descendants(group: int, known: dict) -> dict:
    """Return live {pid: (pgid, start)} for the group and everything it started.

    Children that call setsid leave the group, so they are remembered between
    scans. The start time guards against signalling a recycled pid.
    """
    try:
        raw = subprocess.run(
            [
                "/bin/ps",
                "-ax",
                "-o",
                "pid=",
                "-o",
                "ppid=",
                "-o",
                "pgid=",
                "-o",
                "stat=",
                "-o",
                "lstart=",
            ],
            env={"LC_ALL": "C"},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=True,
        ).stdout
    except (OSError, RuntimeError, subprocess.SubprocessError):
        # Includes Python refusing to fork during exit; keep the last known set.
        return known
    rows, children = {}, defaultdict(list)
    for line in raw.decode("ascii", "replace").splitlines():
        parts = line.split(None, 4)
        if len(parts) < 5 or parts[3].startswith("Z"):
            continue
        pid, parent, pgid = map(int, parts[:3])
        rows[pid] = (pgid, parts[4].strip())
        children[parent].append(pid)
    pending = [
        pid
        for pid, (pgid, start) in rows.items()
        if pgid == group or (pid in known and known[pid][1] == start)
    ]
    found = {}
    while pending:
        pid = pending.pop()
        if pid not in found:
            found[pid] = rows[pid]
            pending.extend(children[pid])
    return found


def _signal(group: int, known: dict, number: int) -> None:
    # macOS reports EPERM for a group containing only zombies.
    with suppress(ProcessLookupError, PermissionError):
        os.killpg(group, number)
    for pid, (pgid, _) in known.items():
        if pgid != group:
            with suppress(ProcessLookupError, PermissionError):
                os.kill(pid, number)


def _stop(proc: subprocess.Popen, known: dict) -> None:
    """Terminate, then kill, whatever is left. Always returns in bounded time."""
    known = _descendants(proc.pid, known)
    _signal(proc.pid, known, signal.SIGTERM)
    kill_at = time.monotonic() + GRACE_SECONDS
    while known and time.monotonic() < kill_at + KILL_SECONDS:
        time.sleep(0.05)
        proc.poll()
        known = _descendants(proc.pid, known)
        if time.monotonic() >= kill_at:
            _signal(proc.pid, known, signal.SIGKILL)
    _signal(proc.pid, known, signal.SIGKILL)
    with suppress(subprocess.TimeoutExpired):
        proc.wait(timeout=1)


def _shutdown() -> None:
    _closing.set()
    with _changed:
        _changed.wait_for(
            lambda: not _active, timeout=GRACE_SECONDS + KILL_SECONDS + 1.5
        )
        remaining = list(_active)
    for proc in remaining:
        _signal(proc.pid, {}, signal.SIGKILL)


atexit.register(_shutdown)


def _tail(fd: int, final: bool = True) -> str:
    size = os.fstat(fd).st_size
    start = max(0, size - READ_BYTES)
    # pread leaves the file offset shared with the running command untouched.
    data = os.pread(fd, READ_BYTES, start)
    if start:
        for _ in range(3):
            if data and data[0] & 0xC0 == 0x80:
                data = data[1:]
    # While running, hold back a character whose last bytes are not written yet.
    text = codecs.getincrementaldecoder("utf-8")("replace").decode(data, final)
    if start:
        head, _, rest = text.partition("\n")
        if rest and len(head) < 1000:
            text = rest
    text = _readable(text)
    if start or len(text) > OUTPUT_CHARS:
        text = OMITTED + text[-OUTPUT_CHARS:]
    return text


def _readable(text: str) -> str:
    text = _ESCAPES.sub("", text)
    # Progress bars redraw a line with \r; keep only its last version.
    text = "\n".join(line.rstrip("\r").rsplit("\r", 1)[-1] for line in text.split("\n"))
    return _CONTROLS.sub("", text)
