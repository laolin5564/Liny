"""Wire contract, structured task status, sources and summaries for team flows."""

from __future__ import annotations

import copy
from pathlib import PurePosixPath
import re
import time

import answer_queue
import competition
import team_brief
import workflow

PROTOCOL_VERSION = 1
_HEX_ID = re.compile(r"[0-9a-f]{32}")
_CONTROL_CHARS = re.compile(r"[\x00-\x1f\x7f-\x9f\ud800-\udfff]")

ROLES = ("host", "planner", "member", "summarizer")
_ROLE_ALIASES = {"worker": "member"}

ROLE_ACTIONS = {
    "host": frozenset(
        {
            "ask_user",
            "propose_team",
            "submit_plan",
            "send_message",
            "get_workspace",
            "get_context",
            "get_workflow",
            "task_status",
        }
    ),
    "planner": frozenset(
        {
            "ask_user",
            "submit_plan",
            "get_workspace",
            "get_context",
            "get_workflow",
            "task_status",
        }
    ),
    "member": frozenset(
        {
            "ask_user",
            "send_message",
            "get_workspace",
            "get_context",
            "get_workflow",
            "task_status",
        }
    ),
    "summarizer": frozenset(
        {
            "ask_user",
            "get_workspace",
            "get_context",
            "get_workflow",
            "task_status",
        }
    ),
}

ACTIVE_PHASES = frozenset(
    {
        "waiting",
        "queued",
        "prepare",
        "upload",
        "run",
        "offline",
        "receive",
        "merge",
        "verify",
        "stopping",
    }
)
TERMINAL_PHASES = frozenset({"done", "error", "cancelled"})
ALL_PHASES = ACTIVE_PHASES | TERMINAL_PHASES
RECEIPT_STATUSES = frozenset({"ok", "waiting", "error", "cancelled", "duplicate"})

TRANSITIONS = {
    "waiting": frozenset({"prepare", "cancelled", "error"}),
    "queued": frozenset(
        {"prepare", "upload", "run", "receive", "merge", "verify", "cancelled", "error"}
    ),
    "prepare": frozenset({"upload", "run", "stopping", "cancelled", "error"}),
    "upload": frozenset({"run", "offline", "stopping", "cancelled", "error"}),
    "run": frozenset(
        {
            "offline",
            "receive",
            "merge",
            "verify",
            "upload",
            "stopping",
            "done",
            "cancelled",
            "error",
        }
    ),
    "offline": frozenset({"run", "upload", "receive", "stopping", "cancelled", "error"}),
    "receive": frozenset({"merge", "verify", "done", "stopping", "cancelled", "error"}),
    "merge": frozenset({"verify", "done", "stopping", "cancelled", "error"}),
    "verify": frozenset({"done", "stopping", "cancelled", "error"}),
    "stopping": frozenset({"cancelled", "error", "done"}),
    "done": frozenset(),
    "cancelled": frozenset(),
    "error": frozenset(),
}
RECOVERY_TARGETS = frozenset({"queued", "waiting", "prepare", "receive", "merge"})

_ALLOWED_STATUS_ARGS = frozenset(
    {
        "task_id",
        "member_id",
        "include_sources",
        "include_summary",
        "include_tasks",
        "phase",
    }
)
_IDENTITY_KEYS = frozenset(
    {"project_id", "session_id", "attempt_id", "call_id", "role", "group_id"}
)


def _explicit_read_only(task: dict) -> bool | None:
    has_snake = "read_only" in task and task["read_only"] is not None
    has_camel = "readOnly" in task and task["readOnly"] is not None
    if not has_snake and not has_camel:
        return None
    values = []
    if has_snake:
        val = task["read_only"]
        if not isinstance(val, bool):
            raise ValueError("只读属性必须为布尔值。")
        values.append(val)
    if has_camel:
        val = task["readOnly"]
        if not isinstance(val, bool):
            raise ValueError("只读属性必须为布尔值。")
        values.append(val)
    if len(values) == 2 and values[0] != values[1]:
        raise ValueError("只读属性冲突。")
    return values[0]


def _normalize_scope(value: object) -> str:
    if not isinstance(value, str) or not value.strip() or _CONTROL_CHARS.search(value):
        raise ValueError("工作范围请填写项目内的相对路径。")
    path = PurePosixPath(value.strip())
    if path.is_absolute() or ".." in path.parts:
        raise ValueError("工作范围请填写项目内的相对路径。")
    return path.as_posix()


def is_read_only(task: dict, *, allow_legacy_prefix: bool = False) -> bool:
    """Resolve read-only task attribute without relying on text prefixes for new tasks."""
    if not isinstance(task, dict):
        raise ValueError("任务记录格式无效。")
    explicit = _explicit_read_only(task)
    if explicit is not None:
        return explicit
    if task.get("mode") == "ask":
        return True
    if allow_legacy_prefix:
        label = task.get("assignment") or task.get("body") or ""
        if isinstance(label, str) and label.lstrip(" 【[（(").startswith("只读"):
            return True
    return False


def effective_mode(
    task: dict, *, parent_mode: str | None = None, allow_legacy_prefix: bool = False
) -> str:
    if is_read_only(task, allow_legacy_prefix=allow_legacy_prefix) or parent_mode == "ask":
        return "ask"
    mode = task.get("mode") or parent_mode or "edit"
    if mode not in ("ask", "edit", "agent"):
        raise ValueError("任务执行模式无效。")
    return mode


def validate_task_attributes(task: dict, *, allow_legacy_prefix: bool = False) -> dict:
    """Validate structured read-only, mode and write-scope invariants."""
    read_only = is_read_only(task, allow_legacy_prefix=allow_legacy_prefix)
    mode = effective_mode(task, allow_legacy_prefix=allow_legacy_prefix)
    raw_scopes = task.get("write_scopes") if "write_scopes" in task else task.get("writeScopes", [])
    if raw_scopes is None:
        raw_scopes = []
    if not isinstance(raw_scopes, list):
        raise ValueError("写入范围必须为路径列表。")
    scopes = list(dict.fromkeys(_normalize_scope(item) for item in raw_scopes))
    if read_only and scopes:
        raise ValueError("只读任务不能声明写入路径。")
    if read_only and task.get("teamFlow") == "competition":
        raise ValueError("竞赛成员独立提交方案，请选择编辑或开发模式。")
    return {"read_only": read_only, "mode": mode, "write_scopes": scopes}


def routing(message: dict) -> dict:
    name = message.get("teamFlow")
    inputs = message.get("teamInputs", [])
    if name is None and "teamInputs" not in message:
        return {}
    read_only = _explicit_read_only(message)
    if (
        name not in ("relay", "synthesis", "review", "competition")
        or not message.get("groupID")
        or "steerTo" in message
        or not isinstance(inputs, list)
        or not all(isinstance(jid, str) and _HEX_ID.fullmatch(jid) for jid in inputs)
        or message["jid"] in inputs
        or len(set(inputs)) != len(inputs)
    ):
        raise ValueError("协作方式或前序任务编号不正确。")
    if read_only is True:
        raw_scopes = message.get("write_scopes") if "write_scopes" in message else message.get("writeScopes")
        if isinstance(raw_scopes, list) and raw_scopes:
            raise ValueError("只读任务不能声明写入路径。")
    if name == "competition":
        if inputs or message.get("mode") == "ask" or read_only is True:
            raise ValueError("竞赛成员独立提交方案，请选择编辑或开发模式。")
        result = {
            "teamFlow": name,
            "teamInputs": [],
            "verificationCommand": competition.command_for(message.get("verificationCommand")),
        }
        if read_only is not None:
            result["readOnly"] = read_only
        return result
    result = {"teamFlow": name, "teamInputs": inputs}
    if read_only is not None:
        result["readOnly"] = read_only
    return result


def resolved(source, turns):
    """Only explicit answers can continue a blocked task; manual retries remain separate."""
    seen = set()
    while source.get("responseJID"):
        jid = source["responseJID"]
        nxt = turns.get(jid)
        if (
            not nxt
            or jid in seen
            or nxt.get("questionSource") != source["jid"]
            or any(nxt.get(k) != source.get(k) for k in ("project", "sid", "groupID", "teamFlow"))
        ):
            raise ValueError("问题答复和原任务不匹配。")
        seen.add(jid)
        source = nxt
    return source


def sources_for(turn: dict, turns: dict) -> list[dict]:
    """Match exact attempts, never the latest result in the session or project."""
    sources = []
    sessions = {turn["sid"]}
    inputs = turn.get("teamInputs", [])
    prefix = []
    for jid in inputs:
        source = turns.get(jid)
        if not source:
            raise ValueError("找不到前序任务，请检查本组成员是否都已发出。")
        source = resolved(source, turns)
        expected = []
        if turn["teamFlow"] == "relay":
            expected = prefix
        elif turn["teamFlow"] == "review":
            expected = prefix[:1]
        # A waiting member follows a clarification. Once the brief is saved,
        # its inputs identify exactly what the member read, even if the author
        # later answers another question and produces a different result.
        actual = source.get("teamInputs", [])
        if "_teamBrief" not in source and actual != expected:
            actual = [resolved(turns[j], turns)["jid"] if j in turns else j for j in actual]
        if (
            source["sid"] in sessions
            or source["project"] != turn["project"]
            or source.get("groupID") != turn["groupID"]
            or source.get("teamFlow") != turn["teamFlow"]
            or actual != expected
        ):
            raise ValueError("前序任务的项目、分组或接力顺序不匹配。")
        sessions.add(source["sid"])
        sources.append(source)
        prefix.append(source["jid"])
    return sources


def public_source(source: dict) -> dict:
    """Pending paths must exclude batches already identical on the client Mac."""
    row = {key: value for key, value in source.items() if not key.startswith("_")}
    # An interrupted preview is stored as done so its files stay reviewable.
    # Only the handoff should classify this attempt as an incomplete delivery.
    if row.get("phase") == "done" and row.get("interrupted"):
        row["phase"] = "error"
    row["sourceAssignment"] = row.get("assignment", "")
    if source.get("merge") in {"preview", "partial", "conflict"} and "_batches" in source:
        row["pendingPaths"] = workflow._remaining(source)
    if source.get("merge") == "undoConflict":
        row["revertedPaths"] = [
            path
            for batch in source.get("_batches", {}).values()
            if batch["status"] == "reverted"
            for path in batch.get("paths", [])
        ]
    return row


def attachments_for(turn: dict, sources: list[dict]) -> list[dict]:
    result = list(turn.get("attachments") or [])
    seen = {item["id"] for item in result}
    for source in sources:
        for block in source.get("blocks") or []:
            if block.get("kind") == "steer" and block.get("state") == "sent":
                for item in block.get("attachments") or []:
                    # The recipient already received upstream images on the initial turn.
                    if turn.get("questionSource") and item["kind"] == "image":
                        continue
                    if item["id"] not in seen:
                        seen.add(item["id"])
                        result.append(item)
    return result


def snapshot_id(base) -> str:
    # Same byte and executable-bit identity used for existing mini snapshots.
    import transport

    try:
        return transport._tree_digest(base)
    except (ValueError, OSError, RuntimeError):
        # A local CLI may support symlinks outside the mini sync format.
        return ""


def normalize_role(role: object) -> str:
    if not isinstance(role, str) or not role.strip():
        raise ValueError("协作角色无效。")
    key = _ROLE_ALIASES.get(role.strip(), role.strip())
    if key not in ROLE_ACTIONS:
        raise ValueError(f"未知的协作角色：{role}")
    return key


def role_for(turn: dict, *, parent: dict | None = None) -> str:
    if turn.get("_planning"):
        return "planner"
    if turn.get("_parent"):
        return "member"
    if turn.get("teamwork") == "plan":
        return "planner"
    flow = turn.get("teamFlow")
    inputs = turn.get("teamInputs") or []
    if flow == "synthesis" and inputs:
        return "summarizer"
    if flow == "review" and len(inputs) > 1:
        return "summarizer"
    if turn.get("_children"):
        if turn.get("_step") != "delegate" and any(
            isinstance(b, dict) and b.get("kind") == "subagent" for b in turn.get("blocks") or []
        ):
            return "summarizer"
        return "host"
    if flow in ("relay", "review", "competition") or (turn.get("groupID") and parent is not None):
        return "member"
    if turn.get("groupID"):
        return "member"
    return "host"


def can_perform(role: object, action: object) -> bool:
    try:
        normalized = normalize_role(role)
    except ValueError:
        return False
    return isinstance(action, str) and action in ROLE_ACTIONS[normalized]


def require_permission(role: object, action: object) -> str:
    normalized = normalize_role(role)
    if not isinstance(action, str) or action not in ROLE_ACTIONS[normalized]:
        raise PermissionError(f"角色 {normalized} 无权执行动作 {action}。")
    return normalized


def attempt_id_for(turn: dict) -> str:
    value = turn.get("_attemptID")
    if isinstance(value, str) and value.strip():
        return value
    return f"{turn['jid']}:1"


def is_recoverable(turn: dict) -> bool:
    if turn.get("phase") != "error":
        return False
    if turn.get("_step") in {"receive", "merge"}:
        return True
    return bool(turn.get("recoverable"))


def can_transition(
    current: str, target: str, *, recover: bool = False, read_only: bool = False
) -> bool:
    if current not in ALL_PHASES or target not in ALL_PHASES:
        return False
    if read_only and target in {"receive", "merge"}:
        return False
    if recover:
        return current == "error" and target in RECOVERY_TARGETS
    return target in TRANSITIONS[current]


def _receipt(status: str, call_id: str = "", result=None, error=None) -> dict:
    return {
        "status": status,
        "call_id": call_id,
        "result": result,
        "error": error,
    }


def _error(code: str, message: str) -> dict:
    return {"code": code, "message": message}


def _non_empty_str(value: object) -> bool:
    return isinstance(value, str) and bool(value.strip()) and not _CONTROL_CHARS.search(value)


def transition(
    turn: dict,
    target: str,
    *,
    attempt_id: str | None = None,
    call_id: str | None = None,
    recover: bool = False,
    error: str | None = None,
    files: list | None = None,
    written: list | None = None,
    interrupted: bool | None = None,
    ended: float | None = None,
    now: float | None = None,
) -> dict:
    """Validate and apply a structured task state transition with receipt semantics."""
    cid = call_id or ""
    if call_id is not None and not _non_empty_str(call_id):
        return _receipt("error", "", None, _error("invalid_args", "调用标识无效。"))
    if target not in ALL_PHASES:
        return _receipt("error", cid, None, _error("invalid_args", f"未知的任务状态：{target}"))
    if attempt_id is not None and not _non_empty_str(attempt_id):
        return _receipt("error", cid, None, _error("invalid_args", "执行尝试标识无效。"))
    try:
        read_only = is_read_only(turn)
    except ValueError as exc:
        return _receipt("error", cid, None, _error("invalid_task", str(exc)))

    active_attempt = attempt_id_for(turn)
    retired = list(turn.get("_retiredAttempts") or [])
    receipt_store = turn.setdefault("_transitionReceipts", {})

    fingerprint = {
        "target": target,
        "attempt_id": attempt_id or active_attempt,
        "recover": bool(recover),
        "error": error,
        "files": copy.deepcopy(files),
        "written": copy.deepcopy(written),
        "interrupted": interrupted,
    }
    if cid and cid in receipt_store:
        prior = receipt_store[cid]
        if prior["fingerprint"] != fingerprint:
            return _receipt(
                "error",
                cid,
                None,
                _error("call_conflict", "同一调用标识不能用于不同的状态变更。"),
            )
        cached = copy.deepcopy(prior["receipt"])
        cached["status"] = "duplicate"
        if isinstance(cached.get("result"), dict):
            cached["result"]["changed"] = False
        return cached

    if not recover and attempt_id is not None:
        if attempt_id != active_attempt or attempt_id in retired:
            return _receipt(
                "error",
                cid,
                None,
                _error("stale_receipt", "回执对应的执行尝试已过期，已忽略。"),
            )
    if recover and attempt_id is not None:
        if attempt_id == active_attempt or attempt_id in retired:
            return _receipt(
                "error",
                cid,
                None,
                _error("stale_receipt", "恢复任务必须使用新的执行尝试标识。"),
            )

    current = turn.get("phase", "")
    if current == "cancelled":
        if target == "cancelled" and not recover:
            res = {
                "task_id": turn["jid"],
                "attempt_id": active_attempt,
                "previous_phase": "cancelled",
                "phase": "cancelled",
                "changed": False,
                "read_only": read_only,
                "recovery_count": int(turn.get("_recoveryCount", 0)),
            }
            out = _receipt("duplicate", cid, res, None)
            if cid:
                receipt_store[cid] = {"fingerprint": fingerprint, "receipt": copy.deepcopy(out)}
            return out
        return _receipt(
            "cancelled",
            cid,
            None,
            _error("task_cancelled", "任务已取消，忽略后续状态变更。"),
        )

    if current == "done" and target == "done" and not recover:
        if (
            (files is not None and files != turn.get("files", []))
            or (written is not None and written != turn.get("written", []))
            or (interrupted is not None and bool(interrupted) != bool(turn.get("interrupted", False)))
        ):
            return _receipt(
                "error",
                cid,
                None,
                _error("completion_conflict", "任务已完成，不能使用冲突结果覆盖原交付。"),
            )
        res = {
            "task_id": turn["jid"],
            "attempt_id": active_attempt,
            "previous_phase": "done",
            "phase": "done",
            "changed": False,
            "read_only": read_only,
            "recovery_count": int(turn.get("_recoveryCount", 0)),
        }
        out = _receipt("duplicate", cid, res, None)
        if cid:
            receipt_store[cid] = {"fingerprint": fingerprint, "receipt": copy.deepcopy(out)}
        return out

    if read_only:
        if target in {"receive", "merge"}:
            return _receipt(
                "error",
                cid,
                None,
                _error("read_only_violation", "只读任务不能进入接收或合并阶段。"),
            )
        if (
            (files and len(files) > 0)
            or (written and len(written) > 0)
            or (target == "done" and (turn.get("files") or turn.get("written")))
        ):
            return _receipt(
                "error",
                cid,
                None,
                _error("read_only_violation", "只读任务不能产出文件修改。"),
            )

    if not can_transition(current, target, recover=recover, read_only=read_only):
        return _receipt(
            "error",
            cid,
            None,
            _error("invalid_transition", f"不能从 {current} 状态转换到 {target}。"),
        )

    if recover:
        if active_attempt not in retired:
            retired.append(active_attempt)
        turn["_retiredAttempts"] = retired
        count = int(turn.get("_recoveryCount", 0)) + 1
        turn["_recoveryCount"] = count
        new_attempt = attempt_id or f"{turn['jid']}:{count + 1}"
        if new_attempt == active_attempt or new_attempt in retired:
            return _receipt(
                "error",
                cid,
                None,
                _error("stale_receipt", "恢复任务必须使用新的执行尝试标识。"),
            )
        turn["_attemptID"] = new_attempt
        turn["error"] = ""
        turn["ended"] = 0
        turn["interrupted"] = False
        active_attempt = new_attempt
    else:
        turn.setdefault("_attemptID", active_attempt)

    turn["phase"] = target
    if error is not None:
        turn["error"] = error
    elif target == "done" and not interrupted:
        turn["error"] = ""
    if files is not None:
        turn["files"] = copy.deepcopy(files)
    if written is not None:
        turn["written"] = list(written)
    if interrupted is not None:
        turn["interrupted"] = bool(interrupted)
    if target in TERMINAL_PHASES:
        turn["ended"] = ended if ended is not None else (now if now is not None else time.time())

    result = {
        "task_id": turn["jid"],
        "attempt_id": active_attempt,
        "previous_phase": current,
        "phase": target,
        "changed": True,
        "read_only": read_only,
        "recovery_count": int(turn.get("_recoveryCount", 0)),
    }
    out = _receipt("ok", cid, result, None)
    if cid:
        receipt_store[cid] = {"fingerprint": fingerprint, "receipt": copy.deepcopy(out)}
    return out


def _latest_verification(turn: dict) -> dict | None:
    rows = turn.get("verifications")
    if not isinstance(rows, list) or not rows:
        return None
    last = rows[-1]
    if not isinstance(last, dict):
        return None
    return {
        "id": last.get("id", ""),
        "state": last.get("state", ""),
        "exit_code": last.get("exitCode"),
        "source": last.get("source", ""),
        "host": last.get("host", ""),
        "started": last.get("started", 0),
        "ended": last.get("ended", 0),
    }


def _file_entries(row: dict) -> list[dict]:
    result = []
    for item in row.get("files") or []:
        if not isinstance(item, dict) or not isinstance(item.get("path"), str):
            continue
        result.append(
            {
                "path": item["path"],
                "kind": item.get("kind", ""),
                "plus": item.get("plus", 0),
                "minus": item.get("minus", 0),
                "binary": bool(item.get("binary", False)),
            }
        )
    return result


def _transferable_blocks(row: dict) -> list[dict]:
    items = []
    for block in row.get("blocks") or []:
        if not isinstance(block, dict):
            continue
        kind, state = block.get("kind"), block.get("state")
        if kind == "text":
            body = block.get("body")
            if isinstance(body, str) and body.strip():
                items.append({"kind": "text", "text": body.strip("\n")})
        elif kind in ("consult", "subagent") and state == "ok":
            detail = block.get("detail")
            if isinstance(detail, str) and detail.strip():
                entry = {"kind": kind, "text": detail.strip("\n")}
                if isinstance(block.get("name"), str) and block["name"]:
                    entry["name"] = block["name"]
                if isinstance(block.get("provider"), str) and block["provider"]:
                    entry["provider"] = block["provider"]
                items.append(entry)
        elif kind == "steer" and state == "sent":
            body = block.get("body")
            if isinstance(body, str) and body.strip():
                items.append({"kind": "steer", "text": body.strip("\n")})
    return items


def _attachment_summary(item: dict) -> dict:
    return {
        k: item[k]
        for k in ("id", "kind", "name")
        if k in item and isinstance(item[k], str)
    }


def task_state(
    turn: dict,
    turns: dict | None = None,
    *,
    role: str | None = None,
    allow_legacy_prefix: bool = False,
) -> dict:
    """Return a clean, public, JSON-serializable snapshot of a task's structured state."""
    pub = public_source(turn)
    phase = turn.get("phase", "")
    interrupted = bool(turn.get("interrupted", False))
    delivery_phase = "error" if (phase == "done" and interrupted) else phase
    read_only = is_read_only(turn, allow_legacy_prefix=allow_legacy_prefix)
    mode = effective_mode(turn, allow_legacy_prefix=allow_legacy_prefix)
    parent = turns.get(turn["_parent"]) if turns and turn.get("_parent") else None
    resolved_role = normalize_role(role) if role is not None else role_for(turn, parent=parent)
    raw_scopes = turn.get("write_scopes") if "write_scopes" in turn else turn.get("writeScopes") or []
    write_scopes = [] if read_only else [s for s in raw_scopes if isinstance(s, str)]
    changed_paths = [f["path"] for f in _file_entries(turn)]
    latest_check = _latest_verification(turn)
    usable = not interrupted and team_brief.has_result(pub)
    state = {
        "task_id": turn["jid"],
        "session_id": turn["sid"],
        "project_id": turn["project"],
        "group_id": turn.get("groupID", ""),
        "parent_task_id": turn.get("_parent", ""),
        "attempt_id": attempt_id_for(turn),
        "recovery_count": int(turn.get("_recoveryCount", 0)),
        "flow": turn.get("teamFlow", ""),
        "role": resolved_role,
        "phase": phase,
        "delivery_phase": delivery_phase,
        "terminal": phase in TERMINAL_PHASES,
        "read_only": read_only,
        "mode": mode,
        "provider": turn.get("provider", ""),
        "model": turn.get("liveModel") or turn.get("model", ""),
        "requested_model": turn.get("model", ""),
        "bot_id": turn.get("botID", ""),
        "bot_name": turn.get("botName", ""),
        "assignment": turn.get("assignment", ""),
        "write_scopes": write_scopes,
        "inputs": list(turn.get("teamInputs") or []),
        "missing_inputs": list(turn.get("teamMissing") or []),
        "inherited_attachments": list(turn.get("teamInherited") or []),
        "snapshot_id": turn.get("teamSnapshot", ""),
        "has_result": usable,
        "interrupted": interrupted,
        "recoverable": is_recoverable(turn),
        "merge_state": turn.get("merge", "none"),
        "changed_paths": changed_paths,
        "written_paths": list(turn.get("written") or []),
        "conflict_paths": list(turn.get("conflicts") or []),
        "pending_paths": list(pub.get("pendingPaths") or []),
        "reverted_paths": list(pub.get("revertedPaths") or []),
        "verification": latest_check,
        "error": turn.get("error", ""),
        "merge_error": turn.get("mergeError", ""),
        "started": turn.get("started", 0),
        "ended": turn.get("ended", 0),
    }
    if turn.get("memberID"):
        state["member_id"] = turn["memberID"]
    if turn.get("revisionOf"):
        state["revision_of"] = turn["revisionOf"]
    if turn.get("revisionCheck"):
        state["revision_check"] = turn["revisionCheck"]
    return state


def _card_phase(card: dict) -> str:
    state = card.get("state", "busy")
    if state == "ok":
        return "done"
    if state == "error":
        return "error"
    if state == "stopped":
        return "cancelled"
    crew_status = card.get("crewStatus", "")
    if crew_status in {"等待前置任务", "等待领取"}:
        return "waiting"
    if crew_status == "等待重连":
        return "offline"
    if crew_status == "接收改动":
        return "receive"
    if crew_status == "正在停止":
        return "stopping"
    if crew_status == "准备执行":
        return "prepare"
    return "run"


def subtask_states(
    parent: dict, turns: dict | None = None, *, allow_legacy_prefix: bool = False
) -> list[dict]:
    """Return structured status entries for a parent turn's subagents/pool tasks."""
    cards = {
        b["id"]: b
        for b in parent.get("blocks") or []
        if isinstance(b, dict) and b.get("kind") == "subagent" and isinstance(b.get("id"), str)
    }
    items = []
    for rec in parent.get("_children") or []:
        jid = rec["jid"]
        member = rec.get("member") or {}
        card = cards.get(jid, {})
        child = turns.get(jid) if turns else None
        if child is not None:
            entry = task_state(child, turns, role="member", allow_legacy_prefix=allow_legacy_prefix)
            entry["member_id"] = member.get("memberID", "")
            entry["dependencies"] = list(member.get("dependencies") or [])
            if not entry["write_scopes"] and not entry["read_only"]:
                entry["write_scopes"] = list(member.get("writeScopes") or [])
            if card:
                entry["crew_status"] = card.get("crewStatus", "")
                entry["merge_state"] = card.get("mergeState", entry["merge_state"])
                entry["scope_warning"] = card.get("scopeWarning", "")
            if rec.get("seat") is not None:
                entry["seat"] = rec["seat"]
            items.append(entry)
            continue
        combined = {**member, **({"mode": "ask"} if parent.get("mode") == "ask" else {})}
        read_only = is_read_only(combined, allow_legacy_prefix=allow_legacy_prefix)
        phase = _card_phase(card) if card else "waiting"
        entry = {
            "task_id": jid,
            "session_id": rec.get("sid", ""),
            "project_id": parent["project"],
            "group_id": parent.get("groupID", ""),
            "parent_task_id": parent["jid"],
            "member_id": member.get("memberID", ""),
            "attempt_id": f"{jid}:{card.get('attempts', 1)}",
            "recovery_count": max(0, int(card.get("attempts", 1)) - 1),
            "flow": "pool" if parent.get("_seats") or parent.get("swarm") else "delegation",
            "role": "member",
            "phase": phase,
            "delivery_phase": phase,
            "terminal": phase in TERMINAL_PHASES,
            "read_only": read_only,
            "mode": "ask" if read_only else parent.get("mode", "edit"),
            "provider": card.get("provider") or member.get("provider", ""),
            "model": card.get("name") or member.get("model", ""),
            "requested_model": member.get("model", ""),
            "bot_id": "",
            "bot_name": "",
            "assignment": card.get("body") or member.get("assignment", ""),
            "dependencies": list(member.get("dependencies") or []),
            "write_scopes": [] if read_only else list(member.get("writeScopes") or []),
            "inputs": list(member.get("dependencies") or []),
            "missing_inputs": [],
            "inherited_attachments": [],
            "snapshot_id": parent.get("teamSnapshot", ""),
            "has_result": card.get("state") == "ok",
            "interrupted": False,
            "recoverable": False,
            "crew_status": card.get("crewStatus", ""),
            "merge_state": card.get("mergeState", "none"),
            "changed_paths": list(card.get("changedPaths") or []),
            "written_paths": [],
            "conflict_paths": [],
            "pending_paths": [],
            "reverted_paths": [],
            "scope_warning": card.get("scopeWarning", ""),
            "verification": None,
            "error": card.get("detail", "") if card.get("state") == "error" else "",
            "merge_error": card.get("mergeDetail", "") if card.get("mergeState") in {"conflict", "error", "blocked"} else "",
            "started": parent.get("started", 0),
            "ended": 0,
        }
        if rec.get("seat") is not None:
            entry["seat"] = rec["seat"]
        items.append(entry)
    return items


def _awaiting_answer(source: dict, deleted: set) -> bool:
    return (
        source.get("sid") not in deleted
        and bool(source.get("_explicitQuestion") or source.get("questionOnly"))
        and bool(answer_queue.pending(source))
    )


def _resolved_public_rows(turn: dict, turns: dict, *, deleted_sessions=()) -> list[dict]:
    deleted = set(deleted_sessions)
    rows = []
    for source in sources_for(turn, turns):
        if source["sid"] in deleted and answer_queue.pending(source):
            source = dict(source, phase="cancelled", blocks=[], files=[], written=[], conflicts=[])
        row = public_source(source)
        if _awaiting_answer(source, deleted):
            row["awaitingAnswer"] = True
        rows.append(row)
    return rows


def _source_item_from_row(row: dict, index: int, *, allow_legacy_prefix: bool = False) -> dict:
    usable = team_brief.has_result(row)
    read_only = is_read_only(row, allow_legacy_prefix=allow_legacy_prefix)
    data = {
        "order": index,
        "task_id": row["jid"],
        "session_id": row.get("sid", ""),
        "project_id": row.get("project", ""),
        "group_id": row.get("groupID", ""),
        "flow": row.get("teamFlow", ""),
        "phase": row.get("phase", ""),
        "has_result": usable,
        "read_only": read_only,
        "mode": effective_mode(row, allow_legacy_prefix=allow_legacy_prefix),
        "provider": row.get("provider", ""),
        "model": row.get("liveModel") or row.get("model", ""),
        "requested_model": row.get("model", ""),
        "bot_id": row.get("botID", ""),
        "bot_name": row.get("botName", ""),
        "assignment": row.get("sourceAssignment", row.get("assignment", "")),
        "snapshot_id": row.get("teamSnapshot", ""),
        "merge_state": row.get("merge", "none"),
        "merge_error": row.get("mergeError", ""),
        "files": _file_entries(row),
        "written_paths": list(row.get("written") or []),
        "conflict_paths": list(row.get("conflicts") or []),
        "pending_paths": list(row.get("pendingPaths") or []),
        "reverted_paths": list(row.get("revertedPaths") or []),
        "content": _transferable_blocks(row),
        "error": row.get("error", "") if row.get("phase") == "error" else "",
        "verification": _latest_verification(row),
    }
    return {"source": "team_flow", "kind": "team_source", "data": data}


def structured_sources(
    turn: dict,
    turns: dict,
    *,
    deleted_sessions=(),
    allow_legacy_prefix: bool = False,
) -> list[dict]:
    """Build provenance-tagged {source, kind, data} items for upstream sources."""
    if turn.get("teamInputs"):
        rows = _resolved_public_rows(turn, turns, deleted_sessions=deleted_sessions)
        return [
            _source_item_from_row(row, index, allow_legacy_prefix=allow_legacy_prefix)
            for index, row in enumerate(rows, 1)
        ]
    if turn.get("_parent") and turn["_parent"] in turns:
        parent = turns[turn["_parent"]]
        rec = next((r for r in parent.get("_children") or [] if r["jid"] == turn["jid"]), None)
        if not rec:
            return []
        deps = list(rec.get("member", {}).get("dependencies") or [])
        if not deps:
            return []
        by_member = {r["member"]["memberID"]: r for r in parent.get("_children") or []}
        cards = {
            b["id"]: b
            for b in parent.get("blocks") or []
            if isinstance(b, dict) and b.get("kind") == "subagent"
        }
        items = []
        for index, dep_id in enumerate(deps, 1):
            dep_rec = by_member.get(dep_id)
            if not dep_rec:
                continue
            child = turns.get(dep_rec["jid"])
            if child is not None:
                items.append(
                    _source_item_from_row(
                        public_source(child), index, allow_legacy_prefix=allow_legacy_prefix
                    )
                )
            else:
                card = cards.get(dep_rec["jid"], {})
                member = dep_rec.get("member") or {}
                read_only = is_read_only(member, allow_legacy_prefix=allow_legacy_prefix)
                items.append(
                    {
                        "source": "team_flow",
                        "kind": "team_source",
                        "data": {
                            "order": index,
                            "task_id": dep_rec["jid"],
                            "member_id": dep_id,
                            "session_id": dep_rec.get("sid", ""),
                            "project_id": parent["project"],
                            "group_id": parent.get("groupID", ""),
                            "flow": "pool" if parent.get("_seats") or parent.get("swarm") else "delegation",
                            "phase": _card_phase(card),
                            "has_result": card.get("state") == "ok",
                            "read_only": read_only,
                            "mode": "ask" if read_only else parent.get("mode", "edit"),
                            "provider": card.get("provider") or member.get("provider", ""),
                            "model": card.get("name") or member.get("model", ""),
                            "requested_model": member.get("model", ""),
                            "assignment": card.get("body") or member.get("assignment", ""),
                            "merge_state": card.get("mergeState", "none"),
                            "changed_paths": list(card.get("changedPaths") or []),
                            "content": (
                                [{"kind": "text", "text": card["detail"]}]
                                if card.get("state") == "ok" and card.get("detail")
                                else []
                            ),
                            "error": card.get("detail", "") if card.get("state") == "error" else "",
                        },
                    }
                )
        return items
    return []


def _file_overlaps(entries: list[dict]) -> list[dict]:
    by_path: dict[str, list[dict]] = {}
    for entry in entries:
        reverted = set(entry.get("reverted_paths") or [])
        paths = [
            f["path"]
            for f in entry.get("files") or []
            if isinstance(f, dict) and isinstance(f.get("path"), str)
        ] or list(entry.get("changed_paths") or [])
        for path in dict.fromkeys(paths):
            if entry.get("merge_state") == "reverted" or path in reverted:
                continue
            by_path.setdefault(path, []).append(
                {
                    "task_id": entry["task_id"],
                    "bot_name": entry.get("bot_name", ""),
                    "provider": entry.get("provider", ""),
                    "merge_state": entry.get("merge_state", "none"),
                }
            )
    return [
        {"path": path, "tasks": owners}
        for path, owners in by_path.items()
        if len(owners) > 1
    ]


def _group_members(turn: dict, turns: dict, *, deleted_sessions=()) -> list[dict]:
    deleted = set(deleted_sessions)
    group_id = turn.get("groupID")
    if not group_id:
        return []
    members = [
        row
        for row in turns.values()
        if row.get("project") == turn.get("project")
        and row.get("groupID") == group_id
        and row.get("sid") not in deleted
    ]
    members.sort(key=lambda r: (r.get("started", 0), r["jid"]))
    return members


def summary_data(
    turn: dict,
    turns: dict,
    *,
    deleted_sessions=(),
    allow_legacy_prefix: bool = False,
) -> dict:
    """Build structured summary data for synthesis, review, relay, competition or delegation."""
    if turn.get("teamInputs"):
        rows = _resolved_public_rows(turn, turns, deleted_sessions=deleted_sessions)
        source_items = [
            _source_item_from_row(row, index, allow_legacy_prefix=allow_legacy_prefix)
            for index, row in enumerate(rows, 1)
        ]
        entries = [item["data"] for item in source_items]
        flow = turn.get("teamFlow", "")
        effective_flow = flow
        if flow == "review":
            effective_flow = "relay" if len(rows) == 1 else "synthesis"

        pending_ids = [
            r["jid"]
            for r in rows
            if r.get("phase") not in TERMINAL_PHASES or r.get("awaitingAnswer")
        ]
        usable = sum(1 for r, e in zip(rows, entries) if not r.get("awaitingAnswer") and e["has_result"])
        failed = sum(1 for r in rows if r.get("phase") == "error")
        cancelled = sum(1 for r in rows if r.get("phase") == "cancelled")
        empty = sum(
            1
            for r, e in zip(rows, entries)
            if r.get("phase") == "done" and not r.get("awaitingAnswer") and not e["has_result"]
        )
        missing_ids = [
            r["jid"]
            for r, e in zip(rows, entries)
            if r.get("awaitingAnswer") or not e["has_result"]
        ]
        snapshots = list(dict.fromkeys(r["teamSnapshot"] for r in rows if r.get("teamSnapshot")))
        attachments = attachments_for(turn, rows)
        base_count = len(turn.get("attachments") or [])
        inherited = [_attachment_summary(a) for a in attachments[base_count:]]

        ready = not pending_ids
        can_proceed = False
        block_reason = ""
        if not ready:
            block_reason = "前序任务尚未完成。"
        elif effective_flow == "relay" and not entries[-1]["has_result"]:
            block_reason = "上一位成员没有交付可用结果，接力未继续。"
        elif usable == 0:
            block_reason = "成员均未交付可用结果，未调用汇总模型。"
        else:
            can_proceed = True

        return {
            "flow": flow,
            "handoff_flow": effective_flow,
            "group_id": turn.get("groupID", ""),
            "task_id": turn["jid"],
            "project_id": turn["project"],
            "ready": ready,
            "can_proceed": can_proceed,
            "block_reason": block_reason,
            "total_count": len(entries),
            "usable_count": usable,
            "failed_count": failed,
            "cancelled_count": cancelled,
            "empty_count": empty,
            "pending_count": len(pending_ids),
            "pending_ids": pending_ids,
            "missing_ids": missing_ids,
            "snapshot_ids": snapshots,
            "snapshot_mismatch": len(snapshots) > 1,
            "overlaps": _file_overlaps(entries),
            "inherited_attachments": inherited,
            "sources": entries,
        }

    if turn.get("_children"):
        subtasks = subtask_states(turn, turns, allow_legacy_prefix=allow_legacy_prefix)
        pending_ids = [s["task_id"] for s in subtasks if not s["terminal"]]
        usable = sum(1 for s in subtasks if s["has_result"])
        failed = sum(1 for s in subtasks if s["phase"] == "error")
        cancelled = sum(1 for s in subtasks if s["phase"] == "cancelled")
        empty = sum(1 for s in subtasks if s["phase"] == "done" and not s["has_result"])
        missing_ids = [s["task_id"] for s in subtasks if not s["has_result"]]
        ready = not pending_ids
        return {
            "flow": "pool" if turn.get("_seats") or turn.get("swarm") else "delegation",
            "handoff_flow": "synthesis",
            "group_id": turn.get("groupID", ""),
            "task_id": turn["jid"],
            "project_id": turn["project"],
            "ready": ready,
            "can_proceed": ready,
            "block_reason": "" if ready else "协作成员尚未全部结束。",
            "total_count": len(subtasks),
            "usable_count": usable,
            "failed_count": failed,
            "cancelled_count": cancelled,
            "empty_count": empty,
            "pending_count": len(pending_ids),
            "pending_ids": pending_ids,
            "missing_ids": missing_ids,
            "snapshot_ids": [turn["teamSnapshot"]] if turn.get("teamSnapshot") else [],
            "snapshot_mismatch": False,
            "overlaps": _file_overlaps(subtasks),
            "inherited_attachments": [],
            "host_share": turn.get("_hostShare", ""),
            "plan_error": turn.get("_planError", ""),
            "sources": subtasks,
        }

    members = _group_members(turn, turns, deleted_sessions=deleted_sessions)
    flow = turn.get("teamFlow") or "parallel"
    if flow == "competition":
        members = [m for m in members if m.get("teamFlow") == "competition"]
    rows = [public_source(m) for m in members]
    entries = [
        _source_item_from_row(row, index, allow_legacy_prefix=allow_legacy_prefix)["data"]
        for index, row in enumerate(rows, 1)
    ]
    pending_ids = [r["jid"] for r in rows if r.get("phase") not in TERMINAL_PHASES]
    usable = sum(1 for e in entries if e["has_result"])
    failed = sum(1 for r in rows if r.get("phase") == "error")
    cancelled = sum(1 for r in rows if r.get("phase") == "cancelled")
    empty = sum(1 for r, e in zip(rows, entries) if r.get("phase") == "done" and not e["has_result"])
    missing_ids = [r["jid"] for r, e in zip(rows, entries) if not e["has_result"]]
    snapshots = list(dict.fromkeys(r["teamSnapshot"] for r in rows if r.get("teamSnapshot")))
    ready = not pending_ids
    return {
        "flow": flow,
        "handoff_flow": flow,
        "group_id": turn.get("groupID", ""),
        "task_id": turn["jid"],
        "project_id": turn["project"],
        "ready": ready,
        "can_proceed": ready and (usable > 0 or not entries),
        "block_reason": "" if ready else "本组成员尚未全部完成。",
        "total_count": len(entries),
        "usable_count": usable,
        "failed_count": failed,
        "cancelled_count": cancelled,
        "empty_count": empty,
        "pending_count": len(pending_ids),
        "pending_ids": pending_ids,
        "missing_ids": missing_ids,
        "snapshot_ids": snapshots,
        "snapshot_mismatch": len(snapshots) > 1,
        "overlaps": _file_overlaps(entries),
        "inherited_attachments": [],
        "sources": entries,
    }


def summary_context(
    turn: dict,
    turns: dict,
    *,
    deleted_sessions=(),
    allow_legacy_prefix: bool = False,
) -> dict:
    return {
        "source": "team_flow",
        "kind": "team_summary",
        "data": summary_data(
            turn, turns, deleted_sessions=deleted_sessions, allow_legacy_prefix=allow_legacy_prefix
        ),
    }


def handoff_data(
    turn: dict,
    turns: dict,
    *,
    deleted_sessions=(),
    allow_legacy_prefix: bool = False,
) -> dict:
    """Assemble structured handoff payload for engine.prepare_team and downstream adapters."""
    rows = _resolved_public_rows(turn, turns, deleted_sessions=deleted_sessions)
    sources_ctx = [
        _source_item_from_row(row, index, allow_legacy_prefix=allow_legacy_prefix)
        for index, row in enumerate(rows, 1)
    ]
    summary = summary_data(
        turn, turns, deleted_sessions=deleted_sessions, allow_legacy_prefix=allow_legacy_prefix
    )
    attachments = attachments_for(turn, rows)
    base_len = len(turn.get("attachments") or [])
    inherited_ids = [item["id"] for item in attachments[base_len:]]
    return {
        "flow": summary["handoff_flow"],
        "sources": rows,
        "context": [
            *sources_ctx,
            {"source": "team_flow", "kind": "team_summary", "data": summary},
        ],
        "summary": summary,
        "attachments": attachments,
        "input_ids": [row["jid"] for row in rows],
        "missing_ids": summary["missing_ids"],
        "inherited_ids": inherited_ids,
        "can_proceed": summary["can_proceed"],
        "block_reason": summary["block_reason"],
    }


def _collect_scope(
    caller: dict,
    all_turns: dict,
    *,
    deleted_sessions=(),
) -> tuple[str, list[dict], dict[str, dict], dict[str, dict]]:
    """Collect tasks strictly inside the caller's isolation boundary (project + group/parent/session)."""
    deleted = set(deleted_sessions)
    project = caller["project"]
    by_task: dict[str, dict] = {}
    by_member: dict[str, dict] = {}

    if caller.get("_parent") and caller["_parent"] in all_turns:
        parent = all_turns[caller["_parent"]]
        if parent.get("project") == project and parent.get("sid") not in deleted:
            flow = "pool" if parent.get("_seats") or parent.get("swarm") else "delegation"
            p_state = task_state(parent, all_turns)
            by_task[parent["jid"]] = p_state
            rows = [p_state]
            if parent.get("_planner"):
                planner_rec = parent["_planner"]
                p_turn = all_turns.get(planner_rec["jid"])
                if p_turn is not None:
                    st = task_state(p_turn, all_turns, role="planner")
                    by_task[st["task_id"]] = st
                    rows.append(st)
            for st in subtask_states(parent, all_turns):
                by_task[st["task_id"]] = st
                if st.get("member_id"):
                    by_member[st["member_id"]] = st
                rows.append(st)
            return flow, rows, by_task, by_member

    if caller.get("_children") or caller.get("_planner"):
        flow = "pool" if caller.get("_seats") or caller.get("swarm") else "delegation"
        p_state = task_state(caller, all_turns)
        by_task[caller["jid"]] = p_state
        rows = [p_state]
        if caller.get("_planner"):
            planner_rec = caller["_planner"]
            p_turn = all_turns.get(planner_rec["jid"])
            if p_turn is not None:
                st = task_state(p_turn, all_turns, role="planner")
                by_task[st["task_id"]] = st
                rows.append(st)
        for st in subtask_states(caller, all_turns):
            by_task[st["task_id"]] = st
            if st.get("member_id"):
                by_member[st["member_id"]] = st
            rows.append(st)
        return flow, rows, by_task, by_member

    if caller.get("groupID"):
        members = _group_members(caller, all_turns, deleted_sessions=deleted)
        flow = caller.get("teamFlow") or "parallel"
        rows = []
        for row in members:
            st = task_state(row, all_turns)
            by_task[st["task_id"]] = st
            rows.append(st)
        return flow, rows, by_task, by_member

    # Standalone session scope: isolate to same project and session only.
    same_session = [
        row
        for row in all_turns.values()
        if row.get("project") == project
        and row.get("sid") == caller["sid"]
        and row.get("sid") not in deleted
    ]
    same_session.sort(key=lambda r: (r.get("started", 0), r["jid"]))
    rows = []
    for row in same_session:
        st = task_state(row, all_turns)
        by_task[st["task_id"]] = st
        rows.append(st)
    return caller.get("teamFlow") or "single", rows, by_task, by_member


def _redact_peer_for_member(entry: dict) -> dict:
    """Members see coordination status of peers without private or sensitive details."""
    keep = (
        "task_id",
        "member_id",
        "group_id",
        "parent_task_id",
        "flow",
        "role",
        "phase",
        "delivery_phase",
        "terminal",
        "read_only",
        "mode",
        "provider",
        "model",
        "bot_name",
        "assignment",
        "dependencies",
        "write_scopes",
        "inputs",
        "snapshot_id",
        "has_result",
        "crew_status",
        "merge_state",
        "changed_paths",
        "error",
    )
    return {k: entry[k] for k in keep if k in entry}


def _counts(rows: list[dict]) -> dict:
    return {
        "total": len(rows),
        "waiting": sum(1 for r in rows if r["phase"] == "waiting"),
        "active": sum(1 for r in rows if r["phase"] in ACTIVE_PHASES),
        "done": sum(1 for r in rows if r["phase"] == "done"),
        "error": sum(1 for r in rows if r["phase"] == "error"),
        "cancelled": sum(1 for r in rows if r["phase"] == "cancelled"),
        "read_only": sum(1 for r in rows if r["read_only"]),
    }


def _validate_status_args(args: dict | None) -> dict:
    if args is None:
        return {}
    if not isinstance(args, dict):
        raise ValueError("task_status 参数必须为对象。")
    for key in args:
        if key in _IDENTITY_KEYS:
            raise ValueError(f"参数 {key} 不允许由模型提供，调用身份由引擎绑定。")
        if key not in _ALLOWED_STATUS_ARGS:
            raise ValueError(f"task_status 包含未知参数：{key}")
    normalized: dict = {}
    for key in ("task_id", "member_id"):
        if key in args and args[key] is not None:
            if not _non_empty_str(args[key]):
                raise ValueError(f"参数 {key} 必须为非空字符串。")
            normalized[key] = args[key].strip()
    for key in ("include_sources", "include_summary", "include_tasks"):
        if key in args and args[key] is not None:
            if not isinstance(args[key], bool):
                raise ValueError(f"参数 {key} 必须为布尔值。")
            normalized[key] = args[key]
    if "phase" in args and args["phase"] is not None:
        if not isinstance(args["phase"], str) or args["phase"] not in (ALL_PHASES | {"active", "terminal"}):
            raise ValueError("参数 phase 取值无效。")
        normalized["phase"] = args["phase"]
    return normalized


def _validate_binding(binding: object) -> tuple[dict | None, str, dict | None]:
    if not isinstance(binding, dict):
        return None, "", _error("invalid_binding", "调用身份绑定缺失或格式错误。")
    cid = binding.get("call_id") if isinstance(binding.get("call_id"), str) else ""
    for field in ("project_id", "session_id", "task_id", "attempt_id", "call_id", "role"):
        if not _non_empty_str(binding.get(field)):
            return None, cid, _error("invalid_binding", f"调用身份缺少或无效字段：{field}")
    try:
        role = normalize_role(binding["role"])
    except ValueError as exc:
        return None, cid, _error("invalid_binding", str(exc))
    return (
        {
            "project_id": binding["project_id"].strip(),
            "session_id": binding["session_id"].strip(),
            "task_id": binding["task_id"].strip(),
            "attempt_id": binding["attempt_id"].strip(),
            "call_id": binding["call_id"].strip(),
            "role": role,
        },
        binding["call_id"].strip(),
        None,
    )


def _handle_locked(
    action: str,
    args: dict | None,
    binding: dict,
    all_turns: dict,
    receipts: dict | None,
    deleted_sessions,
) -> dict:
    bound, cid, err = _validate_binding(binding)
    if err is not None:
        return _receipt("error", cid, None, err)
    assert bound is not None
    role = bound["role"]

    if action != "task_status":
        if not can_perform(role, action):
            return _receipt("error", cid, None, _error("forbidden", f"角色 {role} 无权执行动作 {action}。"))
        return _receipt("error", cid, None, _error("unsupported_action", f"team_flow 不处理动作：{action}"))

    if not can_perform(role, action):
        return _receipt("error", cid, None, _error("forbidden", f"角色 {role} 无权执行动作 {action}。"))

    try:
        clean_args = _validate_status_args(args)
    except ValueError as exc:
        return _receipt("error", cid, None, _error("invalid_args", str(exc)))

    caller = all_turns.get(bound["task_id"])
    if caller is None:
        return _receipt("error", cid, None, _error("task_not_found", "找不到绑定对应的当前任务。"))

    if caller.get("project") != bound["project_id"] or caller.get("sid") != bound["session_id"]:
        return _receipt(
            "error",
            cid,
            None,
            _error("source_isolated", "调用身份与任务所属项目或会话不匹配。"),
        )

    deleted = set(deleted_sessions)
    if caller.get("sid") in deleted:
        return _receipt("cancelled", cid, None, _error("session_deleted", "当前会话已删除。"))

    store = receipts if receipts is not None else caller.setdefault("_flowReceipts", {})
    fingerprint = {
        "action": action,
        "args": clean_args,
        "task_id": bound["task_id"],
        "attempt_id": bound["attempt_id"],
        "role": role,
    }
    if cid in store:
        prior = store[cid]
        if prior["fingerprint"] != fingerprint:
            return _receipt(
                "error",
                cid,
                None,
                _error("call_conflict", "同一调用标识使用了不同的参数或身份。"),
            )
        cached = copy.deepcopy(prior["receipt"])
        cached["status"] = "duplicate"
        return cached

    active_attempt = attempt_id_for(caller)
    retired = caller.get("_retiredAttempts") or []
    if bound["attempt_id"] != active_attempt or bound["attempt_id"] in retired:
        return _receipt(
            "error",
            cid,
            None,
            _error("stale_receipt", "调用对应的执行尝试已过期，已拒绝。"),
        )

    phase = caller.get("phase", "")
    if phase == "cancelled":
        return _receipt("cancelled", cid, None, _error("task_cancelled", "当前任务已取消。"))
    if phase in TERMINAL_PHASES:
        return _receipt(
            "error",
            cid,
            None,
            _error("stale_receipt", "当前任务已结束，不能再受理新的状态查询。"),
        )

    include_sources = clean_args.get("include_sources", False)
    include_summary = clean_args.get("include_summary", False)
    include_tasks = clean_args.get("include_tasks", True)
    if include_summary and role not in ("host", "summarizer"):
        return _receipt("error", cid, None, _error("forbidden", "当前角色无权查看汇总数据。"))

    flow, scoped_rows, by_task, by_member = _collect_scope(
        caller, all_turns, deleted_sessions=deleted
    )

    target_state = None
    target_turn = caller
    if "task_id" in clean_args:
        tid = clean_args["task_id"]
        if tid in by_task:
            target_state = by_task[tid]
            target_turn = all_turns.get(tid, caller)
        elif tid in all_turns:
            return _receipt(
                "error",
                cid,
                None,
                _error("source_isolated", "无权访问其他项目、分组或会话的任务状态。"),
            )
        else:
            return _receipt("error", cid, None, _error("task_not_found", "找不到指定的任务。"))
    elif "member_id" in clean_args:
        mid = clean_args["member_id"]
        if mid in by_member:
            target_state = by_member[mid]
            target_turn = all_turns.get(target_state["task_id"], caller)
        else:
            # Check if member_id belongs to a foreign parent turn to preserve isolation diagnostics.
            foreign = any(
                any(
                    (rec.get("member") or {}).get("memberID") == mid
                    for rec in row.get("_children") or []
                )
                for row in all_turns.values()
                if row["jid"] not in by_task
            )
            if foreign:
                return _receipt(
                    "error",
                    cid,
                    None,
                    _error("source_isolated", "无权访问其他项目、分组或会话的成员状态。"),
                )
            return _receipt("error", cid, None, _error("task_not_found", "找不到指定的协作成员。"))

    if include_sources and role not in ("host", "summarizer") and target_state is not None and target_state["task_id"] != caller["jid"]:
        return _receipt(
            "error",
            cid,
            None,
            _error("forbidden", "当前角色只能查看自身任务的前置来源详情。"),
        )

    self_state = task_state(caller, all_turns, role=role)
    visible_rows = scoped_rows
    if role == "member":
        visible_rows = [
            self_state if row["task_id"] == caller["jid"] else _redact_peer_for_member(row)
            for row in scoped_rows
        ]
        if target_state is not None and target_state["task_id"] != caller["jid"]:
            target_state = _redact_peer_for_member(target_state)

    phase_filter = clean_args.get("phase")
    if phase_filter == "active":
        filtered_rows = [r for r in visible_rows if r["phase"] in ACTIVE_PHASES]
    elif phase_filter == "terminal":
        filtered_rows = [r for r in visible_rows if r["phase"] in TERMINAL_PHASES]
    elif phase_filter:
        filtered_rows = [r for r in visible_rows if r["phase"] == phase_filter]
    else:
        filtered_rows = visible_rows

    counts = _counts(scoped_rows)
    status_fragment = {
        "source": "team_flow",
        "kind": "task_status",
        "data": {
            "flow": flow,
            "group_id": caller.get("groupID", ""),
            "role": role,
            "self": self_state,
            "counts": counts,
            **({"target": target_state} if target_state is not None else {}),
            **({"tasks": filtered_rows} if include_tasks else {}),
        },
    }
    context_items = [status_fragment]
    result = {
        "version": PROTOCOL_VERSION,
        "role": role,
        "flow": flow,
        "group_id": caller.get("groupID", ""),
        "self": self_state,
        "counts": counts,
        "context": context_items,
    }
    if target_state is not None:
        result["target"] = target_state
    if include_tasks:
        result["tasks"] = filtered_rows

    if include_sources:
        source_turn = target_turn if target_state is not None else caller
        try:
            src_items = structured_sources(source_turn, all_turns, deleted_sessions=deleted)
        except ValueError as exc:
            return _receipt("error", cid, None, _error("source_isolated", str(exc)))
        result["sources"] = [item["data"] for item in src_items]
        context_items.extend(src_items)

    if include_summary:
        summary_target = target_turn if target_state is not None else caller
        if (
            summary_target is caller
            and caller.get("_parent")
            and caller["_parent"] in all_turns
        ):
            summary_target = all_turns[caller["_parent"]]
        try:
            summary_obj = summary_data(summary_target, all_turns, deleted_sessions=deleted)
        except ValueError as exc:
            return _receipt("error", cid, None, _error("source_isolated", str(exc)))
        result["summary"] = summary_obj
        context_items.append({"source": "team_flow", "kind": "team_summary", "data": summary_obj})

    out = _receipt("ok", cid, result, None)
    store[cid] = {"fingerprint": fingerprint, "receipt": copy.deepcopy(out)}
    return out


def handle(
    action: str,
    args: dict | None,
    binding: dict,
    *,
    turns: dict | None = None,
    engine=None,
    receipts: dict | None = None,
    deleted_sessions=(),
) -> dict:
    """Unified control handler for task_status queries with role and isolation checks."""
    if engine is not None:
        with engine.stateLock:
            combined = dict(engine.turns)
            combined.update(getattr(engine, "child_jobs", {}))
            if turns:
                combined.update(turns)
            deleted = deleted_sessions or getattr(engine, "deleted_sessions", ())
            return _handle_locked(action, args, binding, combined, receipts, deleted)
    if turns is None:
        cid = binding.get("call_id", "") if isinstance(binding, dict) and isinstance(binding.get("call_id"), str) else ""
        return _receipt("error", cid, None, _error("unavailable", "缺少任务状态数据源。"))
    return _handle_locked(action, args, binding, turns, receipts, deleted_sessions)
