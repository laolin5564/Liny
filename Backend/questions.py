"""Structured ask_user validation, identity, and legacy trailer parsing.

No provider, storage or dispatch dependencies.
"""

from __future__ import annotations

import copy
import hashlib
import json
import re


ACTION = "ask_user"
PROTOCOL_VERSION = 1
VALID_STATUSES = frozenset({"ok", "waiting", "error", "cancelled", "duplicate"})
VALID_DELIVERIES = frozenset({"live", "queue"})
ALLOWED_ROLES = frozenset(
    {"host", "assistant", "lead", "main", "primary", "solo", "summarizer", "coordinator"}
)
FORBIDDEN_ARG_KEYS = frozenset(
    {"project_id", "session_id", "task_id", "attempt_id", "call_id", "role", "binding", "engine"}
)
ALLOWED_ARG_KEYS = frozenset({"questions", "header", "title"})
ALLOWED_QUESTION_KEYS = frozenset(
    {"id", "question", "options", "allow_free_text", "allowFreeText", "free_text", "freeText", "header"}
)
ALLOWED_OPTION_KEYS = frozenset({"id", "label", "description"})
MAX_QUESTIONS = 20
MAX_OPTIONS = 20
MAX_ID_LENGTH = 128

_DELIVERY_ALIASES = {
    "live": "live",
    "native": "live",
    "realtime": "live",
    "queue": "queue",
    "queued": "queue",
    "continuation": "queue",
    "persistent": "queue",
}
_VERSION_KEYS = (
    "orchestrationVersion",
    "_orchestrationVersion",
    "protocolVersion",
    "_protocolVersion",
    "requestVersion",
    "_requestVersion",
)
_STRUCTURED_FLAGS = ("structuredControl", "_structuredControl", "_structuredQuestion")
_CONTROL_CHARS = re.compile(r"[\x00-\x1f\x7f\ud800-\udfff]")

# Fallback registry used only when handle(action, args, binding) is called without
# an explicit turn/state container. Bound callers always pass turn/state or go
# through answer_queue.
_DEFAULT_STATE: dict[str, dict] = {}
_DEFAULT_CALL_OWNERS: dict[str, str] = {}


def reset_state() -> None:
    """Clear in-memory fallback state used by standalone handle() calls in tests."""
    _DEFAULT_STATE.clear()
    _DEFAULT_CALL_OWNERS.clear()


def is_legacy_turn(turn: dict) -> bool:
    """Return True only when a turn is explicitly legacy or an unversioned historical record."""
    if not isinstance(turn, dict):
        return False
    for key in ("legacyMarkup", "_legacyMarkup"):
        if isinstance(turn.get(key), bool):
            return turn[key]
    for key in _VERSION_KEYS:
        value = turn.get(key)
        if type(value) is int:
            return value <= 0
    if any(turn.get(key) is True for key in _STRUCTURED_FLAGS):
        return False
    if isinstance(turn.get("_askCalls"), dict):
        return False
    return True


def guidance(turn: dict) -> str:
    if not isinstance(turn, dict) or turn.get("_parent") or not is_legacy_turn(turn):
        return ""
    return (
        "能继续就直接做，不额外请示。仅当缺少用户决定或必要信息、无法继续时，"
        "在回复末尾按以下格式逐行提问，每行一个问题，可省略 options，不加代码围栏。\n"
        'LINY_QUESTION {"question":"...","options":["...","..."]}'
    )


def receipt(status: str, call_id: str = "", *, result=None, error: str = "") -> dict:
    if status not in VALID_STATUSES:
        raise ValueError(f"不支持的回执状态：{status}")
    return {
        "status": status,
        "call_id": call_id if isinstance(call_id, str) else "",
        "result": copy.deepcopy(result) if result is not None else None,
        "error": error or "",
    }


def _clean_text(value) -> str:
    if not isinstance(value, str) or _CONTROL_CHARS.search(value):
        return ""
    return value.strip()


def _clean_id(value, *, max_len: int = MAX_ID_LENGTH) -> str:
    text = _clean_text(value)
    if not text or len(text) > max_len:
        return ""
    return text


def _clean_attempt(value) -> str:
    if type(value) is int and value >= 0:
        return str(value)
    return _clean_id(value)


def _resolve_delivery(binding: dict, explicit: str | None = None) -> str:
    raw = explicit
    if raw is None:
        raw = binding.get("delivery")
    if raw is None:
        raw = binding.get("response_mode")
    if raw is not None:
        if not isinstance(raw, str):
            raise ValueError("提问投递模式格式无效。")
        mapped = _DELIVERY_ALIASES.get(raw.strip().lower())
        if not mapped:
            raise ValueError(f"不支持的提问投递模式：{raw}")
        return mapped
    caps = binding.get("capabilities")
    if isinstance(caps, dict):
        if (caps.get("native_ask") or caps.get("live_ask")) and (
            binding.get("native_request_id") or binding.get("live_channel")
        ):
            return "live"
    return "queue"


def validate_binding(binding: dict, *, delivery: str | None = None) -> dict:
    if not isinstance(binding, dict):
        raise ValueError("缺少有效的调用绑定信息。")
    project_id = _clean_text(binding.get("project_id"))
    session_id = _clean_id(binding.get("session_id"), max_len=256)
    task_id = _clean_id(binding.get("task_id"), max_len=256)
    attempt_id = _clean_attempt(binding.get("attempt_id"))
    call_id = _clean_id(binding.get("call_id"), max_len=256)
    role = _clean_text(binding.get("role")).lower()
    if not project_id:
        raise ValueError("调用绑定缺少有效的 project_id。")
    if not session_id:
        raise ValueError("调用绑定缺少有效的 session_id。")
    if not task_id:
        raise ValueError("调用绑定缺少有效的 task_id。")
    if not attempt_id:
        raise ValueError("调用绑定缺少有效的 attempt_id。")
    if not call_id:
        raise ValueError("调用绑定缺少有效的 call_id。")
    if not role or role not in ALLOWED_ROLES:
        raise PermissionError("当前角色无权向用户提问。")
    resolved_delivery = _resolve_delivery(binding, explicit=delivery)
    normalized = {
        "project_id": project_id,
        "session_id": session_id,
        "task_id": task_id,
        "attempt_id": attempt_id,
        "call_id": call_id,
        "role": role,
        "delivery": resolved_delivery,
    }
    native_req = binding.get("native_request_id")
    if native_req is not None:
        cleaned_req = _clean_id(native_req, max_len=256)
        if not cleaned_req:
            raise ValueError("调用绑定中的 native_request_id 无效。")
        normalized["native_request_id"] = cleaned_req
    turn_id = binding.get("turn_id")
    if turn_id is not None:
        cleaned_turn = _clean_id(turn_id, max_len=256)
        if not cleaned_turn:
            raise ValueError("调用绑定中的 turn_id 无效。")
        normalized["turn_id"] = cleaned_turn
    return normalized


def _parse_bool_flag(raw: dict, keys: tuple[str, ...], default: bool) -> bool:
    found = [k for k in keys if k in raw and raw[k] is not None]
    if not found:
        return default
    values = []
    for key in found:
        val = raw[key]
        if not isinstance(val, bool):
            raise ValueError(f"字段 {key} 必须为布尔值。")
        values.append(val)
    if len(set(values)) > 1:
        raise ValueError("自由输入开关参数存在冲突。")
    return values[0]


def _normalize_options(raw_options) -> tuple[list[str], dict[str, str]]:
    if raw_options is None:
        return [], {}
    if not isinstance(raw_options, list):
        raise ValueError("options 必须为数组。")
    if len(raw_options) > MAX_OPTIONS:
        raise ValueError(f"单个问题的选项数量不能超过 {MAX_OPTIONS} 项。")
    labels: list[str] = []
    seen: set[str] = set()
    details: dict[str, str] = {}
    for entry in raw_options:
        if isinstance(entry, str):
            label = _clean_text(entry)
            if not label:
                raise ValueError("选项文本不能为空且不能包含控制字符。")
            description = ""
        elif isinstance(entry, dict):
            unknown = set(entry) - ALLOWED_OPTION_KEYS
            if unknown:
                raise ValueError(f"选项包含不支持的字段：{', '.join(sorted(unknown))}。")
            label = _clean_text(entry.get("label"))
            if not label:
                raise ValueError("选项对象必须提供有效的 label。")
            raw_desc = entry.get("description")
            if raw_desc is None or raw_desc == "":
                description = ""
            else:
                description = _clean_text(raw_desc)
                if not description:
                    raise ValueError("选项 description 不能包含控制字符。")
            raw_opt_id = entry.get("id")
            if raw_opt_id is not None and not _clean_id(raw_opt_id):
                raise ValueError("选项 id 格式无效。")
        else:
            raise ValueError("选项必须为字符串或包含 label 的对象。")
        if label not in seen:
            seen.add(label)
            labels.append(label)
        if description and label not in details:
            details[label] = description
    return labels, details


def validate_args(args: dict) -> dict:
    if not isinstance(args, dict):
        raise ValueError("ask_user 参数必须为对象。")
    forged = set(args) & FORBIDDEN_ARG_KEYS
    if forged:
        raise ValueError(f"业务参数不能包含引擎身份字段：{', '.join(sorted(forged))}。")
    unknown_top = set(args) - ALLOWED_ARG_KEYS
    if unknown_top:
        raise ValueError(f"ask_user 参数包含不支持的字段：{', '.join(sorted(unknown_top))}。")
    raw_questions = args.get("questions")
    if not isinstance(raw_questions, list) or not raw_questions:
        raise ValueError("args.questions 必须为非空数组。")
    if len(raw_questions) > MAX_QUESTIONS:
        raise ValueError(f"单次最多提出 {MAX_QUESTIONS} 个问题。")

    top_header = ""
    for key in ("header", "title"):
        if key in args and args[key] is not None:
            cleaned = _clean_text(args[key])
            if not cleaned:
                raise ValueError(f"字段 {key} 不能为空或包含控制字符。")
            top_header = cleaned
            break

    items = []
    seen_ids: set[str] = set()
    for index, raw in enumerate(raw_questions):
        if not isinstance(raw, dict):
            raise ValueError(f"第 {index + 1} 个问题必须为对象。")
        unknown = set(raw) - ALLOWED_QUESTION_KEYS
        if unknown:
            raise ValueError(
                f"第 {index + 1} 个问题包含不支持的字段：{', '.join(sorted(unknown))}。"
            )
        qid = _clean_id(raw.get("id"))
        if not qid:
            raise ValueError(f"第 {index + 1} 个问题缺少有效的稳定 id。")
        if qid in seen_ids:
            raise ValueError(f"问题 id 重复：{qid}。")
        seen_ids.add(qid)

        question = _clean_text(raw.get("question"))
        if question in ("", "...", "…"):
            raise ValueError(f"问题 {qid} 缺少有效的题目内容。")
        options, option_details = _normalize_options(raw.get("options"))
        allow_free_text = _parse_bool_flag(
            raw, ("allow_free_text", "allowFreeText", "free_text", "freeText"), True
        )
        if not options and not allow_free_text:
            raise ValueError(f"问题 {qid} 没有可选项，必须允许自由输入。")

        header = ""
        if "header" in raw and raw["header"] is not None:
            header = _clean_text(raw["header"])
            if not header:
                raise ValueError(f"问题 {qid} 的 header 格式无效。")

        entry = {
            "id": qid,
            "question": question,
            "options": options,
            "allow_free_text": allow_free_text,
        }
        if header:
            entry["header"] = header
        if option_details:
            entry["option_details"] = option_details
        items.append(entry)

    result = {"questions": items}
    if top_header:
        result["header"] = top_header
    return result


def record_id(binding: dict, question_id: str) -> str:
    """Stable per-(project, session, task, attempt, call, question_id) record key."""
    identity = json.dumps(
        [
            binding["project_id"],
            binding["session_id"],
            binding["task_id"],
            binding["attempt_id"],
            binding["call_id"],
            question_id,
        ],
        separators=(",", ":"),
        ensure_ascii=False,
    ).encode()
    return hashlib.sha256(identity).hexdigest()[:32]


def call_fingerprint(action: str, normalized_args: dict, delivery: str) -> str:
    payload = json.dumps(
        [action, delivery, normalized_args],
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
    ).encode()
    return hashlib.sha256(payload).hexdigest()


def build_records(binding: dict, normalized_args: dict) -> list[dict]:
    built = []
    for item in normalized_args["questions"]:
        row = {
            "id": record_id(binding, item["id"]),
            "questionId": item["id"],
            "question": item["question"],
            "options": list(item["options"]),
            "allowFreeText": item["allow_free_text"],
            "delivery": binding["delivery"],
            "callId": binding["call_id"],
            "attemptId": binding["attempt_id"],
            "sessionId": binding["session_id"],
            "taskId": binding["task_id"],
            "projectId": binding["project_id"],
        }
        if item.get("header"):
            row["header"] = item["header"]
        if item.get("option_details"):
            row["optionDetails"] = dict(item["option_details"])
        if binding.get("native_request_id"):
            row["nativeRequestId"] = binding["native_request_id"]
        if binding.get("turn_id"):
            row["turnId"] = binding["turn_id"]
        built.append(row)
    return built


def _identity_tuple(record: dict) -> tuple[str, str, str, str]:
    return (
        record["project_id"],
        record["session_id"],
        record["task_id"],
        record["attempt_id"],
    )


def _public_question_view(row: dict) -> dict:
    view = {
        "id": row.get("questionId") or row["id"],
        "record_id": row["id"],
        "question": row["question"],
        "options": list(row.get("options", [])),
        "allow_free_text": bool(row.get("allowFreeText", True)),
        "delivery": row.get("delivery", "queue"),
    }
    if row.get("header"):
        view["header"] = row["header"]
    if row.get("optionDetails"):
        view["option_details"] = dict(row["optionDetails"])
    return view


def _answer_view(row: dict) -> dict:
    return {
        "id": row.get("questionId") or row["id"],
        "record_id": row["id"],
        "question": row["question"],
        "answer": row.get("answer", ""),
        "dismissed": bool(row.get("dismissed")),
        "cancelled": bool(row.get("cancelled")),
    }


def build_call_result(turn: dict, call_rec: dict) -> dict:
    by_id = {q["id"]: q for q in turn.get("questions", []) if isinstance(q, dict) and "id" in q}
    ordered = [by_id[rid] for rid in call_rec.get("question_ids", []) if rid in by_id]
    answers = {}
    items = []
    pending_count = 0
    answered_count = 0
    dismissed_count = 0
    for row in ordered:
        entry = _answer_view(row)
        items.append(entry)
        answers[entry["id"]] = entry
        if row.get("answer"):
            answered_count += 1
        elif row.get("dismissed") or row.get("cancelled"):
            dismissed_count += 1
        else:
            pending_count += 1
    result = {
        "mode": call_rec["delivery"],
        "project_id": call_rec["project_id"],
        "session_id": call_rec["session_id"],
        "task_id": call_rec["task_id"],
        "attempt_id": call_rec["attempt_id"],
        "call_id": call_rec["call_id"],
        "questions": [_public_question_view(row) for row in ordered],
        "answers": answers,
        "items": items,
        "pending_count": pending_count,
        "answered_count": answered_count,
        "dismissed_count": dismissed_count,
        "deduplicated": bool(call_rec.get("deduplicated")),
    }
    if call_rec.get("native_request_id"):
        result["native_request_id"] = call_rec["native_request_id"]
    if call_rec.get("turn_id"):
        result["turn_id"] = call_rec["turn_id"]
    if call_rec.get("response_jid"):
        result["response_jid"] = call_rec["response_jid"]
    return result


def duplicate_receipt(turn: dict, call_rec: dict) -> dict:
    result = build_call_result(turn, call_rec)
    result["original_status"] = call_rec["status"]
    return receipt("duplicate", call_rec["call_id"], result=result, error=call_rec.get("error", ""))


def _same_attempt_question(existing: dict, binding: dict) -> bool:
    if existing.get("cancelled"):
        return False
    return (
        existing.get("sessionId") == binding["session_id"]
        and existing.get("taskId") == binding["task_id"]
        and existing.get("attemptId") == binding["attempt_id"]
        and existing.get("projectId") == binding["project_id"]
    )


def register_call(
    turn: dict,
    norm_binding: dict,
    norm_args: dict,
    *,
    call_owners: dict[str, str] | None = None,
) -> tuple[dict, bool]:
    """Validate and register one ask_user call onto `turn`.

    Returns (receipt_dict, mutated).
    """
    call_id = norm_binding["call_id"]
    task_id = norm_binding["task_id"]
    attempt_id = norm_binding["attempt_id"]
    delivery = norm_binding["delivery"]
    fingerprint = call_fingerprint(ACTION, norm_args, delivery)

    if call_owners is not None:
        owner = call_owners.get(call_id)
        if owner is not None and owner != task_id:
            return receipt("error", call_id, error="调用标识已绑定到其他任务。"), False

    calls = turn.setdefault("_askCalls", {})
    existing_call = calls.get(call_id)
    if existing_call is not None:
        if _identity_tuple(existing_call) != _identity_tuple(norm_binding):
            return receipt("error", call_id, error="调用标识已绑定到其他会话或尝试。"), False
        if existing_call.get("fingerprint") != fingerprint:
            return receipt("error", call_id, error="同一调用标识不能更改参数。"), False
        return duplicate_receipt(turn, existing_call), False

    retired = turn.get("_retiredAttempts") or []
    if attempt_id in retired:
        return receipt("cancelled", call_id, error="该执行尝试已过期，未创建问题。"), False
    active_attempt = turn.get("_activeAttempt")
    if active_attempt and active_attempt != attempt_id:
        has_active_live = any(
            isinstance(c, dict)
            and c.get("delivery") == "live"
            and c.get("status") == "waiting"
            and c.get("attempt_id") == active_attempt
            for c in calls.values()
        )
        if has_active_live:
            return receipt("error", call_id, error="当前任务存在其他未结束的执行尝试。"), False

    phase = turn.get("phase")
    if phase in {"stopping", "cancelled"}:
        return receipt("cancelled", call_id, error="任务已取消或正在停止，未创建问题。"), False
    if phase == "error":
        return receipt("error", call_id, error="任务已失败，无法提交问题。"), False
    if delivery == "live" and phase is not None and phase != "run":
        return receipt("error", call_id, error="原生实时提问仅在任务运行期间可用。"), False
    if delivery == "queue" and turn.get("responseJID"):
        return receipt("error", call_id, error="原任务已进入答复接续，无法追加新问题。"), False

    existing_rows = turn.get("questions") if isinstance(turn.get("questions"), list) else []
    by_qid: dict[str, dict] = {}
    by_text: dict[tuple[str, str], dict] = {}
    for row in existing_rows:
        if not isinstance(row, dict) or not _same_attempt_question(row, norm_binding):
            continue
        if row.get("questionId"):
            by_qid[row["questionId"]] = row
        by_text[(row.get("delivery", "queue"), row.get("question", ""))] = row

    candidate_records = build_records(norm_binding, norm_args)
    new_rows: list[dict] = []
    option_updates: list[tuple[dict, list[str], dict[str, str]]] = []
    question_ids: list[str] = []
    question_map: dict[str, str] = {}
    deduplicated = False

    for cand in candidate_records:
        raw_id = cand["questionId"]
        same_id = by_qid.get(raw_id)
        if same_id is not None:
            if same_id.get("question") != cand["question"]:
                return receipt("error", call_id, error=f"同一次尝试中题目 {raw_id} 的内容冲突。"), False
            if same_id.get("delivery", "queue") != delivery:
                return receipt("error", call_id, error=f"题目 {raw_id} 已以其他投递模式登记。"), False
            merged_options = list(dict.fromkeys([*same_id.get("options", []), *cand["options"]]))
            merged_details = {**same_id.get("optionDetails", {}), **cand.get("optionDetails", {})}
            if not same_id.get("answer") and not same_id.get("dismissed"):
                option_updates.append((same_id, merged_options, merged_details))
            question_ids.append(same_id["id"])
            question_map[raw_id] = same_id["id"]
            deduplicated = True
            continue

        same_text = by_text.get((delivery, cand["question"]))
        if same_text is not None:
            merged_options = list(dict.fromkeys([*same_text.get("options", []), *cand["options"]]))
            merged_details = {**same_text.get("optionDetails", {}), **cand.get("optionDetails", {})}
            if not same_text.get("answer") and not same_text.get("dismissed"):
                option_updates.append((same_text, merged_options, merged_details))
            question_ids.append(same_text["id"])
            question_map[raw_id] = same_text["id"]
            deduplicated = True
            continue

        new_rows.append(cand)
        question_ids.append(cand["id"])
        question_map[raw_id] = cand["id"]

    for target, merged_options, merged_details in option_updates:
        target["options"] = merged_options
        if merged_details:
            target["optionDetails"] = merged_details

    if new_rows:
        turn["questions"] = [*existing_rows, *new_rows]
    elif "questions" not in turn:
        turn["questions"] = list(existing_rows)

    turn["_structuredQuestion"] = True
    turn["_explicitQuestion"] = True
    turn["_activeAttempt"] = attempt_id

    by_record_id = {q["id"]: q for q in turn["questions"] if isinstance(q, dict) and "id" in q}
    all_settled = all(
        by_record_id[rid].get("answer")
        or by_record_id[rid].get("dismissed")
        or by_record_id[rid].get("cancelled")
        for rid in question_ids
        if rid in by_record_id
    )
    status = "ok" if (delivery == "live" and all_settled) else "waiting"

    call_rec = {
        "action": ACTION,
        "call_id": call_id,
        "project_id": norm_binding["project_id"],
        "session_id": norm_binding["session_id"],
        "task_id": task_id,
        "attempt_id": attempt_id,
        "role": norm_binding["role"],
        "delivery": delivery,
        "fingerprint": fingerprint,
        "status": status,
        "question_ids": question_ids,
        "question_map": question_map,
        "deduplicated": deduplicated,
        "replied": status == "ok",
        "error": "",
    }
    if norm_binding.get("native_request_id"):
        call_rec["native_request_id"] = norm_binding["native_request_id"]
    if norm_binding.get("turn_id"):
        call_rec["turn_id"] = norm_binding["turn_id"]
    calls[call_id] = call_rec
    if call_owners is not None:
        call_owners[call_id] = task_id

    result = build_call_result(turn, call_rec)
    call_rec["result"] = copy.deepcopy(result)
    return receipt(status, call_id, result=result), True


def handle(
    action: str,
    args: dict,
    binding: dict,
    *,
    turn: dict | None = None,
    state: dict | None = None,
    delivery: str | None = None,
) -> dict:
    """Structured control entry for ask_user."""
    call_id = binding.get("call_id", "") if isinstance(binding, dict) and isinstance(binding.get("call_id"), str) else ""
    if action != ACTION:
        return receipt("error", call_id, error=f"不支持的动作：{action}")
    try:
        norm_binding = validate_binding(binding, delivery=delivery)
    except (ValueError, PermissionError) as exc:
        return receipt("error", call_id, error=str(exc))

    call_id = norm_binding["call_id"]
    target = turn if turn is not None else state
    if target is not None:
        if not isinstance(target, dict):
            return receipt("error", call_id, error="目标任务记录格式无效。")
        if target.get("_parent"):
            return receipt("error", call_id, error="内部子任务无权向用户提问。")
        if target.get("jid") and target["jid"] != norm_binding["task_id"]:
            return receipt("error", call_id, error="调用绑定与目标任务不一致。")
        if target.get("sid") and target["sid"] != norm_binding["session_id"]:
            return receipt("error", call_id, error="调用绑定与目标会话不一致。")
        if target.get("project") and str(target["project"]) != norm_binding["project_id"]:
            return receipt("error", call_id, error="调用绑定与目标项目不一致。")

    try:
        norm_args = validate_args(args)
    except ValueError as exc:
        return receipt("error", call_id, error=str(exc))

    owners = None
    if target is None:
        task_key = norm_binding["task_id"]
        owner = _DEFAULT_CALL_OWNERS.get(call_id)
        if owner is not None and owner != task_key:
            return receipt("error", call_id, error="调用标识已绑定到其他任务。")
        target = _DEFAULT_STATE.setdefault(
            task_key,
            {
                "jid": task_key,
                "sid": norm_binding["session_id"],
                "project": norm_binding["project_id"],
                "orchestrationVersion": PROTOCOL_VERSION,
                "questions": [],
            },
        )
        owners = _DEFAULT_CALL_OWNERS

    out, _ = register_call(target, norm_binding, norm_args, call_owners=owners)
    return out


_MARKER = re.compile(r" {0,3}LINY_QUESTION[ \t]+(.+)")
_FENCE = re.compile(r" {0,3}(`{3,}|~{3,})")
_EXAMPLE = re.compile(
    r"(?:示例|举例|例如|样例|引用|日志|命令输出|格式如下|\b(?:example|sample|log|output|quote))"
    r"(?:如下|为)?[：:\s]*$",
    re.I,
)


def _in_example(lines, stop):
    """A trailer inside an unclosed fence is still source text, even at EOF."""
    fence = previous = ""
    for i in range(stop):
        raw = lines[i]
        line = raw.strip()
        if not line:
            continue
        previous = line
        if fence:
            if line.startswith(fence) and not line.strip(fence[0]):
                fence = ""
        elif match := _FENCE.match(raw):
            fence = match[1]
    return bool(fence or _EXAMPLE.search(previous))


def _field(value):
    if not isinstance(value, str) or _CONTROL_CHARS.search(value):
        return ""
    return value.strip()


def _parse(payload):
    try:
        item = json.loads(payload)
    except (ValueError, RecursionError):
        return None
    if not isinstance(item, dict):
        return None
    question = _field(item.get("question"))
    options = item.get("options", [])
    if question in ("", "...", "…") or not isinstance(options, list):
        return None
    choices = list(dict.fromkeys(_field(value) for value in options))
    return (question, choices) if "" not in choices else None


# For models that answer without the protocol, a question mark alone is never enough.
_REQUEST = re.compile(
    r"^(?:(?:请(?:问)?[你您]?(?:能否|可以|能)?|[你您]?(?:能否|可否|能不能)|(?:我|还)?需要[你您])"
    r"(?:提供|补充|告诉我|告知|给出|指定|选择|选定|上传|填写|明确)(?:一下)?"
    r"|(?:please|(?:can|could|would) you(?: please)?|i need you to)\s+"
    r"(?:provide|share|send|tell me|specify|choose|select|pick|upload|supply|clarify)\s+(?!if\b))",
    re.I,
)
_CHOICE = re.compile(
    r"^(?:(?:请(?:问|确认)|[你您](?:希望|想|要|偏好|倾向|选)|需要[你您]确认)"
    r".*(?:还是|或者|哪[个种项一套份条款])"
    r"|which\b.*\b(?:(?:do|would) you (?:want|prefer|choose|like)|should (?:i|we))\b"
    r"|(?:do you (?:want|prefer)|would you prefer|please confirm)\b.*\b(?:or|which)\b)",
    re.I,
)
_OFFER = re.compile(
    r"需要我|(?:是否|要不要|希望我|想让我)(?:现在|再|还要|还需要)?继续"
    r"|(?:if|whether) (?:you|i) (?:would like|want|need|should continue)\b"
    r"|(?:want|like) me to (?:continue|proceed)\b",
    re.I,
)


def _direct(raw):
    if raw.startswith(("    ", "\t")) or raw.lstrip().startswith((">", "`", "“", '"')):
        return None
    line = raw.strip()
    if "LINY_QUESTION" in line:
        return None
    last = re.split(r"(?<=[。！？])\s*(?=\S)|(?<=[.!?])\s+(?=\S)", line)[-1]
    if _OFFER.search(last):
        return None
    request = _REQUEST.match(last)
    if request and last[request.end() :].strip(" \t。？?!！."):
        return last, []
    if _CHOICE.match(last) and (
        last.endswith(("？", "?"))
        or last.lower().startswith(("请确认", "please confirm"))
    ):
        return last, []
    return None


def _trailer(lines, *, allow_plain=False):
    """Only the trailing marker rows, or one unambiguous last sentence."""
    rows = []
    for i in reversed(range(len(lines))):
        line = lines[i].rstrip("\r\n")
        if not line.strip():
            continue
        match = _MARKER.fullmatch(line)
        if match:
            rows.append((i, _parse(match[1])))
            continue
        if not rows and allow_plain:
            rows.append((i, _direct(line)))
        break
    if not any(item for _, item in rows) or _in_example(lines, rows[-1][0]):
        return []
    return [(i, item) for i, item in reversed(rows) if item]


def public_blocks(blocks):
    return [
        block for block in blocks
        if isinstance(block, dict)
        and block.get("kind") == "text"
        and block.get("role", "assistant") == "assistant"
        and not block.get("hidden")
        and block.get("state", "ok") == "ok"
        and isinstance(block.get("body"), str)
    ]


def extract_legacy(turn: dict) -> list[dict]:
    """Explicit legacy body parser for historical turns recorded before structured ask_user."""
    if (
        not isinstance(turn, dict)
        or turn.get("phase") != "done"
        or turn.get("_parent")
        or turn.get("error")
    ):
        return []
    jid, blocks = turn.get("jid"), turn.get("blocks")
    if not isinstance(jid, str) or not jid.strip() or not isinstance(blocks, list):
        return []
    text = "\n".join(block["body"] for block in public_blocks(blocks))
    return records(jid, _trailer(text.splitlines(), allow_plain=True))


def extract(turn: dict, *, legacy: bool | None = None) -> list[dict]:
    """Extract questions from a turn. Legacy body parsing is disabled for versioned turns."""
    use_legacy = is_legacy_turn(turn) if legacy is None else bool(legacy)
    if not use_legacy:
        return []
    return extract_legacy(turn)


def _grouped(rows):
    """Use the same first-seen question and option order on screen and in replies."""
    unique = {}
    for index, (question, choices) in rows:
        positions, options = unique.setdefault(question, ([], {}))
        positions.append(index)
        options.update(dict.fromkeys(choices))
    return unique


def records(jid, rows):
    results = []
    for question, (_, choices) in _grouped(rows).items():
        options = list(choices)
        identity = json.dumps([jid, question, options], separators=(",", ":")).encode()
        key = hashlib.sha256(identity).hexdigest()[:32]
        results.append({"id": key, "question": question, "options": options})
    return results


def _display_lines(lines):
    grouped = _grouped(_trailer(lines))
    for question, (positions, options) in grouped.items():
        index = positions[0]
        raw = lines[index]
        ending = raw[len(raw.rstrip("\r\n")) :]
        lines[index] = (ending or "\n").join(
            [question, *("• " + item for item in options)]
        ) + ending
        for duplicate in positions[1:]:
            lines[duplicate] = ""
    return bool(grouped)


def display_blocks(blocks):
    """Render the public trailer once, retaining block boundaries and earlier examples."""
    visible = public_blocks(blocks)
    if not any("LINY_QUESTION" in block["body"] for block in visible):
        return False
    lines, ends = [], []
    for block in visible:
        lines.extend(block["body"].splitlines(keepends=True))
        ends.append(len(lines))
    if not _display_lines(lines):
        return False
    offset = 0
    for block, end in zip(visible, ends):
        block["body"] = "".join(lines[offset:end])
        offset = end
    return True


def display_text(body: str) -> str:
    if not isinstance(body, str):
        return ""
    if "LINY_QUESTION" not in body:
        return body
    lines = body.splitlines(keepends=True)
    _display_lines(lines)
    return "".join(lines)


def reply_prompt(source: dict, question: dict, answer: str, *, others=()) -> str:
    def quote(value):
        return "\n".join("> " + line for line in value.splitlines())

    parts = [
        "请在原会话中根据这条答复继续处理下方指定的任务。即使已有更新消息，答复也只针对所列问题。",
        f"原任务 {source.get('jid', '')}\n"
        + quote(source.get("prompt") or "见原任务附件"),
    ]
    if source.get("assignment"):
        parts.append("原分工\n" + quote(source["assignment"]))
    for item, value in [(question, answer), *others]:
        qid = item.get("questionId") or item.get("id", "")
        parts.append(f"原问题 {qid}\n" + quote(item["question"]))
        if item.get("options"):
            parts.append(
                "原选项\n"
                + quote(
                    "\n".join(
                        f"{n}. {option}" for n, option in enumerate(item["options"], 1)
                    )
                )
            )
        parts.append("用户答复\n" + value.strip())
    return "\n\n".join(parts)
