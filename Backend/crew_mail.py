"""One-hop participant messages. The parent outbox and existing steer receipts survive restart."""

from __future__ import annotations

import json
import re
import time
import uuid

import crew
import frames

_TERMINAL = {"done", "cancelled", "error"}
_PREFIX = "LINY_MESSAGE "
_FENCE = re.compile(r"\s*(`{3,}|~{3,})")


def directives(child):
    """Parse standalone lines from assistant text, never tools, quotes or code examples."""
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


def messages_only(child, text):
    """Control messages alone are not a worker's deliverable."""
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
    target = next(
        (b for b in parent["blocks"] if b["kind"] == "subagent" and b.get("memberID") == recipient),
        None,
    )
    row = dict(
        requestID=rid, senderID=sender, memberID=recipient, text=text,
        state="queued", detail="等待成员接收。", created=time.time(),
    )
    if recipient == sender or not target:
        row.update(state="error", detail="只能向本轮的其他成员发送消息。")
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
        row.update(state=item["state"], detail=item["detail"] or "已收到成员回执。")
        return
    if ended or child.get("_draining") or (engine.stage(child) / "stop").exists():
        row.update(state="error", detail="成员已停止接收消息，未收到送达回执。")
        return
    if not child.get("_interactive"):
        row.update(state="error", detail="当前成员不支持运行中追加消息，请在原卡片上追问。")
        return
    if not item:
        item = frames.block(mid, "steer", _body(row), state="pending")
        item["attachments"] = []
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
    for row in parent.get("crewMessages", []):
        if row["state"] in ("sent", "error"):
            continue
        if jobs is None:
            jobs = {r["member"]["memberID"]: r["jid"] for r in parent["_children"]}
        jid = jobs.get(row["memberID"])
        target = current if current and current["jid"] == jid else engine.child_jobs.get(jid)
        if target is None:
            continue  # Not started yet, or waiting for an existing checkpoint to reopen.
        old = row.copy()
        _deliver(engine, target, row)
        dirty |= old != row
    return dirty


def exchange(engine, parent, child, member):
    previous = len(parent.get("crewMessages", ()))
    added = False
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
            engine.publish({"kind": "problem", "message": "成员消息暂未保存，尚未转发。"})
    return pump(engine, parent, child) or added
