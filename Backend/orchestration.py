"""Versioned execution requests, control events, receipts and shared validation.

Single source of truth for the orchestration contract shared by the engine,
adapters, local/remote bridges, API runners and action modules. Pure standard
library, no IO, no network and no credentials.
"""

from __future__ import annotations

import copy
import hashlib
import json
import math
import re
import threading
from pathlib import Path, PurePosixPath
from typing import Any, Callable

VERSION = 1
SUPPORTED_VERSIONS = (1,)
SCHEMA_NAME = "liny.orchestration"

ROLES = ("host", "planner", "worker", "summarizer", "solo")
MODES = ("ask", "edit", "agent")
ACTIONS = (
    "ask_user",
    "propose_team",
    "submit_plan",
    "send_message",
    "get_workspace",
    "get_context",
    "get_workflow",
    "task_status",
)
RECEIPT_STATUSES = ("ok", "waiting", "error", "cancelled", "duplicate")
TIMINGS = ("realtime", "continuation")
ATTACHMENT_KINDS = ("image", "file", "reference")

CONTEXT_SOURCES = (
    "user",
    "assistant",
    "tool",
    "memory",
    "session_ref", "project_memory", "conversation_history", "history_import",
    "goals", "model_fallback", "crew_message", "host_message",
    "history",
    "goal",
    "fallback",
    "team_brief",
    "task_context",
    "workflow",
    "member_report",
    "system_continuation",
    "steer",
    "delegation",
    "summary",
    "workspace",
    "status",
    "legacy",
)

CAPABILITY_BOOL_FIELDS = (
    "instructions",
    "separate_instructions",
    "native_ask_user",
    "internal_tools",
    "structured_tasks",
    "attachments",
    "images",
    "resume",
    "steering",
    "mcp",
    "tools",
    "usage",
)

BINDING_REQUIRED_FIELDS = (
    "project_id",
    "session_id",
    "task_id",
    "attempt_id",
    "call_id",
    "role",
)
BINDING_OPTIONAL_FIELDS = (
    "provider",
    "mode",
    "turn_id",
    "team_id",
    "member_id",
    "connection_id",
    "channel",
)

ROLE_PERMISSIONS: dict[str, tuple[str, ...]] = {
    "host": (
        "ask_user",
        "propose_team",
        "send_message",
        "get_workspace",
        "get_context",
        "get_workflow",
        "task_status",
    ),
    "solo": (
        "ask_user",
        "propose_team",
        "get_workspace",
        "get_context",
        "get_workflow",
        "task_status",
    ),
    "planner": (
        "submit_plan",
        "ask_user",
        "get_workspace",
        "get_context",
        "get_workflow",
        "task_status",
    ),
    "worker": (
        "send_message",
        "get_workspace",
        "get_context",
        "get_workflow",
        "task_status",
    ),
    "summarizer": (
        "ask_user",
        "propose_team",
        "get_workspace",
        "get_context",
        "get_workflow",
        "task_status",
    ),
}

_DEGRADATION_MESSAGES: dict[str, str] = {
    "instructions": "当前通道不支持独立指令字段，将保留核心职责并降级非必要运行说明。",
    "separate_instructions": "当前通道不支持独立指令字段，将保留核心职责并降级非必要运行说明。",
    "native_ask_user": "当前通道不支持原生实时提问，将改用持久化待答队列接续。",
    "internal_tools": "当前通道不支持内部调度工具，将保留自然语言回答与手动操作入口。",
    "structured_tasks": "当前通道不支持结构化任务通道，无法直接提交结构化分工。",
    "attachments": "当前通道不支持附件引用。",
    "images": "当前通道不支持图片输入。",
    "resume": "当前通道不支持原生会话恢复，将按需补回历史资料。",
    "steering": "当前通道不支持运行中引导。",
    "mcp": "当前通道不支持 MCP 工具接入。",
    "tools": "当前通道不支持工具调用，已降级为纯文本能力。",
    "usage": "当前通道不提供用量统计。",
}

_HEX32 = re.compile(r"[0-9a-f]{32}")
_IDENT = re.compile(r"[a-z][a-z0-9_.-]*")
_PROVIDER = re.compile(r"[a-z][a-z0-9_-]*")
_CTRL = re.compile(r"[\x00-\x1f\x7f\ud800-\udfff]")
_TEXT_BAD = re.compile(r"[\x00\ud800-\udfff]")
_MULTILINE_CTRL = re.compile(r"[\x00-\x08\x0b-\x1f\x7f\ud800-\udfff]")
_SPACE = re.compile(r"\s+")
_ACTION_PREFIX = re.compile(r"^(?:mcp__liny__|liny[.:/_])")
_EPHEMERAL_SOCKET = re.compile(r"(?:/tmp/ly-[A-Za-z0-9_.-]+/m\.sock|--mcp-client\s+\S+m\.sock)")

_SECRET_KEY_TOKENS = frozenset(
    {
        "apikey",
        "deepseekkey",
        "authorization",
        "cookie",
        "setcookie",
        "password",
        "passwd",
        "secret",
        "secretkey",
        "token",
        "accesstoken",
        "refreshtoken",
        "authtoken",
        "privatekey",
        "clientsecret",
        "sessioncookie",
        "bearer",
        "profile",
        "privateprofile",
    }
)
_SECRET_VALUE_PATTERNS = (
    re.compile(r"\bbearer\s+[A-Za-z0-9._~+/=-]{8,}", re.I),
    re.compile(r"\bsk-[A-Za-z0-9_-]{16,}"),
    re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}"),
    re.compile(r"\bxox[baprs]-[A-Za-z0-9-]{16,}"),
    re.compile(
        r"(?:authorization|cookie|api[_-]?key|(?:access|auth|refresh)[_-]?token|"
        r"secret(?:[_-]?key)?|password|passwd)[\\\"']*\s*[:=：]\s*\S+",
        re.I,
    ),
)
_DIAGNOSTIC_CREDENTIAL = re.compile(
    r"(?:authorization|cookie|api[_-]?key|(?:access|auth|refresh)[_-]?token|\btoken|"
    r"secret(?:[_-]?key)?|password|passwd|密码|口令|密钥|令牌)[\\\"']*\s*[:=：]"
    r"|\bbearer\s+|\bsk-[A-Za-z0-9_-]{12,}",
    re.I,
)
_HIDDEN = "[已隐藏]"


class OrchestrationError(ValueError):
    """Structured contract failure with a stable code and Chinese diagnostic."""

    def __init__(
        self,
        message: str,
        *,
        code: str = "orchestration_error",
        retryable: bool = False,
        details: dict[str, Any] | None = None,
    ):
        clean = redact_diagnostic(message)
        super().__init__(clean)
        self.code = code
        self.message = clean
        self.retryable = bool(retryable)
        self.details = copy.deepcopy(details) if isinstance(details, dict) else None

    def to_error(self) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "code": self.code,
            "message": self.message,
            "retryable": self.retryable,
        }
        if self.details:
            payload["details"] = copy.deepcopy(self.details)
        return payload


class UnsupportedVersionError(OrchestrationError):
    def __init__(self, version: Any):
        super().__init__(
            f"不支持的协议版本：{version!r}，当前仅支持版本 {VERSION}。",
            code="unsupported_version",
            details={"version": version if _is_json_primitive(version) else str(type(version).__name__)},
        )


class ValidationError(OrchestrationError):
    def __init__(self, message: str, *, details: dict[str, Any] | None = None):
        super().__init__(message, code="invalid_args", details=details)


class PermissionDeniedError(OrchestrationError):
    def __init__(self, message: str, *, details: dict[str, Any] | None = None):
        super().__init__(message, code="permission_denied", details=details)


class IdempotencyConflictError(OrchestrationError):
    def __init__(self, call_id: str):
        super().__init__(
            f"调用标识 {call_id} 已记录不同参数，拒绝重复提交。",
            code="idempotency_conflict",
            details={"call_id": call_id},
        )


class SecretLeakError(OrchestrationError):
    def __init__(self, location: str = ""):
        suffix = f"（位置：{location}）" if location else ""
        super().__init__(
            f"协议载荷不允许包含凭据或私密配置{suffix}。",
            code="secret_detected",
            details={"location": location} if location else None,
        )


def _is_json_primitive(value: Any) -> bool:
    if value is None or isinstance(value, (bool, int, str)):
        return True
    if isinstance(value, float):
        return math.isfinite(value)
    return False


def _norm_key(key: str) -> str:
    return re.sub(r"[^a-z0-9]", "", key.lower())


def redact_diagnostic(value: Any) -> str:
    """Strip credentials and temporary socket paths from error diagnostics."""
    text = str(value or "")
    marker = _DIAGNOSTIC_CREDENTIAL.search(text)
    if marker:
        text = text[: marker.start()] + _HIDDEN
    text = _EPHEMERAL_SOCKET.sub("[临时通道]", text)
    return text


def has_ephemeral_endpoint(text: str) -> bool:
    return isinstance(text, str) and bool(_EPHEMERAL_SOCKET.search(text))


def _check_json_and_secrets(
    value: Any,
    *,
    path: str = "$",
    check_string_values: bool = True,
    depth: int = 0,
) -> None:
    if depth > 64:
        raise ValidationError("载荷嵌套层级过深。")
    if value is None or isinstance(value, (bool, int)):
        return
    if isinstance(value, float):
        if not math.isfinite(value):
            raise ValidationError(f"字段 {path} 包含非法浮点数。")
        return
    if isinstance(value, str):
        if _TEXT_BAD.search(value):
            raise ValidationError(f"字段 {path} 包含非法字符。")
        if check_string_values:
            for pattern in _SECRET_VALUE_PATTERNS:
                if pattern.search(value):
                    raise SecretLeakError(path)
        return
    if isinstance(value, list):
        for idx, item in enumerate(value):
            _check_json_and_secrets(
                item,
                path=f"{path}[{idx}]",
                check_string_values=check_string_values,
                depth=depth + 1,
            )
        return
    if isinstance(value, dict):
        for key, item in value.items():
            if not isinstance(key, str) or _CTRL.search(key):
                raise ValidationError(f"字段 {path} 含有无效键名。")
            child_path = f"{path}.{key}"
            if _norm_key(key) in _SECRET_KEY_TOKENS:
                raise SecretLeakError(child_path)
            _check_json_and_secrets(
                item,
                path=child_path,
                check_string_values=check_string_values,
                depth=depth + 1,
            )
        return
    raise ValidationError(f"字段 {path} 不是可序列化的 JSON 类型。")


def assert_no_secrets(payload: Any, *, check_string_values: bool = True) -> None:
    """Reject credential keys, private profiles and credential tokens."""
    _check_json_and_secrets(payload, path="$", check_string_values=check_string_values)


def _canonical_json(data: Any) -> str:
    return json.dumps(
        data,
        ensure_ascii=False,
        allow_nan=False,
        sort_keys=True,
        separators=(",", ":"),
    )


def _validate_version(version: Any) -> int:
    if isinstance(version, bool) or not isinstance(version, int):
        raise UnsupportedVersionError(version)
    if version not in SUPPORTED_VERSIONS:
        raise UnsupportedVersionError(version)
    return version


def _validate_single_line(value: Any, label: str, *, limit: int = 2000, allow_empty: bool = False) -> str:
    if not isinstance(value, str):
        raise ValidationError(f"{label}必须是字符串。")
    if _CTRL.search(value):
        raise ValidationError(f"{label}不能包含控制字符。")
    cleaned = value.strip()
    if not cleaned and not allow_empty:
        raise ValidationError(f"{label}不能为空。")
    if len(cleaned) > limit:
        raise ValidationError(f"{label}超出长度限制（最多 {limit} 字符）。")
    return cleaned


def _validate_text(value: Any, label: str, *, limit: int = 20000, allow_empty: bool = False) -> str:
    if not isinstance(value, str):
        raise ValidationError(f"{label}必须是字符串。")
    if _MULTILINE_CTRL.search(value):
        raise ValidationError(f"{label}包含非法控制字符。")
    cleaned = value.strip()
    if not cleaned and not allow_empty:
        raise ValidationError(f"{label}不能为空。")
    if len(cleaned) > limit:
        raise ValidationError(f"{label}超出长度限制（最多 {limit} 字符）。")
    return cleaned


def _validate_rel_path(value: Any, label: str = "路径") -> str:
    if not isinstance(value, str) or not value.strip() or _CTRL.search(value):
        raise ValidationError(f"{label}请填写项目内的相对路径。")
    raw = value.strip().replace("\\", "/")
    if raw.startswith("/") or re.match(r"^[A-Za-z]:/", raw):
        raise ValidationError(f"{label}不能使用绝对路径：{value}")
    path = PurePosixPath(raw)
    if path.is_absolute() or ".." in path.parts or path.as_posix() in ("", "."):
        raise ValidationError(f"{label}必须位于项目目录内：{value}")
    return path.as_posix()


def _validate_attachment(item: Any, index: int) -> dict[str, Any]:
    if not isinstance(item, dict):
        raise ValidationError(f"第 {index + 1} 个附件格式无效。")
    _check_json_and_secrets(item, path=f"$.user.attachments[{index}]", check_string_values=True)
    kind = item.get("kind")
    if kind not in ATTACHMENT_KINDS:
        raise ValidationError(f"无法识别的附件类型：{kind!r}。")
    result: dict[str, Any] = {"kind": kind}
    if "id" in item and item["id"] not in (None, ""):
        result["id"] = _validate_single_line(item["id"], "附件标识", limit=128)
    name = item.get("name", "")
    if name not in (None, ""):
        result["name"] = _validate_single_line(name, "附件名称", limit=512)
    path = item.get("path", "")
    if path not in (None, ""):
        if not isinstance(path, str) or _CTRL.search(path) or not path.strip():
            raise ValidationError("附件路径无效。")
        result["path"] = path
    if "media_type" in item and item["media_type"] not in (None, ""):
        result["media_type"] = _validate_single_line(item["media_type"], "附件媒体类型", limit=128)
    elif "mime" in item and item["mime"] not in (None, ""):
        result["media_type"] = _validate_single_line(item["mime"], "附件媒体类型", limit=128)
    if "size" in item and item["size"] is not None:
        if isinstance(item["size"], bool) or not isinstance(item["size"], int) or item["size"] < 0:
            raise ValidationError("附件大小必须为非负整数。")
        result["size"] = item["size"]
    if "sha256" in item and item["sha256"] not in (None, ""):
        result["sha256"] = _validate_single_line(item["sha256"], "附件校验值", limit=128)
    if "inline" in item and item["inline"] is not None:
        if not isinstance(item["inline"], bool):
            raise ValidationError("附件 inline 字段必须为布尔值。")
        result["inline"] = item["inline"]
    if not result.get("path") and not result.get("name") and not result.get("inline"):
        raise ValidationError(f"第 {index + 1} 个附件缺少路径或名称。")
    return result


def validate_user(user: Any) -> dict[str, Any]:
    """Validate user={text, attachments} without mutating or trimming user text."""
    if not isinstance(user, dict):
        raise ValidationError("user 必须是包含 text 和 attachments 的字典。")
    extra = set(user) - {"text", "attachments"}
    if extra:
        for key in sorted(extra):
            if _norm_key(key) in _SECRET_KEY_TOKENS:
                raise SecretLeakError(f"$.user.{key}")
        raise ValidationError(f"user 包含未定义的字段：{', '.join(sorted(extra))}。")
    text = user.get("text", "")
    if not isinstance(text, str) or _TEXT_BAD.search(text):
        raise ValidationError("user.text 必须是合法字符串。")
    raw_attachments = user.get("attachments", [])
    if not isinstance(raw_attachments, list):
        raise ValidationError("user.attachments 必须是数组。")
    attachments = [_validate_attachment(item, i) for i, item in enumerate(raw_attachments)]
    return {"text": text, "attachments": attachments}


def validate_runtime(runtime: Any) -> dict[str, Any]:
    """Validate runtime execution settings and forbid embedded secrets."""
    if not isinstance(runtime, dict):
        raise ValidationError("runtime 必须是字典。")
    _check_json_and_secrets(runtime, path="$.runtime", check_string_values=True)
    clean = copy.deepcopy(runtime)
    if "provider" in clean and clean["provider"] != "":
        if not isinstance(clean["provider"], str) or not _PROVIDER.fullmatch(clean["provider"]):
            raise ValidationError("runtime.provider 格式无效。")
    if "mode" in clean and clean["mode"] is not None:
        if clean["mode"] not in MODES:
            raise ValidationError(f"runtime.mode 无效：{clean['mode']!r}。")
    if "role" in clean and clean["role"] is not None:
        if clean["role"] not in ROLES:
            raise ValidationError(f"runtime.role 无效：{clean['role']!r}。")
    for key in ("model", "effort", "native", "language", "codex_access", "codex_account"):
        if key in clean and clean[key] is not None and not isinstance(clean[key], str):
            raise ValidationError(f"runtime.{key} 必须是字符串。")
    for key in ("resume", "steer", "read_only", "consult", "codex_fast", "legacy"):
        if key in clean and clean[key] is not None and not isinstance(clean[key], bool):
            raise ValidationError(f"runtime.{key} 必须是布尔值。")
    if "instructions" in clean and clean["instructions"] is not None:
        inst = clean["instructions"]
        if isinstance(inst, str):
            if _TEXT_BAD.search(inst):
                raise ValidationError("runtime.instructions 包含非法字符。")
        elif isinstance(inst, list) and all(isinstance(s, str) and not _TEXT_BAD.search(s) for s in inst):
            pass
        else:
            raise ValidationError("runtime.instructions 必须是字符串或字符串数组。")
    return clean


def validate_context_item(item: Any, index: int = 0) -> dict[str, Any]:
    """Validate one context entry carrying explicit source, kind and data."""
    if not isinstance(item, dict):
        raise ValidationError(f"context[{index}] 必须是字典。")
    for required in ("source", "kind", "data"):
        if required not in item:
            raise ValidationError(f"context[{index}] 缺少必填字段 {required}。")
    source = item["source"]
    if not isinstance(source, str) or (source not in CONTEXT_SOURCES and not re.fullmatch(r"team_member:[a-f0-9]{32}", source)):
        raise ValidationError(f"context[{index}].source 无效：{source!r}。")
    kind = item["kind"]
    if not isinstance(kind, str) or not _IDENT.fullmatch(kind):
        raise ValidationError(f"context[{index}].kind 无效：{kind!r}。")
    # Context data may quote code or logs discussing auth headers; still forbid
    # credential keys and embedded private profiles anywhere in structured data.
    _check_json_and_secrets(
        item,
        path=f"$.context[{index}]",
        check_string_values=False,
    )
    clean = copy.deepcopy(item)
    return clean


def validate_context(context: Any) -> list[dict[str, Any]]:
    if context is None:
        return []
    if not isinstance(context, (list, tuple)):
        raise ValidationError("context 必须是包含 source、kind、data 的数组。")
    return [validate_context_item(item, i) for i, item in enumerate(context)]


def validate_capabilities(capabilities: Any) -> dict[str, Any]:
    if capabilities is None:
        return {}
    if not isinstance(capabilities, dict):
        raise ValidationError("capabilities 必须是字典。")
    _check_json_and_secrets(capabilities, path="$.capabilities", check_string_values=True)
    clean = copy.deepcopy(capabilities)
    for field in CAPABILITY_BOOL_FIELDS:
        if field in clean and not isinstance(clean[field], bool):
            raise ValidationError(f"capabilities.{field} 必须是布尔值。")
    if "protocol_version" in clean:
        _validate_version(clean["protocol_version"])
    return clean


def negotiate_capabilities(
    capabilities: dict[str, Any],
    *,
    required: tuple[str, ...] | list[str] = (),
) -> dict[str, Any]:
    """Inspect declared capabilities and return explicit degradation reasons."""
    caps = validate_capabilities(capabilities)
    known = set(CAPABILITY_BOOL_FIELDS) | {"protocol_version", "degraded_reasons", "degradations"}
    unknown = sorted(k for k in caps if k not in known)
    degraded: dict[str, str] = {}
    if isinstance(caps.get("degraded_reasons"), dict):
        for k, v in caps["degraded_reasons"].items():
            if isinstance(k, str) and isinstance(v, str) and v.strip():
                degraded[k] = v.strip()
    supported: dict[str, bool] = {}
    for name in required:
        if name not in CAPABILITY_BOOL_FIELDS:
            supported[name] = False
            degraded[name] = f"未知能力字段 {name}，已按不支持降级处理。"
            continue
        ok = bool(caps.get(name, False))
        supported[name] = ok
        if not ok and name not in degraded:
            degraded[name] = _DEGRADATION_MESSAGES.get(name, f"当前通道不支持 {name} 能力。")
    for name in unknown:
        degraded.setdefault(name, f"未识别的能力声明 {name}，已忽略。")
    return {
        "supported": supported,
        "degraded": degraded,
        "unknown": unknown,
        "all_supported": all(supported.values()) if required else not degraded,
    }


def build_request(
    *,
    user: dict[str, Any],
    runtime: dict[str, Any],
    context: list[dict[str, Any]] | tuple[dict[str, Any], ...] = (),
    capabilities: dict[str, Any] | None = None,
    version: int = VERSION,
) -> dict[str, Any]:
    """Build a validated version=1 execution request."""
    ver = _validate_version(version)
    return {
        "version": ver,
        "user": validate_user(user),
        "runtime": validate_runtime(runtime),
        "context": validate_context(context),
        "capabilities": validate_capabilities(capabilities),
    }


def is_versioned_request(payload: Any) -> bool:
    return (
        isinstance(payload, dict)
        and "version" in payload
        and "user" in payload
        and "runtime" in payload
    )


def is_legacy_request(request: Any) -> bool:
    return isinstance(request, dict) and bool(
        isinstance(request.get("runtime"), dict) and request["runtime"].get("legacy") is True
    )


def strip_ephemeral(request: dict[str, Any]) -> dict[str, Any]:
    """Return a persistence-safe copy with ephemeral endpoints and runtime secrets stripped."""
    clean = decode_request(request, allow_legacy=False)
    runtime = clean["runtime"]
    for key in list(runtime):
        value = runtime[key]
        if key in ("mcp_socket", "control_socket", "ephemeral_endpoint", "helper_command"):
            del runtime[key]
        elif isinstance(value, str) and has_ephemeral_endpoint(value):
            del runtime[key]
    return clean


def from_legacy_record(
    record: Any,
    *,
    options: dict[str, Any] | None = None,
    capabilities: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Read an unversioned legacy user_frame or localrun request without prefix guessing."""
    if not isinstance(record, dict):
        raise ValidationError("旧记录格式无效，必须是字典。")
    if "version" in record:
        return decode_request(record, allow_legacy=False)

    if isinstance(record.get("message"), dict) and "options" in record:
        frame = record["message"]
        raw_options = record.get("options") if options is None else options
    else:
        frame = record
        raw_options = options or {}

    if not isinstance(raw_options, dict):
        raise ValidationError("旧记录中的 options 格式无效。")
    inner = frame.get("message") if isinstance(frame, dict) else None
    content = inner.get("content") if isinstance(inner, dict) else None
    if (
        not isinstance(frame, dict)
        or frame.get("type") != "user"
        or not isinstance(inner, dict)
        or inner.get("role") != "user"
        or not isinstance(content, list)
    ):
        raise ValidationError("无法识别的旧执行记录格式。")

    texts: list[str] = []
    attachments: list[dict[str, Any]] = []
    for index, part in enumerate(content):
        if not isinstance(part, dict):
            raise ValidationError(f"旧记录第 {index + 1} 段内容无效。")
        ptype = part.get("type")
        if ptype == "text":
            text = part.get("text")
            if not isinstance(text, str) or _TEXT_BAD.search(text):
                raise ValidationError("旧记录包含无效文本内容。")
            texts.append(text)
        elif ptype == "image":
            source = part.get("source") if isinstance(part.get("source"), dict) else {}
            media = source.get("media_type")
            raw_data = source.get("data")
            digest = (
                hashlib.sha256(raw_data.encode("ascii", "ignore")).hexdigest()
                if isinstance(raw_data, str) and raw_data
                else ""
            )
            att: dict[str, Any] = {
                "kind": "image",
                "name": f"legacy-image-{len(attachments) + 1}",
                "inline": True,
            }
            if isinstance(media, str) and media:
                att["media_type"] = media
            if digest:
                att["sha256"] = digest
            attachments.append(att)
        else:
            raise ValidationError(f"旧记录包含不支持的内容片段：{ptype!r}。")

    # Filter out any sensitive keys defensively if present in legacy options.
    safe_runtime: dict[str, Any] = {"legacy": True, "legacy_protocol": "stream-json-v0"}
    for key, value in raw_options.items():
        if not isinstance(key, str) or _norm_key(key) in _SECRET_KEY_TOKENS:
            continue
        if key == "codexAccess":
            safe_runtime["codex_access"] = value
        elif key == "codexFast":
            safe_runtime["codex_fast"] = value
        elif key == "codexAccount":
            safe_runtime["codex_account"] = value
        else:
            safe_runtime[key] = value

    # Preserve exact original text without guessing or stripping legacy prefixes.
    joined = "\n\n".join(texts)
    legacy_ctx = [
        {
            "source": "legacy",
            "kind": "legacy_frame",
            "data": {
                "protocol": "stream-json-v0",
                "text_parts": len(texts),
                "image_parts": len(attachments),
                "prefix_stripped": False,
            },
        }
    ]
    return build_request(
        user={"text": joined, "attachments": attachments},
        runtime=safe_runtime,
        context=legacy_ctx,
        capabilities=capabilities or {},
    )


def encode_request(request: dict[str, Any]) -> str:
    """Validate and serialize a version=1 execution request to compact JSON."""
    validated = decode_request(request, allow_legacy=False)
    return json.dumps(validated, ensure_ascii=False, allow_nan=False, separators=(",", ":"))


def decode_request(raw: str | bytes | dict[str, Any], *, allow_legacy: bool = False) -> dict[str, Any]:
    """Decode and validate a version=1 execution request (optionally reading legacy records)."""
    if isinstance(raw, (str, bytes, bytearray)):
        try:
            data = json.loads(raw)
        except (ValueError, UnicodeDecodeError, RecursionError) as exc:
            raise ValidationError("执行请求不是合法的 JSON。") from exc
    elif isinstance(raw, dict):
        data = raw
    else:
        raise ValidationError("执行请求必须是 JSON 字符串或字典。")

    if not isinstance(data, dict):
        raise ValidationError("执行请求顶层必须是 JSON 对象。")

    if "version" not in data:
        if allow_legacy:
            return from_legacy_record(data)
        raise ValidationError("执行请求缺少 version 字段。")

    version = _validate_version(data.get("version"))
    allowed_top = {"version", "user", "runtime", "context", "capabilities"}
    extra = set(data) - allowed_top
    if extra:
        for key in sorted(extra):
            if _norm_key(key) in _SECRET_KEY_TOKENS:
                raise SecretLeakError(f"$.{key}")
        raise ValidationError(f"执行请求包含未定义字段：{', '.join(sorted(extra))}。")
    for required in ("user", "runtime"):
        if required not in data:
            raise ValidationError(f"执行请求缺少必填字段 {required}。")

    return build_request(
        user=data["user"],
        runtime=data["runtime"],
        context=data.get("context", []),
        capabilities=data.get("capabilities", {}),
        version=version,
    )


def extract_request(
    message: dict[str, Any],
    options: dict[str, Any] | None = None,
    *,
    allow_legacy: bool = True,
) -> dict[str, Any]:
    """Read either a version=1 request or a legacy dispatch (message, options) pair."""
    if is_versioned_request(message):
        return decode_request(message, allow_legacy=False)
    if allow_legacy:
        return from_legacy_record(message, options=options)
    raise ValidationError("仅接受 version=1 的执行请求。")


def prepare_dispatch(
    jid: str,
    sid: str,
    base: Path | str,
    request: dict[str, Any],
    *,
    options: dict[str, Any] | None = None,
    profile: dict[str, Any] | None = None,
) -> tuple[tuple[str, str, Path, dict[str, Any], dict[str, Any]], dict[str, Any]]:
    """Preserve dispatch(jid, sid, base, message, options, *, profile=None) contract.

    Returns (positional_args, private_kwargs). Private profile stays strictly in
    private_kwargs and is never serialized into message or options.
    """
    if not isinstance(jid, str) or not _HEX32.fullmatch(jid):
        raise ValidationError("任务编号 jid 格式无效。")
    if not isinstance(sid, str) or not _HEX32.fullmatch(sid):
        raise ValidationError("会话编号 sid 格式无效。")
    validated = decode_request(request, allow_legacy=False)
    merged_options = copy.deepcopy(options) if options is not None else {}
    if not isinstance(merged_options, dict):
        raise ValidationError("dispatch options 必须是字典。")
    _check_json_and_secrets(merged_options, path="$.options", check_string_values=True)
    # Populate core dispatch options from runtime if absent, without copying secrets.
    rt = validated["runtime"]
    for src, dst in (
        ("provider", "provider"),
        ("model", "model"),
        ("effort", "effort"),
        ("mode", "mode"),
        ("resume", "resume"),
        ("native", "native"),
        ("steer", "steer"),
        ("codex_access", "codexAccess"),
        ("codex_fast", "codexFast"),
        ("codex_account", "codexAccount"),
        ("consult", "consult"),
    ):
        if src in rt and dst not in merged_options:
            merged_options[dst] = copy.deepcopy(rt[src])
    private_kwargs: dict[str, Any] = {}
    if profile is not None:
        if not isinstance(profile, dict):
            raise ValidationError("私密 profile 必须是字典。")
        private_kwargs["profile"] = profile
    return (jid, sid, Path(base), validated, merged_options), private_kwargs


def call_dispatch(
    runner: Any,
    jid: str,
    sid: str,
    base: Path | str,
    request: dict[str, Any],
    *,
    options: dict[str, Any] | None = None,
    profile: dict[str, Any] | None = None,
) -> Any:
    """Invoke runner.dispatch preserving positional args and private profile kwarg."""
    positional, private_kwargs = prepare_dispatch(
        jid, sid, base, request, options=options, profile=profile
    )
    return runner.dispatch(*positional, **private_kwargs)


def normalize_action(action: Any) -> str:
    if not isinstance(action, str) or not action.strip() or _CTRL.search(action):
        raise ValidationError("动作名称无效。")
    cleaned = _ACTION_PREFIX.sub("", action.strip())
    if cleaned not in ACTIONS:
        raise ValidationError(f"不支持的控制动作：{action}。")
    return cleaned


def validate_binding(binding: Any) -> dict[str, Any]:
    """Validate engine-owned identity binding."""
    if not isinstance(binding, dict):
        raise ValidationError("binding 必须是字典。")
    _check_json_and_secrets(binding, path="$.binding", check_string_values=True)
    allowed = set(BINDING_REQUIRED_FIELDS) | set(BINDING_OPTIONAL_FIELDS)
    extra = set(binding) - allowed
    if extra:
        raise ValidationError(f"binding 包含未定义字段：{', '.join(sorted(extra))}。")
    clean: dict[str, Any] = {}
    for field in BINDING_REQUIRED_FIELDS:
        if field not in binding:
            raise ValidationError(f"binding 缺少必填字段 {field}。")
        clean[field] = _validate_single_line(binding[field], f"binding.{field}", limit=128)
    if clean["role"] not in ROLES:
        raise ValidationError(f"binding.role 无效：{clean['role']!r}。")
    for field in BINDING_OPTIONAL_FIELDS:
        if field in binding and binding[field] not in (None, ""):
            val = _validate_single_line(binding[field], f"binding.{field}", limit=128)
            if field == "mode" and val not in MODES:
                raise ValidationError(f"binding.mode 无效：{val!r}。")
            clean[field] = val
    return clean


def allowed_actions(
    role: str,
    *,
    mode: str | None = None,
    capabilities: dict[str, Any] | None = None,
) -> tuple[str, ...]:
    if role not in ROLES:
        raise ValidationError(f"未知角色：{role!r}。")
    caps = validate_capabilities(capabilities)
    if caps.get("internal_tools") is False:
        return ()
    actions = list(ROLE_PERMISSIONS[role])
    if caps.get("structured_tasks") is False:
        actions = [a for a in actions if a != "submit_plan"]
    if mode == "ask" and "submit_plan" in actions:
        # Read-only plans are allowed in ask mode, keep submit_plan and validate tasks.
        pass
    return tuple(actions)


def check_permission(
    action: str,
    binding: dict[str, Any],
    *,
    args: dict[str, Any] | None = None,
    capabilities: dict[str, Any] | None = None,
) -> None:
    act = normalize_action(action)
    role = binding["role"]
    mode = binding.get("mode")
    permitted = allowed_actions(role, mode=mode, capabilities=capabilities)
    if act not in permitted:
        raise PermissionDeniedError(
            f"当前角色 {role} 无权调用动作 {act}。",
            details={"role": role, "action": act},
        )
    if mode == "ask" and act == "propose_team" and isinstance(args, dict) and args.get("docs"):
        raise PermissionDeniedError(
            "问答模式下不能提议文档任务池协作。",
            details={"mode": mode, "action": act},
        )


def _validate_ask_user_args(args: dict[str, Any]) -> dict[str, Any]:
    extra = set(args) - {"questions", "timing"}
    if extra:
        raise ValidationError(f"ask_user 包含未定义参数：{', '.join(sorted(extra))}。")
    rows = args.get("questions")
    if not isinstance(rows, list) or not (1 <= len(rows) <= 20):
        raise ValidationError("ask_user.questions 必须是包含 1 至 20 题的数组。")
    seen_ids: set[str] = set()
    normalized: list[dict[str, Any]] = []
    for idx, item in enumerate(rows):
        if not isinstance(item, dict):
            raise ValidationError(f"第 {idx + 1} 道题格式无效。")
        item_extra = set(item) - {"id", "question", "options", "allow_free_text", "free_text"}
        if item_extra:
            raise ValidationError(f"第 {idx + 1} 道题包含未定义字段：{', '.join(sorted(item_extra))}。")
        qid = _validate_single_line(item.get("id"), f"第 {idx + 1} 题 id", limit=128)
        if qid in seen_ids:
            raise ValidationError(f"存在重复的问题 id：{qid}。")
        seen_ids.add(qid)
        qtext = _validate_single_line(item.get("question"), f"第 {idx + 1} 题 question", limit=1000)
        if qtext in ("...", "…"):
            raise ValidationError(f"第 {idx + 1} 题内容不能为占位符。")
        raw_options = item.get("options", [])
        if not isinstance(raw_options, list) or len(raw_options) > 20:
            raise ValidationError(f"第 {idx + 1} 题 options 必须是最多 20 项的数组。")
        options = list(
            dict.fromkeys(
                _validate_single_line(opt, f"第 {idx + 1} 题选项", limit=200)
                for opt in raw_options
            )
        )
        free_raw = item.get("allow_free_text", item.get("free_text", True))
        if not isinstance(free_raw, bool):
            raise ValidationError(f"第 {idx + 1} 题 allow_free_text 必须是布尔值。")
        if not options and not free_raw:
            raise ValidationError(f"第 {idx + 1} 题未提供选项时必须允许自由输入。")
        normalized.append(
            {
                "id": qid,
                "question": qtext,
                "options": options,
                "allow_free_text": free_raw,
            }
        )
    result: dict[str, Any] = {"questions": normalized}
    if "timing" in args and args["timing"] is not None:
        if args["timing"] not in TIMINGS:
            raise ValidationError(f"无效的响应时机：{args['timing']!r}。")
        result["timing"] = args["timing"]
    return result


def _validate_propose_team_args(args: dict[str, Any]) -> dict[str, Any]:
    extra = set(args) - {"task", "host", "members", "docs"}
    if extra:
        raise ValidationError(f"propose_team 包含未定义参数：{', '.join(sorted(extra))}。")
    task = _validate_text(args.get("task"), "共同目标 task", limit=2000)
    host = _validate_text(args.get("host", ""), "主持人职责 host", limit=2000, allow_empty=True)
    has_members = "members" in args and args["members"] is not None
    has_docs = "docs" in args and args["docs"] is not None
    if has_members and has_docs:
        raise ValidationError("propose_team 的 members 与 docs 互斥，不能同时提供。")
    if not has_members and not has_docs:
        raise ValidationError("propose_team 必须提供 members 或 docs 之一。")
    if has_docs:
        raw_docs = args["docs"]
        if not isinstance(raw_docs, list) or not (1 <= len(raw_docs) <= 6):
            raise ValidationError("propose_team.docs 必须是包含 1 至 6 个相对路径的数组。")
        docs = list(dict.fromkeys(_validate_rel_path(p, "文档路径") for p in raw_docs))
        if any(p.endswith("的相对路径") for p in docs):
            raise ValidationError("propose_team.docs 不能使用示例占位路径。")
        return {"task": task, "host": host, "docs": docs}

    raw_members = args["members"]
    if not isinstance(raw_members, list) or not (1 <= len(raw_members) <= 20):
        raise ValidationError("propose_team.members 必须是包含 1 至 20 项的数组。")
    members: list[dict[str, Any]] = []
    seen_member_ids: set[str] = set()
    for idx, row in enumerate(raw_members):
        if not isinstance(row, dict):
            raise ValidationError(f"第 {idx + 1} 位成员格式无效。")
        row_extra = set(row) - {"id", "agent", "provider", "assignment", "scopes", "after", "read_only"}
        if row_extra:
            raise ValidationError(f"第 {idx + 1} 位成员包含未定义字段：{', '.join(sorted(row_extra))}。")
        member_id = None
        if "id" in row and row["id"] not in (None, ""):
            member_id = _validate_single_line(row["id"], f"第 {idx + 1} 位成员 id", limit=128)
            if member_id in seen_member_ids:
                raise ValidationError(f"存在重复的成员 id：{member_id}。")
            seen_member_ids.add(member_id)
        agent = _validate_single_line(
            row.get("agent") if row.get("agent") is not None else row.get("provider"),
            f"第 {idx + 1} 位成员 agent",
            limit=80,
        )
        assignment = _validate_text(row.get("assignment"), f"第 {idx + 1} 位成员分工", limit=2000)
        if assignment in ("...", "…", "目标、范围和交回内容"):
            raise ValidationError(f"第 {idx + 1} 位成员分工不能为占位符。")
        raw_scopes = row.get("scopes", [])
        if not isinstance(raw_scopes, list):
            raise ValidationError(f"第 {idx + 1} 位成员 scopes 必须是数组。")
        scopes = list(dict.fromkeys(_validate_rel_path(s, "成员 scopes") for s in raw_scopes))
        raw_after = row.get("after", [])
        if not isinstance(raw_after, list):
            raise ValidationError(f"第 {idx + 1} 位成员 after 必须是数组。")
        after: list[int | str] = []
        for dep in raw_after:
            if isinstance(dep, bool) or not isinstance(dep, (int, str)):
                raise ValidationError(f"第 {idx + 1} 位成员 after 包含无效依赖。")
            if isinstance(dep, int) and (dep < 1 or dep > len(raw_members) or dep == idx + 1):
                raise ValidationError(f"第 {idx + 1} 位成员 after 索引无效：{dep}。")
            if isinstance(dep, str):
                dep = _validate_single_line(dep, "成员依赖", limit=128)
                if member_id and dep == member_id:
                    raise ValidationError(f"成员 {member_id} 不能依赖自身。")
            if dep not in after:
                after.append(dep)
        read_only = row.get("read_only", False)
        if not isinstance(read_only, bool):
            raise ValidationError(f"第 {idx + 1} 位成员 read_only 必须是布尔值。")
        entry: dict[str, Any] = {
            "agent": agent,
            "assignment": assignment,
            "scopes": scopes,
            "after": after,
            "read_only": read_only,
        }
        if member_id is not None:
            entry["id"] = member_id
        members.append(entry)
    # Detect cycles among both positional (1-based) and explicit string ID references.
    id_to_node = {
        member["id"]: str(i) for i, member in enumerate(members, 1) if "id" in member
    }
    dep_graph: dict[str, list[str]] = {}
    for i, member in enumerate(members, 1):
        node = str(i)
        refs: list[str] = []
        for dep in member["after"]:
            if isinstance(dep, int):
                refs.append(str(dep))
            elif dep in id_to_node:
                refs.append(id_to_node[dep])
            elif seen_member_ids:
                raise ValidationError(f"第 {i} 位成员引用了未知依赖：{dep}。")
        dep_graph[node] = refs
    _check_dependency_cycles(dep_graph)
    return {"task": task, "host": host, "members": members}


def _check_dependency_cycles(graph: dict[str, list[str]]) -> None:
    state: dict[str, int] = {}  # 0=unvisited, 1=visiting, 2=done

    def dfs(node: str, stack: list[str]) -> None:
        state[node] = 1
        for dep in graph[node]:
            st = state.get(dep, 0)
            if st == 1:
                cycle = stack[stack.index(dep) :] + [dep]
                raise ValidationError(
                    f"任务依赖存在循环：{' -> '.join(cycle)}。",
                    details={"cycle": cycle},
                )
            if st == 0:
                dfs(dep, stack + [dep])
        state[node] = 2

    for node in graph:
        if state.get(node, 0) == 0:
            dfs(node, [node])


def _validate_submit_plan_args(args: dict[str, Any]) -> dict[str, Any]:
    extra = set(args) - {"kind", "tasks", "host"}
    if extra:
        raise ValidationError(f"submit_plan 包含未定义参数：{', '.join(sorted(extra))}。")
    kind = args.get("kind")
    if kind not in ("fixed", "pool"):
        raise ValidationError("submit_plan.kind 必须是 'fixed' 或 'pool'。")
    host = _validate_text(args.get("host", ""), "主持人职责 host", limit=2000, allow_empty=True)
    raw_tasks = args.get("tasks")
    if not isinstance(raw_tasks, list) or not (1 <= len(raw_tasks) <= 40):
        raise ValidationError("submit_plan.tasks 必须是包含 1 至 40 项任务的数组。")
    tasks: list[dict[str, Any]] = []
    seen_ids: set[str] = set()
    for idx, row in enumerate(raw_tasks):
        if not isinstance(row, dict):
            raise ValidationError(f"第 {idx + 1} 项任务格式无效。")
        row_extra = set(row) - {"id", "assignment", "scopes", "after", "read_only", "agent"}
        if row_extra:
            raise ValidationError(f"第 {idx + 1} 项任务包含未定义字段：{', '.join(sorted(row_extra))}。")
        tid = _validate_single_line(row.get("id"), f"第 {idx + 1} 项任务 id", limit=128)
        if tid in seen_ids:
            raise ValidationError(f"存在重复的任务 id：{tid}。")
        seen_ids.add(tid)
        assignment = _validate_text(row.get("assignment"), f"任务 {tid} 的 assignment", limit=4000)
        raw_scopes = row.get("scopes", [])
        if not isinstance(raw_scopes, list):
            raise ValidationError(f"任务 {tid} 的 scopes 必须是数组。")
        scopes = list(dict.fromkeys(_validate_rel_path(s, f"任务 {tid} 的 scopes") for s in raw_scopes))
        raw_after = row.get("after", [])
        if not isinstance(raw_after, list):
            raise ValidationError(f"任务 {tid} 的 after 必须是数组。")
        after = list(dict.fromkeys(_validate_single_line(d, f"任务 {tid} 的依赖", limit=128) for d in raw_after))
        read_only = row.get("read_only", False)
        if not isinstance(read_only, bool):
            raise ValidationError(f"任务 {tid} 的 read_only 必须是布尔值。")
        raw_agent = row.get("agent", "")
        if kind == "fixed":
            agent = _validate_single_line(raw_agent, f"固定席位任务 {tid} 的 agent", limit=80)
        else:
            agent = _validate_single_line(raw_agent or "", f"任务 {tid} 的 agent", limit=80, allow_empty=True)
        entry: dict[str, Any] = {
            "id": tid,
            "assignment": assignment,
            "scopes": scopes,
            "after": after,
            "read_only": read_only,
        }
        if agent or kind == "fixed":
            entry["agent"] = agent
        tasks.append(entry)

    graph: dict[str, list[str]] = {}
    for task in tasks:
        tid = task["id"]
        for dep in task["after"]:
            if dep == tid:
                raise ValidationError(f"任务 {tid} 不能依赖自身。")
            if dep not in seen_ids:
                raise ValidationError(f"任务 {tid} 引用了未知依赖：{dep}。")
        graph[tid] = list(task["after"])
    _check_dependency_cycles(graph)
    return {"kind": kind, "tasks": tasks, "host": host}


def _validate_send_message_args(args: dict[str, Any], binding: dict[str, Any] | None) -> dict[str, Any]:
    extra = set(args) - {"to", "text"}
    if extra:
        raise ValidationError(f"send_message 包含未定义参数：{', '.join(sorted(extra))}。")
    recipient = _validate_single_line(args.get("to"), "收件人 to", limit=128)
    if binding and binding.get("member_id") and recipient == binding["member_id"]:
        raise ValidationError("不能向自己发送协作消息。")
    text = _validate_text(args.get("text"), "消息正文 text", limit=20000)
    return {"to": recipient, "text": text}


def _validate_get_workspace_args(args: dict[str, Any]) -> dict[str, Any]:
    extra = set(args) - {"path", "include_files", "include_branch", "max_entries"}
    if extra:
        raise ValidationError(f"get_workspace 包含未定义参数：{', '.join(sorted(extra))}。")
    out: dict[str, Any] = {}
    if "path" in args and args["path"] not in (None, ""):
        out["path"] = _validate_rel_path(args["path"], "工作区路径")
    for flag in ("include_files", "include_branch"):
        if flag in args and args[flag] is not None:
            if not isinstance(args[flag], bool):
                raise ValidationError(f"get_workspace.{flag} 必须是布尔值。")
            out[flag] = args[flag]
    if "max_entries" in args and args["max_entries"] is not None:
        val = args["max_entries"]
        if isinstance(val, bool) or not isinstance(val, int) or not (1 <= val <= 5000):
            raise ValidationError("get_workspace.max_entries 必须是 1 至 5000 的整数。")
        out["max_entries"] = val
    return out


def _validate_get_context_args(args: dict[str, Any]) -> dict[str, Any]:
    extra = set(args) - {"sources", "kinds", "ids", "query", "limit"}
    if extra:
        raise ValidationError(f"get_context 包含未定义参数：{', '.join(sorted(extra))}。")
    out: dict[str, Any] = {}
    if "sources" in args and args["sources"] is not None:
        raw = args["sources"]
        if not isinstance(raw, list) or not all(isinstance(s, str) and s in CONTEXT_SOURCES for s in raw):
            raise ValidationError("get_context.sources 包含未知来源。")
        out["sources"] = list(dict.fromkeys(raw))
    if "kinds" in args and args["kinds"] is not None:
        raw = args["kinds"]
        if not isinstance(raw, list) or not all(isinstance(s, str) and _IDENT.fullmatch(s) for s in raw):
            raise ValidationError("get_context.kinds 包含无效类别。")
        out["kinds"] = list(dict.fromkeys(raw))
    if "ids" in args and args["ids"] is not None:
        raw = args["ids"]
        if not isinstance(raw, list):
            raise ValidationError("get_context.ids 必须是数组。")
        out["ids"] = list(dict.fromkeys(_validate_single_line(v, "资料 id", limit=128) for v in raw))
    if "query" in args and args["query"] is not None:
        out["query"] = _validate_single_line(args["query"], "查询词 query", limit=500, allow_empty=True)
    if "limit" in args and args["limit"] is not None:
        val = args["limit"]
        if isinstance(val, bool) or not isinstance(val, int) or not (1 <= val <= 100):
            raise ValidationError("get_context.limit 必须是 1 至 100 的整数。")
        out["limit"] = val
    return out


def _validate_get_workflow_args(args: dict[str, Any]) -> dict[str, Any]:
    extra = set(args) - {"name", "kind", "stage", "topics"}
    if extra:
        raise ValidationError(f"get_workflow 包含未定义参数：{', '.join(sorted(extra))}。")
    out: dict[str, Any] = {}
    for key in ("name", "kind", "stage"):
        if key in args and args[key] not in (None, ""):
            out[key] = _validate_single_line(args[key], f"get_workflow.{key}", limit=128)
    if "topics" in args and args["topics"] is not None:
        raw = args["topics"]
        if not isinstance(raw, list):
            raise ValidationError("get_workflow.topics 必须是数组。")
        out["topics"] = list(dict.fromkeys(_validate_single_line(v, "工作流主题", limit=128) for v in raw))
    return out


def _validate_task_status_args(args: dict[str, Any]) -> dict[str, Any]:
    extra = set(args) - {"task_id", "member_id", "include_files", "include_history"}
    if extra:
        raise ValidationError(f"task_status 包含未定义参数：{', '.join(sorted(extra))}。")
    out: dict[str, Any] = {}
    for key in ("task_id", "member_id"):
        if key in args and args[key] not in (None, ""):
            out[key] = _validate_single_line(args[key], f"task_status.{key}", limit=128)
    for key in ("include_files", "include_history"):
        if key in args and args[key] is not None:
            if not isinstance(args[key], bool):
                raise ValidationError(f"task_status.{key} 必须是布尔值。")
            out[key] = args[key]
    return out


def validate_action_args(
    action: Any,
    args: Any,
    *,
    binding: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Validate and normalize business arguments for any supported action."""
    act = normalize_action(action)
    if not isinstance(args, dict):
        raise ValidationError(f"动作 {act} 的参数必须是 JSON 对象。")
    _check_json_and_secrets(args, path=f"$.args({act})", check_string_values=True)
    if act == "ask_user":
        return _validate_ask_user_args(args)
    if act == "propose_team":
        return _validate_propose_team_args(args)
    if act == "submit_plan":
        return _validate_submit_plan_args(args)
    if act == "send_message":
        return _validate_send_message_args(args, binding)
    if act == "get_workspace":
        return _validate_get_workspace_args(args)
    if act == "get_context":
        return _validate_get_context_args(args)
    if act == "get_workflow":
        return _validate_get_workflow_args(args)
    if act == "task_status":
        return _validate_task_status_args(args)
    raise ValidationError(f"不支持的控制动作：{act}。")


def build_control_request(
    *,
    action: str,
    args: dict[str, Any],
    binding: dict[str, Any],
    version: int = VERSION,
    timing: str | None = None,
    timeout_sec: int | float | None = None,
) -> dict[str, Any]:
    """Build a cross-process control event envelope."""
    ver = _validate_version(version)
    clean_binding = validate_binding(binding)
    act = normalize_action(action)
    clean_args = validate_action_args(act, args, binding=clean_binding)
    envelope: dict[str, Any] = {
        "version": ver,
        "kind": "control_request",
        "action": act,
        "args": clean_args,
        "binding": clean_binding,
    }
    if timing is not None:
        if timing not in TIMINGS:
            raise ValidationError(f"无效的响应时机：{timing!r}。")
        envelope["timing"] = timing
    if timeout_sec is not None:
        if (
            isinstance(timeout_sec, bool)
            or not isinstance(timeout_sec, (int, float))
            or not math.isfinite(timeout_sec)
            or timeout_sec <= 0
        ):
            raise ValidationError("timeout_sec 必须是正数。")
        envelope["timeout_sec"] = timeout_sec
    return envelope


def encode_control_request(request: dict[str, Any]) -> str:
    validated = decode_control_request(request)
    return json.dumps(validated, ensure_ascii=False, allow_nan=False, separators=(",", ":"))


def decode_control_request(raw: str | bytes | dict[str, Any]) -> dict[str, Any]:
    if isinstance(raw, (str, bytes, bytearray)):
        try:
            data = json.loads(raw)
        except (ValueError, UnicodeDecodeError, RecursionError) as exc:
            raise ValidationError("控制请求不是合法的 JSON。") from exc
    elif isinstance(raw, dict):
        data = raw
    else:
        raise ValidationError("控制请求必须是 JSON 字符串或字典。")
    if not isinstance(data, dict):
        raise ValidationError("控制请求顶层必须是 JSON 对象。")
    if "version" not in data:
        raise ValidationError("控制请求缺少 version 字段。")
    version = _validate_version(data.get("version"))
    if data.get("kind", "control_request") != "control_request":
        raise ValidationError("控制请求 kind 字段无效。")
    extra = set(data) - {"version", "kind", "action", "args", "binding", "timing", "timeout_sec"}
    if extra:
        for key in sorted(extra):
            if _norm_key(key) in _SECRET_KEY_TOKENS:
                raise SecretLeakError(f"$.{key}")
        raise ValidationError(f"控制请求包含未定义字段：{', '.join(sorted(extra))}。")
    for required in ("action", "args", "binding"):
        if required not in data:
            raise ValidationError(f"控制请求缺少必填字段 {required}。")
    return build_control_request(
        action=data["action"],
        args=data["args"],
        binding=data["binding"],
        version=version,
        timing=data.get("timing"),
        timeout_sec=data.get("timeout_sec"),
    )


def _normalize_error(error: Any) -> dict[str, Any] | None:
    if error is None:
        return None
    if isinstance(error, OrchestrationError):
        return error.to_error()
    if isinstance(error, Exception):
        return {
            "code": "internal_error",
            "message": redact_diagnostic(str(error) or type(error).__name__),
            "retryable": False,
        }
    if isinstance(error, str):
        return {
            "code": "error",
            "message": redact_diagnostic(error),
            "retryable": False,
        }
    if isinstance(error, dict):
        _check_json_and_secrets(error, path="$.error", check_string_values=False)
        code = error.get("code", "error")
        if not isinstance(code, str) or not code.strip() or _CTRL.search(code):
            raise ValidationError("error.code 必须是非空字符串。")
        message = redact_diagnostic(error.get("message", ""))
        retryable = error.get("retryable", False)
        if not isinstance(retryable, bool):
            raise ValidationError("error.retryable 必须是布尔值。")
        out: dict[str, Any] = {
            "code": code.strip(),
            "message": message,
            "retryable": retryable,
        }
        if "details" in error and error["details"] is not None:
            if not isinstance(error["details"], dict):
                raise ValidationError("error.details 必须是字典。")
            out["details"] = copy.deepcopy(error["details"])
        return out
    raise ValidationError("error 字段格式无效。")


def build_receipt(
    *,
    status: str,
    call_id: str,
    result: Any = None,
    error: Any = None,
    version: int = VERSION,
    action: str | None = None,
    timing: str | None = None,
    original_status: str | None = None,
) -> dict[str, Any]:
    """Build a validated control receipt carrying status, call_id, result and error."""
    ver = _validate_version(version)
    if status not in RECEIPT_STATUSES:
        raise ValidationError(f"无效的回执状态：{status!r}。")
    cid = _validate_single_line(call_id, "call_id", limit=128)
    _check_json_and_secrets(result, path="$.result", check_string_values=True)
    norm_error = _normalize_error(error)
    if status == "ok" and norm_error is not None:
        raise ValidationError("status=ok 的回执不能包含 error。")
    if status == "error" and norm_error is None:
        norm_error = {"code": "error", "message": "控制动作执行失败。", "retryable": False}

    receipt: dict[str, Any] = {
        "version": ver,
        "status": status,
        "call_id": cid,
        "result": copy.deepcopy(result),
        "error": norm_error,
    }
    if action is not None:
        receipt["action"] = normalize_action(action)
    if timing is not None:
        if timing not in TIMINGS:
            raise ValidationError(f"无效的响应时机：{timing!r}。")
        receipt["timing"] = timing
    if original_status is not None:
        if original_status not in RECEIPT_STATUSES or original_status == "duplicate":
            raise ValidationError(f"无效的原始回执状态：{original_status!r}。")
        receipt["original_status"] = original_status
    return receipt


def encode_receipt(receipt: dict[str, Any]) -> str:
    validated = decode_receipt(receipt)
    return json.dumps(validated, ensure_ascii=False, allow_nan=False, separators=(",", ":"))


def decode_receipt(raw: str | bytes | dict[str, Any]) -> dict[str, Any]:
    if isinstance(raw, (str, bytes, bytearray)):
        try:
            data = json.loads(raw)
        except (ValueError, UnicodeDecodeError, RecursionError) as exc:
            raise ValidationError("回执不是合法的 JSON。") from exc
    elif isinstance(raw, dict):
        data = raw
    else:
        raise ValidationError("回执必须是 JSON 字符串或字典。")
    if not isinstance(data, dict):
        raise ValidationError("回执顶层必须是 JSON 对象。")
    if "version" not in data:
        raise ValidationError("回执缺少 version 字段。")
    version = _validate_version(data.get("version"))
    allowed = {"version", "status", "call_id", "result", "error", "action", "timing", "original_status"}
    extra = set(data) - allowed
    if extra:
        for key in sorted(extra):
            if _norm_key(key) in _SECRET_KEY_TOKENS:
                raise SecretLeakError(f"$.{key}")
        raise ValidationError(f"回执包含未定义字段：{', '.join(sorted(extra))}。")
    for required in ("status", "call_id", "result", "error"):
        if required not in data:
            raise ValidationError(f"回执缺少必填字段 {required}。")
    return build_receipt(
        status=data["status"],
        call_id=data["call_id"],
        result=data["result"],
        error=data["error"],
        version=version,
        action=data.get("action"),
        timing=data.get("timing"),
        original_status=data.get("original_status"),
    )


def idempotency_key(binding: dict[str, Any]) -> str:
    """Compute a deterministic idempotency key from engine-bound identity."""
    clean = validate_binding(binding)
    parts = [
        clean["project_id"],
        clean["session_id"],
        clean["task_id"],
        clean["attempt_id"],
        clean["call_id"],
    ]
    return hashlib.sha256(_canonical_json(parts).encode("utf-8")).hexdigest()


def args_fingerprint(action: str, args: dict[str, Any]) -> str:
    """Deterministic digest for (action, args) used to detect same-ID arg mismatches."""
    return hashlib.sha256(_canonical_json({"action": action, "args": args}).encode("utf-8")).hexdigest()


class ControlHub:
    """Unified control router with schema validation, permissions and idempotency."""

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._handlers: dict[str, Callable[[str, dict[str, Any], dict[str, Any]], Any]] = {}
        self._records: dict[str, dict[str, Any]] = {}
        self._in_flight: dict[str, tuple[str, threading.Event]] = {}
        self._cancelled_tasks: set[str] = set()
        self._cancelled_attempts: set[tuple[str, str]] = set()
        self._cancelled_calls: set[str] = set()
        self._active_attempts: dict[str, str] = {}
        self._active_connections: dict[tuple[str, str], str] = {}

    def register(
        self,
        action: str,
        handler: Callable[[str, dict[str, Any], dict[str, Any]], Any],
    ) -> None:
        act = normalize_action(action)
        if not callable(handler):
            raise ValidationError(f"动作 {act} 的处理函数不可调用。")
        with self._lock:
            self._handlers[act] = handler

    def unregister(self, action: str) -> None:
        act = normalize_action(action)
        with self._lock:
            self._handlers.pop(act, None)

    def has_handler(self, action: str) -> bool:
        act = normalize_action(action)
        with self._lock:
            return act in self._handlers

    def activate_attempt(
        self,
        task_id: str,
        attempt_id: str,
        *,
        connection_id: str | None = None,
    ) -> None:
        tid = _validate_single_line(task_id, "task_id", limit=128)
        aid = _validate_single_line(attempt_id, "attempt_id", limit=128)
        cid = (
            _validate_single_line(connection_id, "connection_id", limit=128)
            if connection_id is not None
            else None
        )
        with self._lock:
            self._active_attempts[tid] = aid
            if cid is not None:
                self._active_connections[(tid, aid)] = cid

    def cancel(
        self,
        *,
        task_id: str | None = None,
        attempt_id: str | None = None,
        call_id: str | None = None,
    ) -> None:
        with self._lock:
            if task_id and attempt_id:
                self._cancelled_attempts.add((task_id, attempt_id))
            elif task_id:
                self._cancelled_tasks.add(task_id)
            if call_id:
                self._cancelled_calls.add(call_id)

    def _is_cancelled(self, binding: dict[str, Any]) -> bool:
        tid, aid, cid = binding["task_id"], binding["attempt_id"], binding["call_id"]
        return (
            tid in self._cancelled_tasks
            or (tid, aid) in self._cancelled_attempts
            or cid in self._cancelled_calls
        )

    def _stale_error(self, binding: dict[str, Any]) -> OrchestrationError | None:
        tid, aid = binding["task_id"], binding["attempt_id"]
        active_attempt = self._active_attempts.get(tid)
        if active_attempt is not None and active_attempt != aid:
            return OrchestrationError(
                "当前尝试已过期，旧尝试请求不能修改新任务。",
                code="stale_attempt",
                details={"task_id": tid, "attempt_id": aid},
            )
        conn = binding.get("connection_id")
        active_conn = self._active_connections.get((tid, aid))
        if active_conn is not None and conn is not None and conn != active_conn:
            return OrchestrationError(
                "当前连接已失效，旧连接请求已忽略。",
                code="stale_connection",
                details={"task_id": tid, "attempt_id": aid, "connection_id": conn},
            )
        return None

    def resolve_waiting(
        self,
        binding: dict[str, Any],
        *,
        status: str = "ok",
        result: Any = None,
        error: Any = None,
    ) -> dict[str, Any]:
        """Transition a waiting receipt to a terminal state exactly once."""
        clean_binding = validate_binding(binding)
        key = idempotency_key(clean_binding)
        if status not in ("ok", "error", "cancelled"):
            raise ValidationError("等待回执只能转为 ok、error 或 cancelled 终态。")
        with self._lock:
            rec = self._records.get(key)
            if rec is None:
                raise ValidationError("找不到待完成的控制调用记录。")
            saved = rec["receipt"]
            if saved["status"] != "waiting":
                return build_receipt(
                    status="duplicate",
                    call_id=saved["call_id"],
                    result=saved["result"],
                    error=saved["error"],
                    action=saved.get("action"),
                    timing=saved.get("timing"),
                    original_status=saved["status"],
                )
            updated = build_receipt(
                status=status,
                call_id=saved["call_id"],
                result=result,
                error=error,
                action=saved.get("action"),
                timing=saved.get("timing"),
            )
            rec["receipt"] = updated
            return copy.deepcopy(updated)

    def handle(
        self,
        action: Any,
        args: Any,
        binding: Any,
        *,
        capabilities: dict[str, Any] | None = None,
        timing: str | None = None,
    ) -> dict[str, Any]:
        """Unified control entrypoint: validate, check idempotency/permissions, dispatch."""
        fallback_call_id = (
            binding.get("call_id").strip()
            if isinstance(binding, dict)
            and isinstance(binding.get("call_id"), str)
            and binding.get("call_id").strip()
            and not _CTRL.search(binding.get("call_id"))
            else "invalid-call-id"
        )
        try:
            clean_binding = validate_binding(binding)
        except OrchestrationError as exc:
            return build_receipt(status="error", call_id=fallback_call_id, error=exc)

        call_id = clean_binding["call_id"]
        key = idempotency_key(clean_binding)

        try:
            act = normalize_action(action)
        except OrchestrationError as exc:
            with self._lock:
                if key in self._records or key in self._in_flight:
                    return build_receipt(
                        status="error",
                        call_id=call_id,
                        error=IdempotencyConflictError(call_id),
                    )
            return build_receipt(status="error", call_id=call_id, error=exc)

        # Validate args before touching state, while still detecting same-ID arg mismatch
        # against any already-committed or in-flight record for this call_id.
        try:
            clean_args = validate_action_args(act, args, binding=clean_binding)
        except OrchestrationError as exc:
            with self._lock:
                if key in self._records or key in self._in_flight:
                    return build_receipt(
                        status="error",
                        call_id=call_id,
                        action=act,
                        error=IdempotencyConflictError(call_id),
                    )
            return build_receipt(status="error", call_id=call_id, action=act, error=exc)

        fp = args_fingerprint(act, clean_args)

        while True:
            wait_event: threading.Event | None = None
            with self._lock:
                existing = self._records.get(key)
                if existing is not None:
                    if existing["fingerprint"] != fp:
                        return build_receipt(
                            status="error",
                            call_id=call_id,
                            action=act,
                            error=IdempotencyConflictError(call_id),
                        )
                    saved = existing["receipt"]
                    return build_receipt(
                        status="duplicate",
                        call_id=saved["call_id"],
                        result=saved["result"],
                        error=saved["error"],
                        action=saved.get("action"),
                        timing=saved.get("timing"),
                        original_status=saved["status"],
                    )

                flying = self._in_flight.get(key)
                if flying is not None:
                    flying_fp, wait_event = flying
                    if flying_fp != fp:
                        return build_receipt(
                            status="error",
                            call_id=call_id,
                            action=act,
                            error=IdempotencyConflictError(call_id),
                        )
                else:
                    if self._is_cancelled(clean_binding):
                        receipt = build_receipt(
                            status="cancelled",
                            call_id=call_id,
                            action=act,
                            timing=timing,
                            error={
                                "code": "cancelled",
                                "message": "本轮已停止，操作已取消。",
                                "retryable": False,
                            },
                        )
                        self._records[key] = {"fingerprint": fp, "receipt": receipt}
                        return copy.deepcopy(receipt)

                    stale = self._stale_error(clean_binding)
                    if stale is not None:
                        return build_receipt(
                            status="error",
                            call_id=call_id,
                            action=act,
                            timing=timing,
                            error=stale,
                        )

                    try:
                        check_permission(
                            act, clean_binding, args=clean_args, capabilities=capabilities
                        )
                    except OrchestrationError as exc:
                        return build_receipt(
                            status="error",
                            call_id=call_id,
                            action=act,
                            timing=timing,
                            error=exc,
                        )

                    handler = self._handlers.get(act)
                    if handler is None:
                        return build_receipt(
                            status="error",
                            call_id=call_id,
                            action=act,
                            timing=timing,
                            error=OrchestrationError(
                                f"控制动作 {act} 尚未注册处理入口。",
                                code="unregistered_action",
                                details={"action": act},
                            ),
                        )
                    done_event = threading.Event()
                    self._in_flight[key] = (fp, done_event)
                    break
            if wait_event is not None:
                wait_event.wait()

        # Invoke handler outside the hub lock so blocking/waiting handlers do not stall polling.
        receipt: dict[str, Any] | None = None
        try:
            raw_out = handler(act, copy.deepcopy(clean_args), copy.deepcopy(clean_binding))
            receipt = self._coerce_receipt(raw_out, call_id=call_id, action=act, timing=timing)
        except OrchestrationError as exc:
            receipt = build_receipt(
                status="error",
                call_id=call_id,
                action=act,
                timing=timing,
                error=exc,
            )
        except Exception as exc:
            receipt = build_receipt(
                status="error",
                call_id=call_id,
                action=act,
                timing=timing,
                error=exc,
            )
        finally:
            with self._lock:
                if receipt is not None:
                    self._records.setdefault(key, {"fingerprint": fp, "receipt": receipt})
                entry = self._in_flight.pop(key, None)
                if entry is not None:
                    entry[1].set()

        return copy.deepcopy(self._records[key]["receipt"])

    @staticmethod
    def _coerce_receipt(
        raw_out: Any,
        *,
        call_id: str,
        action: str,
        timing: str | None,
    ) -> dict[str, Any]:
        if isinstance(raw_out, dict) and "status" in raw_out and raw_out["status"] in RECEIPT_STATUSES:
            return build_receipt(
                status=raw_out["status"],
                call_id=raw_out.get("call_id", call_id),
                result=raw_out.get("result"),
                error=raw_out.get("error"),
                action=raw_out.get("action", action),
                timing=raw_out.get("timing", timing),
                original_status=raw_out.get("original_status"),
            )
        return build_receipt(
            status="ok",
            call_id=call_id,
            result=raw_out,
            error=None,
            action=action,
            timing=timing,
        )

    def snapshot(self) -> dict[str, Any]:
        """Export persistence-safe idempotency state without credentials or endpoints."""
        with self._lock:
            return {
                "version": VERSION,
                "records": copy.deepcopy(self._records),
                "cancelled_tasks": sorted(self._cancelled_tasks),
                "cancelled_attempts": [list(pair) for pair in sorted(self._cancelled_attempts)],
                "cancelled_calls": sorted(self._cancelled_calls),
            }

    def restore(self, data: dict[str, Any]) -> None:
        """Restore persisted idempotency records after restart."""
        if not isinstance(data, dict):
            raise ValidationError("控制状态快照必须是字典。")
        _validate_version(data.get("version"))
        _check_json_and_secrets(data, path="$.snapshot", check_string_values=True)
        raw_records = data.get("records", {})
        if not isinstance(raw_records, dict):
            raise ValidationError("控制状态快照 records 必须是字典。")
        restored: dict[str, dict[str, Any]] = {}
        for key, entry in raw_records.items():
            if not isinstance(key, str) or not isinstance(entry, dict):
                raise ValidationError("控制状态快照包含无效记录。")
            fp = _validate_single_line(entry.get("fingerprint"), "记录指纹", limit=128)
            receipt = decode_receipt(entry.get("receipt"))
            restored[key] = {"fingerprint": fp, "receipt": receipt}
        with self._lock:
            self._records = restored
            self._cancelled_tasks = set(
                s for s in data.get("cancelled_tasks", []) if isinstance(s, str)
            )
            self._cancelled_attempts = {
                (pair[0], pair[1])
                for pair in data.get("cancelled_attempts", [])
                if isinstance(pair, (list, tuple))
                and len(pair) == 2
                and all(isinstance(s, str) for s in pair)
            }
            self._cancelled_calls = set(
                s for s in data.get("cancelled_calls", []) if isinstance(s, str)
            )


_DEFAULT_HUB = ControlHub()


def register_handler(
    action: str,
    handler: Callable[[str, dict[str, Any], dict[str, Any]], Any],
) -> None:
    _DEFAULT_HUB.register(action, handler)


def handle(
    action: Any,
    args: Any,
    binding: Any,
    *,
    capabilities: dict[str, Any] | None = None,
    timing: str | None = None,
    hub: ControlHub | None = None,
) -> dict[str, Any]:
    """Module-level control entrypoint following handle(action, args, binding)."""
    target = hub if hub is not None else _DEFAULT_HUB
    return target.handle(action, args, binding, capabilities=capabilities, timing=timing)


def measure_request(request: dict[str, Any]) -> dict[str, Any]:
    """Measure UTF-8 byte breakdown of a version=1 request for A5 baselines."""
    validated = decode_request(request, allow_legacy=False)
    user_text = validated["user"]["text"]
    raw_inst = validated["runtime"].get("instructions", "")
    if isinstance(raw_inst, list):
        inst_text = "\n\n".join(raw_inst)
    elif isinstance(raw_inst, str):
        inst_text = raw_inst
    else:
        inst_text = ""
    context_json = json.dumps(validated["context"], ensure_ascii=False, separators=(",", ":"))
    caps_json = json.dumps(validated["capabilities"], ensure_ascii=False, separators=(",", ":"))
    total_json = encode_request(validated)
    return {
        "version": validated["version"],
        "user_text_chars": len(user_text),
        "user_text_bytes": len(user_text.encode("utf-8")),
        "attachments_count": len(validated["user"]["attachments"]),
        "instructions_bytes": len(inst_text.encode("utf-8")),
        "context_count": len(validated["context"]),
        "context_bytes": len(context_json.encode("utf-8")),
        "capabilities_bytes": len(caps_json.encode("utf-8")),
        "total_json_bytes": len(total_json.encode("utf-8")),
    }
