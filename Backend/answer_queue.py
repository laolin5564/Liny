"""Answers belong to the original turn, card and worker, independent of the active chat."""

from __future__ import annotations

import copy
import hashlib
import json
import threading
import uuid

import project_memory
import questions


def _delivery_of(item: dict) -> str:
    return item.get("delivery", "queue") if isinstance(item, dict) else "queue"


def _is_pending(item: dict) -> bool:
    return (
        isinstance(item, dict)
        and not item.get("answer")
        and not item.get("dismissed")
        and not item.get("cancelled")
    )


def _mark_question_only(turn: dict, items: list[dict]) -> None:
    # A pure question cannot be used as a completed review or implementation.
    active = [item for item in items if _delivery_of(item) != "live" and _is_pending(item)]
    if not active:
        return
    if any(
        b.get("kind") in ("subagent", "consult")
        and b.get("detail")
        and b.get("state") == "ok"
        for b in turn.get("blocks", ())
        if isinstance(b, dict)
    ):
        return
    text = "\n".join(
        block["body"].strip()
        for block in questions.public_blocks(turn.get("blocks", ()))
        if block["body"].strip()
    )
    rendered = "\n".join(
        line
        for item in active
        for line in [item["question"], *("• " + value for value in item.get("options", ()))]
    )
    if (turn.get("_structuredQuestion") and not text) or text.split() == rendered.split():
        turn["questionOnly"] = True


def capture(turn, *, legacy: bool | None = None):
    if turn.get("_parent"):
        return
    if "questions" in turn:
        if turn.get("_structuredQuestion"):
            _mark_question_only(turn, turn["questions"])
        return
    use_legacy = questions.is_legacy_turn(turn) if legacy is None else bool(legacy)
    if not use_legacy:
        return
    items = questions.extract(dict(turn, phase="done"), legacy=True)
    if not items:
        return
    turn["questions"] = items
    if questions.display_blocks(turn["blocks"]):
        turn["_explicitQuestion"] = True
    _mark_question_only(turn, items)


def pending(turn, *, delivery: str | None = None):
    return [
        q
        for q in turn.get("questions", [])
        if _is_pending(q) and (delivery is None or _delivery_of(q) == delivery)
    ]


def has_pending(turn, *, delivery: str | None = None) -> bool:
    return bool(pending(turn, delivery=delivery))


def blocks_autostart(turn) -> bool:
    """Pending questions always take precedence over automatic team startup."""
    return has_pending(turn)


def _queue_questions(turn):
    return [
        q
        for q in turn.get("questions", [])
        if isinstance(q, dict) and _delivery_of(q) != "live"
    ]


def continuation_attachments(source):
    # A clarification or goal round has no image picker. Keep file references,
    # but never turn the previous screenshot into a fresh upload.
    return [item for item in source["attachments"] if item["kind"] != "image"]


def continuation(source):
    answers = [q for q in _queue_questions(source) if q.get("answer")]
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
        "codexFast", "codexAccount",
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
        for item in _queue_questions(source)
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


def _call_owners(engine) -> dict[str, str]:
    if not hasattr(engine, "_ask_call_owners"):
        engine._ask_call_owners = {}
    return engine._ask_call_owners


def _live_waiters(engine) -> dict[tuple[str, str], dict]:
    if not hasattr(engine, "_live_waiters"):
        engine._live_waiters = {}
    return engine._live_waiters


def _match_project(turn: dict, project_id: str) -> bool:
    if str(turn.get("project", "")) == project_id:
        return True
    if turn.get("projectID") and str(turn["projectID"]) == project_id:
        return True
    return False


def _deliver_callbacks(engine, deliveries: list[tuple[threading.Event | None, object, dict]]) -> None:
    for event, callback, payload in deliveries:
        if event is not None:
            event.set()
        if callable(callback):
            try:
                callback(copy.deepcopy(payload))
            except Exception as exc:  # noqa: BLE001 - durable answer must not be rolled back by callback errors
                if hasattr(engine, "publish"):
                    engine.publish(
                        {"kind": "problem", "message": "实时问答回包投递失败。" + str(exc)}
                    )


def _sync_call_records(
    engine,
    turn: dict,
    *,
    delivery_filter: str | None = None,
) -> list[tuple[threading.Event | None, object, dict]]:
    """Refresh call record results and collect any newly-completed live callbacks."""
    calls = turn.get("_askCalls")
    if not isinstance(calls, dict):
        return []
    waiters = _live_waiters(engine)
    deliveries: list[tuple[threading.Event | None, object, dict]] = []
    by_id = {q["id"]: q for q in turn.get("questions", []) if isinstance(q, dict) and "id" in q}

    for call_id, call_rec in calls.items():
        if not isinstance(call_rec, dict):
            continue
        mode = call_rec.get("delivery", "queue")
        if delivery_filter is not None and mode != delivery_filter:
            continue
        if mode == "queue" and turn.get("responseJID"):
            call_rec["response_jid"] = turn["responseJID"]
        result = questions.build_call_result(turn, call_rec)
        call_rec["result"] = copy.deepcopy(result)

        qids = call_rec.get("question_ids", [])
        all_settled = bool(qids) and all(
            rid in by_id and not _is_pending(by_id[rid]) for rid in qids
        )
        if not all_settled or call_rec.get("status") != "waiting":
            continue

        if mode == "live":
            call_rec["status"] = "ok"
            call_rec["replied"] = True
            call_rec["error"] = ""
            payload = questions.receipt("ok", call_id, result=result)
            waiter = waiters.get((turn["jid"], call_id))
            if waiter and not waiter.get("delivered"):
                waiter["delivered"] = True
                waiter["receipt"] = copy.deepcopy(payload)
                deliveries.append((waiter.get("event"), waiter.get("callback"), payload))
        else:
            call_rec["status"] = "ok"
            call_rec["error"] = ""

    return deliveries


def get_call(turn: dict, call_id: str) -> dict | None:
    calls = turn.get("_askCalls") if isinstance(turn, dict) else None
    if not isinstance(calls, dict):
        return None
    rec = calls.get(call_id)
    if not isinstance(rec, dict):
        return None
    result = questions.build_call_result(turn, rec)
    return questions.receipt(rec["status"], call_id, result=result, error=rec.get("error", ""))


def handle_action(
    action: str,
    args: dict,
    binding: dict,
    *,
    engine=None,
    on_resolve=None,
    delivery: str | None = None,
) -> dict:
    """Structured ask_user control entry bound to engine state and persistence."""
    call_id = (
        binding.get("call_id", "")
        if isinstance(binding, dict) and isinstance(binding.get("call_id"), str)
        else ""
    )
    if action != questions.ACTION:
        return questions.receipt("error", call_id, error=f"不支持的动作：{action}")

    bound_engine = engine
    if bound_engine is None and isinstance(binding, dict) and binding.get("engine") is not None:
        bound_engine = binding.get("engine")
    if bound_engine is None:
        return questions.handle(action, args, binding, delivery=delivery)

    try:
        norm_binding = questions.validate_binding(binding, delivery=delivery)
    except (ValueError, PermissionError) as exc:
        return questions.receipt("error", call_id, error=str(exc))
    call_id = norm_binding["call_id"]

    try:
        norm_args = questions.validate_args(args)
    except ValueError as exc:
        return questions.receipt("error", call_id, error=str(exc))

    deliveries: list[tuple[threading.Event | None, object, dict]] = []
    with bound_engine.team_changed:
        turn = bound_engine.turns.get(norm_binding["task_id"])
        if not turn or turn["sid"] in bound_engine.deleted_sessions:
            return questions.receipt("error", call_id, error="原任务已不存在。")
        if turn.get("_parent"):
            return questions.receipt("error", call_id, error="内部子任务无权向用户提问。")
        if turn["sid"] != norm_binding["session_id"]:
            return questions.receipt("error", call_id, error="调用绑定与原会话不一致。")
        if not _match_project(turn, norm_binding["project_id"]):
            return questions.receipt("error", call_id, error="调用绑定与原项目不一致。")

        # Stopping state may be recorded via stop marker before phase updates.
        if (
            turn["phase"] == "run"
            and hasattr(bound_engine, "can_stop")
            and not bound_engine.can_stop(turn)
        ):
            return questions.receipt("cancelled", call_id, error="任务正在停止，未创建问题。")

        owners = _call_owners(bound_engine)
        previous = copy.deepcopy(turn)
        out, mutated = questions.register_call(
            turn, norm_binding, norm_args, call_owners=owners
        )
        if not mutated:
            return out

        mode = norm_binding["delivery"]
        if mode == "live":
            waiters = _live_waiters(bound_engine)
            key = (turn["jid"], call_id)
            event = threading.Event()
            delivered = out["status"] == "ok"
            waiters[key] = {
                "event": event,
                "callback": on_resolve,
                "delivered": delivered,
                "receipt": copy.deepcopy(out) if delivered else None,
            }
            if delivered:
                deliveries.append((event, on_resolve, out))

        try:
            bound_engine.save(turn)
        except Exception:
            if owners.get(call_id) == turn["jid"] and call_id not in previous.get("_askCalls", {}):
                owners.pop(call_id, None)
            _live_waiters(bound_engine).pop((turn["jid"], call_id), None)
            turn.clear()
            turn.update(previous)
            raise
        bound_engine.team_changed.notify_all()

    _deliver_callbacks(bound_engine, deliveries)
    return out


def wait_live(engine, task_id: str, call_id: str, *, timeout: float | None = None) -> dict:
    """Wait without holding engine locks until a live ask_user call settles or times out."""
    with engine.team_changed:
        turn = engine.turns.get(task_id)
        if not turn or turn["sid"] in engine.deleted_sessions:
            return questions.receipt("cancelled", call_id, error="原任务已不存在。")
        current = get_call(turn, call_id)
        if current is None:
            return questions.receipt("error", call_id, error="找不到对应的实时提问。")
        if current["status"] in {"ok", "cancelled"}:
            return current
        waiters = _live_waiters(engine)
        waiter = waiters.get((task_id, call_id))
        if waiter is None:
            waiter = {"event": threading.Event(), "callback": None, "delivered": False, "receipt": None}
            waiters[(task_id, call_id)] = waiter
        event = waiter["event"]

    # Wait strictly outside engine locks so polling, answering and cancel stay live.
    event.wait(timeout)

    with engine.team_changed:
        turn = engine.turns.get(task_id)
        if not turn or turn["sid"] in engine.deleted_sessions:
            return questions.receipt("cancelled", call_id, error="原任务已不存在。")
        current = get_call(turn, call_id)
        if current is None:
            return questions.receipt("cancelled", call_id, error="实时提问已失效。")
        if current["status"] == "waiting" and timeout is not None:
            return questions.receipt("waiting", call_id, result=current["result"], error="等待用户答复超时。")
        return current


def _cancel_calls_locked(
    engine,
    turn: dict,
    *,
    delivery_filter: str | None,
    call_id: str | None = None,
    attempt_id: str | None = None,
    reason: str = "任务已取消或停止。",
    save: bool = True,
) -> tuple[list[dict], list[tuple[threading.Event | None, object, dict]]]:
    calls = turn.get("_askCalls")
    if not isinstance(calls, dict):
        return [], []
    waiters = _live_waiters(engine)
    cancelled_receipts: list[dict] = []
    deliveries: list[tuple[threading.Event | None, object, dict]] = []
    cancelled_qids: set[str] = set()
    changed = False

    for cid, call_rec in calls.items():
        if not isinstance(call_rec, dict) or call_rec.get("status") != "waiting":
            continue
        if delivery_filter is not None and call_rec.get("delivery", "queue") != delivery_filter:
            continue
        if call_id is not None and cid != call_id:
            continue
        if attempt_id is not None and call_rec.get("attempt_id") != str(attempt_id):
            continue
        call_rec["status"] = "cancelled"
        call_rec["error"] = reason
        call_rec["replied"] = True
        cancelled_qids.update(call_rec.get("question_ids", ()))
        changed = True

    if cancelled_qids and isinstance(turn.get("questions"), list):
        active_waiting_qids: set[str] = set()
        for call_rec in calls.values():
            if isinstance(call_rec, dict) and call_rec.get("status") == "waiting":
                active_waiting_qids.update(call_rec.get("question_ids", ()))
        new_questions = []
        for row in turn["questions"]:
            if (
                isinstance(row, dict)
                and row.get("id") in cancelled_qids
                and row.get("id") not in active_waiting_qids
                and _is_pending(row)
            ):
                new_questions.append(
                    dict(row, dismissed=True, cancelled=True, state="cancelled")
                )
            else:
                new_questions.append(row)
        turn["questions"] = new_questions

    if changed:
        for cid, call_rec in calls.items():
            if (
                isinstance(call_rec, dict)
                and call_rec.get("status") == "cancelled"
                and (call_id is None or cid == call_id)
                and (attempt_id is None or call_rec.get("attempt_id") == str(attempt_id))
                and (delivery_filter is None or call_rec.get("delivery", "queue") == delivery_filter)
            ):
                result = questions.build_call_result(turn, call_rec)
                call_rec["result"] = copy.deepcopy(result)
                rec_out = questions.receipt("cancelled", cid, result=result, error=call_rec.get("error", reason))
                cancelled_receipts.append(rec_out)
                waiter = waiters.get((turn["jid"], cid))
                if waiter and not waiter.get("delivered"):
                    waiter["delivered"] = True
                    waiter["receipt"] = copy.deepcopy(rec_out)
                    deliveries.append((waiter.get("event"), waiter.get("callback"), rec_out))
        if save:
            engine.save(turn)
        engine.team_changed.notify_all()

    return cancelled_receipts, deliveries


def cancel_live(
    engine,
    turn: dict,
    *,
    call_id: str | None = None,
    attempt_id: str | None = None,
    reason: str = "任务已取消或停止。",
) -> list[dict]:
    """Cancel pending live ask_user requests on `turn` and wake all waiters."""
    with engine.team_changed:
        receipts, deliveries = _cancel_calls_locked(
            engine,
            turn,
            delivery_filter="live",
            call_id=call_id,
            attempt_id=attempt_id,
            reason=reason,
            save=True,
        )
    _deliver_callbacks(engine, deliveries)
    return receipts


def cancel_turn(
    engine,
    turn: dict,
    *,
    reason: str = "任务已取消或停止。",
) -> list[dict]:
    """Cancel all unfinished live and queued ask_user calls when a turn aborts or is deleted."""
    with engine.team_changed:
        receipts, deliveries = _cancel_calls_locked(
            engine,
            turn,
            delivery_filter=None,
            reason=reason,
            save=turn.get("sid") not in getattr(engine, "deleted_sessions", ()),
        )
    _deliver_callbacks(engine, deliveries)
    return receipts


def advance_attempt(
    engine,
    turn: dict,
    new_attempt_id,
    *,
    reason: str = "已切换到新的执行尝试。",
) -> list[dict]:
    """Retire the current attempt so stale calls or answers from it cannot mutate newer attempts."""
    cleaned = questions._clean_attempt(new_attempt_id)
    if not cleaned:
        raise ValueError("新的 attempt_id 无效。")
    with engine.team_changed:
        previous = turn.get("_activeAttempt")
        retired = list(turn.get("_retiredAttempts") or [])
        if previous and previous != cleaned and previous not in retired:
            retired.append(previous)
        turn["_retiredAttempts"] = retired
        turn["_activeAttempt"] = cleaned
        receipts, deliveries = _cancel_calls_locked(
            engine,
            turn,
            delivery_filter="live",
            attempt_id=previous if previous and previous != cleaned else None,
            reason=reason,
            save=False,
        )
        engine.save(turn)
        engine.team_changed.notify_all()
    _deliver_callbacks(engine, deliveries)
    return receipts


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
    ask_owners = engine._ask_call_owners = {}
    engine._live_waiters = {}
    for source in list(engine.turns.values()):
        if source["sid"] in engine.deleted_sessions:
            continue
        receipts = source.get("_replyReceipts")
        if isinstance(receipts, dict):
            for request in receipts:
                owners[request] = source["jid"]
        calls = source.get("_askCalls")
        if isinstance(calls, dict):
            for cid in calls:
                ask_owners[cid] = source["jid"]
            # Any live in-flight ask_user loses its worker connection across restart.
            # Retire it cleanly so it neither hangs pending nor leaks into queue resume.
            with engine.team_changed:
                _cancel_calls_locked(
                    engine,
                    source,
                    delivery_filter="live",
                    reason="引擎已重启，原实时提问连接已中断。",
                    save=True,
                )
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
    last_list = source.pop("_lastQuestions", None)
    last = source.pop("_lastQuestion", None)
    reopen_ids = set(last_list) if isinstance(last_list, list) else ({last} if last else set())
    source.pop("responseJID", None)
    source.pop("_responseRefs", None)
    for item in source["questions"]:
        if item["id"] in reopen_ids:
            item.pop("answer", None)
            item.pop("dismissed", None)
    calls = source.get("_askCalls")
    if isinstance(calls, dict) and reopen_ids:
        for call_rec in calls.values():
            if (
                isinstance(call_rec, dict)
                and call_rec.get("delivery", "queue") == "queue"
                and any(qid in reopen_ids for qid in call_rec.get("question_ids", ()))
            ):
                call_rec["status"] = "waiting"
                call_rec.pop("response_jid", None)
                call_rec["result"] = questions.build_call_result(source, call_rec)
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
    pending_map = parent.setdefault("_childApprovals", {})
    jid = child["jid"]
    previous = pending_map.get(jid)
    card = child.get("codexApproval") if child["phase"] == "run" else None
    if card and card.get("id") == parent.get("_decidedChildCards", {}).get(jid):
        return False  # A late report must not replace a newer card from this worker.
    if card:
        pending_map[jid] = card
    else:
        pending_map.pop(jid, None)
    old = parent.get("codexApproval")
    _show_next_approval(parent)
    return previous != pending_map.get(jid) or old != parent.get("codexApproval")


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


def handle(first, second, binding=None, *, engine=None, on_resolve=None, delivery=None):
    """Dual entry:
    - handle(engine, message): legacy/client answerQuestion command handler.
    - handle(action, args, binding, *, engine=..., on_resolve=...): structured ask_user entry.
    """
    if binding is not None or isinstance(first, str):
        return handle_action(
            first, second, binding, engine=engine, on_resolve=on_resolve, delivery=delivery
        )
    return _handle_client_answer(first, second)


def _handle_client_answer(engine, message):
    ticket = message.get("ticket", "")
    deliveries: list[tuple[threading.Event | None, object, dict]] = []
    try:
        with engine.team_changed:
            turn = engine.turns.get(message.get("jid"))
            if not turn or turn["sid"] in engine.deleted_sessions:
                raise ValueError("原任务已不存在。")
            deliveries = _answer(engine, turn, message) or []
            engine.team_changed.notify_all()
        error = ""
    except (ValueError, OSError, TypeError, KeyError, RuntimeError) as exc:
        error = str(exc) or "请刷新后重新回答。"
    if deliveries:
        _deliver_callbacks(engine, deliveries)
    engine.publish({"kind": "answerReceipt", "ticket": ticket, "message": error})


def _resolve_item_value(item: dict, choice, text, dismiss: bool) -> dict:
    if choice is not None:
        options = {str(index): value for index, value in enumerate(item.get("options", ()))}
        if not isinstance(choice, str) or choice not in options:
            raise ValueError("这个选项已不可用。")
        return {"answer": options[choice]}
    if dismiss:
        return {"dismissed": True}
    if item.get("allowFreeText") is False:
        raise ValueError("请从当前问题的选项中选择。")
    if not isinstance(text, str) or not text.strip():
        raise ValueError("请填写答复。")
    return {"answer": text.strip()}


def _parse_batch_entries(message: dict) -> list[tuple[str, object, object, bool]]:
    raw_answers = message.get("answers")
    if not isinstance(raw_answers, list) or not raw_answers:
        raise ValueError("请检查提问和答复。")
    parsed = []
    seen: set[str] = set()
    for entry in raw_answers:
        if not isinstance(entry, dict):
            raise ValueError("请检查提问和答复。")
        qid = entry.get("id")
        choice = entry.get("choice")
        text = entry.get("answer")
        dismiss = entry.get("dismiss") is True
        if (
            not isinstance(qid, str)
            or not qid
            or qid in seen
            or (choice is not None) + (text is not None) + dismiss != 1
        ):
            raise ValueError("请检查提问和答复。")
        seen.add(qid)
        parsed.append((qid, choice, text, dismiss))
    return parsed


def _answer(engine, turn, message):
    request = message.get("requestID")
    if not isinstance(request, str) or not request:
        raise ValueError("请检查提问和答复。")

    is_batch = "answers" in message and message.get("id") is None
    if is_batch:
        if (
            message.get("choice") is not None
            or message.get("answer") is not None
            or message.get("dismiss") is True
        ):
            raise ValueError("请检查提问和答复。")
        entries = _parse_batch_entries(message)
        signature = hashlib.sha256(
            json.dumps(["batch", entries], ensure_ascii=False).encode()
        ).hexdigest()
    else:
        qid = message.get("id")
        choice = message.get("choice")
        text = message.get("answer")
        dismiss = message.get("dismiss") is True
        if (
            not isinstance(qid, str)
            or not qid
            or (choice is not None) + (text is not None) + dismiss != 1
        ):
            raise ValueError("请检查提问和答复。")
        entries = [(qid, choice, text, dismiss)]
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
        return []

    # Phone request IDs already include the device. Index the durable receipts
    # across jobs so a retry with a different (jid, id) cannot answer a new card.
    if not hasattr(engine, "_reply_owners"):
        engine._reply_owners = {}
    owners = engine._reply_owners
    if request in owners and owners[request] != turn["jid"]:
        raise ValueError("这次答复属于另一项任务，请刷新问题。")

    if not is_batch:
        qid, choice, text, dismiss = entries[0]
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
            return []

    pending_by_id = {q["id"]: q for q in pending(turn)}
    targets = []
    deliveries_seen: set[str] = set()
    for qid, choice, text, dismiss in entries:
        item = pending_by_id.get(qid)
        if not item:
            raise ValueError("问题已处理或状态已更新，请刷新。")
        mode = _delivery_of(item)
        deliveries_seen.add(mode)
        if len(deliveries_seen) > 1:
            raise ValueError("同一次提交不能混用实时提问与队列提问。")
        targets.append((item, _resolve_item_value(item, choice, text, dismiss)))

    mode = next(iter(deliveries_seen))
    if mode == "live":
        if turn["phase"] != "run" or not engine.can_stop(turn):
            raise ValueError("实时提问已结束或任务正在停止，请刷新。")
        active_attempt = turn.get("_activeAttempt")
        calls = turn.get("_askCalls") or {}
        for item, _ in targets:
            if active_attempt and item.get("attemptId") and item["attemptId"] != active_attempt:
                raise ValueError("该尝试的实时提问已过期，请刷新。")
            call_rec = calls.get(item.get("callId", ""))
            if not isinstance(call_rec, dict) or call_rec.get("status") != "waiting":
                raise ValueError("实时提问已处理或已取消，请刷新。")

        previous = copy.deepcopy(turn)
        updates = {item["id"]: value for item, value in targets}
        turn["questions"] = [
            dict(q, **updates[q["id"]]) if q["id"] in updates else q
            for q in turn["questions"]
        ]
        turn["_replyReceipts"] = {**receipts, request: signature}
        deliveries = _sync_call_records(engine, turn, delivery_filter="live")
        try:
            engine.save(turn)
        except Exception:
            # Roll back delivered flag on waiters if save failed before commit.
            waiters = _live_waiters(engine)
            for _, _, payload in deliveries:
                waiter = waiters.get((turn["jid"], payload["call_id"]))
                if waiter:
                    waiter["delivered"] = False
                    waiter["receipt"] = None
            turn.clear()
            turn.update(previous)
            raise
        owners[request] = turn["jid"]
        return deliveries

    # Persistent queue continuation branch.
    if turn.get("responseJID") or not _waiting(turn):
        raise ValueError("问题已处理或状态已更新，请刷新。")
    refs = project_memory.references(message).get(
        "memoryRefs", turn.get("memoryRefs", []) if "memoryRefs" not in message else []
    )
    previous = copy.deepcopy(turn)
    updates = {item["id"]: value for item, value in targets}
    turn["questions"] = [
        dict(q, **updates[q["id"]]) if q["id"] in updates else q
        for q in turn["questions"]
    ]
    turn["_replyReceipts"] = {**receipts, request: signature}
    turn.update(
        _lastQuestion=entries[-1][0],
        _lastQuestions=[qid for qid, _, _, _ in entries],
        _lastReceipt=request,
    )
    complete = not pending(turn, delivery="queue")
    ready = complete and any(q.get("answer") for q in _queue_questions(turn))
    try:
        if ready:
            engine.require_enabled(turn)
            turn.update(responseJID=uuid.uuid4().hex, _responseRefs=refs)
        if turn.get("goal") and complete and not ready:
            turn["goal"] = dict(turn["goal"], state="paused", canResume=True,
                                detail="问题已略过，可补充说明后继续。")
        _sync_call_records(engine, turn, delivery_filter="queue")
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
    return []
