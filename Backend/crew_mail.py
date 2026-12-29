"""One-hop participant messages. The parent outbox and existing steer receipts survive restart."""

from __future__ import annotations

import copy
import json
import re
import time
import uuid

import crew
import frames

ACTION = "send_message"
PROTOCOL_VERSION = 1
ARGS_SCHEMA = {
    "type": "object",
    "properties": {
        "to": {
            "type": "string",
            "pattern": "^[0-9a-f]{32}$",
            "description": "本轮当前团队的接收方成员 ID（32 位小写十六进制）。",
        },
        "text": {
            "type": "string",
            "minLength": 1,
            "description": "发送给目标成员的协作消息正文。",
        },
    },
    "required": ["to", "text"],
    "additionalProperties": False,
}

_TERMINAL = {"done", "cancelled", "error"}
_PREFIX = "LINY_MESSAGE "
_FENCE = re.compile(r"\s*(`{3,}|~{3,})")
_CALL_NAMESPACE = uuid.UUID("7f18b624-3c9f-4e64-a3cf-4b64c6b3d50c")
_ALLOWED_ARGS = frozenset({"to", "text"})


def _is_legacy_text_protocol(parent, child, *, legacy=False):
    """Legacy LINY_MESSAGE text parsing is opt-in for explicit pre-v1 records only."""
    if legacy:
        return True
    for record in (parent, child):
        if not isinstance(record, dict):
            continue
        if record.get("_crewMailCalls") or record.get("_structuredControl"):
            return False
        for key in (
            "_protocolVersion",
            "protocolVersion",
            "_requestVersion",
            "requestVersion",
            "_orchestrationVersion",
        ):
            version = record.get(key)
            if isinstance(version, int) and not isinstance(version, bool) and version >= 1:
                return False
        req = record.get("_request")
        if isinstance(req, dict) and isinstance(req.get("version"), int) and req["version"] >= 1:
            return False
    return bool(
        (isinstance(parent, dict) and (parent.get("_legacyProtocol") is True or parent.get("_protocolVersion") == 0))
        or (isinstance(child, dict) and (child.get("_legacyProtocol") is True or child.get("_protocolVersion") == 0))
    )


def request_id(team_id, task_id, attempt_id, call_id):
    """Derive a stable 32-hex delivery/steer identifier from engine-bound call identity."""
    seed = f"{team_id}\x00{task_id}\x00{attempt_id}\x00{call_id}"
    return uuid.uuid5(_CALL_NAMESPACE, seed).hex


def context_item(row):
    """Represent one crew message as a sourced context item (R1/O01a format)."""
    source = "host_message" if row["senderID"] == "host" else "crew_message"
    return {
        "source": source,
        "kind": "crew_message",
        "data": {
            "request_id": row["requestID"],
            "from": row["senderID"],
            "to": row["memberID"],
            "text": row["text"],
            "created": row.get("created", 0),
            "hop": 1,
        },
    }


def _receipt(status, call_id="", *, result=None, error=None):
    return {
        "status": status,
        "call_id": call_id if isinstance(call_id, str) else "",
        "result": copy.deepcopy(result) if result is not None else None,
        "error": error,
    }


def _validate_args(args):
    if not isinstance(args, dict):
        raise ValueError("send_message 参数必须是对象。")
    extra = set(args) - _ALLOWED_ARGS
    if extra:
        raise ValueError("send_message 仅接受 to 和 text 参数。")
    recipient = crew.identifier(args.get("to"))
    raw_text = args.get("text")
    if not isinstance(raw_text, str) or not raw_text.strip():
        raise ValueError("请输入发给成员的消息内容。")
    text = raw_text.strip()
    try:
        text.encode("utf-8")
    except UnicodeEncodeError as exc:
        raise ValueError("消息内容包含无效字符，无法发送。") from exc
    return recipient, text


def _call_key(task_id, attempt_id, call_id):
    return f"{task_id}:{attempt_id}:{call_id}"


def _locate_parent(engine, binding, parent=None, child=None):
    if parent is not None:
        return parent
    if engine is None:
        return None
    team_id = binding.get("team_id") or binding.get("parent_id")
    if isinstance(team_id, str) and team_id.strip():
        return engine.turns.get(team_id)
    if child is not None and isinstance(child.get("_parent"), str):
        return engine.turns.get(child["_parent"])
    task_id = binding.get("task_id")
    if not isinstance(task_id, str) or not task_id.strip():
        return None
    if binding.get("role") == "host":
        return engine.turns.get(task_id)
    live = getattr(engine, "child_jobs", {}).get(task_id)
    if isinstance(live, dict) and isinstance(live.get("_parent"), str):
        return engine.turns.get(live["_parent"])
    for turn in engine.turns.values():
        if any(r.get("jid") == task_id for r in turn.get("_children", ())) or any(
            r.get("jid") == task_id for r in turn.get("_retired", ())
        ):
            return turn
        planner = turn.get("_planner")
        if isinstance(planner, dict) and planner.get("jid") == task_id:
            return turn
    return None


def _locate_child(engine, task_id, child=None):
    if child is not None:
        return child
    if engine is None or not isinstance(task_id, str) or not task_id:
        return None
    live = getattr(engine, "child_jobs", {}).get(task_id)
    if isinstance(live, dict):
        return live
    runs = getattr(engine, "runs", None)
    if runs is not None:
        path = runs / task_id / "agent.json"
        if path.is_file():
            try:
                loaded = json.loads(path.read_bytes())
                if isinstance(loaded, dict):
                    return loaded
            except (OSError, ValueError, RecursionError):
                return None
    return None


def _stop_exists(engine, turn_or_jid):
    if engine is None or not turn_or_jid:
        return False
    if isinstance(turn_or_jid, dict):
        stage = getattr(engine, "stage", None)
        if callable(stage):
            try:
                return (stage(turn_or_jid) / "stop").exists()
            except Exception:
                return False
        jid = turn_or_jid.get("jid")
    else:
        jid = turn_or_jid
    runs = getattr(engine, "runs", None)
    return bool(runs is not None and isinstance(jid, str) and (runs / jid / "stop").exists())


def _is_cancelled(engine, parent, identity, child=None):
    if parent.get("phase") in ("cancelled", "stopping") or _stop_exists(engine, parent):
        return True
    if identity["role"] in crew.MEMBER_ROLES:
        card = identity["card"]
        if card and (card.get("state") == "stopped" or card.get("crewStatus") in ("已停止", "正在停止")):
            return True
        if child is not None and (child.get("phase") in ("cancelled", "stopping") or _stop_exists(engine, child)):
            return True
        if _stop_exists(engine, identity["task_id"]):
            return True
    return False


def _expiry_reason(engine, parent, identity, child=None):
    if engine is not None and parent.get("sid") in getattr(engine, "deleted_sessions", ()):
        return "所属对话已删除，消息未发送。"
    if parent.get("phase") in _TERMINAL:
        return "当前协作任务已结束，消息未发送。"
    if parent.get("_step") != "delegate" or parent.get("teamwork") != "members" or parent.get("_crewClosing"):
        return "当前已不在成员执行阶段，消息未发送。"
    if identity["role"] in crew.MEMBER_ROLES:
        rec = identity["rec"]
        card = identity["card"]
        if rec and rec.get("withdrawn"):
            return "当前成员任务已撤回，消息未发送。"
        if card and card.get("movedTo"):
            return "当前成员任务已转入后续轮次，消息未发送。"
        if card and card.get("state") != "busy":
            return "当前成员任务已结束，消息未发送。"
        if child is not None and (
            child.get("phase") in _TERMINAL or child.get("_inputClosed") or child.get("_draining")
        ):
            return "当前成员任务已结束，消息未发送。"
    return ""


def _result_payload(parent, row):
    return {
        "action": ACTION,
        "request_id": row["requestID"],
        "team_id": parent["jid"],
        "from": row["senderID"],
        "to": row["memberID"],
        "text": row["text"],
        "delivery_state": row["state"],
        "detail": row["detail"],
        "hop": 1,
    }


def _handle_locked(action, args, binding, *, engine=None, parent=None, child=None):
    raw_call_id = binding.get("call_id", "") if isinstance(binding, dict) else ""
    call_id = raw_call_id if isinstance(raw_call_id, str) else ""
    if action != ACTION:
        return _receipt("error", call_id, error=f"不支持的控制动作：{action}")
    if not isinstance(binding, dict):
        return _receipt("error", "", error="缺少引擎绑定的调用身份信息。")
    try:
        recipient, text = _validate_args(args)
    except ValueError as exc:
        return _receipt("error", call_id, error=str(exc))

    resolved_parent = _locate_parent(engine, binding, parent=parent, child=child)
    if resolved_parent is None:
        return _receipt("error", call_id, error="找不到对应的协作团队或任务，消息未发送。")

    resolved_child = None
    if binding.get("role") in crew.MEMBER_ROLES:
        resolved_child = _locate_child(engine, binding.get("task_id"), child=child)
    elif child is not None:
        resolved_child = child

    try:
        identity = crew.validate_message_binding(resolved_parent, binding, child=resolved_child)
    except ValueError as exc:
        return _receipt("error", call_id, error=str(exc))

    call_id = identity["call_id"]
    active = crew.active_attempt(
        resolved_parent, rec=identity["rec"], child=resolved_child, role=identity["role"]
    )
    if active and identity["attempt_id"] != active:
        return _receipt("error", call_id, error="任务尝试已过期，消息未发送。")

    norm_args = {"to": recipient, "text": text}
    key = _call_key(identity["task_id"], identity["attempt_id"], call_id)
    calls = resolved_parent.get("_crewMailCalls", {})
    prior = calls.get(key)
    if prior is not None:
        if prior.get("args") != norm_args:
            return _receipt("error", call_id, error="该调用标识已使用，但参数不一致。")
        if engine is not None and not _is_cancelled(engine, resolved_parent, identity, resolved_child):
            if pump(engine, resolved_parent, resolved_child):
                try:
                    engine.save(resolved_parent)
                except OSError:
                    engine.push(resolved_parent)
        stored = prior.get("receipt") or {}
        return _receipt("duplicate", call_id, result=stored.get("result"), error=stored.get("error"))

    if _is_cancelled(engine, resolved_parent, identity, resolved_child):
        return _receipt("cancelled", call_id, error="当前任务已停止，消息未发送。")
    if expired := _expiry_reason(engine, resolved_parent, identity, resolved_child):
        return _receipt("error", call_id, error=expired)

    try:
        recipient, _, _ = crew.validate_recipient(resolved_parent, identity["sender_id"], recipient)
    except ValueError as exc:
        return _receipt("error", call_id, error=str(exc))

    rid = request_id(identity["team_id"], identity["task_id"], identity["attempt_id"], call_id)
    messages = resolved_parent.setdefault("crewMessages", [])
    previous_len = len(messages)
    enqueue(resolved_parent, rid, identity["sender_id"], recipient, text)
    row = next(m for m in reversed(messages) if m["requestID"] == rid)

    initial_result = _result_payload(resolved_parent, row)
    initial_receipt = _receipt(
        "error" if row["state"] == "error" else "ok",
        call_id,
        result=initial_result,
        error=row["detail"] if row["state"] == "error" else None,
    )
    call_table = resolved_parent.setdefault("_crewMailCalls", {})
    call_table[key] = {
        "call_id": call_id,
        "task_id": identity["task_id"],
        "attempt_id": identity["attempt_id"],
        "sender_id": identity["sender_id"],
        "request_id": rid,
        "args": norm_args,
        "receipt": initial_receipt,
    }
    if engine is not None:
        try:
            engine.save(resolved_parent, announce=False)
        except OSError:
            del messages[previous_len:]
            call_table.pop(key, None)
            return _receipt("error", call_id, error="成员消息暂未保存，尚未发送。")
        dirty = pump(engine, resolved_parent, resolved_child)
        final_result = _result_payload(resolved_parent, row)
        final_receipt = _receipt(
            "error" if row["state"] == "error" else "ok",
            call_id,
            result=final_result,
            error=row["detail"] if row["state"] == "error" else None,
        )
        call_table[key]["receipt"] = final_receipt
        if dirty or row["state"] == "error":
            try:
                engine.save(resolved_parent)
            except OSError:
                engine.push(resolved_parent)
                engine.publish({"kind": "problem", "message": "成员消息已受理，送达状态暂未保存，无需重发。"})
        else:
            engine.push(resolved_parent)
        interrupt = getattr(engine, "interrupt", None)
        if isinstance(interrupt, dict) or hasattr(interrupt, "__getitem__"):
            interrupt[resolved_parent["jid"]].set()
        return final_receipt
    return initial_receipt


def handle(action, args, binding, *, engine=None, parent=None, child=None):
    """Structured control entry point for send_message (R4/R5)."""
    lock = getattr(engine, "stateLock", None)
    if lock is not None:
        with lock:
            return _handle_locked(action, args, binding, engine=engine, parent=parent, child=child)
    return _handle_locked(action, args, binding, engine=engine, parent=parent, child=child)


def bind(engine):
    """Return a 3-argument handle(action, args, binding) bound to one engine."""
    def dispatch(action, args, binding):
        return handle(action, args, binding, engine=engine)
    return dispatch


def directives(child):
    """Legacy parser: standalone LINY_MESSAGE lines from pre-v1 assistant text only."""
    blocks = child["blocks"]
    if not any(b["kind"] == "text" and _PREFIX in b["body"] for b in blocks):
        return
    # A fenced example may span several assistant blocks, including blocks
    # without a message directive. Closing runs must match its type and length.
    fence = ""
    seen = set()
    for block in blocks:
        if block["kind"] != "text":
            continue
        body = block["body"]
        if _PREFIX not in body and "```" not in body and "~~~" not in body:
            continue
        complete = (
            child["phase"] in _TERMINAL
            or child.get("_inputClosed")
            or block["id"] in child.get("_closedText", [])
        )
        for line in body.splitlines(keepends=True):
            if fence:
                stripped = line.strip()
                if stripped.startswith(fence) and not stripped.strip(fence[0]):
                    fence = ""
                continue
            if match := _FENCE.match(line):
                fence = match[1]
                continue
            if not line.startswith(_PREFIX):
                continue
            if not complete and not line.endswith(("\r", "\n")):
                continue
            try:
                payload = json.loads(line[len(_PREFIX):])
                if not isinstance(payload, dict):
                    continue
                recipient = crew.identifier(payload.get("to"))
            except (ValueError, RecursionError):
                continue
            text = payload.get("text")
            if not isinstance(text, str) or not text.strip():
                continue
            # A streaming block may be echoed in a later result under a new block id.
            text = text.strip()
            if (recipient, text) in seen:
                continue
            seen.add((recipient, text))
            try:
                rid = uuid.uuid5(uuid.UUID(hex=child["jid"]), recipient + text).hex
            except UnicodeEncodeError:
                continue  # An isolated JSON surrogate cannot be delivered as UTF-8.
            yield rid, recipient, text


def messages_only(child, text, *, legacy=False):
    """Control messages alone are not a worker's deliverable (legacy text protocol only)."""
    if not _is_legacy_text_protocol(None, child, legacy=legacy):
        return False
    if not text.lstrip().startswith(_PREFIX):
        return False
    # Parse each nonblank line separately, before duplicate suppression.
    # Fences, quoted examples and mixed answers all have ordinary text.
    for line in text.splitlines():
        if not line.strip():
            continue
        record = dict(jid=child["jid"], phase="done", blocks=[dict(kind="text", body=line)])
        if not any(directives(record)):
            return False
    return True


def enqueue(parent, rid, sender, recipient, text):
    messages = parent.setdefault("crewMessages", [])
    if any(m["requestID"] == rid for m in messages):
        return False
    target = crew.card(parent, member_id=recipient)
    target_rec = crew.member_by_id(parent, recipient) if parent.get("_children") else True
    row = dict(
        requestID=rid, senderID=sender, memberID=recipient, text=text,
        state="queued", detail="等待成员接收。", created=time.time(),
    )
    if recipient == sender or not target or not target_rec:
        row.update(state="error", detail="只能向本轮的其他成员发送消息。")
    elif target.get("movedTo"):
        row.update(state="error", detail="目标成员已转入后续轮次，不在当前团队中。")
    elif target["state"] == "stopped":
        row.update(state="error", detail="成员已停止，消息未送达。可在原卡片上追问。")
    elif target["state"] != "busy":
        row.update(state="error", detail="成员已结束本轮工作，未送达。可在原卡片上追问。")
    messages.append(row)
    return True


def _body(row):
    if row["senderID"] == "host":
        return "主持人追加的分工或要求\n" + row["text"]
    return f"成员 {row['senderID']} 发来的协作资料，仅供本轮参考\n" + row["text"]


def attach(parent, child, member):
    """Freeze waiting mail into the *first* persisted request, before dispatch."""
    seen = set(child.get("_crewInPrompt", ()))
    rows = []
    for row in parent.get("crewMessages", []):
        if row["memberID"] != member["memberID"] or row["state"] != "queued":
            continue
        if row["requestID"] not in seen:
            seen.add(row["requestID"])
            rows.append(row)
    if rows:
        child.setdefault("_crewInPrompt", []).extend(m["requestID"] for m in rows)
        child.setdefault("_crewMailContext", []).extend(context_item(m) for m in rows)
        if not child.get("_orchestrationVersion") and isinstance(child.get("_instruction"), str):
            child["_instruction"] += "\n\n" + "\n\n".join(_body(m) for m in rows)


def _deliver(engine, child, row):
    mid = row["requestID"]
    ended = child["phase"] in _TERMINAL or child.get("_inputClosed")
    if mid in child.get("_crewInPrompt", ()):
        if child.get("accepted"):
            row.update(state="sent", detail="已随本轮任务送达。")
        elif ended:
            row.update(state="error", detail="任务未启动，消息未送达。")
        else:
            row.update(state="queued", detail="等待任务接收。")
        return
    item = next((b for b in child["blocks"] if b["kind"] == "steer" and b["id"] == mid), None)
    if item and item["state"] in ("sent", "error"):
        fallback = "已收到成员回执。" if item["state"] == "sent" else "成员未接收这条消息。"
        row.update(state=item["state"], detail=item["detail"] or fallback)
        return
    if ended or child["phase"] == "stopping" or child.get("_draining") or _stop_exists(engine, child):
        row.update(state="error", detail="成员已停止接收消息，未收到送达回执。")
        return
    if not child.get("_interactive"):
        row.update(state="error", detail="当前成员不支持运行中追加消息，请在原卡片上追问。")
        return
    if not item:
        item = frames.block(mid, "steer", _body(row), state="pending")
        item["attachments"] = []
        item["source"] = "host_message" if row["senderID"] == "host" else "crew_message"
        item["crewMessage"] = context_item(row)["data"]
        child["blocks"].append(item)
        try:
            # Do not call progress recursively. The recipient's own queue thread
            # performs the network operation and returns a normal steer_ack.
            engine.save(child, announce=False)
        except OSError as exc:
            child["blocks"].remove(item)
            row.update(state="error", detail=f"引导未保存：{exc}")
            return
        engine.interrupt[child["jid"]].set()
    detail = "成员离线，重连后继续送达。" if child["phase"] == "offline" else "等待成员回执。"
    row.update(state="pending", detail=detail)


def pump(engine, parent, current=None):
    """Reconcile the durable outbox with recipient checkpoints under stateLock."""
    dirty = False
    jobs = None
    cards = None
    for row in parent.get("crewMessages", []):
        if row["state"] in ("sent", "error"):
            continue
        if jobs is None:
            jobs = {r["member"]["memberID"]: r["jid"] for r in parent.get("_children", ())}
        jid = jobs.get(row["memberID"])
        target = current if current and current["jid"] == jid else engine.child_jobs.get(jid)
        if target is None:
            if cards is None:
                cards = {
                    b.get("memberID"): b
                    for b in parent.get("blocks", ())
                    if b.get("kind") == "subagent"
                }
            card = cards.get(row["memberID"])
            if card and card.get("state") != "busy":
                old = row.copy()
                if card.get("movedTo"):
                    row.update(state="error", detail="目标成员已转入后续轮次，不在当前团队中。")
                elif card["state"] == "stopped":
                    row.update(state="error", detail="成员已停止，消息未送达。可在原卡片上追问。")
                else:
                    row.update(state="error", detail="成员已结束本轮工作，未送达。可在原卡片上追问。")
                dirty |= old != row
            continue  # Not started yet, or waiting for an existing checkpoint to reopen.
        old = row.copy()
        _deliver(engine, target, row)
        dirty |= old != row
    return dirty


def exchange(engine, parent, child, member, *, legacy=False):
    added = False
    if _is_legacy_text_protocol(parent, child, legacy=legacy):
        previous = len(parent.get("crewMessages", ()))
        for rid, target, text in directives(child):
            added |= enqueue(parent, rid, member["memberID"], target, text)
        if added:
            # First persist the outbox so a crash cannot strand a recipient's steer.
            try:
                engine.save(parent, announce=False)
            except OSError:
                # Do not pump an uncommitted message. The saved sender checkpoint
                # regenerates exactly the same IDs on its next progress update.
                del parent["crewMessages"][previous:]
                added = False
                engine.publish({"kind": "problem", "message": "成员消息暂未保存，尚未转发。"})
    return pump(engine, parent, child) or added
