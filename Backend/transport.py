"""One native Claude Code conversation per sid, one resumable transfer per jid.

Local and SSH targets share the same controller and launchd worker. A job runs
in its desktop user session even after this engine or its SSH connection exits.
"""

from __future__ import annotations

import base64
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
PROTOCOL_VERSION = 1
INTERNAL_TOOLS = (
    "ask_user",
    "propose_team",
    "submit_plan",
    "send_message",
    "get_workspace",
    "get_context",
    "get_workflow",
    "task_status",
)
_INTERNAL_TOOL_RE = re.compile(
    r"^(?:(?:liny|internal|orchestration)[_.-])?"
    r"(?:ask_user|propose_team|submit_plan|send_message|get_workspace|get_context|get_workflow|task_status)$"
)
_ROLES = ("", "host", "planner", "worker", "summarizer", "solo", "reviewer", "synthesizer", "member")
_TURN_KINDS = (
    "",
    "user",
    "follow_up",
    "steer",
    "continuation",
    "summary",
    "team_task",
    "internal",
)
_SOURCE_RE = re.compile(r"^[a-zA-Z0-9_.:-]{1,64}$")
_LANGUAGE_RE = re.compile(r"^[a-zA-Z0-9_-]{0,16}$")
_IMAGE_MIMES = frozenset({"image/png", "image/jpeg", "image/gif", "image/webp"})
_SENSITIVE_KEYS = frozenset(
    {
        "profile",
        "apikey",
        "api_key",
        "token",
        "access_token",
        "auth_token",
        "refresh_token",
        "oauth_token",
        "secret",
        "secret_key",
        "password",
        "passwd",
        "authorization",
        "headers",
        "env",
        "cookie",
    }
)
_WORKER_CAPABILITY_KEYS = (
    "system_instructions",
    "structured_request",
    "context_channel",
    "internal_tools",
    "non_agent_mcp",
    "desktop_mcp",
    "steer",
    "attachments",
    "resume",
)
_LEGACY_WORKER_CAPABILITIES = {
    "system_instructions": False,
    "structured_request": False,
    "context_channel": False,
    "internal_tools": False,
    "non_agent_mcp": False,
    "desktop_mcp": True,
    "steer": True,
    "attachments": True,
    "resume": True,
}
_CURRENT_WORKER_CAPABILITIES = {key: True for key in _WORKER_CAPABILITY_KEYS}
_BINDING_KEYS = ("project_id", "session_id", "task_id", "attempt_id", "call_id", "role")
_RUNTIME_KEYS = frozenset(
    {
        "provider",
        "mode",
        "read_only",
        "model",
        "effort",
        "resume",
        "steer",
        "role",
        "turn_kind",
        "language",
        "instructions",
        "binding",
        "mcp",
        "desktop_mcp",
        "internal_tools",
        "tools",
    }
)
_REQUEST_KEYS = frozenset({"version", "user", "runtime", "context", "capabilities"})
_MAX_INSTRUCTIONS_BYTES = 65_536
_MAX_CONTEXT_ITEMS = 64
_MAX_CONTEXT_BYTES = 262_144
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
    "unsupported_protocol": "远端 Claude 工作进程不支持当前执行请求协议版本，请升级或降级后重试。",
    "invalid_input": "发送到 Claude 的请求参数未通过白名单校验。",
    "invalid_mode": "无效的 Claude 会话模式。",
    "missing_input": "远端任务缺少必要输入，未启动本轮任务。",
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


def _doctor_metadata(data: bytes) -> tuple[str, list[dict], int, dict[str, bool]]:
    """Older workers return a status line only. Never forward arbitrary CLI fields."""
    legacy_caps = dict(_LEGACY_WORKER_CAPABILITIES)
    try:
        info = json.loads(data) if data else {}
    except (ValueError, RecursionError):
        return "", [], 0, legacy_caps
    if not isinstance(info, dict):
        return "", [], 0, legacy_caps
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
    raw_proto = info.get("protocol")
    if (
        isinstance(raw_proto, int)
        and not isinstance(raw_proto, bool)
        and 0 <= raw_proto <= 999
    ):
        protocol = raw_proto
    else:
        protocol = 0
    capabilities = dict(
        _CURRENT_WORKER_CAPABILITIES if protocol >= 1 else _LEGACY_WORKER_CAPABILITIES
    )
    raw_caps = info.get("capabilities")
    if protocol >= 1 and isinstance(raw_caps, dict):
        for key in _WORKER_CAPABILITY_KEYS:
            if isinstance(raw_caps.get(key), bool):
                capabilities[key] = raw_caps[key]
    return plan, models, protocol, capabilities


def _check_no_secrets(value, *, depth: int = 0) -> None:
    if depth > 6:
        return
    if isinstance(value, dict):
        for key, item in value.items():
            if isinstance(key, str) and key.lower() in _SENSITIVE_KEYS:
                raise ValueError("远程请求不能包含凭据或敏感运行配置。")
            _check_no_secrets(item, depth=depth + 1)
    elif isinstance(value, (list, tuple)):
        for item in value:
            _check_no_secrets(item, depth=depth + 1)


def _validate_image_block(block: dict) -> dict:
    source = block.get("source")
    if (
        not isinstance(source, dict)
        or source.get("type") != "base64"
        or source.get("media_type") not in _IMAGE_MIMES
        or not isinstance(source.get("data"), str)
        or not source["data"]
        or "\x00" in source["data"]
    ):
        raise ValueError("图片附件格式无效。")
    return {
        "type": "image",
        "source": {
            "type": "base64",
            "media_type": source["media_type"],
            "data": source["data"],
        },
    }


def _encode_image_file(path: Path, name: str) -> dict:
    data = path.read_bytes()
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        mime = "image/png"
    elif data.startswith(b"\xff\xd8\xff"):
        mime = "image/jpeg"
    else:
        raise ValueError(f"图片格式不正确，请重新添加 {name}")
    encoded = base64.b64encode(data).decode("ascii")
    return {
        "type": "image",
        "source": {"type": "base64", "media_type": mime, "data": encoded},
    }


def _read_text_attachment(path: Path, name: str) -> str:
    try:
        body = path.read_text(encoding="utf-8-sig")
    except UnicodeDecodeError as exc:
        raise ValueError(f"无法将 {name} 作为文本读取。图片请直接粘贴。") from exc
    if "\x00" in body:
        raise ValueError("外部二进制文件不能当作文本附件。请把它放入项目或转成图片。")
    return body


def _validate_rel_path(rel: str) -> str:
    if not isinstance(rel, str) or not rel or "\x00" in rel or "\n" in rel or "\r" in rel:
        raise ValueError("无效的项目文件引用路径。")
    path = Path(rel)
    if path.is_absolute() or ".." in path.parts:
        raise ValueError("无效的项目文件引用路径。")
    return rel


def _extract_fallback_images(frame: dict | None) -> list[dict]:
    if not isinstance(frame, dict) or frame.get("type") != "user":
        return []
    message = frame.get("message")
    if not isinstance(message, dict) or message.get("role") != "user":
        return []
    content = message.get("content")
    if not isinstance(content, list):
        return []
    images = []
    for item in content:
        if isinstance(item, dict) and item.get("type") == "image":
            images.append(_validate_image_block(item))
    return images


def _build_user_content(
    user: dict,
    *,
    fallback_frame: dict | None = None,
    base: Path | None = None,
) -> list[dict]:
    if not isinstance(user, dict):
        raise ValueError("执行请求缺少有效的 user 字段。")
    unknown = set(user) - {"text", "attachments"}
    if unknown:
        raise ValueError("user 字段包含未授权的属性。")
    text = user.get("text", "")
    if not isinstance(text, str) or "\x00" in text:
        raise ValueError("用户输入文本无效。")
    attachments = user.get("attachments", [])
    if attachments is None:
        attachments = []
    if not isinstance(attachments, list):
        raise ValueError("用户附件列表无效。")

    parts: list[dict] = []
    refs: list[str] = []
    fallback_images = iter(_extract_fallback_images(fallback_frame))

    for item in attachments:
        if not isinstance(item, dict):
            raise ValueError("无法识别的附件条目。")
        if item.get("type") == "image":
            parts.append(_validate_image_block(item))
            continue
        kind = item.get("kind")
        if kind == "image":
            if "data" in item and "media_type" in item:
                parts.append(
                    _validate_image_block(
                        {
                            "type": "image",
                            "source": {
                                "type": "base64",
                                "media_type": item["media_type"],
                                "data": item["data"],
                            },
                        }
                    )
                )
            elif isinstance(item.get("path"), (str, os.PathLike)):
                p = Path(item["path"])
                parts.append(_encode_image_file(p, str(item.get("name") or p.name)))
            else:
                matched = next(fallback_images, None)
                if matched is None:
                    raise ValueError("图片附件缺少内容数据。")
                parts.append(matched)
            continue
        if refs:
            refs.append("\n\n")
        if kind == "reference":
            if "rel" in item:
                rel = _validate_rel_path(item["rel"])
            elif isinstance(item.get("path"), (str, os.PathLike)):
                p = Path(item["path"])
                if not p.is_absolute():
                    rel = _validate_rel_path(str(p))
                elif isinstance(item.get("project"), (str, os.PathLike)):
                    rel = _validate_rel_path(
                        str(p.resolve().relative_to(Path(item["project"]).resolve()))
                    )
                elif base is not None:
                    rel = _validate_rel_path(str(p.resolve().relative_to(base.resolve())))
                else:
                    raise ValueError("项目文件引用缺少相对路径。")
            else:
                raise ValueError("项目文件引用缺少路径。")
            refs.append(f"项目中的文件或文件夹：{rel}")
        elif kind == "file":
            name = str(item.get("name") or "")
            if not name or "\x00" in name or "\n" in name or "\r" in name:
                raise ValueError("文本附件缺少有效文件名。")
            if isinstance(item.get("text"), str):
                body = item["text"]
                if "\x00" in body:
                    raise ValueError(
                        "外部二进制文件不能当作文本附件。请把它放入项目或转成图片。"
                    )
            elif isinstance(item.get("path"), (str, os.PathLike)):
                body = _read_text_attachment(Path(item["path"]), name)
            else:
                raise ValueError("文本附件缺少内容。")
            refs.extend((f"附上的文本文件 {name}\n", body, "\n（文件结束）"))
        else:
            raise ValueError("无法识别的附件类型。")

    if refs:
        parts.append({"type": "text", "text": "".join(refs)})
    if text != "":
        parts.append({"type": "text", "text": text})
    if not parts:
        raise ValueError("没有可发送的消息。")
    return parts


def _normalize_internal_tools(value) -> list[str]:
    if value is None:
        return []
    if not isinstance(value, (list, tuple)):
        raise ValueError("内部工具列表格式无效。")
    seen: set[str] = set()
    names: list[str] = []
    for item in value:
        if not isinstance(item, str) or not _INTERNAL_TOOL_RE.fullmatch(item):
            raise ValueError("包含未授权的内部工具名称。")
        if item not in seen:
            seen.add(item)
            names.append(item)
    if len(names) > 32:
        raise ValueError("内部工具数量超出限制。")
    return names


def _normalize_instructions(value) -> str:
    if value is None or value == "":
        return ""
    if isinstance(value, str):
        text = value
    elif isinstance(value, (list, tuple)) and all(isinstance(v, str) for v in value):
        text = "\n\n".join(v for v in value if v)
    else:
        raise ValueError("无效的系统指令内容。")
    if "\x00" in text or len(text.encode("utf-8")) > _MAX_INSTRUCTIONS_BYTES:
        raise ValueError("系统指令内容无效或超出长度限制。")
    return text


def _normalize_binding(value) -> dict[str, str]:
    if value is None:
        return {}
    if not isinstance(value, dict):
        raise ValueError("无效的调用身份绑定。")
    unknown = set(value) - set(_BINDING_KEYS)
    if unknown:
        raise ValueError("调用身份绑定包含未授权字段。")
    binding: dict[str, str] = {}
    for key in _BINDING_KEYS:
        if key not in value or value[key] in (None, ""):
            continue
        item = value[key]
        if not isinstance(item, str) or "\x00" in item or "\n" in item or len(item) > 128:
            raise ValueError("调用身份绑定字段无效。")
        if key == "role" and item not in _ROLES:
            raise ValueError("无效的角色声明。")
        binding[key] = item
    return binding


def _normalize_context(items) -> list[dict]:
    if items is None:
        return []
    if not isinstance(items, list) or len(items) > _MAX_CONTEXT_ITEMS:
        raise ValueError("任务资料列表格式无效或数量超限。")
    normalized: list[dict] = []
    for item in items:
        if not isinstance(item, dict):
            raise ValueError("任务资料条目必须为对象。")
        unknown = set(item) - {"source", "kind", "data"}
        if unknown or "source" not in item or "kind" not in item or "data" not in item:
            raise ValueError("任务资料条目缺少必需字段或包含未授权属性。")
        source, kind, data = item["source"], item["kind"], item["data"]
        if (
            not isinstance(source, str)
            or not _SOURCE_RE.fullmatch(source)
            or not isinstance(kind, str)
            or not _SOURCE_RE.fullmatch(kind)
        ):
            raise ValueError("任务资料来源或类型标识无效。")
        _check_no_secrets(data)
        normalized.append({"source": source, "kind": kind, "data": data})
    try:
        encoded = json.dumps(normalized, ensure_ascii=False, separators=(",", ":")).encode(
            "utf-8"
        )
    except (TypeError, ValueError) as exc:
        raise ValueError("任务资料无法序列化为 JSON。") from exc
    if len(encoded) > _MAX_CONTEXT_BYTES:
        raise ValueError("任务资料总大小超出远程传输限制。")
    return normalized


def _resolve_worker_capabilities(
    worker_protocol: int | None,
    worker_capabilities: dict[str, bool] | None,
) -> tuple[int, dict[str, bool]]:
    if worker_protocol is None:
        protocol = PROTOCOL_VERSION
    elif (
        isinstance(worker_protocol, int)
        and not isinstance(worker_protocol, bool)
        and worker_protocol >= 0
    ):
        protocol = worker_protocol
    else:
        raise ValueError("无效的远端工作进程协议版本。")
    caps = dict(
        _CURRENT_WORKER_CAPABILITIES if protocol >= 1 else _LEGACY_WORKER_CAPABILITIES
    )
    if worker_capabilities is not None:
        if not isinstance(worker_capabilities, dict):
            raise ValueError("无效的远端工作进程能力声明。")
        for key in _WORKER_CAPABILITY_KEYS:
            if isinstance(worker_capabilities.get(key), bool):
                caps[key] = worker_capabilities[key]
    return protocol, caps


def negotiate_request(
    request: dict,
    *,
    options: dict | None = None,
    worker_protocol: int | None = None,
    worker_capabilities: dict[str, bool] | None = None,
) -> dict:
    """Validate a version=1 execution request and negotiate against worker capabilities."""
    if not isinstance(request, dict):
        raise ValueError("执行请求必须为对象。")
    version = request.get("version")
    if isinstance(version, bool) or version != PROTOCOL_VERSION:
        raise ValueError("不支持的执行请求版本。")
    unknown_top = set(request) - _REQUEST_KEYS
    if unknown_top:
        raise ValueError("执行请求包含未授权的顶层字段。")
    _check_no_secrets(request)
    if options is not None:
        if not isinstance(options, dict):
            raise ValueError("无效的传输选项。")
        _check_no_secrets(options)
    else:
        options = {}

    runtime = request.get("runtime")
    if runtime is None:
        runtime = {}
    if not isinstance(runtime, dict):
        raise ValueError("执行请求的 runtime 字段必须为对象。")
    unknown_rt = set(runtime) - _RUNTIME_KEYS
    if unknown_rt:
        raise ValueError("执行请求的 runtime 包含未授权字段。")
    if runtime.get("provider", "claude") != "claude":
        raise ValueError("此通道只接收 Claude 的执行请求。")

    req_caps = request.get("capabilities")
    if req_caps is None:
        req_caps = {}
    if not isinstance(req_caps, dict):
        raise ValueError("执行请求的 capabilities 字段必须为对象。")

    mode = runtime.get("mode", options.get("mode", "edit"))
    model = runtime.get("model", options.get("model", "")) or ""
    effort = runtime.get("effort", options.get("effort", "")) or ""
    resume = bool(runtime.get("resume", options.get("resume", False)))
    steer_wanted = bool(runtime.get("steer", options.get("steer", False)))
    if mode not in ("ask", "edit", "agent"):
        raise ValueError("无效的会话模式。")
    read_only = runtime.get("read_only", False)
    if not isinstance(read_only, bool) or (read_only and mode != "ask"):
        raise ValueError("read_only 必须为布尔值，只读任务须使用 ask 模式。")
    if not isinstance(model, str) or (model and not _MODEL.fullmatch(model)):
        raise ValueError("无效的 Claude 模型。")
    if not isinstance(effort, str) or (effort and effort not in _EFFORTS):
        raise ValueError("无效的思考强度。")

    role = runtime.get("role", "") or ""
    if not isinstance(role, str) or role not in _ROLES:
        raise ValueError("无效的执行角色。")
    turn_kind = runtime.get("turn_kind", "") or ""
    if not isinstance(turn_kind, str) or turn_kind not in _TURN_KINDS:
        raise ValueError("无效的回合来源类型。")
    language = runtime.get("language", "") or ""
    if not isinstance(language, str) or not _LANGUAGE_RE.fullmatch(language):
        raise ValueError("无效的语言配置。")
    instructions = _normalize_instructions(runtime.get("instructions"))
    binding = _normalize_binding(runtime.get("binding"))
    context = _normalize_context(request.get("context"))

    tools_cfg = runtime.get("tools")
    if tools_cfg is not None:
        if not isinstance(tools_cfg, dict):
            raise ValueError("runtime.tools 必须为对象。")
        unknown_tools = set(tools_cfg) - {"desktop", "internal"}
        if unknown_tools:
            raise ValueError("runtime.tools 包含未授权字段。")
    else:
        tools_cfg = {}

    if "desktop" in tools_cfg:
        if not isinstance(tools_cfg["desktop"], bool):
            raise ValueError("runtime.tools.desktop 必须为布尔值。")
        desktop_wanted = tools_cfg["desktop"]
    elif "desktop_mcp" in runtime:
        if not isinstance(runtime["desktop_mcp"], bool):
            raise ValueError("runtime.desktop_mcp 必须为布尔值。")
        desktop_wanted = runtime["desktop_mcp"]
    elif "desktop_mcp" in options:
        if not isinstance(options["desktop_mcp"], bool):
            raise ValueError("options.desktop_mcp 必须为布尔值。")
        desktop_wanted = options["desktop_mcp"]
    elif "mcp" in runtime:
        if not isinstance(runtime["mcp"], bool):
            raise ValueError("runtime.mcp 必须为布尔值。")
        desktop_wanted = runtime["mcp"]
    else:
        desktop_wanted = options.get("mcp") is True and mode == "agent"

    raw_internal = (
        tools_cfg.get("internal")
        if "internal" in tools_cfg
        else runtime.get("internal_tools", options.get("internal_tools"))
    )
    internal_wanted = _normalize_internal_tools(raw_internal)

    raw_user = request.get("user")
    has_attachments = isinstance(raw_user, dict) and bool(raw_user.get("attachments"))

    remote_proto, remote_caps = _resolve_worker_capabilities(
        worker_protocol, worker_capabilities
    )
    wire_proto = min(remote_proto, PROTOCOL_VERSION)
    degradations: list[dict[str, str]] = []
    effective_caps = dict(remote_caps)

    strict = req_caps.get("strict") is True or options.get("strict") is True
    for key, val in req_caps.items():
        if key == "strict":
            continue
        if key not in _WORKER_CAPABILITY_KEYS:
            degradations.append(
                {
                    "feature": str(key),
                    "reason": "unknown_capability",
                    "message": f"未识别的能力声明 {key}，未向远端透传。",
                }
            )
            continue
        if not isinstance(val, bool):
            raise ValueError(f"能力声明 {key} 必须为布尔值。")
        effective_caps[key] = effective_caps[key] and val

    # Desktop MCP is strictly restricted to agent mode.
    desktop_enabled = False
    if desktop_wanted:
        if mode != "agent":
            degradations.append(
                {
                    "feature": "desktop_mcp",
                    "reason": "non_agent_mode",
                    "message": "桌面工具仅在开发模式可用，非开发模式已隔离。",
                }
            )
        elif not effective_caps["desktop_mcp"]:
            degradations.append(
                {
                    "feature": "desktop_mcp",
                    "reason": "capability_disabled",
                    "message": "当前能力配置未启用桌面工具服务。",
                }
            )
        else:
            desktop_enabled = True

    # Internal orchestration tools are independent of desktop/browser switches and work in all modes.
    internal_enabled: list[str] = []
    if internal_wanted:
        if wire_proto < 1 or not remote_caps["internal_tools"]:
            degradations.append(
                {
                    "feature": "internal_tools",
                    "reason": "legacy_worker",
                    "message": "旧版远端工作进程不支持独立内部调度工具，已降级停用。",
                }
            )
        elif mode != "agent" and not effective_caps["non_agent_mcp"]:
            degradations.append(
                {
                    "feature": "non_agent_mcp",
                    "reason": "non_agent_mcp_unsupported",
                    "message": "当前工作进程不支持非开发模式内部工具通道，已降级停用。",
                }
            )
        elif not effective_caps["internal_tools"]:
            degradations.append(
                {
                    "feature": "internal_tools",
                    "reason": "capability_disabled",
                    "message": "当前能力配置已停用内部调度工具。",
                }
            )
        else:
            internal_enabled = list(internal_wanted)

    # System instructions channel: never fall back to concatenating into user text.
    instructions_enabled = ""
    if instructions:
        if wire_proto < 1 or not remote_caps["system_instructions"]:
            degradations.append(
                {
                    "feature": "system_instructions",
                    "reason": "legacy_worker",
                    "message": "旧版远端工作进程不支持独立系统指令字段，未改写用户正文。",
                }
            )
        elif not effective_caps["system_instructions"]:
            degradations.append(
                {
                    "feature": "system_instructions",
                    "reason": "capability_disabled",
                    "message": "当前能力配置已停用独立系统指令字段，未改写用户正文。",
                }
            )
        else:
            instructions_enabled = instructions

    # Structured sourced context channel: never elevate to system prompt or pollute user text.
    context_enabled: list[dict] = []
    if context:
        if wire_proto < 1 or not remote_caps["context_channel"]:
            degradations.append(
                {
                    "feature": "context_channel",
                    "reason": "legacy_worker",
                    "message": "旧版远端工作进程不支持独立资料通道，未将资料拼入用户正文。",
                }
            )
        elif not effective_caps["context_channel"]:
            degradations.append(
                {
                    "feature": "context_channel",
                    "reason": "capability_disabled",
                    "message": "当前能力配置已停用独立资料通道，未将资料拼入用户正文。",
                }
            )
        else:
            context_enabled = context

    steer_enabled = False
    if steer_wanted:
        if not effective_caps["steer"]:
            degradations.append(
                {
                    "feature": "steer",
                    "reason": "capability_disabled",
                    "message": "当前工作进程或能力配置不支持运行中引导。",
                }
            )
        else:
            steer_enabled = True

    if resume and not effective_caps["resume"]:
        degradations.append(
            {
                "feature": "resume",
                "reason": "capability_disabled",
                "message": "当前能力配置已停用会话恢复。",
            }
        )
        resume = False

    if has_attachments and not effective_caps["attachments"]:
        degradations.append(
            {
                "feature": "attachments",
                "reason": "capability_disabled",
                "message": "当前能力配置不支持附件传输。",
            }
        )

    return {
        "protocol": wire_proto,
        "remote_protocol": remote_proto,
        "compatible": not degradations,
        "degraded": bool(degradations),
        "strict": strict,
        "capabilities": effective_caps,
        "degradations": degradations,
        "resolved": {
            "mode": mode,
            "read_only": read_only,
            "model": model,
            "effort": effort,
            "resume": resume,
            "steer": steer_enabled,
            "desktop": desktop_enabled,
            "internal_tools": internal_enabled,
            "role": role,
            "turn_kind": turn_kind,
            "language": language,
            "instructions": instructions_enabled,
            "binding": binding,
            "context": context_enabled,
        },
    }


def migrate_inflight(record: dict) -> dict:
    """Migrate an in-flight job/options record without retroactively widening permissions."""
    if not isinstance(record, dict):
        raise ValueError("在途任务记录必须为对象。")
    _check_no_secrets(record)
    raw_proto = record.get("protocol", record.get("version"))
    if raw_proto is None:
        mode = record.get("mode", "edit")
        if mode not in ("ask", "edit", "agent"):
            raise ValueError("在途任务的会话模式无效。")
        model = record.get("model") or ""
        effort = record.get("effort") or ""
        if model and not _MODEL.fullmatch(model):
            raise ValueError("在途任务的 Claude 模型无效。")
        if effort and effort not in _EFFORTS:
            raise ValueError("在途任务的思考强度无效。")
        desktop = mode == "agent" and record.get("mcp") is True
        return {
            "protocol": 0,
            "migrated": True,
            "mode": mode,
            "sid": _id(record["sid"]) if "sid" in record else "",
            "resume": bool(record.get("resume")),
            "model": model,
            "effort": effort,
            "steer": record.get("steer") is True,
            "desktop": desktop,
            "internal_tools": [],
        }
    if isinstance(raw_proto, bool) or raw_proto not in (0, PROTOCOL_VERSION):
        raise ValueError("不支持的在途任务协议版本。")
    mode = record.get("mode", "edit")
    if mode not in ("ask", "edit", "agent"):
        raise ValueError("在途任务的会话模式无效。")
    tools = record.get("tools") if isinstance(record.get("tools"), dict) else {}
    desktop = mode == "agent" and (
        tools.get("desktop") is True
        or ("desktop" not in tools and record.get("mcp") is True)
    )
    internal = (
        _normalize_internal_tools(tools.get("internal")) if raw_proto >= 1 else []
    )
    return {
        "protocol": raw_proto,
        "migrated": False,
        "mode": mode,
        "sid": _id(record["sid"]) if "sid" in record else "",
        "resume": bool(record.get("resume")),
        "model": record.get("model") or "",
        "effort": record.get("effort") or "",
        "steer": record.get("steer") is True,
        "desktop": desktop,
        "internal_tools": internal,
    }


def _extract_versioned_request(message: dict, options: dict) -> dict | None:
    if isinstance(options, dict) and "request" in options:
        req = options["request"]
        if not isinstance(req, dict):
            raise ValueError("options.request 必须为执行请求对象。")
        return req
    if isinstance(message, dict) and "version" in message:
        return message
    if isinstance(options, dict) and "version" in options:
        return options
    return None


def _split_context(request: dict, options: dict) -> tuple[dict, list[dict]]:
    """Leave sourced data to get_context when the worker can ask for it.

    A turn that Liny continues by itself has no user text. Its reason is sent as
    a labelled block, because the CLI needs a message to start from.
    """
    items = request.get("context")
    user = request.get("user")
    if not isinstance(items, list) or not isinstance(user, dict):
        return request, []
    started = []
    if not user.get("text") and not user.get("attachments"):
        started = [
            item for item in items
            if isinstance(item, dict) and item.get("source") == "system_continuation"
        ]
    if "get_context" in (options.get("internal_tools") or ()):
        items = []
    else:
        items = [item for item in items if item not in started]
    return {**request, "context": items}, started


def _build_payload(
    sid: str,
    message: dict,
    options: dict,
    *,
    base: Path | None = None,
    worker_protocol: int | None = None,
    worker_capabilities: dict[str, bool] | None = None,
) -> tuple[bytes, dict]:
    if not isinstance(options, dict):
        raise ValueError("无效的传输选项。")
    _check_no_secrets(options)
    request = _extract_versioned_request(message, options)
    if request is None:
        # Legacy protocol 0 path: keep exact wire format for existing callers and tests.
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
        cfg: dict = {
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
        wire = b"".join(
            (json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n").encode(
                "utf-8"
            )
            for row in (cfg, message)
        )
        return wire, {
            "protocol": 0,
            "remote_protocol": 0,
            "compatible": True,
            "degraded": False,
            "capabilities": dict(_LEGACY_WORKER_CAPABILITIES),
            "degradations": [],
        }

    eff_worker_proto = options.get("worker_protocol", worker_protocol)
    eff_worker_caps = options.get("worker_capabilities", worker_capabilities)
    slim, started = _split_context(request, options)
    negotiation = negotiate_request(
        slim,
        options=options,
        worker_protocol=eff_worker_proto,
        worker_capabilities=eff_worker_caps,
    )
    if (
        "get_context" in (options.get("internal_tools") or ())
        and "get_context" not in negotiation["resolved"]["internal_tools"]
    ):
        # The tool was declined, so the data has to travel with the request.
        slim, started = _split_context(request, {**options, "internal_tools": []})
        negotiation = negotiate_request(
            slim,
            options=options,
            worker_protocol=eff_worker_proto,
            worker_capabilities=eff_worker_caps,
        )
    if negotiation["strict"] and negotiation["degraded"]:
        reasons = "；".join(item["message"] for item in negotiation["degradations"])
        raise RuntimeError(f"远端能力不足：{reasons}")

    res = negotiation["resolved"]
    user_dict = request.get("user")
    if not negotiation["capabilities"].get("attachments", True) and isinstance(
        user_dict, dict
    ) and user_dict.get("attachments"):
        raise RuntimeError("远端能力不足：当前能力配置不支持附件传输。")
    fallback = None if request is message else message
    if started:
        parts = [
            {
                "type": "text",
                "text": f"[参考资料 source={item['source']} kind={item['kind']}]\n"
                + (item["data"] if isinstance(item["data"], str)
                   else json.dumps(item["data"], ensure_ascii=False)),
            }
            for item in _normalize_context(started)
        ]
    else:
        parts = _build_user_content(user_dict, fallback_frame=fallback, base=base)
    user_frame = {"type": "user", "message": {"role": "user", "content": parts}}

    cfg = {
        "mode": res["mode"],
        "sid": _id(sid),
        "resume": res["resume"],
        "model": res["model"],
        "effort": res["effort"],
    }
    if res["desktop"]:
        cfg["mcp"] = True
    if res["steer"]:
        cfg["steer"] = True

    if negotiation["protocol"] >= 1:
        cfg["protocol"] = PROTOCOL_VERSION
        if res["desktop"] or res["internal_tools"]:
            cfg["tools"] = {
                "desktop": res["desktop"],
                "internal": res["internal_tools"],
            }
        rt_wire: dict = {}
        if res["read_only"]:
            rt_wire["read_only"] = True
        if res["role"]:
            rt_wire["role"] = res["role"]
        if res["turn_kind"]:
            rt_wire["turn_kind"] = res["turn_kind"]
        if res["language"]:
            rt_wire["language"] = res["language"]
        if res["instructions"]:
            rt_wire["instructions"] = res["instructions"]
        if res["binding"]:
            rt_wire["binding"] = res["binding"]
        if rt_wire:
            cfg["runtime"] = rt_wire
        if res["context"]:
            cfg["context"] = res["context"]
        cfg["capabilities"] = {
            k: negotiation["capabilities"][k] for k in _WORKER_CAPABILITY_KEYS
        }

    wire = b"".join(
        (json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n").encode(
            "utf-8"
        )
        for row in (cfg, user_frame)
    )
    return wire, negotiation


def _payload(
    sid: str,
    message: dict,
    options: dict,
    *,
    base: Path | None = None,
    worker_protocol: int | None = None,
    worker_capabilities: dict[str, bool] | None = None,
) -> bytes:
    wire, _ = _build_payload(
        sid,
        message,
        options,
        base=base,
        worker_protocol=worker_protocol,
        worker_capabilities=worker_capabilities,
    )
    return wire


def _steer_frame(mid: str, message: dict, *, base: Path | None = None) -> dict:
    """Build a strictly whitelisted stream-json user frame for live steering."""
    ident = str(uuid.UUID(hex=_id(mid)))
    if not isinstance(message, dict):
        raise ValueError("无效的引导消息。")
    _check_no_secrets(message)

    if "version" in message:
        version = message.get("version")
        if isinstance(version, bool) or version != PROTOCOL_VERSION:
            raise ValueError("不支持的引导请求版本。")
        unknown = set(message) - _REQUEST_KEYS
        if unknown:
            raise ValueError("引导请求包含未授权的顶层字段。")
        runtime = message.get("runtime")
        if runtime is not None:
            if not isinstance(runtime, dict):
                raise ValueError("引导请求的 runtime 字段无效。")
            if _normalize_instructions(runtime.get("instructions")):
                raise ValueError("运行中追加消息不支持修改系统指令。")
        if message.get("context"):
            raise ValueError("运行中追加消息不支持附带上下文资料。")
        parts = _build_user_content(message.get("user"), base=base)
    elif "user" in message and "message" not in message:
        unknown = set(message) - {"user"}
        if unknown:
            raise ValueError("引导消息包含未授权字段。")
        parts = _build_user_content(message["user"], base=base)
    elif "text" in message and "message" not in message and "type" not in message:
        parts = _build_user_content(message, base=base)
    else:
        body = message.get("message")
        if (
            message.get("type") != "user"
            or not isinstance(body, dict)
            or body.get("role") != "user"
        ):
            raise ValueError("没有可发送的引导消息。")
        raw_content = body.get("content")
        if isinstance(raw_content, str):
            if not raw_content or "\x00" in raw_content:
                raise ValueError("没有可发送的引导消息。")
            parts = [{"type": "text", "text": raw_content}]
        elif isinstance(raw_content, list) and raw_content:
            parts = []
            for block in raw_content:
                if not isinstance(block, dict):
                    raise ValueError("引导消息内容块无效。")
                kind = block.get("type")
                if kind == "text":
                    text = block.get("text")
                    if not isinstance(text, str) or "\x00" in text:
                        raise ValueError("引导消息文本无效。")
                    parts.append({"type": "text", "text": text})
                elif kind == "image":
                    parts.append(_validate_image_block(block))
                else:
                    raise ValueError("引导消息包含不支持的内容块类型。")
        else:
            raise ValueError("没有可发送的引导消息。")

    return {
        "type": "user",
        "message": {"role": "user", "content": parts},
        "uuid": ident,
        "priority": "next",
    }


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
    internal_bridge = True  # worker.pl can reach Liny's scheduling tools in every mode.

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
        self._worker_protocol: int | None = None
        self._worker_capabilities: dict[str, bool] | None = None
        self._last_negotiation: dict | None = None

    @property
    def target(self) -> str | None:
        return self._HOST

    @property
    def local(self) -> bool:
        return self.target == ""

    @property
    def worker_protocol(self) -> int:
        return PROTOCOL_VERSION if self._worker_protocol is None else self._worker_protocol

    @property
    def worker_capabilities(self) -> dict[str, bool]:
        if self._worker_capabilities is not None:
            return dict(self._worker_capabilities)
        return dict(
            _CURRENT_WORKER_CAPABILITIES
            if self.worker_protocol >= 1
            else _LEGACY_WORKER_CAPABILITIES
        )

    @property
    def last_negotiation(self) -> dict | None:
        return self._last_negotiation

    def negotiate(
        self,
        request: dict,
        *,
        options: dict | None = None,
        worker_protocol: int | None = None,
        worker_capabilities: dict[str, bool] | None = None,
    ) -> dict:
        return negotiate_request(
            request,
            options=options,
            worker_protocol=(
                self._worker_protocol if worker_protocol is None else worker_protocol
            ),
            worker_capabilities=(
                self._worker_capabilities
                if worker_capabilities is None
                else worker_capabilities
            ),
        )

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
            plan, models, protocol, capabilities = (
                _doctor_metadata(data)
                if state == "ok"
                else ("", [], 0, dict(_LEGACY_WORKER_CAPABILITIES))
            )
            if state == "ok":
                self._worker_protocol = protocol
                self._worker_capabilities = dict(capabilities)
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
                "protocol": protocol,
                "capabilities": capabilities,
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
                "protocol": 0,
                "capabilities": dict(_LEGACY_WORKER_CAPABILITIES),
                "message": "无法读取 Claude Code 工作进程。"
                if isinstance(exc, OSError)
                else str(exc),
            }

    def dispatch(
        self, jid: str, sid: str, base: Path, message: dict, options: dict
    ) -> str:
        """Publish one exact snapshot and start the given job at most once."""
        _id(jid)
        payload, negotiation = _build_payload(
            sid,
            message,
            options,
            base=Path(base),
            worker_protocol=self._worker_protocol,
            worker_capabilities=self._worker_capabilities,
        )
        self._last_negotiation = negotiation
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
        frame = _steer_frame(mid, message)
        data = (
            json.dumps(frame, ensure_ascii=False, separators=(",", ":")) + "\n"
        ).encode()
        state = self._state("steer", jid, mid, payload=data)
        if state == "conflict":
            raise ValueError("该引导消息标识已用于不同内容，未重复发送。")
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
