"""Clarifications belong to a concrete turn, never to whichever chat is active."""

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
    for block in turn["blocks"]:
        if block["kind"] == "text":
            before = block["body"]
            block["body"] = questions.display_text(before)
            if block["body"] != before:
                turn["_explicitQuestion"] = True
    # A pure question cannot be used as a completed review or implementation.
    text = "\n".join(
        block["body"].strip()
        for block in turn["blocks"]
        if block.get("kind") == "text" and block.get("body", "").strip()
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
        "verificationCommand",
    )
    message = {key: source[key] for key in fields if key in source}
    message.update(
        op="send",
        jid=source["responseJID"],
        instruction=source.get("_instruction", ""),
        prompt=prompt,
        attachments=source["attachments"],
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


def resume(engine, source):
    jid = source.get("responseJID")
    if jid and jid not in engine.turns:
        engine.enqueue(continuation(source), replying_to=source)


def restore(engine):
    """A crash between saving a reply and queuing it reuses the SAME new jid."""
    for source in list(engine.turns.values()):
        if source["sid"] in engine.deleted_sessions:
            continue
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
        resume(engine, turn)
        return
    card = turn.get("codexApproval")
    if card and card["id"] == qid and turn["phase"] == "run" and engine.can_stop(turn):
        if not choice or not any(option["id"] == choice for option in card["choices"]):
            raise ValueError("请从当前问题的选项中选择。")
        if not engine.command(
            dict(op="codexApproval", jid=turn["jid"], requestId=qid, choice=choice)
        ):
            raise ValueError("此请求已被其他设备处理或任务已结束，请刷新。")
        turn["_replyReceipts"] = {**receipts, request: signature}
        turn.pop("codexApproval", None)
        engine.save(turn)
        return
    item = next((q for q in pending(turn) if q["id"] == qid), None)
    if turn["phase"] != "done" or not item:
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
    ready = not pending(turn) and any(q.get("answer") for q in turn["questions"])
    try:
        if ready:
            engine.require_enabled(turn)
            turn.update(responseJID=uuid.uuid4().hex, _responseRefs=refs)
        if turn.get("goal") and not pending(turn) and not ready:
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
    engine.push(turn)
