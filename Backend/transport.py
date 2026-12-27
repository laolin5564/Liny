"""One native Claude Code conversation per sid, one resumable transfer per jid.

Local and SSH targets share the same controller and launchd worker. A job runs
in its desktop user session even after this engine or its SSH connection exits.
"""

from __future__ import annotations

import hashlib
import io
import json
import os
import re
import shlex
import shutil
import stat
import subprocess
import tarfile
import tempfile
import threading
import uuid
from pathlib import Path


class Offline(Exception):
    """Retry the same job id or poll position when the connection returns."""


_REMOTE = ".local/share/minicode/v1"
_LIB = Path(__file__).resolve().parent / "remote"
_SSH = [
    "/usr/bin/ssh",
    "-T",
    "-o",
    "BatchMode=yes",
    "-o",
    "StrictHostKeyChecking=yes",
    "-o",
    "UpdateHostKeys=no",
    "-o",
    "ForwardAgent=no",
    "-o",
    "ClearAllForwardings=yes",
    "-o",
    "ConnectTimeout=10",
    "-o",
    "ControlMaster=auto",
    "-o",
    "ControlPath=~/.ssh/minicode-%C",
    "-o",
    "ControlPersist=90",
    "-o",
    "ServerAliveInterval=10",
    "-o",
    "ServerAliveCountMax=2",
]
_UNCONFIGURED = "请在「设置 → 模型与智能体」中选择 Claude Code 所在的 Mac。"
# Never accept shell syntax, options or rsync's host:path form as a target.
# Complex hosts, custom ports, jump hosts and IPv6 can use OpenSSH aliases.
_TARGET = re.compile(r"(?:[a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9_][a-zA-Z0-9_.-]*")
_ID = re.compile("[0-9a-f]{32}")
_STATUS = re.compile("[a-z_]+")
_MODEL = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9._+-]*(\[1m\])?")
_EFFORTS = ("low", "medium", "high", "xhigh", "max")
_ERRORS = {
    "no_gui": "请登录 Claude 所在 Mac 的桌面。",
    "no_login": "请在运行 Claude Code 的 Mac 上登录 Claude 官方账号。",
    "wrong_auth": "Claude Code 当前未使用 Claude 官方账号。",
    "key_auth": "Claude Code 正在使用 API 密钥。请切换至 Claude 官方订阅登录。",
    "auth_unavailable": "未能读取 Claude Code 登录状态，请检查 CLI 版本和桌面会话。",
    "wrong_provider": "Claude Code 当前未使用 Claude 官方服务。",
    "wrong_plan": "未检测到 Claude 官方订阅，请检查登录账号和套餐。",
    "missing_cli": "未找到 Claude Code 命令行工具，请安装后重试。",
    "mcp_path": "无法准备本轮桌面工具的专用连接目录。",
    "mcp_unavailable": "Claude 未连上本轮桌面工具，请检查桌面连接。",
    "bootstrap_error": "无法启动 Claude 桌面任务，请检查登录状态。",
    "health_timeout": "Claude 登录检查超时，请稍后重试。",
    "interrupted": "Claude 桌面任务已中断。",
    "session_busy": "此会话上一轮尚未结束。",
    "upload_missing": "传输目录不存在，请重新连接原任务。",
    "cannot_publish_upload": "无法保存这次传输。",
    "cannot_create_upload": "无法准备传输目录。",
    "write_failed": "Claude 工作区写入失败，请检查剩余磁盘空间。",
    "invalid_offset": "任务进度与本地位置不一致，请从开头读取该任务。",
    "unload_failed": "Claude 暂未停止本次任务，请重试。",
    "tree_read": "无法读取完整的项目副本，请检查目录权限后重新取回。",
    "tree_special": "项目目录中包含特殊设备或套接字，无法完整取回。",
}


def _id(value: str) -> str:
    if not isinstance(value, str) or not _ID.fullmatch(value):
        raise ValueError("无效的任务或会话编号")
    return value


def _reply_line(raw: bytes) -> bytes:
    # control.pl terminates every acknowledgement with LF. A prefix such as
    # "uplo" is not a valid response even if SSH reported success.
    if not raw.endswith(b"\n") or not (line := raw.strip()):
        raise Offline("Claude 工作进程尚未确认本轮状态，将按原任务编号重新核对。")
    return line


def _run(
    argv: list[str],
    payload: bytes = b"",
    timeout: float | None = None,
    *,
    home: Path | None = None,
) -> bytes:
    # A local controller does not need an inbound SSH session or API credentials.
    env = (
        {"HOME": str(home), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
        if home is not None
        else os.environ
    )
    try:
        p = subprocess.run(
            argv,
            check=False,
            input=payload,
            capture_output=True,
            timeout=timeout,
            env={**env, "LANG": "en_US.UTF-8", "LC_ALL": "C"},
            cwd=home,
        )
    except subprocess.TimeoutExpired as exc:
        raise Offline("连接 Claude 工作进程超时，稍后将继续检查原任务。") from exc
    except OSError as exc:
        raise RuntimeError(f"无法使用系统工具 {Path(argv[0]).name}。") from exc
    if p.returncode == 0:
        return p.stdout
    # The remote command can include file contents and provider diagnostics on
    # stderr. Return only classified errors, never raw diagnostics or payloads.
    err = p.stderr.decode(errors="replace").lower()
    if (
        "host key verification failed" in err
        or "host identification has changed" in err
    ):
        raise RuntimeError("SSH 主机密钥未通过核验，请先在终端连接并核对目标主机。")
    if (
        "permission denied (publickey" in err
        or "too many authentication failures" in err
    ):
        raise RuntimeError("目标 Mac 未接受 SSH 登录，请检查密钥和 SSH 配置。")
    if "no space left on device" in err:
        raise RuntimeError("文件传输空间不足，请检查可用磁盘空间。")
    code = next((v for v in err.splitlines() if v in _ERRORS), "")
    if code:
        raise RuntimeError(_ERRORS[code])
    if re.search(
        r"(?:at .*?\.pl line [0-9]+|can.t open perl script|^\w+_\w+\s*$)", err
    ):
        raise RuntimeError("无法完成本轮传输，请检查工作目录。")
    # Local Perl also exits 255 on failure. Retrying it as an SSH disconnect
    # would strand a local job in the reconnect loop.
    if home is None and (
        p.returncode == 255
        or re.search(
            r"timed out|timeout|connection (?:closed|reset|lost|broken|refused)|broken pipe|"
            r"not responding|unexpected end of file|unexpected eof|unexpectedly closed|network is unreachable|"
            r"no route to host|mux_client|connection unexpectedly closed|connection abort|"
            r"could not resolve hostname|operation now in progress",
            err,
        )
    ):
        raise Offline("暂时联系不上目标 Mac，请检查网络和 SSH 配置。")
    if argv[0] == "/usr/bin/rsync":
        if home is None and p.returncode in (10, 12, 30, 35):
            raise Offline("传输连接已中断，稍后将重新连接原任务。")
        raise RuntimeError(
            f"同步工作目录失败，rsync 返回 {p.returncode}。请检查项目权限或可用空间。"
        )
    raise RuntimeError(f"Claude 工作进程无法执行本次操作，退出码 {p.returncode}。")


def _tree_digest(folder: Path) -> str:
    """Identity of a workspace across devices, independent of modification times."""
    if folder.is_symlink() or not folder.is_dir():
        raise ValueError("项目快照应为实际目录。")
    root = folder.resolve(strict=True)
    sha = hashlib.sha256()

    def visit(directory: Path, prefix: bytes):
        with os.scandir(directory) as entries:
            items = sorted(entries, key=lambda x: os.fsencode(x.name))
        for entry in items:
            name = prefix + os.fsencode(entry.name)
            path = Path(entry.path)
            mode = entry.stat(follow_symlinks=False).st_mode
            if stat.S_ISDIR(mode):
                sha.update(b"d" + name + b"\0")
                visit(path, name + b"/")
            elif stat.S_ISREG(mode):
                with path.open("rb") as stream:
                    content = hashlib.file_digest(stream, "sha256").digest()
                sha.update((b"x" if mode & 0o100 else b"f") + name + b"\0" + content)
            elif stat.S_ISLNK(mode):
                target = os.readlink(path)
                if os.path.isabs(target) or not path.resolve().is_relative_to(root):
                    raise ValueError(
                        f"副本中的链接指向其他目录，未同步 {path.relative_to(root)}。"
                    )
                sha.update(b"l" + name + b"\0" + os.fsencode(target) + b"\0")
            else:
                raise ValueError(
                    f"项目包含不能同步的特殊文件 {path.relative_to(root)}。"
                )

    visit(root, b"")
    return sha.hexdigest()


def _doctor_metadata(data: bytes) -> tuple[str, list[dict]]:
    """Older workers return a status line only. Never forward arbitrary CLI fields."""
    try:
        info = json.loads(data) if data else {}
    except (ValueError, RecursionError):
        return "", []
    if not isinstance(info, dict):
        return "", []
    plan = info.get("plan")
    if plan not in ("Max", "Pro", "Team", "Enterprise"):
        plan = ""
    models = []
    rows = info.get("models")
    if isinstance(rows, list):
        for row in rows:
            if not isinstance(row, dict):
                continue
            mid, alias, title = (row.get(k) for k in ("id", "alias", "title"))
            if not (
                isinstance(mid, str)
                and mid.startswith("claude-")
                and _MODEL.fullmatch(mid)
                and isinstance(alias, str)
                and _MODEL.fullmatch(alias)
                and isinstance(title, str)
                and re.fullmatch(
                    r"[A-Za-z][a-zA-Z0-9]* [0-9]+(?:\.[0-9]+)*(?: \(1M\))?", title
                )
            ):
                continue
            levels = row.get("efforts")
            efforts = (
                [v for v in _EFFORTS if v in levels] if isinstance(levels, list) else []
            )
            models.append(
                {"id": mid, "alias": alias, "title": title, "efforts": efforts}
            )
    return plan, models


def _payload(sid: str, message: dict, options: dict) -> bytes:
    mode = options.get("mode", "edit")
    model = options.get("model") or ""
    effort = options.get("effort") or ""
    if mode not in ("ask", "edit", "agent"):
        raise ValueError("无效的会话模式。")
    if model and not _MODEL.fullmatch(model):
        raise ValueError("无效的 Claude 模型。")
    if effort and effort not in _EFFORTS:
        raise ValueError("无效的思考强度。")
    content = message.get("message") if isinstance(message, dict) else None
    if (
        not isinstance(content, dict)
        or message.get("type") != "user"
        or content.get("role") != "user"
        or not content.get("content")
    ):
        raise ValueError("没有可发送的消息。")
    cfg = {
        "mode": mode,
        "sid": _id(sid),
        "resume": bool(options.get("resume")),
        "model": model,
        "effort": effort,
    }
    if mode == "agent" and options.get("mcp") is True:
        cfg["mcp"] = True
    if options.get("steer") is True:
        cfg["steer"] = True
    return b"".join(
        (json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n").encode(
            "utf-8"
        )
        for row in (cfg, message)
    )


def _project_key(base: Path, sid: str) -> str:
    # capture.json is private, local input metadata. No local project path
    # needs to be sent to the worker for cross-conversation delta compression.
    if base.name == "base":
        try:
            root = json.loads((base.parent / "capture.json").read_bytes())["root"]
            if isinstance(root, str) and os.path.isabs(root):
                return hashlib.sha256(os.fsencode(root)).hexdigest()[:32]
        except (OSError, TypeError, KeyError, ValueError):
            pass
    return sid


def _seed_receive(basis: Path, stage: Path) -> None:
    """Use a private copy-on-write basis for rsync, or start empty."""
    if basis.is_dir() and not basis.is_symlink():
        p = subprocess.run(
            ["/bin/cp", "-cRp", str(basis), str(stage)],
            capture_output=True,
            check=False,
        )
        if p.returncode and stage.exists():
            shutil.rmtree(stage)
    stage.mkdir(mode=0o700, exist_ok=True)


class _Receive:
    """One download attempt. Only interrupted transfers hand off a private basis."""

    def __init__(self, dest: Path):
        self.dest = dest
        self.expected = ""
        self.partial: tempfile.TemporaryDirectory | None = None

    @staticmethod
    def discard(tmp: tempfile.TemporaryDirectory | None) -> None:
        if tmp is not None:
            # A missing or replaced basis is never a reason to follow a link.
            if os.path.islink(tmp.name):
                os.unlink(tmp.name)
            try:
                tmp.cleanup()
            except NotADirectoryError:
                # The private directory was replaced with a file. It no
                # longer belongs to this transfer. Still cancel the remote job.
                pass

    @staticmethod
    def reusable(stage: Path) -> bool:
        if stage.parent.is_symlink() or stage.is_symlink():
            return False
        try:
            with os.scandir(stage) as entries:
                return next(entries, None) is not None
        except OSError:
            return False


class ClaudeTransport:
    """One destination for the lifetime of an in-flight job, including retries."""

    Offline = Offline
    _id = staticmethod(_id)

    def __init__(self, target: str | None):
        if target is not None:
            if not isinstance(target, str) or (
                target != "" and not _TARGET.fullmatch(target.strip())
            ):
                raise ValueError(
                    "请输入 SSH 主机别名或 用户名@主机。自定义端口请在 SSH 配置中设置。"
                )
            target = target.strip()
        self._HOST = target
        self._SSH = list(_SSH)
        self._home = Path.home() if self.local else None
        self._root = str(self._home / _REMOTE) if self.local else f"{target}:{_REMOTE}"
        self._install_lock = threading.Lock()
        self._installed = ""
        self._publication = 0
        self._receive_lock = threading.Lock()
        self._receives: dict[str, _Receive] = {}
        self._receiving: dict[tuple[str, Path], _Receive] = {}

    @property
    def target(self) -> str | None:
        return self._HOST

    @property
    def local(self) -> bool:
        return self.target == ""

    def _ssh(
        self, command: str, payload: bytes = b"", timeout: float | None = None
    ) -> bytes:
        if self.target is None:
            raise RuntimeError(_UNCONFIGURED)
        if self.local:
            # Only trusted controller scripts enter this shell. Frames and uploads
            # always travel over stdin exactly as in the SSH transport.
            return _run(["/bin/sh", "-c", command], payload, timeout, home=self._home)
        return _run([*self._SSH, self._HOST, command], payload, timeout)

    def read_history(self, native: str) -> list[dict]:
        session = str(uuid.UUID(native))
        script = (_LIB / "history.pl").read_bytes()
        rows = json.loads(self._ssh("/usr/bin/perl - " + session, script, timeout=60))
        if not isinstance(rows, list):
            raise ValueError("无法读取 Claude Code 会话。")
        return rows

    def discover_sessions(self) -> list[dict]:
        """Run an independent reader without installing or starting a worker."""
        script = (_LIB / "discover.pl").read_bytes()
        rows = json.loads(self._ssh("/usr/bin/perl -", script, timeout=20))
        if not isinstance(rows, list):
            raise ValueError("无法识别 Claude Code 的会话列表。")
        return rows

    def _install(
        self,
        refresh: bool = False,
        *,
        existing_job: bool = False,
        since: int | None = None,
    ) -> str:
        """Publish a pair of immutable worker scripts. Concurrent client upgrades coexist."""
        if self.target is None:
            raise RuntimeError(_UNCONFIGURED)
        with self._install_lock:
            # Concurrent jobs can discover the same missing worker. Only the
            # first one needs to upload it for this destination.
            if self._installed and (
                not refresh or (since is not None and since != self._publication)
            ):
                return self._installed
            files = {
                name: (_LIB / name).read_bytes() for name in ("control.pl", "worker.pl")
            }
            key = hashlib.sha256(b"\0".join(files.values())).hexdigest()[:24]
            # Reopening an SSH job usually finds this exact version already
            # published. _call checks its presence in the operation itself.
            if existing_job and not self.local and not refresh:
                self._installed = key
                return key
            bundle = io.BytesIO()
            with tarfile.open(fileobj=bundle, mode="w:gz") as tar:
                for name, data in files.items():
                    part = tarfile.TarInfo(name)
                    part.size = len(data)
                    part.mode = 0o600
                    tar.addfile(part, io.BytesIO(data))
            # The path contains only a fixed prefix and a hash computed above.
            cmd = f"""set -eu
umask 077
lib="$HOME/{_REMOTE}/lib"
mkdir -p "$lib"
if [ -f "$lib/{key}/control.pl" ] && [ -f "$lib/{key}/worker.pl" ]; then
  cat >/dev/null
else
  tmp=$(mktemp -d "$lib/.incoming.XXXXXXXX")
  trap '/bin/rm -rf "$tmp"' EXIT
  /usr/bin/tar -xzf - -C "$tmp"
  /usr/bin/perl -e '
    my ($src,$dst)=@ARGV;
    exit 0 if rename($src,$dst);
    exit 1 if -l $dst || !-d $dst;
    for my $name (qw(control.pl worker.pl)) {{
      link("$src/$name","$dst/$name") || -f "$dst/$name" || exit 1;
    }}
  ' "$tmp" "$lib/{key}"
fi"""
            self._ssh(cmd, bundle.getvalue(), timeout=30)
            self._installed = key
            self._publication += 1
            return key

    def _call(self, op: str, jid: str, *args: str, payload: bytes = b"") -> bytes:
        _id(jid)
        if not re.fullmatch("[a-z_]+", op) or any(
            not re.fullmatch("[a-f0-9]+", arg) for arg in args
        ):
            raise ValueError("无效的工作进程操作")
        # If the user's cache was removed between connections, republish just this client version.
        existing_job = op in ("poll", "cancel", "check", "cleanup")
        publication = None
        for restore in (False, True):
            key = self._install(restore, existing_job=existing_job, since=publication)
            publication = self._publication
            cmd = (
                f'ctl="$HOME/{_REMOTE}/lib/{key}/control.pl"; '
                'if [ ! -f "$ctl" ] || [ ! -f "${ctl%/*}/worker.pl" ]; '
                "then cat >/dev/null; echo restore_worker; "
                f'else exec /usr/bin/perl "$ctl" {shlex.join([op, jid, *args])}; fi'
            )
            out = self._ssh(
                cmd, payload, timeout=45 if op in ("doctor", "quota") else None
            )
            if out != b"restore_worker\n":
                return out
        raise RuntimeError("无法启动 Liny 工作进程。")

    def _state(self, op: str, jid: str, *args: str, payload: bytes = b"") -> str:
        raw = self._call(op, jid, *args, payload=payload)
        data = _reply_line(raw).decode("ascii", errors="replace")
        if not _STATUS.fullmatch(data):
            raise RuntimeError("未收到有效的 Claude 任务状态。")
        return data

    def _sync(self, src: str, dst: str) -> None:
        if self.target is None:
            raise RuntimeError(_UNCONFIGURED)
        # Only a committed job download uses a reusable, private receiver.
        # --partial is supported by both macOS openrsync and legacy rsync.
        partial = (
            not self.local
            and src.startswith(f"{self._root}/jobs/")
            and src.endswith("/result/")
        )
        # Don't use -a: root ownership, devices and special files are not needed for
        # source trees. Files of identical size and timestamp must still be checked.
        _run(
            [
                "/usr/bin/rsync",
                "--recursive",
                "--links",
                "--perms",
                "--times",
                "--checksum",
                "--delete",
                *(["--partial"] if partial else []),
                *(
                    []
                    if self.local
                    else ["--compress", "--timeout=120", "-e", shlex.join(self._SSH)]
                ),
                "--",
                src,
                dst,
            ],
            home=self._home,
        )

    def doctor(self) -> dict:
        """Check the actual logged-in launchd domain, without sending a model prompt."""
        try:
            header, _, data = self._call("doctor", uuid.uuid4().hex).partition(b"\n")
            state, _, version = (
                header.strip().decode("ascii", errors="replace").partition(" ")
            )
            if not re.fullmatch(r"[a-zA-Z0-9._-]{0,80}", version):
                version = ""
            plan, models = _doctor_metadata(data) if state == "ok" else ("", [])
            account = f"Claude {plan}" if plan else "Claude"
            return {
                "online": True,
                "version": version,
                "auth": state == "ok",
                "authState": {
                    "ok": "official",
                    "missing_cli": "missing",
                    "no_login": "signedOut",
                    "key_auth": "key",
                }.get(state, "unknown"),
                "plan": plan,
                "models": models,
                "message": (
                    f"{account} 已登录。"
                    if state == "ok"
                    else _ERRORS.get(state, "Claude Code 桌面认证检查未完成。")
                ),
            }
        except (RuntimeError, Offline, OSError) as exc:
            return {
                "online": False,
                "version": "",
                "auth": False,
                "authState": "unknown",
                "plan": "",
                "models": [],
                "message": "无法读取 Claude Code 工作进程。"
                if isinstance(exc, OSError)
                else str(exc),
            }

    def dispatch(
        self, jid: str, sid: str, base: Path, message: dict, options: dict
    ) -> str:
        """Publish one exact snapshot and start the given job at most once."""
        _id(jid)
        payload = _payload(sid, message, options)
        attempt = uuid.uuid4().hex
        key = _project_key(Path(base), sid)
        state = self._state("prepare", jid, sid, attempt, key)
        if state != "upload":
            return state
        try:
            expected = _tree_digest(Path(base))
            remote = f"{self._root}/uploads/{jid}-{attempt}/base/"
            for _ in range(2):
                self._sync(str(Path(base).resolve()) + "/", remote)
                state = self._state(
                    "start", jid, sid, attempt, key, expected, payload=payload
                )
                if state != "fresh_copy":
                    return state
            raise RuntimeError("项目快照内容不一致，本轮尚未发送给 Claude。")
        except (RuntimeError, OSError, ValueError):
            try:
                self._state("abort_upload", jid, attempt)
                if self._state("status", jid) == "cancelled":
                    return "cancelled"
            except (RuntimeError, Offline, OSError):
                pass
            raise

    def steer(self, jid: str, mid: str, message: dict) -> bool:
        """Submit once to this worker's inbox. The CLI receipt arrives through poll."""
        frame = dict(message, uuid=str(uuid.UUID(hex=_id(mid))), priority="next")
        data = (
            json.dumps(frame, ensure_ascii=False, separators=(",", ":")) + "\n"
        ).encode()
        state = self._state("steer", jid, mid, payload=data)
        if state not in ("accepted", "inactive"):
            raise Offline("Claude 工作进程尚未确认引导消息，稍后将核对原消息。")
        return state == "accepted"

    def poll(self, jid: str, offset: int) -> tuple[str, int, list[dict]]:
        """Only advance at a whole JSON-lines boundary, including the terminal event."""
        if not isinstance(offset, int) or isinstance(offset, bool) or offset < 0:
            raise ValueError("无效的进度位置。")
        raw = self._call("poll", jid, str(offset))
        # Consume one record at a time rather than copying the entire batch
        # once for partition and again for split. Offsets count wire bytes.
        stream = io.BytesIO(raw)
        match = re.fullmatch(rb"([a-z_]+) ([0-9]+)\n", stream.readline())
        end = offset + len(raw) - stream.tell()
        if not match or int(match[2]) != end or not raw.endswith(b"\n"):
            raise Offline("没有完整收到任务进度，稍后从原位置继续。")
        frames = []
        for line in stream:
            if line.isspace():
                continue
            try:
                event = json.loads(line)
            except (TypeError, ValueError):
                raise RuntimeError("Claude Code 返回了无法识别的进度数据。") from None
            if not isinstance(event, dict):
                raise RuntimeError("Claude Code 返回的进度格式无效。")  # noqa: TRY004 - remote protocol fault
            frames.append(event)
        return match[1].decode("ascii"), end, frames

    def _live_digest(self, jid: str, sid: str) -> str:
        data = _reply_line(self._call("live_check", jid, sid))
        if data == b"inactive":
            raise RuntimeError("Claude 已不在本轮开发会话中，未取得运行中的项目副本。")
        if not re.fullmatch(rb"[a-f0-9]{64}", data):
            raise RuntimeError("未收到本轮项目副本的有效校验值。")
        return data.decode("ascii")

    def live_snapshot(self, jid: str, sid: str, base: Path, dest: Path) -> str:
        """Publish only a verified view of this running Claude turn, never a merge result."""
        _id(jid)
        _id(sid)
        base, dest = Path(base), Path(dest)
        if not base.is_dir() or base.is_symlink():
            raise ValueError("本轮原始项目快照不存在。")
        if os.path.lexists(dest) or any(
            dest.resolve().is_relative_to(path.resolve())
            for path in (base, base.parent / "result")
        ):
            raise ValueError("运行中的项目副本需要独立的新目录。")
        dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=dest.parent, prefix=".live-") as tmp:
            stage = Path(tmp) / "workspace"
            _seed_receive(base, stage)
            expected = self._live_digest(jid, sid)
            remote = f"{self._root}/sessions/{sid}/workspace/"
            self._sync(remote, str(stage.resolve()) + "/")
            actual = _tree_digest(stage)
            if self._live_digest(jid, sid) != expected:
                raise RuntimeError("同步期间项目有变化，请在编辑完成后重试。")
            if actual != expected:
                raise RuntimeError("项目副本校验不一致，未使用本次副本。")
            if os.path.lexists(dest):
                raise ValueError("运行中的项目副本目录已存在，未覆盖原有文件。")
            stage.rename(dest)
            return actual

    def download(self, jid: str, dest: Path) -> None:
        """Only publish a verified result. Retain partial bytes across SSH loss."""
        _id(jid)
        dest = Path(dest)
        dest = dest.parent.resolve() / dest.name
        attempt = _Receive(dest)
        key = (jid, dest)
        # Only the engine's per-job layout reserves a sibling named "stop".
        managed = dest.name == "result" and dest.parent.name == jid

        def active() -> bool:
            return self._receiving.get(key) is attempt and not (
                managed and (dest.parent / "stop").exists()
            )

        with self._receive_lock:
            # A second request must not invalidate a running writer, even
            # when that request targets another directory or later fails.
            if key in self._receiving:
                raise RuntimeError("正在向此目录取回本轮结果。")
            self._receiving[key] = attempt
            previous = self._receives.pop(jid, None)
        # The active call owns the directory until rsync exits. A concurrent
        # cancel/cleanup revokes the attempt without deleting under a writer.
        tmp = previous.partial if previous else None
        try:
            if os.path.lexists(dest):
                raise ValueError("结果目录已存在，未覆盖原有文件。")
            # A successful worker publishes an immutable result per jid. Keep
            # the original digest on retry, even if the partial tree vanished.
            expected = previous.expected if previous and previous.dest == dest else ""
            if not expected:
                reply = _reply_line(self._call("check", jid))
                state, _, expected = reply.decode("ascii", errors="replace").partition(
                    " "
                )
                if state != "ok" or not re.fullmatch(r"[a-f0-9]{64}", expected):
                    raise RuntimeError(
                        _ERRORS.get(state, "尚未取得本次任务的完整编辑结果。")
                    )
            if tmp:
                stage = Path(tmp.name) / "result"
                if previous.dest != dest or not _Receive.reusable(stage):
                    _Receive.discard(tmp)
                    tmp = None
            resumed = tmp is not None
            if not tmp:
                dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                tmp = tempfile.TemporaryDirectory(dir=dest.parent, prefix=".receive-")
                stage = Path(tmp.name) / "result"
                _seed_receive(dest.parent / "base", stage)
            for retry in (False, True):
                with self._receive_lock:
                    if not active():
                        raise RuntimeError("本次结果取回已停止。")
                try:
                    self._sync(f"{self._root}/jobs/{jid}/result/", str(stage) + "/")
                    if _tree_digest(stage) == expected:
                        break
                except Offline:
                    keep = not self.local and _Receive.reusable(stage)
                    with self._receive_lock:
                        if active() and jid not in self._receives:
                            self._receives[jid] = attempt
                            attempt.expected = expected
                            if keep:
                                attempt.partial, tmp = tmp, None
                    raise
                except (OSError, RuntimeError, ValueError):
                    if retry or not resumed:
                        raise
                if retry:
                    raise RuntimeError(
                        "文件校验不一致，已保留工作进程的结果，可重新取回。"
                    )
                # An unusable delta basis must never block a clean download.
                _Receive.discard(tmp)
                tmp = tempfile.TemporaryDirectory(dir=dest.parent, prefix=".receive-")
                stage = Path(tmp.name) / "result"
                stage.mkdir(mode=0o700)
            with self._receive_lock:
                if not active():
                    raise RuntimeError("本次结果取回已停止。")
                if os.path.lexists(dest):
                    raise ValueError("结果目录已存在，未覆盖原有文件。")
                stage.rename(dest)
        finally:
            with self._receive_lock:
                if self._receiving.get(key) is attempt:
                    del self._receiving[key]
            _Receive.discard(tmp)

    def _discard_receive(self, jid: str) -> None:
        with self._receive_lock:
            attempt = self._receives.pop(_id(jid), None)
            for key in tuple(self._receiving):
                if key[0] == jid:
                    del self._receiving[key]
        if attempt:
            _Receive.discard(attempt.partial)

    def cancel(self, jid: str) -> str:
        self._discard_receive(jid)
        return self._state("cancel", jid)

    def cleanup(self, jid: str) -> None:
        self._discard_receive(jid)
        if self._state("cleanup", jid) != "removed":
            raise RuntimeError("任务尚未结束，保留任务工作目录。")


def for_target(target: str | None) -> ClaudeTransport:
    """Empty means this Mac. None means no destination has been chosen yet."""
    return ClaudeTransport(target)


# Keep the original module-level surface for existing callers without implicitly
# executing Claude on the local machine or contacting a preset destination.
_default = for_target(None)
_HOST = _default.target
_ssh = _default._ssh
read_history = _default.read_history
discover_sessions = _default.discover_sessions
_call = _default._call
_state = _default._state
_sync = _default._sync
doctor = _default.doctor
dispatch = _default.dispatch
steer = _default.steer
poll = _default.poll
live_snapshot = _default.live_snapshot
download = _default.download
cancel = _default.cancel
cleanup = _default.cleanup
