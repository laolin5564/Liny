"""Let the host finish with what is done while slow members keep working.

A release moves every unfinished member, with its live job, into a new turn of
the same conversation. Nothing is stopped or dispatched twice. The host of the
first turn starts at once. When the moved members return, their changes are
merged into the newest project files and the host reviews them separately.
"""

from __future__ import annotations

import copy
import json
import shutil
import time
import uuid
from pathlib import Path

import agent_merge
import answer_queue
import changes
import crew
import crew_feed
import team_proposal

ORIGIN = "members-original"
END = {"done", "error", "cancelled"}
MOVED = "转入后续轮次"
# Wait half as long again as the slowest finished member, within these limits.
GRACE = (300, 1200)


def origin(engine, parent):
    """The snapshot every member of this round started from."""
    return engine.stage(parent) / (ORIGIN if parent.get("lateFrom") else "original")


def next_turn(queue):
    """Bring the first turn that can run to the front. Members still at work never block it."""
    for index, turn in enumerate(queue or ()):
        if turn.get("lateFrom") and turn["_step"] == "delegate" and not turn.get("_lateReady"):
            continue
        if index:
            queue.insert(0, queue.pop(index))
        return turn
    return None


def _cards(parent):
    return {b["id"]: b for b in parent["blocks"] if b["kind"] == "subagent"}


def check(parent):
    """Explain why a manual request cannot be honoured. Caller holds stateLock."""
    if parent.get("lateFrom"):
        raise ValueError("这一轮正在等待转入的成员，不影响你继续发送新任务。")
    if parent.get("goal"):
        raise ValueError("持续目标需要等本轮成员全部结束后统一验收。")
    states = [card["state"] for card in _cards(parent).values()]
    if "busy" not in states:
        raise ValueError("成员都已结束，正在交给主持人。")
    if "ok" not in states:
        raise ValueError("还没有成员交付结果，暂时无法先汇总。")


def grace(children):
    longest = max((c["ended"] - c["started"] for c in children if c.get("ended") and c.get("started")), default=0)
    return min(max(longest / 2, GRACE[0]), GRACE[1])


def _unsettled(engine, group, launched, outcomes):
    """Open records, or None while one of them is between being launched and having a job."""
    rows = [r for r in group if r["jid"] not in outcomes]
    if any(r["jid"] in launched and r["jid"] not in engine.child_jobs for r in rows):
        return None
    return rows


def due(engine, parent, group, launched, outcomes):
    with engine.stateLock:
        if (
            parent.get("lateFrom") or parent.get("goal") or parent.get("_releaseFailed")
            or engine.close.is_set() or (engine.stage(parent) / "stop").exists()
        ):
            return False
        rows = _unsettled(engine, group, launched, outcomes)
        if not rows:
            return False
        cards = _cards(parent)
        delivered = [r for r in group if cards[r["jid"]]["state"] == "ok" and r["jid"] in outcomes]
        if not delivered:
            return False
        if parent.get("_wrap"):
            return True
        # Opinions are meant to be compared side by side, and a member waiting for
        # another one still has a place in this round. Only the user may cut those short.
        if parent["mode"] == "ask" or any(r["jid"] not in launched for r in rows):
            return False
        if len(delivered) * 2 < len(group):
            return False
        ended = [outcomes[r["jid"]] for r in group if r["jid"] in outcomes]
        return time.time() - max(c.get("ended", 0) for c in ended) >= grace(ended)


def _new(engine, parent, factory):
    msg = {key: parent[key] for key in team_proposal._SOURCE_FIELDS if key in parent}
    msg.update(
        jid=uuid.uuid4().hex, prompt="继续收取上一轮未完成的分工，交回后合并到最新项目。",
        attachments=[], instruction=parent.get("_instruction", ""), memoryRefs=parent.get("memoryRefs", []),
        consultModel=parent.get("_consultModel", ""), consultEffort=parent.get("_consultEffort", ""),
    )
    late = factory(msg, engine.root)
    engine.bind_sources(late, parent)
    late.update(
        lateFrom=parent["jid"], _step="delegate", phase="run", teamwork="members", _interactive=False,
        _sourcePrompt=parent["prompt"], _sourceAttachments=parent["attachments"],
        **{key: copy.deepcopy(parent[key]) for key in
           ("swarm", "_seats", "_seatFails", "_benched", "_presets", "_catalog", "branch", "sessionRefs") if key in parent},
    )
    return late


def release(engine, parent, group, launched, outcomes, factory):
    """Runs on the round's own thread. Returns whether the roster changed."""
    stage = None
    try:
        late = _new(engine, parent, factory)
        stage = engine.stage(late)
        stage.mkdir(mode=0o700)
        agent_merge.copy_original(origin(engine, parent), stage / ORIGIN)
        shutil.copyfile(engine.stage(parent) / "capture.json", stage / "capture.json")
        with engine.stateLock:
            rows = _unsettled(engine, group, launched, outcomes)
            if (
                not rows or engine.close.is_set() or parent["sid"] in engine.deleted_sessions
                or (engine.stage(parent) / "stop").exists()
            ):
                shutil.rmtree(stage, ignore_errors=True)
                return False
            _fill(engine, parent, late, rows, launched)
            engine.save(late, False)
            engine._register(late)
            engine.queues[late["sid"]].append(late)
            _move(engine, parent, late)
            engine.push(late)
    except (OSError, ValueError, RuntimeError) as exc:
        if stage is not None:
            shutil.rmtree(stage, ignore_errors=True)
        with engine.stateLock:
            parent.pop("_wrap", None)
            parent["_releaseFailed"] = True
        engine.publish({"kind": "problem", "message": f"未能先行汇总，仍会等待全部成员。{exc}"})
        return False
    engine.background(drive, engine, late, factory)
    return True


def _fill(engine, parent, late, rows, launched):
    """Choose who continues as a member and what is left for the later host."""
    cards, open_ids = _cards(parent), {r["member"]["memberID"] for r in rows}
    moving, left = set(), []
    # A task can only keep waiting for members that move with it. One that also
    # needs a finished member would miss that member's code in its private copy.
    for rec, _ in crew.order(parent["_children"]):
        key, deps = rec["member"]["memberID"], rec["member"]["dependencies"]
        if key not in open_ids:
            continue
        if rec["jid"] in launched or moving.issuperset(deps):
            moving.add(key)
        else:
            left.append(rec)
    for rec in rows:
        if rec["member"]["memberID"] not in moving:
            continue
        rec = copy.deepcopy(rec)
        rec["member"]["dependencies"] = [d for d in rec["member"]["dependencies"] if d in moving]
        late["_children"] = [*late.get("_children", []), rec]
        late["blocks"].append(dict(copy.deepcopy(cards[rec["jid"]]), dependencies=rec["member"]["dependencies"]))
    late["_movedMembers"] = sorted(open_ids)
    if left:
        late["_hostShare"] = "以下分工的前置成果已在上一轮交付，请在当前副本里接着完成\n" + "\n".join(
            rec["member"]["assignment"] for rec in left)


def _child(engine, jid):
    child = engine.child_jobs.get(jid)
    if child is None:
        try:
            child = json.loads((engine.runs / jid / "agent.json").read_bytes())
        except (OSError, ValueError):
            return None  # Not started yet. A damaged record is reported when it is opened.
    return child if isinstance(child, dict) else None


def _save(engine, turn):
    # The later round is already durable and names every moved member, so a
    # restart repeats this step. A full disk must not undo the hand-over.
    try:
        engine.save(turn, False)
    except OSError:
        engine.publish({"kind": "problem", "message": "成员转入后续轮次的记录暂未保存，重启后会自动核对。"})


def _move(engine, parent, late):
    """Hand over live jobs. Safe to repeat after a crash between any two writes."""
    ids = set(late["_movedMembers"])
    pending = any(r["member"]["memberID"] in ids for r in parent["_children"])
    for rec in late["_children"]:
        jid = rec["jid"]
        child = _child(engine, jid)
        if child and child.get("_parent") == parent["jid"]:
            child["_parent"] = late["jid"]
            _save(engine, child)
            answer_queue.update_child_approval(late, child)
        if pending:
            answer_queue.update_child_approval(parent, dict(jid=jid, phase="moved"))
    if not pending:
        return  # A restart after a completed hand-over.
    parent["_children"][:] = [r for r in parent["_children"] if r["member"]["memberID"] not in ids]
    kept = {r["member"]["memberID"] for r in parent["_children"]}
    for rec in parent["_children"]:
        rec["member"]["dependencies"] = [d for d in rec["member"]["dependencies"] if d in kept]
    for card in parent["blocks"]:
        if card["kind"] != "subagent":
            continue
        if card["memberID"] in ids and not card.get("movedTo"):
            crew_feed.clear(card)
            card.update(
                state="stopped", crewStatus=MOVED, movedTo=late["jid"], mergeState="none", mergeDetail="",
                detail="本轮先汇总已完成的部分。这项分工保留现有进度继续执行，结果在后续轮次交回。",
            )
    mail = parent.get("crewMessages", [])
    waiting = [m for m in mail if m["memberID"] in ids and m["state"] in ("queued", "pending")]
    if waiting:
        known = {m["requestID"] for m in late.get("crewMessages", [])}
        late.setdefault("crewMessages", []).extend(m for m in waiting if m["requestID"] not in known)
        parent["crewMessages"] = [m for m in mail if m not in waiting]
        _save(engine, late)
    parent.pop("_wrap", None)
    _save(engine, parent)
    engine.push(parent)


def drive(engine, late, factory):
    """Collect moved members outside the conversation's queue, then ask for a place in it."""
    import subagents  # The scheduler calls this module in turn.

    try:
        if not subagents._batch(engine, late, late["_children"], False, factory):
            return  # Shutting down. The jobs are joined again after a restart.
        with engine.stateLock:
            late["_lateReady"] = True
            engine.save(late)
    except Exception as exc:  # noqa: BLE001 - the queue repeats the step and records the failure
        if engine.close.is_set():
            return
        late["_lateReady"] = True
        engine.publish({"kind": "problem", "message": str(exc)})
    engine.kick(late["sid"])


def restore(engine):
    """Finish an interrupted hand-over before either round can run."""
    with engine.stateLock:
        for late in list(engine.turns.values()):
            if not late.get("lateFrom") or late["phase"] in END or late["_step"] != "delegate":
                continue
            parent = engine.turns.get(late["lateFrom"])
            if parent and "_children" in parent:
                _move(engine, parent, late)


def resume(engine, factory):
    with engine.stateLock:
        rows = [
            t for t in engine.turns.values()
            if t.get("lateFrom") and t["phase"] not in END and t["_step"] == "delegate" and not t.get("_lateReady")
        ]
    for late in rows:
        engine.background(drive, engine, late, factory)


def rebase(engine, turn):
    """Take the project as it is now, including what the first round and the user changed since."""
    stage = engine.stage(turn)
    with engine.stateLock:
        if any(t["started"] > turn["started"] for t in engine._session_rows(turn["sid"])):
            # It answers after those messages, so it also reads and appears after them.
            turn["started"] = time.time()
    base, original = stage / "base", stage / "original"
    for path in (base, original):
        shutil.rmtree(path, ignore_errors=True)
    info = changes.capture(Path(turn["project"]), base)
    base.rename(original)
    resume_native, native, missing = engine.continuation(turn, engine.route(turn) is engine.runners)
    turn.update(
        branch=info["branch"], fileCount=info["files"], byteCount=info["bytes"],
        _resume=resume_native, _nativeResume=native, _contextTurns=missing,
    )


def summary_note(turn):
    if turn.get("lateFrom"):
        return (
            "这些成员在上一轮先行汇总后继续执行，现在交回结果。当前副本取自最新项目，"
            "他们的改动已在此基础上合并。请核对与上一轮成果的衔接，只汇总新交回的部分。\n"
        )
    if any(b.get("movedTo") for b in turn["blocks"] if b["kind"] == "subagent"):
        return (
            "标有 later 的分工仍在执行，结果会在后续轮次交回并由你再次整合。"
            "请先完成其余部分，不要代做这些分工，也尽量不改动它们的 writeScopes。\n"
        )
    return ""
