"""Translate Codex app-server approvals and native user-input requests."""

from __future__ import annotations

import copy
import hashlib
import json
import re
import shlex


APPROVAL_METHODS = frozenset(
    {
        "item/commandExecution/requestApproval",
        "execCommandApproval",
        "item/fileChange/requestApproval",
        "applyPatchApproval",
        "item/permissions/requestApproval",
        "mcpServer/elicitation/request",
    }
)
QUESTION_METHOD = "item/tool/requestUserInput"
LEGACY_QUESTION_METHODS = frozenset(
    {
        "tool/requestUserInput",
        "requestUserInput",
    }
)

ERR_UNSUPPORTED = -32601
ERR_INVALID_PARAMS = -32602
ERR_CANCELLED = -32000

DEFAULT_CAPABILITIES = {
    "native_questions": True,
    "multi_question": True,
    "free_input": True,
    "structured_answers": True,
    "live_question_reply": True,
}
LEGACY_CAPABILITIES = {
    "native_questions": True,
    "multi_question": False,
    "free_input": False,
    "structured_answers": False,
    "live_question_reply": True,
}

_CAPABILITY_ALIASES = {
    "native_questions": ("native_questions", "nativeQuestions"),
    "multi_question": ("multi_question", "multiQuestion"),
    "free_input": ("free_input", "freeInput"),
    "structured_answers": ("structured_answers", "structuredAnswers"),
    "live_question_reply": ("live_question_reply", "liveQuestionReply"),
}
_BINDING_KEYS = (
    "project_id",
    "session_id",
    "task_id",
    "attempt_id",
    "call_id",
    "role",
)
_CTRL_SINGLE = re.compile(r"[\x00-\x1f\x7f\ud800-\udfff]")
_CTRL_MULTILINE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\ud800-\udfff]")

_DECISIONS = {
    "accept": ("accept", "允许一次"),
    "acceptForSession": ("session", "本次会话允许"),
    "decline": ("decline", "拒绝"),
    "cancel": ("cancel", "拒绝并停止"),
}
_LEGACY = {
    "accept": "approved",
    "acceptForSession": "approved_for_session",
    "decline": {"denied": {"rejection": "用户拒绝了本次操作。"}},
}
_ACCESS = {"read": "读取", "write": "写入", "deny": "禁止访问"}


def _display(text):
    # Display only selected fields. Keep secrets out of persisted card text even
    # for common literal credentials embedded in commands or headers.
    text = re.sub(r"(?i)(https?://)[^\s/@]+@", r"\1…@", text)
    text = re.sub(r"(?i)(\b(?:bearer|basic)\s+)[^\s'\";]+", r"\1…", text)
    return re.sub(
        r"""(?ix)(\b[\w-]*(?:password|passwd|secret|token|api[_-]?key|cookie)
            [\"']?\s*(?:[=:]\s*|\s+))("[^"]*"|'[^']*'|[^\s'\"&;]+)""",
        r"\1…",
        text,
    )


def _permissions(profile):
    network = profile.get("network") or {}
    if network.get("enabled") is True:
        yield "访问互联网"
    files = profile.get("fileSystem") or {}
    for access in ("read", "write"):
        for path in files.get(access) or []:
            yield f"{_ACCESS[access]}  {path}"
    for entry in files.get("entries") or []:
        access, path = entry["access"], entry["path"]
        if path["type"] == "special":
            value = path["value"]
            target = value.get("path") or value["kind"]
            if value.get("subpath"):
                target += "/" + value["subpath"]
        else:
            target = path.get("path") or path["pattern"]
        yield f"{_ACCESS[access]}  {target}"


def _changes(params, item):
    if params.get("grantRoot"):
        yield "申请写入目录  " + params["grantRoot"]
    paths = [(c["path"], c["kind"]) for c in item.get("changes", [])]
    paths.extend(params.get("fileChanges", {}).items())
    for path, change in paths:
        verb = {"add": "新增", "delete": "删除", "update": "修改"}[change["type"]]
        dest = change.get("move_path") or change.get("movePath")
        yield f"{verb}  {path}" + (f" → {dest}" if dest else "")


def _command(params, item, lines):
    network = params.get("networkApprovalContext")
    if network:
        lines.append(f"访问  {network['protocol']}  {network['host']}")
    command = params.get("command") or item.get("command")
    if command:
        lines.append(shlex.join(command) if isinstance(command, list) else command)
    lines.extend(_permissions(params.get("additionalPermissions") or {}))
    if params.get("kind") == "writeStdin":
        return "允许向终端输入内容吗？"
    return "允许访问网络吗？" if network else "允许执行这条命令吗？"


def _decisions(params, lines, legacy):
    # The server can restrict the menu. Do not add permissions to an explicit
    # list or turn a one-time approval into a persistent rule.
    available = params.get("availableDecisions")
    if available is None:
        available = ["accept", "acceptForSession", "decline"]
    for n, value in enumerate(available):
        if isinstance(value, str):
            if value in _DECISIONS:
                key, label = _DECISIONS[value]
                yield key, label, {"decision": _LEGACY[value] if legacy else value}
        elif "acceptWithExecpolicyAmendment" in value:
            prefix = value["acceptWithExecpolicyAmendment"]["execpolicy_amendment"]
            lines.append(f"始终允许的命令前缀  {shlex.join(prefix)}")
            yield f"rule_{n}", "始终允许此前缀", {"decision": value}
        elif "applyNetworkPolicyAmendment" in value:
            rule = value["applyNetworkPolicyAmendment"]["network_policy_amendment"]
            verb = {"allow": "始终允许", "deny": "始终拒绝"}[rule["action"]]
            lines.append(f"规则 {n+1} · {verb}访问  {rule['host']}")
            yield f"rule_{n}", f"{verb}规则 {n+1}", {"decision": value}


def _mcp(params, lines):
    if params.get("mode") not in ("form", "openai/form", "openaiForm"):
        return
    schema = params["requestedSchema"]
    properties = schema.get("properties", {})
    content = {}
    if properties:
        if len(properties) != 1:
            return
        key, field = next(iter(properties.items()))
        if field.get("type") != "boolean" or key.lower() not in {
            "allow",
            "confirm",
            "approve",
            "accept",
        }:
            return
        lines.extend([field.get("title"), field.get("description")])
        content[key] = True
    if set(schema.get("required", [])) - content.keys():
        return
    yield "accept", "允许一次", {"action": "accept", "content": content, "_meta": None}
    yield "decline", "拒绝", {"action": "decline", "content": None, "_meta": None}


def prepare(
    method: str, params: dict, item: dict | None = None
) -> tuple[dict, dict] | None:
    """Keep raw result objects in the worker. Only send the card to the UI."""
    if not isinstance(params, dict):
        return None
    item = item or {}
    try:
        lines = [params.get("reason")]
        if method in ("item/commandExecution/requestApproval", "execCommandApproval"):
            title = _command(params, item, lines)
            choices = _decisions(params, lines, method == "execCommandApproval")
        elif method in ("item/fileChange/requestApproval", "applyPatchApproval"):
            title = "允许修改文件吗？"
            lines.extend(_changes(params, item))
            choices = _decisions(params, lines, method == "applyPatchApproval")
        elif method == "item/permissions/requestApproval":
            title = "允许 Codex 使用这些权限吗？"
            profile = params["permissions"]
            grants = {
                k: profile[k]
                for k in ("network", "fileSystem")
                if profile.get(k) is not None
            }
            details = list(dict.fromkeys(_permissions(grants)))
            if not details:
                return None
            lines.extend(details)
            choices = [
                ("accept", "本轮允许", {"permissions": grants, "scope": "turn"}),
                (
                    "session",
                    "本次会话允许",
                    {"permissions": grants, "scope": "session"},
                ),
                ("decline", "拒绝", {"permissions": {}, "scope": "turn"}),
            ]
        elif method == "mcpServer/elicitation/request":
            title = "允许 MCP 工具执行此操作吗？"
            lines = [params["serverName"], params["message"]]
            choices = _mcp(params, lines)
        elif method == "item/tool/requestUserInput":
            (question,) = params["questions"]
            if question.get("isSecret") or not question.get("options"):
                return None
            title = question.get("header") or "请选择"
            lines = [question["question"]]
            choices = []
            for n, option in enumerate(question["options"]):
                label = option["label"]
                if option.get("description"):
                    lines.append(label + " · " + option["description"])
                answer = {"answers": {question["id"]: {"answers": [label]}}}
                choices.append((f"option_{n}", label, answer))
        else:
            return None

        buttons, answers = [], {}
        for key, label, answer in choices:
            if key not in answers:
                buttons.append({"id": key, "label": _display(label)})
                answers[key] = answer
        if not buttons:
            return None
        if params.get("cwd"):
            lines.append("工作目录  " + params["cwd"])
        return {
            "title": _display(title),
            "detail": _display("\n".join(filter(None, lines))),
            "choices": buttons,
        }, answers
    except (AttributeError, KeyError, TypeError, ValueError):
        # Unsupported schema. The transport replies with an RPC error.
        return None


def is_approval_method(method: str) -> bool:
    return isinstance(method, str) and method in APPROVAL_METHODS


def is_question_method(method: str) -> bool:
    return method == QUESTION_METHOD


def is_legacy_question_method(method: str) -> bool:
    return isinstance(method, str) and method in LEGACY_QUESTION_METHODS


def prepare_approval(
    method: str, params: dict, item: dict | None = None
) -> tuple[dict, dict] | None:
    """Translate only native permission approvals, keeping questions independent."""
    if not is_approval_method(method):
        return None
    return prepare(method, params, item)


def normalize_capabilities(capabilities: dict | None = None) -> dict[str, bool]:
    """Resolve native question capabilities, preserving explicit legacy limits."""
    if capabilities is None:
        return dict(DEFAULT_CAPABILITIES)
    if not isinstance(capabilities, dict):
        raise TypeError("capabilities must be a dict or None")
    legacy = (
        capabilities.get("legacy") is True
        or capabilities.get("protocol_version") == 0
        or capabilities.get("protocolVersion") == 0
        or capabilities.get("version") == 0
    )
    resolved = dict(LEGACY_CAPABILITIES if legacy else DEFAULT_CAPABILITIES)
    if capabilities.get("consult") is True:
        resolved["live_question_reply"] = False
    for key, aliases in _CAPABILITY_ALIASES.items():
        for alias in aliases:
            if alias in capabilities and isinstance(capabilities[alias], bool):
                resolved[key] = capabilities[alias]
                break
    return resolved


def _valid_request_id(request_id) -> bool:
    return (isinstance(request_id, int) and not isinstance(request_id, bool)) or (
        isinstance(request_id, str) and bool(request_id)
    )


def _request_key(request_id) -> tuple[str, int | str]:
    if isinstance(request_id, int) and not isinstance(request_id, bool):
        return ("int", request_id)
    return ("str", request_id)


def _clean_text(value, *, multiline: bool = False) -> str | None:
    if not isinstance(value, str):
        return None
    pattern = _CTRL_MULTILINE if multiline else _CTRL_SINGLE
    if pattern.search(value):
        return None
    stripped = value.strip()
    return stripped or None


def _normalize_binding(binding: dict | None, call_id: str) -> dict[str, str]:
    source = binding if isinstance(binding, dict) else {}
    normalized = {}
    for key in _BINDING_KEYS:
        val = source.get(key)
        normalized[key] = val if isinstance(val, str) else ""
    normalized["call_id"] = call_id
    return normalized


def _resolve_call_id(
    params: dict,
    binding: dict | None,
    request_id: int | str | None,
    turn_id: str,
) -> str:
    if isinstance(binding, dict):
        bound = _clean_text(binding.get("call_id"))
        if bound:
            return bound
    for key in ("callId", "call_id"):
        native_call = _clean_text(params.get(key))
        if native_call:
            return native_call
    item_id = _clean_text(params.get("itemId")) or ""
    if request_id is not None and _valid_request_id(request_id):
        kind, value = _request_key(request_id)
        return f"codex:{turn_id}:{item_id}:{kind}:{value}"
    if item_id:
        return f"codex:{turn_id}:{item_id}"
    return ""


def _canonical_json(value) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def _fingerprint(value) -> str:
    return hashlib.sha256(_canonical_json(value).encode("utf-8")).hexdigest()


def stable_question_id(
    native_id: str,
    *,
    binding: dict | None = None,
    thread_id: str | None = None,
    turn_id: str | None = None,
    call_id: str | None = None,
    request_id: int | str | None = None,
) -> str:
    """Derive a deterministic 32-hex question ID scoped to task, turn and call."""
    source = binding if isinstance(binding, dict) else {}
    rid_token = (
        list(_request_key(request_id))
        if request_id is not None and _valid_request_id(request_id)
        else None
    )
    payload = [
        "codex_native_question_v1",
        source.get("project_id") or "",
        source.get("session_id") or "",
        source.get("task_id") or "",
        source.get("attempt_id") or "",
        thread_id or "",
        turn_id or "",
        call_id or source.get("call_id") or "",
        rid_token,
        native_id,
    ]
    return hashlib.sha256(_canonical_json(payload).encode("utf-8")).hexdigest()[:32]


def _question_error(
    code: str,
    message: str,
    *,
    rpc_code: int = ERR_UNSUPPORTED,
    capability: str | None = None,
    request_id: int | str | None = None,
) -> dict:
    error = {
        "code": code,
        "rpc_code": rpc_code,
        "message": message,
        "capability": capability,
    }
    data = {"code": code}
    if capability:
        data["capability"] = capability
    rpc_error = {"code": rpc_code, "message": message, "data": data}
    out = {
        "ok": False,
        "kind": "error",
        "request": None,
        "native": None,
        "error": error,
        "rpc_error": rpc_error,
    }
    if request_id is not None and _valid_request_id(request_id):
        out["rpc_frame"] = {"id": request_id, "error": rpc_error}
    return out


def prepare_question(
    method: str,
    params: dict,
    *,
    request_id: int | str | None = None,
    binding: dict | None = None,
    capabilities: dict | None = None,
    active_thread_id: str | None = None,
    active_turn_id: str | None = None,
) -> dict:
    """Translate Codex native item/tool/requestUserInput into ask_user semantics."""
    if request_id is not None and not _valid_request_id(request_id):
        return _question_error(
            "invalid_request_id",
            "Codex 提问缺少有效的请求标识。",
            rpc_code=ERR_INVALID_PARAMS,
        )
    if is_approval_method(method):
        return _question_error(
            "not_a_question",
            "权限审批请求独立于提问通道，应由原生审批处理。",
            rpc_code=ERR_UNSUPPORTED,
            request_id=request_id,
        )
    if is_legacy_question_method(method):
        return _question_error(
            "unsupported_legacy_protocol",
            f"旧协议方法 {method} 能力不足，请升级 Codex 以支持 item/tool/requestUserInput。",
            rpc_code=ERR_UNSUPPORTED,
            capability="native_questions",
            request_id=request_id,
        )
    if not is_question_method(method):
        return _question_error(
            "unsupported_method",
            "Liny 暂不支持这类原生提问交互。",
            rpc_code=ERR_UNSUPPORTED,
            request_id=request_id,
        )
    if not isinstance(params, dict):
        return _question_error(
            "invalid_params",
            "Codex 提问参数格式无效。",
            rpc_code=ERR_INVALID_PARAMS,
            request_id=request_id,
        )

    try:
        caps = normalize_capabilities(capabilities)
    except TypeError:
        return _question_error(
            "invalid_capabilities",
            "提问能力声明格式无效。",
            rpc_code=ERR_INVALID_PARAMS,
            request_id=request_id,
        )
    if not caps["native_questions"]:
        return _question_error(
            "unsupported_protocol",
            "旧协议能力不足：当前协议不支持 Codex 原生提问通道。",
            rpc_code=ERR_UNSUPPORTED,
            capability="native_questions",
            request_id=request_id,
        )
    if not caps["live_question_reply"]:
        return _question_error(
            "unsupported_live_reply",
            "当前运行通道不支持实时提问回包，无法响应 Codex 原生提问。",
            rpc_code=ERR_UNSUPPORTED,
            capability="live_question_reply",
            request_id=request_id,
        )

    thread_id = params.get("threadId", params.get("conversationId"))
    if thread_id is not None and not isinstance(thread_id, str):
        return _question_error(
            "invalid_params",
            "Codex 提问的线程标识无效。",
            rpc_code=ERR_INVALID_PARAMS,
            request_id=request_id,
        )
    turn_id = params.get("turnId")
    if turn_id is not None and not isinstance(turn_id, str):
        return _question_error(
            "invalid_params",
            "Codex 提问的回合标识无效。",
            rpc_code=ERR_INVALID_PARAMS,
            request_id=request_id,
        )
    if active_thread_id and thread_id and thread_id != active_thread_id:
        return _question_error(
            "stale_thread",
            "提问所属线程与当前会话不一致，已忽略过期请求。",
            rpc_code=ERR_INVALID_PARAMS,
            request_id=request_id,
        )
    if active_turn_id and turn_id and turn_id != active_turn_id:
        return _question_error(
            "stale_turn",
            "提问所属回合已过期，已忽略非当前 turn 的请求。",
            rpc_code=ERR_INVALID_PARAMS,
            request_id=request_id,
        )

    resolved_thread_id = thread_id or active_thread_id or ""
    resolved_turn_id = turn_id or active_turn_id or ""
    item_id = _clean_text(params.get("itemId")) or ""
    native_call_id = (
        _clean_text(params.get("callId")) or _clean_text(params.get("call_id")) or ""
    )
    resolved_call_id = _resolve_call_id(params, binding, request_id, resolved_turn_id)
    resolved_binding = _normalize_binding(binding, resolved_call_id)

    raw_questions = params.get("questions")
    if not isinstance(raw_questions, list) or not raw_questions:
        return _question_error(
            "invalid_params",
            "Codex 提问缺少有效题目列表。",
            rpc_code=ERR_INVALID_PARAMS,
            request_id=request_id,
        )
    if len(raw_questions) > 1 and (
        not caps["multi_question"] or not caps["structured_answers"]
    ):
        return _question_error(
            "unsupported_multi_question",
            "旧协议能力不足：仅支持单题选项交互，不支持多题原生提问。",
            rpc_code=ERR_UNSUPPORTED,
            capability="multi_question",
            request_id=request_id,
        )

    ask_questions = []
    native_questions = []
    id_map = {}
    reverse_id_map = {}
    seen_native_ids = set()

    for raw in raw_questions:
        if not isinstance(raw, dict):
            return _question_error(
                "invalid_params",
                "Codex 提问条目格式无效。",
                rpc_code=ERR_INVALID_PARAMS,
                request_id=request_id,
            )
        if raw.get("isSecret") is True:
            return _question_error(
                "unsupported_secret",
                "Codex 请求密文输入，Liny 暂不支持采集或持久化敏感凭据。",
                rpc_code=ERR_UNSUPPORTED,
                capability="secret_input",
                request_id=request_id,
            )
        if raw.get("isSecret") not in (None, False):
            return _question_error(
                "invalid_params",
                "Codex 提问的 isSecret 字段无效。",
                rpc_code=ERR_INVALID_PARAMS,
                request_id=request_id,
            )
        native_id = _clean_text(raw.get("id"))
        if not native_id:
            return _question_error(
                "invalid_params",
                "Codex 提问缺少稳定的原生题目 ID。",
                rpc_code=ERR_INVALID_PARAMS,
                request_id=request_id,
            )
        if native_id in seen_native_ids:
            return _question_error(
                "duplicate_question_id",
                f"Codex 提问包含重复的题目 ID：{native_id}。",
                rpc_code=ERR_INVALID_PARAMS,
                request_id=request_id,
            )
        seen_native_ids.add(native_id)

        prompt_text = _clean_text(raw.get("question"), multiline=True)
        if not prompt_text:
            return _question_error(
                "invalid_params",
                f"题目 {native_id} 缺少有效的提问正文。",
                rpc_code=ERR_INVALID_PARAMS,
                request_id=request_id,
            )

        raw_header = raw.get("header")
        header = None
        if raw_header is not None:
            header = _clean_text(raw_header)
            if not header:
                return _question_error(
                    "invalid_params",
                    f"题目 {native_id} 的标题格式无效。",
                    rpc_code=ERR_INVALID_PARAMS,
                    request_id=request_id,
                )

        raw_options = raw.get("options")
        if raw_options is not None and not isinstance(raw_options, list):
            return _question_error(
                "invalid_params",
                f"题目 {native_id} 的选项列表格式无效。",
                rpc_code=ERR_INVALID_PARAMS,
                request_id=request_id,
            )

        native_options = []
        display_options = []
        option_descriptions = {}
        seen_labels = set()
        for opt in raw_options or ():
            if not isinstance(opt, dict):
                return _question_error(
                    "invalid_params",
                    f"题目 {native_id} 包含无效选项定义。",
                    rpc_code=ERR_INVALID_PARAMS,
                    request_id=request_id,
                )
            label = _clean_text(opt.get("label"))
            if not label:
                return _question_error(
                    "invalid_params",
                    f"题目 {native_id} 包含空选项标签。",
                    rpc_code=ERR_INVALID_PARAMS,
                    request_id=request_id,
                )
            if label in seen_labels:
                continue
            seen_labels.add(label)
            shown = _display(label)
            native_options.append(label)
            display_options.append(shown)
            raw_desc = opt.get("description")
            if raw_desc is not None:
                desc = _clean_text(raw_desc, multiline=True)
                if desc is None and raw_desc != "":
                    return _question_error(
                        "invalid_params",
                        f"题目 {native_id} 的选项说明格式无效。",
                        rpc_code=ERR_INVALID_PARAMS,
                        request_id=request_id,
                    )
                if desc:
                    option_descriptions[shown] = _display(desc)

        is_other = raw.get("isOther")
        if is_other is not None and not isinstance(is_other, bool):
            return _question_error(
                "invalid_params",
                f"题目 {native_id} 的 isOther 字段无效。",
                rpc_code=ERR_INVALID_PARAMS,
                request_id=request_id,
            )
        raw_multi = raw.get("multiSelect", raw.get("multiple", False))
        if not isinstance(raw_multi, bool):
            return _question_error(
                "invalid_params",
                f"题目 {native_id} 的多选标记无效。",
                rpc_code=ERR_INVALID_PARAMS,
                request_id=request_id,
            )

        if not native_options:
            allow_free_text = True
        elif is_other is False:
            allow_free_text = False
        elif is_other is True:
            allow_free_text = True
        else:
            allow_free_text = bool(caps["free_input"] and caps["structured_answers"])

        needs_free_input = (not native_options) or (is_other is True)
        if needs_free_input and (
            not caps["free_input"] or not caps["structured_answers"]
        ):
            return _question_error(
                "unsupported_free_input",
                "旧协议能力不足：仅支持预设选项，不支持自由文本输入。",
                rpc_code=ERR_UNSUPPORTED,
                capability="free_input",
                request_id=request_id,
            )

        stable_id = stable_question_id(
            native_id,
            binding=resolved_binding,
            thread_id=resolved_thread_id,
            turn_id=resolved_turn_id,
            call_id=resolved_call_id,
            request_id=request_id,
        )
        id_map[stable_id] = native_id
        reverse_id_map[native_id] = stable_id

        ask_item = {
            "id": stable_id,
            "question": _display(prompt_text),
            "options": list(display_options),
            "allow_free_text": allow_free_text,
        }
        if header:
            ask_item["header"] = _display(header)
        if option_descriptions:
            ask_item["option_descriptions"] = option_descriptions
        if raw_multi:
            ask_item["multi_select"] = True
        ask_questions.append(ask_item)

        native_questions.append(
            {
                "id": stable_id,
                "native_id": native_id,
                "question": _display(prompt_text),
                "options": native_options,
                "display_options": display_options,
                "allow_free_text": allow_free_text,
                "multi_select": raw_multi,
            }
        )

    control_request = {
        "version": 1,
        "action": "ask_user",
        "args": {
            "questions": ask_questions,
            "mode": "live",
            "source": "codex_native",
        },
        "binding": resolved_binding,
    }
    native_spec = {
        "method": QUESTION_METHOD,
        "request_id": request_id,
        "thread_id": resolved_thread_id,
        "turn_id": resolved_turn_id,
        "item_id": item_id,
        "native_call_id": native_call_id,
        "call_id": resolved_call_id,
        "questions": native_questions,
        "id_map": id_map,
        "reverse_id_map": reverse_id_map,
    }
    return {
        "ok": True,
        "kind": "ask_user",
        "request": control_request,
        "native": native_spec,
        "error": None,
    }


def _resolve_option_choice(question: dict, choice) -> str | None:
    native_options = question["options"]
    display_options = question["display_options"]
    if not native_options:
        return None
    if isinstance(choice, int) and not isinstance(choice, bool):
        if 0 <= choice < len(native_options):
            return native_options[choice]
        return None
    if not isinstance(choice, str):
        return None
    if choice.isdigit():
        idx = int(choice)
        if 0 <= idx < len(native_options):
            return native_options[idx]
        return None
    if choice.startswith("option_") and choice[7:].isdigit():
        idx = int(choice[7:])
        if 0 <= idx < len(native_options):
            return native_options[idx]
        return None
    for native_label, display_label in zip(native_options, display_options):
        if choice == native_label or choice == display_label:
            return native_label
    return None


def _resolve_answer_entry(question: dict, entry) -> tuple[list[str] | None, dict | None]:
    native_options = question["options"]
    display_options = question["display_options"]
    allow_free = question["allow_free_text"]

    def resolve_text(raw_text) -> tuple[str | None, dict | None]:
        cleaned = _clean_text(raw_text, multiline=True)
        if cleaned is None:
            return None, {"code": "empty_answer", "message": "请填写有效答复。"}
        for native_label, display_label in zip(native_options, display_options):
            if cleaned == native_label or cleaned == display_label:
                return native_label, None
        if not allow_free:
            return None, {
                "code": "free_text_not_allowed",
                "message": "当前题目仅允许从预设选项中选择。",
            }
        return cleaned, None

    if isinstance(entry, str):
        value, err = resolve_text(entry)
        return ([value], None) if err is None else (None, err)

    if not isinstance(entry, dict):
        return None, {"code": "invalid_answer", "message": "答复条目格式无效。"}

    dismiss = entry.get("dismissed") is True
    has_choice = "choice" in entry and entry["choice"] is not None
    has_answer = "answer" in entry and entry["answer"] is not None
    has_answers = "answers" in entry and entry["answers"] is not None
    if (dismiss + has_choice + has_answer + has_answers) != 1:
        return None, {
            "code": "invalid_answer",
            "message": "每道题必须且只能提供一种有效答复方式。",
        }

    if dismiss:
        return [], None
    if has_choice:
        matched = _resolve_option_choice(question, entry["choice"])
        if matched is None:
            return None, {
                "code": "invalid_choice",
                "message": "所选选项不在当前题目的可选项中。",
            }
        return [matched], None
    if has_answer:
        value, err = resolve_text(entry["answer"])
        return ([value], None) if err is None else (None, err)

    raw_list = entry["answers"]
    if not isinstance(raw_list, list):
        return None, {"code": "invalid_answer", "message": "结构化答复列表格式无效。"}
    if not raw_list:
        return [], None
    resolved_list = []
    for item in raw_list:
        value, err = resolve_text(item)
        if err is not None:
            return None, err
        resolved_list.append(value)
    return resolved_list, None


def _extract_answer_map(response: dict) -> tuple[dict | None, dict | None]:
    payload = response
    if isinstance(response.get("result"), dict) and "answers" in response["result"]:
        payload = response["result"]
    raw_answers = payload.get("answers")
    if isinstance(raw_answers, dict):
        return raw_answers, None
    if isinstance(raw_answers, list):
        mapped = {}
        for row in raw_answers:
            if not isinstance(row, dict) or not isinstance(row.get("id"), str) or not row["id"]:
                return None, {
                    "code": "invalid_answers",
                    "message": "结构化答复列表缺少有效的题目 ID。",
                }
            qid = row["id"]
            if qid in mapped:
                return None, {
                    "code": "duplicate_answer",
                    "message": f"答复中包含重复的题目 ID：{qid}。",
                }
            mapped[qid] = {k: v for k, v in row.items() if k != "id"}
        return mapped, None
    return None, {"code": "invalid_answers", "message": "缺少结构化答复内容。"}


def build_reply(native_spec: dict, response: dict) -> dict:
    """Convert an ask_user structured receipt or answers dict into a Codex RPC reply."""
    if not isinstance(native_spec, dict) or not isinstance(response, dict):
        return {
            "ok": False,
            "status": "error",
            "rpc_frame": None,
            "answers": None,
            "error": {"code": "invalid_reply", "message": "答复载荷无效。"},
        }
    rid = native_spec.get("request_id")
    if not _valid_request_id(rid):
        return {
            "ok": False,
            "status": "error",
            "rpc_frame": None,
            "answers": None,
            "error": {"code": "invalid_request_id", "message": "原提问缺少有效请求标识。"},
        }

    status = response.get("status")
    if status == "cancelled":
        err = response.get("error")
        message = (
            err.get("message")
            if isinstance(err, dict) and isinstance(err.get("message"), str)
            else (err if isinstance(err, str) and err else "用户已取消本次提问。")
        )
        rpc_frame = {
            "id": rid,
            "error": {
                "code": ERR_CANCELLED,
                "message": message,
                "data": {"code": "cancelled", "call_id": native_spec.get("call_id", "")},
            },
        }
        return {
            "ok": True,
            "status": "cancelled",
            "rpc_frame": rpc_frame,
            "answers": None,
            "error": {"code": "cancelled", "message": message},
        }
    if status == "error":
        err = response.get("error")
        message = (
            err.get("message")
            if isinstance(err, dict) and isinstance(err.get("message"), str)
            else (err if isinstance(err, str) and err else "提问处理失败。")
        )
        rpc_frame = {
            "id": rid,
            "error": {
                "code": ERR_CANCELLED,
                "message": message,
                "data": {"code": "error", "call_id": native_spec.get("call_id", "")},
            },
        }
        return {
            "ok": True,
            "status": "error",
            "rpc_frame": rpc_frame,
            "answers": None,
            "error": {"code": "error", "message": message},
        }
    if status not in (None, "ok"):
        return {
            "ok": False,
            "status": "error",
            "rpc_frame": None,
            "answers": None,
            "error": {
                "code": "invalid_status",
                "message": f"无法用状态 {status} 完成原生提问回包。",
            },
        }

    answer_map, err = _extract_answer_map(response)
    if err is not None:
        return {
            "ok": False,
            "status": "error",
            "rpc_frame": None,
            "answers": None,
            "error": err,
        }

    id_map = native_spec.get("id_map") or {}
    unknown = [qid for qid in answer_map if qid not in id_map]
    if unknown:
        return {
            "ok": False,
            "status": "error",
            "rpc_frame": None,
            "answers": None,
            "error": {
                "code": "unknown_question_id",
                "message": "答复包含不属于当前提问的题目 ID。",
            },
        }

    native_answers = {}
    for question in native_spec.get("questions") or ():
        stable_id = question["id"]
        if stable_id not in answer_map:
            return {
                "ok": False,
                "status": "error",
                "rpc_frame": None,
                "answers": None,
                "error": {
                    "code": "incomplete_answers",
                    "message": "尚有未回答的问题，无法回包。",
                },
            }
        values, item_err = _resolve_answer_entry(question, answer_map[stable_id])
        if item_err is not None:
            return {
                "ok": False,
                "status": "error",
                "rpc_frame": None,
                "answers": None,
                "error": item_err,
            }
        native_answers[question["native_id"]] = {"answers": values}

    rpc_frame = {"id": rid, "result": {"answers": native_answers}}
    return {
        "ok": True,
        "status": "ok",
        "rpc_frame": rpc_frame,
        "answers": native_answers,
        "error": None,
    }


class QuestionAdapter:
    """Stateful Codex native question adapter with ask_user semantics and once-only replies."""

    def __init__(
        self,
        *,
        binding: dict | None = None,
        capabilities: dict | None = None,
        thread_id: str | None = None,
        turn_id: str | None = None,
        on_request=None,
        on_rpc_reply=None,
    ):
        self.binding = dict(binding) if isinstance(binding, dict) else {}
        self.capabilities = normalize_capabilities(capabilities)
        self.thread_id = thread_id or ""
        self.turn_id = turn_id or ""
        self.stopping = False
        self.on_request = on_request
        self.on_rpc_reply = on_rpc_reply
        self.pending: dict[tuple[str, int | str], dict] = {}
        self.by_call_id: dict[str, tuple[str, int | str]] = {}
        self.completed: dict[tuple[str, int | str], dict] = {}
        self.completed_by_call_id: dict[str, tuple[str, int | str]] = {}
        self.captured_requests: list[dict] = []
        self.captured_replies: list[dict] = []

    def _emit_request(self, control_request: dict) -> None:
        snapshot = copy.deepcopy(control_request)
        self.captured_requests.append(snapshot)
        if self.on_request:
            self.on_request(snapshot)

    def _emit_rpc(self, rpc_frame: dict) -> None:
        snapshot = copy.deepcopy(rpc_frame)
        self.captured_replies.append(snapshot)
        if self.on_rpc_reply:
            self.on_rpc_reply(snapshot)

    def _finish_entry(
        self,
        rkey: tuple[str, int | str],
        entry: dict,
        *,
        terminal_state: str,
        terminal_code: str,
        terminal_message: str,
        receipt: dict,
        rpc_frame: dict | None = None,
    ) -> None:
        self.pending.pop(rkey, None)
        call_id = entry["call_id"]
        if call_id:
            self.by_call_id.pop(call_id, None)
            self.completed_by_call_id[call_id] = rkey
        self.completed[rkey] = {
            "request_id": entry["request_id"],
            "call_id": call_id,
            "thread_id": entry["thread_id"],
            "turn_id": entry["turn_id"],
            "params_fingerprint": entry["params_fingerprint"],
            "native": copy.deepcopy(entry["native"]),
            "terminal_state": terminal_state,
            "terminal_code": terminal_code,
            "terminal_message": terminal_message,
            "receipt": copy.deepcopy(receipt),
            "rpc_frame": copy.deepcopy(rpc_frame) if rpc_frame is not None else None,
        }

    def set_turn(
        self, turn_id: str | None, *, thread_id: str | None = None
    ) -> list[dict]:
        """Bind current thread/turn and expire any pending questions from older turns."""
        if thread_id is not None:
            self.thread_id = thread_id
        new_turn = turn_id or ""
        expired = []
        if new_turn:
            for rkey, entry in list(self.pending.items()):
                if entry["turn_id"] and entry["turn_id"] != new_turn:
                    receipt = {
                        "status": "cancelled",
                        "call_id": entry["call_id"],
                        "result": None,
                        "error": {
                            "code": "stale_turn",
                            "message": "原回合已过期，提问已关闭。",
                        },
                    }
                    self._finish_entry(
                        rkey,
                        entry,
                        terminal_state="expired",
                        terminal_code="stale_turn",
                        terminal_message="原回合已过期，答复不会发往其他回合。",
                        receipt=receipt,
                    )
                    expired.append(receipt)
        self.turn_id = new_turn
        return expired

    def pending_requests(self) -> list[dict]:
        return [copy.deepcopy(entry["request"]) for entry in self.pending.values()]

    def receive_request(
        self, frame: dict, *, binding: dict | None = None
    ) -> dict:
        """Accept a Codex JSON-RPC server request and map native questions to ask_user."""
        if not isinstance(frame, dict) or "method" not in frame or "id" not in frame:
            return {
                "handled": False,
                "status": "error",
                "call_id": "",
                "request": None,
                "error": {"code": "invalid_frame", "message": "JSON-RPC 请求帧无效。"},
                "rpc_frame": None,
            }
        method = frame.get("method")
        rid = frame.get("id")
        params = frame.get("params")
        if is_approval_method(method):
            return {
                "handled": False,
                "kind": "approval",
                "status": "ignored",
                "call_id": "",
                "request": None,
                "error": None,
                "rpc_frame": None,
            }
        if not _valid_request_id(rid):
            return {
                "handled": True,
                "status": "error",
                "call_id": "",
                "request": None,
                "error": {
                    "code": "invalid_request_id",
                    "message": "Codex 请求缺少有效 ID。",
                },
                "rpc_frame": None,
            }
        if self.stopping:
            return {
                "handled": True,
                "status": "cancelled",
                "call_id": "",
                "request": None,
                "error": {
                    "code": "stopped",
                    "message": "本轮已停止，不再受理新的提问请求。",
                },
                "rpc_frame": None,
            }

        rkey = _request_key(rid)
        params_dict = params if isinstance(params, dict) else {}
        merged_binding = {**self.binding, **(binding if isinstance(binding, dict) else {})}
        turn_hint = (
            params_dict.get("turnId")
            if isinstance(params_dict.get("turnId"), str)
            else self.turn_id
        )
        call_id = _resolve_call_id(params_dict, merged_binding, rid, turn_hint)
        params_fp = _fingerprint({"method": method, "params": params})

        # Scope check before touching idempotency cache so an unrelated thread/turn
        # replay never pollutes active state.
        req_thread = params_dict.get("threadId", params_dict.get("conversationId"))
        req_turn = params_dict.get("turnId")
        if self.thread_id and isinstance(req_thread, str) and req_thread and req_thread != self.thread_id:
            return {
                "handled": True,
                "status": "error",
                "call_id": call_id,
                "request": None,
                "error": {
                    "code": "stale_thread",
                    "message": "提问所属线程与当前会话不一致，已忽略过期请求。",
                },
                "rpc_frame": None,
            }
        if self.turn_id and isinstance(req_turn, str) and req_turn and req_turn != self.turn_id:
            return {
                "handled": True,
                "status": "error",
                "call_id": call_id,
                "request": None,
                "error": {
                    "code": "stale_turn",
                    "message": "提问所属回合已过期，已忽略非当前 turn 的请求。",
                },
                "rpc_frame": None,
            }

        # Duplicate check by JSON-RPC request id or call_id.
        existing_key = (
            rkey
            if rkey in self.pending
            else (self.by_call_id.get(call_id) if call_id else None)
        )
        if existing_key is not None and existing_key in self.pending:
            existing = self.pending[existing_key]
            if existing["params_fingerprint"] == params_fp:
                return {
                    "handled": True,
                    "status": "duplicate",
                    "call_id": existing["call_id"],
                    "request": copy.deepcopy(existing["request"]),
                    "error": None,
                    "rpc_frame": None,
                }
            return {
                "handled": True,
                "status": "error",
                "call_id": existing["call_id"],
                "request": None,
                "error": {
                    "code": "duplicate_conflict",
                    "message": "重复的请求或调用标识携带了不同的提问内容。",
                },
                "rpc_frame": None,
            }

        done_key = (
            rkey
            if rkey in self.completed
            else (self.completed_by_call_id.get(call_id) if call_id else None)
        )
        if done_key is not None and done_key in self.completed:
            done = self.completed[done_key]
            if done["params_fingerprint"] == params_fp:
                return {
                    "handled": True,
                    "status": "duplicate",
                    "call_id": done["call_id"],
                    "request": None,
                    "receipt": copy.deepcopy(done["receipt"]),
                    "error": None,
                    "rpc_frame": None,
                }
            return {
                "handled": True,
                "status": "error",
                "call_id": done["call_id"],
                "request": None,
                "error": {
                    "code": "duplicate_conflict",
                    "message": "已结束的请求或调用标识不能复用为不同提问。",
                },
                "rpc_frame": None,
            }

        prepared = prepare_question(
            method,
            params,
            request_id=rid,
            binding=merged_binding,
            capabilities=self.capabilities,
            active_thread_id=self.thread_id or None,
            active_turn_id=self.turn_id or None,
        )
        if not prepared["ok"]:
            rpc_frame = prepared.get("rpc_frame") or {
                "id": rid,
                "error": prepared["rpc_error"],
            }
            receipt = {
                "status": "error",
                "call_id": call_id,
                "result": None,
                "error": prepared["error"],
            }
            self.completed[rkey] = {
                "request_id": rid,
                "call_id": call_id,
                "thread_id": self.thread_id,
                "turn_id": self.turn_id,
                "params_fingerprint": params_fp,
                "native": None,
                "terminal_state": "rejected",
                "terminal_code": prepared["error"]["code"],
                "terminal_message": prepared["error"]["message"],
                "receipt": copy.deepcopy(receipt),
                "rpc_frame": copy.deepcopy(rpc_frame),
            }
            if call_id:
                self.completed_by_call_id[call_id] = rkey
            self._emit_rpc(rpc_frame)
            return {
                "handled": True,
                "status": "error",
                "call_id": call_id,
                "request": None,
                "error": prepared["error"],
                "rpc_frame": rpc_frame,
            }

        native = prepared["native"]
        control_request = prepared["request"]
        resolved_call_id = native["call_id"]
        entry = {
            "request_id": rid,
            "request_key": rkey,
            "call_id": resolved_call_id,
            "thread_id": native["thread_id"],
            "turn_id": native["turn_id"],
            "params_fingerprint": params_fp,
            "request": control_request,
            "native": native,
        }
        self.pending[rkey] = entry
        if resolved_call_id:
            self.by_call_id[resolved_call_id] = rkey
        self._emit_request(control_request)
        return {
            "handled": True,
            "status": "waiting",
            "call_id": resolved_call_id,
            "request": copy.deepcopy(control_request),
            "native": copy.deepcopy(native),
            "error": None,
            "rpc_frame": None,
        }

    def _lookup_key(
        self,
        *,
        call_id: str | None = None,
        request_id: int | str | None = None,
    ) -> tuple[str | None, tuple[str, int | str] | None]:
        if request_id is not None and _valid_request_id(request_id):
            rkey = _request_key(request_id)
            if rkey in self.pending:
                return "pending", rkey
            if rkey in self.completed:
                return "completed", rkey
        if call_id:
            if call_id in self.by_call_id:
                return "pending", self.by_call_id[call_id]
            if call_id in self.completed_by_call_id:
                return "completed", self.completed_by_call_id[call_id]
        return None, None

    def submit_reply(
        self,
        reply: dict,
        *,
        call_id: str | None = None,
        request_id: int | str | None = None,
        turn_id: str | None = None,
        thread_id: str | None = None,
    ) -> dict:
        """Deliver a structured ask_user reply back to the exact original Codex request."""
        if not isinstance(reply, dict):
            return {
                "status": "error",
                "call_id": call_id or "",
                "result": None,
                "error": {"code": "invalid_reply", "message": "答复载荷无效。"},
                "rpc_frame": None,
            }
        target_call_id = call_id or (
            reply.get("call_id") if isinstance(reply.get("call_id"), str) else None
        )
        target_rid = request_id if request_id is not None else reply.get("request_id")
        target_turn = turn_id if turn_id is not None else reply.get("turn_id")
        target_thread = thread_id if thread_id is not None else reply.get("thread_id")

        if target_rid is not None and not _valid_request_id(target_rid):
            return {
                "status": "error",
                "call_id": target_call_id or "",
                "result": None,
                "error": {
                    "code": "invalid_request_id",
                    "message": "答复的请求标识格式无效。",
                },
                "rpc_frame": None,
            }

        bucket, rkey = self._lookup_key(
            call_id=target_call_id, request_id=target_rid
        )
        if bucket is None or rkey is None:
            return {
                "status": "error",
                "call_id": target_call_id or "",
                "result": None,
                "error": {
                    "code": "unknown_request",
                    "message": "找不到对应的原生提问请求，可能已过期或属于其他回合。",
                },
                "rpc_frame": None,
            }

        if bucket == "completed":
            rec = self.completed[rkey]
            if (
                target_rid is not None
                and _valid_request_id(target_rid)
                and _request_key(target_rid) != rkey
            ) or (target_call_id and rec["call_id"] and target_call_id != rec["call_id"]):
                return {
                    "status": "error",
                    "call_id": target_call_id or rec["call_id"],
                    "result": None,
                    "error": {
                        "code": "identity_mismatch",
                        "message": "答复与原请求或调用标识不匹配。",
                    },
                    "rpc_frame": None,
                }
            if target_turn and rec["turn_id"] and target_turn != rec["turn_id"]:
                return {
                    "status": "error",
                    "call_id": rec["call_id"],
                    "result": None,
                    "error": {
                        "code": "stale_turn",
                        "message": "答复所属回合与原提问 turn 不一致，已拒绝回包。",
                    },
                    "rpc_frame": None,
                }
            if rec["terminal_state"] == "replied":
                rebuilt = build_reply(rec["native"], reply)
                if (
                    rebuilt["ok"]
                    and rebuilt["status"] == "ok"
                    and rebuilt["answers"] == rec["receipt"]["result"]["answers"]
                ):
                    return {
                        "status": "duplicate",
                        "call_id": rec["call_id"],
                        "result": copy.deepcopy(rec["receipt"]["result"]),
                        "error": None,
                        "rpc_frame": None,
                    }
                return {
                    "status": "error",
                    "call_id": rec["call_id"],
                    "result": None,
                    "error": {
                        "code": "already_replied",
                        "message": "该提问已回包，不能再次提交不同答复。",
                    },
                    "rpc_frame": None,
                }
            return {
                "status": "error",
                "call_id": rec["call_id"],
                "result": None,
                "error": {
                    "code": rec["terminal_code"],
                    "message": rec["terminal_message"],
                },
                "rpc_frame": None,
            }

        entry = self.pending[rkey]
        if self.stopping:
            return {
                "status": "error",
                "call_id": entry["call_id"],
                "result": None,
                "error": {"code": "stopped", "message": "本轮已停止，不能再回包。"},
                "rpc_frame": None,
            }
        if (
            target_rid is not None
            and _valid_request_id(target_rid)
            and _request_key(target_rid) != entry["request_key"]
        ):
            return {
                "status": "error",
                "call_id": entry["call_id"],
                "result": None,
                "error": {
                    "code": "request_id_mismatch",
                    "message": "答复与原请求标识不匹配。",
                },
                "rpc_frame": None,
            }
        if target_call_id and entry["call_id"] and target_call_id != entry["call_id"]:
            return {
                "status": "error",
                "call_id": target_call_id,
                "result": None,
                "error": {
                    "code": "call_id_mismatch",
                    "message": "答复与原调用标识不匹配。",
                },
                "rpc_frame": None,
            }
        if target_thread and entry["thread_id"] and target_thread != entry["thread_id"]:
            return {
                "status": "error",
                "call_id": entry["call_id"],
                "result": None,
                "error": {
                    "code": "stale_thread",
                    "message": "答复所属线程与原提问不一致，已拒绝回包。",
                },
                "rpc_frame": None,
            }
        if target_turn and entry["turn_id"] and target_turn != entry["turn_id"]:
            return {
                "status": "error",
                "call_id": entry["call_id"],
                "result": None,
                "error": {
                    "code": "stale_turn",
                    "message": "答复所属回合与原提问 turn 不一致，已拒绝回包。",
                },
                "rpc_frame": None,
            }
        if self.turn_id and entry["turn_id"] and entry["turn_id"] != self.turn_id:
            receipt = {
                "status": "cancelled",
                "call_id": entry["call_id"],
                "result": None,
                "error": {
                    "code": "stale_turn",
                    "message": "原提问所属回合已过期，已拒绝回包。",
                },
            }
            self._finish_entry(
                rkey,
                entry,
                terminal_state="expired",
                terminal_code="stale_turn",
                terminal_message="原提问所属回合已过期，已拒绝回包。",
                receipt=receipt,
            )
            return {**receipt, "status": "error", "rpc_frame": None}

        if reply.get("status") == "waiting":
            return {
                "status": "waiting",
                "call_id": entry["call_id"],
                "result": None,
                "error": None,
                "rpc_frame": None,
            }

        if reply.get("status") == "cancelled":
            err = reply.get("error")
            reason = (
                err.get("message")
                if isinstance(err, dict) and isinstance(err.get("message"), str)
                else (err if isinstance(err, str) and err else "用户已取消本次提问。")
            )
            return self.cancel(
                call_id=entry["call_id"],
                request_id=entry["request_id"],
                reason=reason,
                send_rpc_error=True,
            )

        built = build_reply(entry["native"], reply)
        if not built["ok"]:
            return {
                "status": "error",
                "call_id": entry["call_id"],
                "result": None,
                "error": built["error"],
                "rpc_frame": None,
            }

        rpc_frame = built["rpc_frame"]
        if built["status"] == "error":
            receipt = {
                "status": "error",
                "call_id": entry["call_id"],
                "result": None,
                "error": built["error"],
            }
            self._finish_entry(
                rkey,
                entry,
                terminal_state="error",
                terminal_code=built["error"]["code"],
                terminal_message=built["error"]["message"],
                receipt=receipt,
                rpc_frame=rpc_frame,
            )
            self._emit_rpc(rpc_frame)
            return {**receipt, "rpc_frame": rpc_frame}

        receipt = {
            "status": "ok",
            "call_id": entry["call_id"],
            "result": {
                "request_id": entry["request_id"],
                "turn_id": entry["turn_id"],
                "thread_id": entry["thread_id"],
                "answers": built["answers"],
                "delivery": "native_live",
            },
            "error": None,
        }
        self._finish_entry(
            rkey,
            entry,
            terminal_state="replied",
            terminal_code="already_replied",
            terminal_message="该提问已回包。",
            receipt=receipt,
            rpc_frame=rpc_frame,
        )
        self._emit_rpc(rpc_frame)
        return {**receipt, "rpc_frame": rpc_frame}

    def cancel(
        self,
        *,
        call_id: str | None = None,
        request_id: int | str | None = None,
        reason: str = "用户已取消本次提问。",
        send_rpc_error: bool = True,
    ) -> dict:
        """Cancel a pending native question request, emitting at most one RPC error."""
        bucket, rkey = self._lookup_key(call_id=call_id, request_id=request_id)
        if bucket is None or rkey is None:
            return {
                "status": "error",
                "call_id": call_id or "",
                "result": None,
                "error": {
                    "code": "unknown_request",
                    "message": "找不到要取消的原生提问请求。",
                },
                "rpc_frame": None,
            }
        if bucket == "completed":
            rec = self.completed[rkey]
            if rec["terminal_state"] in ("cancelled", "stopped", "resolved"):
                return {
                    "status": "duplicate",
                    "call_id": rec["call_id"],
                    "result": None,
                    "error": rec["receipt"].get("error"),
                    "rpc_frame": None,
                }
            return {
                "status": "error",
                "call_id": rec["call_id"],
                "result": None,
                "error": {
                    "code": "already_replied",
                    "message": "该提问已回包，不能再取消。",
                },
                "rpc_frame": None,
            }

        entry = self.pending[rkey]
        rpc_frame = (
            {
                "id": entry["request_id"],
                "error": {
                    "code": ERR_CANCELLED,
                    "message": reason,
                    "data": {"code": "cancelled", "call_id": entry["call_id"]},
                },
            }
            if send_rpc_error
            else None
        )
        receipt = {
            "status": "cancelled",
            "call_id": entry["call_id"],
            "result": None,
            "error": {"code": "cancelled", "message": reason},
        }
        self._finish_entry(
            rkey,
            entry,
            terminal_state="cancelled",
            terminal_code="cancelled",
            terminal_message="该提问已取消，不能再回包。",
            receipt=receipt,
            rpc_frame=rpc_frame,
        )
        if rpc_frame is not None:
            self._emit_rpc(rpc_frame)
        return {**receipt, "rpc_frame": rpc_frame}

    def resolve(self, params: dict) -> dict | None:
        """Handle Codex serverRequest/resolved without sending an RPC reply."""
        if not isinstance(params, dict):
            return None
        rid = params.get("requestId")
        if not _valid_request_id(rid):
            return None
        thread_id = params.get("threadId", params.get("conversationId"))
        if self.thread_id and isinstance(thread_id, str) and thread_id and thread_id != self.thread_id:
            return None
        rkey = _request_key(rid)
        entry = self.pending.get(rkey)
        if not entry:
            return None
        turn_id = params.get("turnId")
        if isinstance(turn_id, str) and turn_id and entry["turn_id"] and turn_id != entry["turn_id"]:
            return None
        receipt = {
            "status": "cancelled",
            "call_id": entry["call_id"],
            "result": None,
            "error": {
                "code": "resolved_by_server",
                "message": "Codex 服务端已撤回该提问请求。",
            },
        }
        self._finish_entry(
            rkey,
            entry,
            terminal_state="resolved",
            terminal_code="resolved_by_server",
            terminal_message="Codex 服务端已撤回该提问请求，不能再回包。",
            receipt=receipt,
        )
        return {**receipt, "rpc_frame": None}

    def stop(
        self,
        reason: str = "本轮已停止。",
        *,
        send_rpc_error: bool = False,
    ) -> list[dict]:
        """Stop the turn: close all pending questions and reject future requests/replies."""
        self.stopping = True
        closed = []
        for rkey, entry in list(self.pending.items()):
            rpc_frame = (
                {
                    "id": entry["request_id"],
                    "error": {
                        "code": ERR_CANCELLED,
                        "message": reason,
                        "data": {"code": "stopped", "call_id": entry["call_id"]},
                    },
                }
                if send_rpc_error
                else None
            )
            receipt = {
                "status": "cancelled",
                "call_id": entry["call_id"],
                "result": None,
                "error": {"code": "stopped", "message": reason},
            }
            self._finish_entry(
                rkey,
                entry,
                terminal_state="stopped",
                terminal_code="stopped",
                terminal_message="本轮已停止，答复不会回包。",
                receipt=receipt,
                rpc_frame=rpc_frame,
            )
            if rpc_frame is not None:
                self._emit_rpc(rpc_frame)
            closed.append({**receipt, "rpc_frame": rpc_frame})
        return closed
