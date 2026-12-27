"""Answers belong to the original turn, card and worker, independent of the active chat."""

from __future__ import annotations

import hashlib
import json
import uuid

import project_memory
import questions


def capture(turn):
    if turn.get("_parent") or "questions" in turn:
        return
    items = questions.extract(dict(turn, phase="done"))
    if not items:
        return
    turn["questions"] = items
    if questions.display_blocks(turn["blocks"]):
        turn["_explicitQuestion"] = True
    # A pure question cannot be used as a completed review or implementation.
    text = "\n".join(
        block["body"].strip()
        for block in questions.public_blocks(turn["blocks"])
        if block["body"].strip()
    )
    rendered = "\n".join(
        line
        for item in items
        for line in [item["question"], *("• " + value for value in item["options"])]
    )
    if text.split() == rendered.split() and not any(
        b.get("kind") in ("subagent", "consult")
        and b.get("detail")
        and b.get("state") == "ok"
        for b in turn["blocks"]
    ):
        turn["questionOnly"] = True


def pending(turn):
    return [
        q
        for q in turn.get("questions", [])
        if not q.get("answer") and not q.get("dismissed")
    ]


def continuation_attachments(source):
    # A clarification or goal round has no image picker. Keep file references,
    # but never turn the previous screenshot into a fresh upload.
    return [item for item in source["attachments"] if item["kind"] != "image"]


def continuation(source):
    answers = [q for q in source["questions"] if q.get("answer")]
    prompt = "\n\n".join(item["question"] + "\n" + item["answer"] for item in answers)
    fields = (
        "sid",
        "project",
        "provider",
        "model",
        "effort",
        "mode",
        "auto",
        "botID",
        "botName",
        "assignment",
        "groupID",
        "teamFlow",
        "teamInputs",
        "codexAccess",
        "codexFast",
        "verificationCommand",
    )
    message = {key: source[key] for key in fields if key in source}
    message.update(
        op="send",
        jid=source["responseJID"],
        instruction=source.get("_instruction", ""),
        prompt=prompt,
        attachments=continuation_attachments(source),
        memoryRefs=source.get("_responseRefs", []),
    )
    if source.get("provider") == "deepseek":
        message.update(
            consultModel=source.get("_consultModel", ""),
            consultEffort=source.get("_consultEffort", ""),
        )
    return message


def model_prompt(turn, turns):
    """Expand a chain of replies for the model only. Never nest old protocol messages."""
    current = turn
    chain = []
    seen = set()
    while current.get("questionSource"):
        source = turns.get(current["questionSource"])
        if (
            not source
            or source["jid"] in seen
            or source.get("responseJID") != current["jid"]
            or source["sid"] != turn["sid"]
            or source["project"] != turn["project"]
        ):
            break
        seen.add(source["jid"])
        chain.append(source)
        current = source
    replies = [
        (item, item["answer"])
        for source in reversed(chain)
        for item in source.get("questions", [])
        if item.get("answer")
    ]
    if not replies:
        return turn["prompt"]
    return questions.reply_prompt(current, *replies[0], others=replies[1:])


def _waiting(turn):
    goal = turn.get("goal")
    return turn.get("phase") == "done" and (
        not goal or (goal.get("state") == "waiting" and not goal.get("nextJID"))
    )


def resume(engine, source):
    jid = source.get("responseJID")
    if jid and jid not in engine.turns:
        # Promotion removes the queued child. Its steering block is the receipt.
        if not _waiting(source) or jid in getattr(engine, "steer_parents", ()):
            return
        # Recheck the original binding on replay, before enqueue binds current settings.
        engine.require_enabled(source)
        try:
            engine.enqueue(continuation(source), replying_to=source)
        except (ValueError, OSError, RuntimeError) as exc:
            if jid not in engine.turns:
                raise
            # The continuation is durable. A failure in a subsequent checkpoint
            # must not solicit a second reply, on either live delivery or replay.
            engine.publish(
                {"kind": "problem", "message": "答复已保存，更新状态失败。" + str(exc)}
            )


def restore(engine):
    """A crash between saving a reply and queuing it reuses the SAME new jid."""
    owners = engine._reply_owners = {}
    for source in list(engine.turns.values()):
        if source["sid"] in engine.deleted_sessions:
            continue
        receipts = source.get("_replyReceipts")
        if isinstance(receipts, dict):
            for request in receipts:
                owners[request] = source["jid"]
        if not source.get("responseJID") or source["responseJID"] in engine.turns:
            continue
        try:
            resume(engine, source)
        except (ValueError, OSError, RuntimeError) as exc:
            reopen(engine, source)
            engine.publish(
                {"kind": "problem", "message": "问答尚未续上，可重新回答。" + str(exc)}
            )


def reopen(engine, source):
    last = source.pop("_lastQuestion", None)
    source.pop("responseJID", None)
    source.pop("_responseRefs", None)
    for item in source["questions"]:
        if item["id"] == last:
            item.pop("answer", None)
            item.pop("dismissed", None)
    prior = source.pop("_lastReceipt", None)
    source.get("_replyReceipts", {}).pop(prior, None)
    engine.save(source)


def approval_member(turn):
    """Display and deliver a delegated approval using the same private binding."""
    card = turn.get("codexApproval")
    if card:
        return next(
            (key for key, value in turn.get("_childApprovals", {}).items() if value == card),
            None,
        )
    return None


def _show_next_approval(parent):
    card = next(iter(parent["_childApprovals"].values()), None)
    if card:
        parent["codexApproval"] = card
    else:
        parent.pop("codexApproval", None)


def update_child_approval(parent, child):
    """Keep the first pending worker's card visible until that exact card is answered."""
    pending = parent.setdefault("_childApprovals", {})
    jid = child["jid"]
    previous = pending.get(jid)
    card = child.get("codexApproval") if child["phase"] == "run" else None
    if card and card.get("id") == parent.get("_decidedChildCards", {}).get(jid):
        return False  # A late report must not replace a newer card from this worker.
    if card:
        pending[jid] = card
    else:
        pending.pop(jid, None)
    old = parent.get("codexApproval")
    _show_next_approval(parent)
    return previous != pending.get(jid) or old != parent.get("codexApproval")


def _finish_approval(turn):
    member = approval_member(turn)
    if not member:
        turn.pop("codexApproval", None)
        return
    # The worker may report its old card again before consuming the durable decision.
    # Remember only its most recent decision so a new card can be shown immediately.
    card = turn["_childApprovals"].pop(member)
    turn.setdefault("_decidedChildCards", {})[member] = card["id"]
    _show_next_approval(turn)


def handle(engine, message):
    ticket = message.get("ticket", "")
    try:
        with engine.team_changed:
            turn = engine.turns.get(message.get("jid"))
            if not turn or turn["sid"] in engine.deleted_sessions:
                raise ValueError("原任务已不存在。")
            _answer(engine, turn, message)
            engine.team_changed.notify_all()
        error = ""
    except (ValueError, OSError, TypeError, KeyError, RuntimeError) as exc:
        error = str(exc) or "请刷新后重新回答。"
    engine.publish({"kind": "answerReceipt", "ticket": ticket, "message": error})


def _answer(engine, turn, message):
    request = message.get("requestID")
    qid = message.get("id")
    choice = message.get("choice")
    text = message.get("answer")
    dismiss = message.get("dismiss") is True
    if (
        not isinstance(qid, str)
        or not qid
        or not isinstance(request, str)
        or not request
        or (choice is not None) + (text is not None) + dismiss != 1
    ):
        raise ValueError("请检查提问和答复。")
    signature = hashlib.sha256(
        json.dumps([qid, choice, text, dismiss]).encode()
    ).hexdigest()
    receipts = turn.get("_replyReceipts", {})
    if request in receipts:
        if receipts[request] != signature:
            raise ValueError("同一次请求不能更改答复。")
        # Earlier questions and approval cards cannot retry a later delivery.
        if request == turn.get("_lastReceipt"):
            resume(engine, turn)
        return
    # Phone request IDs already include the device. Index the durable receipts
    # across jobs so a retry with a different (jid, id) cannot answer a new card.
    if not hasattr(engine, "_reply_owners"):
        engine._reply_owners = {}
    owners = engine._reply_owners
    if request in owners and owners[request] != turn["jid"]:
        raise ValueError("这次答复属于另一项任务，请刷新问题。")
    card = turn.get("codexApproval")
    if card and card["id"] == qid and turn["phase"] == "run" and engine.can_stop(turn):
        if not choice or not any(option["id"] == choice for option in card["choices"]):
            raise ValueError("请从当前问题的选项中选择。")
        if not engine.command(
            dict(op="codexApproval", jid=turn["jid"], requestId=qid, choice=choice)
        ):
            raise ValueError("此请求已被其他设备处理或任务已结束，请刷新。")
        turn["_replyReceipts"] = {**receipts, request: signature}
        owners[request] = turn["jid"]
        _finish_approval(turn)
        try:
            engine.save(turn)
        except OSError as exc:
            # LocalRunner.answer already saved this exact decision.
            engine.push(turn)
            engine.publish({"kind": "problem", "message": "选择已提交，更新状态失败。" + str(exc)})
        return
    item = next((q for q in pending(turn) if q["id"] == qid), None)
    if not item or turn.get("responseJID") or not _waiting(turn):
        raise ValueError("问题已处理或状态已更新，请刷新。")
    if choice is not None:
        options = {str(index): value for index, value in enumerate(item["options"])}
        if not isinstance(choice, str) or choice not in options:
            raise ValueError("这个选项已不可用。")
        text = options[choice]
    if not dismiss and (not isinstance(text, str) or not text.strip()):
        raise ValueError("请填写答复。")
    refs = project_memory.references(message).get(
        "memoryRefs", turn.get("memoryRefs", []) if "memoryRefs" not in message else []
    )
    previous = dict(turn)
    value = {"dismissed": True} if dismiss else {"answer": text.strip()}
    turn["questions"] = [
        dict(q, **value) if q is item else q for q in turn["questions"]
    ]
    turn["_replyReceipts"] = {**receipts, request: signature}
    turn.update(_lastQuestion=qid, _lastReceipt=request)
    complete = not pending(turn)
    ready = complete and any(q.get("answer") for q in turn["questions"])
    try:
        if ready:
            engine.require_enabled(turn)
            turn.update(responseJID=uuid.uuid4().hex, _responseRefs=refs)
        if turn.get("goal") and complete and not ready:
            turn["goal"] = dict(turn["goal"], state="paused", canResume=True,
                                detail="问题已略过，可补充说明后继续。")
        engine.save(turn, False)
        if ready:
            resume(engine, turn)
    except Exception:
        if not turn.get("responseJID") or turn["responseJID"] not in engine.turns:
            turn.clear()
            turn.update(previous)
            engine.save(turn)
        raise
    owners[request] = turn["jid"]
    engine.push(turn)
    # The unannounced save above bypasses Engine.save's journal refresh.
    # Partial answers and dismissals may never produce another turn.
    if engine.restored:
        engine.journal(turn["sid"])
