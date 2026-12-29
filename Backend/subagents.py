"""Parallel work scoped to a single Liny turn.

The parent is the sole entry in the user's queue. Each child has its own
checkpoint, session, provider job and snapshot. Only the parent may publish
a change to the project. A restarted parent joins the same jobs by ID.
"""

from __future__ import annotations

import contextlib
import json
import posixpath
import re
import shutil
import threading
import time
import uuid
from pathlib import PurePosixPath

import agent_merge
import agent_routing
import answer_queue
import changes
import crew
import crew_feed
import crew_mail
import frames
import history_store
import late_members
import provider_registry
import swarm

END = {"done", "error", "cancelled"}
_WRITE = re.compile(
    r"实现|编写|写入|开发|补[充上]?测试|修[复改]|解决|清理|优化|完善|重构|改[动为成]|新增|添加|删除|创建|执行|运行|部署|落地|干活|implement|fix|build|edit|write",
    re.I,
)
_ASK = re.compile(
    r"问(?!题)|咨询|分析|建议|意见|看|查[看阅]|检查|审|评|复核|判断|讨论|回答|解释|对比|review|ask|opinion",
    re.I,
)


def _member(item):
    if (
        not isinstance(item, dict)
        or not isinstance(item.get("provider"), str)
        or item["provider"] not in provider_registry.ids()
    ):
        raise ValueError("请选择有效的协作智能体。")
    member = {k: item.get(k, "") for k in ("provider", "model", "effort", "assignment")}
    if not all(isinstance(v, str) for v in member.values()):
        raise ValueError("协作成员的模型或分工格式有误。")
    member.update(crew.fields(item))
    member.update(agent_routing.codex_speed(member["provider"], item))
    if item.get("codexAccess") is not None:
        member["codexAccess"] = item["codexAccess"]
    return member


def configure(msg):
    if msg.get("groupID") or msg.get("assignment"):
        return {}  # A manual team member is already executing an assignment.
    members, presets = msg.get("members", []), msg.get("agentPresets", [])
    catalog = msg.get("modelCatalog", {})
    if (
        not isinstance(members, list)
        or not isinstance(presets, list)
        or not isinstance(catalog, dict)
    ):
        raise ValueError("协作成员设置不完整。")
    if not all(
        key in provider_registry.ids()
        and isinstance(values, list)
        and all(isinstance(s, str) for s in values)
        for key, values in catalog.items()
    ):
        raise ValueError("协作模型列表格式有误。")
    if msg.get("solo") not in (None, False, True):
        raise ValueError("协作成员设置不完整。")
    # A queued turn retains the selected models. Credentials never live here.
    return dict(
        _members=[_member(m) for m in members],
        _presets=[_member(m) for m in presets],
        _catalog=catalog,
        _legacyConsult="consultModel" in msg and "agentPresets" not in msg,
        **({"swarm": True} if swarm.requested(msg) else {}),
        # The user saw whom this message would invite and chose to send it to the host alone.
        **({"_solo": True} if msg.get("solo") and not members else {}),
    )


def candidates(engine, turn):
    if "_members" not in turn or turn.get("_parent") or turn.get("_solo"):
        return [], False
    if turn.get("swarm"):
        return [_member(m) for m in swarm.seats(turn, engine.enabled)], True
    with engine.stateLock:
        if turn["_members"]:
            group = [crew.follow_up(engine.turns, turn, member) for member in turn["_members"]]
            crew.ancestors(group)
            return group, agent_routing.wants_plan(turn["prompt"]) and any(
                not item["assignment"] for item in group
            )
        last = next(
            (
                v
                for v in reversed(engine.turns.values())
                if v["sid"] == turn["sid"]
                and v["started"] < turn["started"]
                and v["phase"] in END
                and (v.get("_children") or any(
                    b["kind"] == "consult" for b in v.get("blocks", [])
                ))
            ),
            {},
        )
        successful = {
            b["id"]
            for b in last.get("blocks", [])
            if b["kind"] == "subagent" and crew.answered(b)
        }
        previous = [
            crew.ensure_identity(dict(rec["member"], followUpJID=rec["jid"]), rec["jid"])
            for rec in last.get("_children", [])
            if rec["jid"] in successful
        ]
    if not previous and any(
        b["kind"] == "consult" and b["state"] == "ok" for b in last.get("blocks", [])
    ):
        previous = [
            dict(
                provider="codex",
                model=last.get("_consultModel", ""),
                effort=last.get("_consultEffort", ""),
                assignment="",
            )
        ]
    available = set(engine.enabled)
    group = agent_routing.plan(
        turn["prompt"],
        turn["provider"],
        turn["model"],
        available,
        turn["_presets"],
        turn["_catalog"],
        previous,
    )
    if (
        turn.get("_legacyConsult")
        and turn["provider"] == "deepseek"
        and len(group) == 1
        and group[0]["provider"] == "codex"
        and not group[0].get("followUpJID")
    ):
        return [], False
    planning = agent_routing.wants_plan(turn["prompt"])
    return [_member(m) for m in group], planning and bool(group)


def record(member):
    return dict(
        jid=uuid.uuid4().hex, sid=uuid.uuid4().hex,
        member=crew.ensure_identity(dict(member)),
    )


def cards(turn, records):
    return [
        dict(
            frames.block(
                r["jid"],
                "subagent",
                r["member"]["assignment"] or turn["prompt"],
                r["member"]["model"],
                "busy",
            ),
            provider=r["member"]["provider"],
            readOnly=bool(r["member"].get("readOnly", False)),
            **crew.card_fields(r["member"]),
            crewStatus="等待前置任务" if r["member"]["dependencies"] else "准备执行",
            mergeState="none", mergeDetail="", changedPaths=[],
        )
        for r in records
    ]


def settle(turn, group, planning):
    """Decide whether the host divides the work first. Returns (group, planning, choose)."""
    if turn.get("swarm"):
        return group, True, 0
    # A common implementation brief needs distinct work areas. A review may
    # deliberately ask several members to answer the very same question.
    if len(group) > 1:
        repeated = {m["assignment"] for m in group}
        if not turn.get("_members") and len(repeated) == 1 and _mode(turn, group[0]) != "ask":
            planning = True
            group = [dict(item, assignment="") for item in group]
        elif any(not m["assignment"] and _mode(turn, m) != "ask" for m in group):
            # Several members given the same open request would write the same files.
            planning = True
    if planning and all(item["assignment"] for item in group):
        planning = False
    choose = 0
    if planning and not turn.get("_members"):
        count = agent_routing.requested_count(turn["prompt"])
        if count and count < len(group):
            choose = count
    return group, planning, choose


def preview(engine, msg):
    """Whom sending this draft would invite. Nothing is stored or dispatched."""
    prompt, provider, model = (msg.get(k, "") for k in ("prompt", "provider", "model"))
    if not all(isinstance(v, str) for v in (prompt, provider, model, msg.get("sid", ""))):
        raise ValueError("协作成员设置不完整。")
    provider = provider or "claude"
    if provider not in provider_registry.ids() or msg.get("mode", "edit") not in ("ask", "edit", "agent"):
        raise ValueError("协作成员设置不完整。")
    settings = configure(msg)
    empty = dict(members=[], planning=False, choose=0, lead=None)
    if "_members" not in settings or len(prompt) > 20000:
        return empty
    turn = dict(
        settings,
        prompt=prompt.strip(),
        sid=msg.get("sid", ""),
        started=time.time(),
        provider=provider,
        model=model,
        mode=msg.get("mode", "edit"),
    )
    appointed = None
    if not turn["_members"]:
        appointed = agent_routing.lead(
            turn["prompt"], provider, model, turn["_presets"], turn["_catalog"]
        )
        if appointed and appointed["provider"] not in engine.enabled:
            appointed = None
    group, planning = candidates(engine, turn)
    group, planning, choose = settle(turn, group, planning)
    return dict(
        members=[dict(m, enabled=m["provider"] in engine.enabled) for m in group],
        planning=planning,
        choose=choose,
        lead=appointed,
        **({"swarm": True} if turn.get("swarm") else {}),
    )


def start(engine, turn, group, planning, **fields):
    group, planning, choose = settle(turn, group, planning)
    records = [record(m) for m in group]
    crew.ancestors([r["member"] for r in records])
    if planning:
        fields["_planner"] = record(_member(turn))
        if turn.get("swarm"):
            # Seats are not participants. The plan creates one record per task.
            fields["_seats"] = group
            if turn.get("_planChannel") == "structured":
                records = []
        if choose:
            fields["_choose"] = choose
    else:
        turn["blocks"].extend(cards(turn, records))
        crew.refresh_scopes(turn)
    # Visible progress for the client: the host is dividing the work, or members are at it.
    engine.update(
        turn,
        "run",
        _step="delegate",
        _children=records,
        _interactive=False,
        teamwork="plan" if planning else "members",
        **fields,
    )


def requires_queue(engine, turn):
    if turn.get("swarm"):
        return True
    if turn.get("_members"):
        # Resolve explicit follow-ups before accepting the request, and persist
        # generated IDs with the queued turn instead of changing them after restart.
        turn["_members"], _ = candidates(engine, turn)
        return True
    if not turn.get("_legacyConsult") and "_members" in turn:
        return bool(candidates(engine, turn)[0])
    return False


def _history(engine, parent, member):
    with engine.stateLock:
        prior = [
            t
            for t in engine.turns.values()
            if t["sid"] == parent["sid"]
            and t["started"] < parent["started"]
            and t["phase"] in END
        ]
    recipient = dict(parent, provider=member["provider"], model=member["model"])
    return history_store.conversation_context(recipient, prior, include_own=True)


def _shared_history(engine, parent, member):
    """Build the common quotation once, off the scheduler lock, for same-model peers."""
    lock = threading.Lock()
    text = None

    def read():
        nonlocal text
        with lock:
            if text is None:
                text = _history(engine, parent, member)
            return text

    return read


def task_input(engine, parent, rec, planner, prerequisites, history=None):
    member = rec["member"]
    if planner and parent.get("_seats"):
        text = swarm.plan_prompt(parent["_seats"])
    elif planner and parent.get("_planChannel") == "structured":
        roster = [
            dict(
                index=i,
                memberID=r["member"].get("memberID"),
                name=provider_registry.display_name(r["member"]["provider"]),
                model=r["member"]["model"],
                assignment=r["member"]["assignment"],
                writeScopes=r["member"].get("writeScopes", []),
            )
            for i, r in enumerate(parent["_children"])
        ]
        select = parent.get("_choose")
        selection = (
            f"只给选中的 {select} 位成员分配任务，其余候选不派任务。"
            if select
            else "给每位固定席位成员分配任务。"
        )
        text = (
            "你是主持人，现在只制定工作分工，不要开始实现，稍后由你汇总。"
            "必须调用 submit_plan 工具提交结构化固定席位计划，不要只在回复正文里输出计划。\n"
            'submit_plan 的 kind 使用 "fixed"；host 写明成员完成后由你承担的整理、整合和验收职责；'
            "tasks 每项包含：稳定字符串 id、assignment、agent（成员 memberID，或可唯一识别的席位名）、"
            "scopes（计划修改的项目相对路径数组）、after（前置任务 id 数组，只能指向本计划其他任务，避免循环）、"
            "read_only（布尔值，评审类任务设为 true）。\n"
            "不要使用回复中的 JSON 数组或「只读：」文字前缀表示分工；也不要重复提交已生效的计划。"
            f"{selection}已经给出的分工、依赖和范围保持原样。"
            "成员在各自的独立副本里工作，没有前置任务的成员同时启动。"
            "成员名单为 " + json.dumps(roster, ensure_ascii=False)
        )
    elif planner:
        roster = [
            dict(
                index=i,
                name=provider_registry.display_name(r["member"]["provider"]),
                model=r["member"]["model"],
                assignment=r["member"]["assignment"],
                **crew.card_fields(r["member"]),
            )
            for i, r in enumerate(parent["_children"])
        ]
        select = parent.get("_choose")
        scope = (
            f"从候选成员中选出最合适的 {select} 位，只给选中的成员分工。"
            if select
            else "给每位候选成员分工。"
        )
        text = (
            "你是主持人，现在只制定工作分工，不要开始实现，稍后由你汇总。"
            "成员在各自的独立副本里工作。没有前置任务的成员同时启动，有依赖的成员将收到"
            "全部前置结果与合并后的代码。成员结束后，无冲突的改动会并入你的副本。\n"
            "尽量安排可以并行的独立任务。分工写清目标、范围、交回内容。"
            "修改同一文件需接续工作时请明确先后依赖。评审、调研、找问题、出方案等任务以「只读：」开头。"
            f"{scope}已经给出的分工、依赖和范围保持原样。\n"
            "仅输出 JSON 数组，每位一项，含 index 整数和 assignment 中文字符串。"
            "dependencies 是前置成员的 memberID 数组（也可用 index 整数），只能指向已选中的其他成员，避免循环。"
            "writeScopes 是计划修改的项目相对路径数组。不需要时两项均用空数组。"
            '可以另加一项 {"host": true, "assignment": "…"}，写明成员完成后由你自己承担的工作。'
            "成员名单为 " + json.dumps(roster, ensure_ascii=False)
        )
    else:
        with engine.stateLock:
            peers = [
                f"{r['member']['memberID']} {provider_registry.display_name(r['member']['provider'])}："
                + (r["member"]["assignment"] or "按原始需求处理")
                for r in parent["_children"] if r["jid"] != rec["jid"]
            ]
            records = {b["id"]: b for b in parent["blocks"] if b["kind"] == "subagent"}
            dependencies = [
                dict(memberID=dep["member"]["memberID"], assignment=records[dep["jid"]]["body"],
                     reply=records[dep["jid"]]["detail"], changedPaths=records[dep["jid"]].get("changedPaths", []))
                for dep in prerequisites
            ]
            prior = crew.prior_context(engine.turns, parent, member)
            warning = records[rec["jid"]].get("scopeWarning", "")
        text = (
            "role=worker。你是本轮受邀的子 Agent，主持人是 "
            + provider_registry.display_name(parent["provider"])
            + "。只完成分给你的工作。不要再委派、调用其他模型或代替主持人总结。"
            "你在独立副本中工作。有改动时说明文件与验证结果，最后直接交回结论。"
            "\n你的成员 ID 为 " + member["memberID"]
            + "\n你的分工\n" + (member["assignment"] or "独立处理下方用户请求中交给你的部分。")
        )
        text += swarm.handover(rec)
        if member["writeScopes"]:
            text += "\n计划修改的相对路径\n" + "、".join(member["writeScopes"])
        if warning:
            text += "\n" + warning
        if peers:
            text += "\n其他成员的 ID 与分工，留给他们处理\n" + "\n".join(peers)
        if parent.get("_orchestrationVersion"):
            text += "\n有必要时用 send_message 向同组成员提供资料，不再转派。"
        else:
            text += (
            "\n如需与本轮其他成员沟通，单独输出一行并换行，不加代码围栏，格式为 "
            'LINY_MESSAGE {"to":"接收方成员ID","text":"协作消息"}。'
            "只能给本轮已有成员传递资料，不可发起新任务。不要等待回信。"
        )
        if prior:
            text += "\n这是针对你原卡片的追问。以下为该次记录，以本轮项目副本为准。\n"
            text += json.dumps(prior, ensure_ascii=False)
        if dependencies:
            text += "\n前置工作已完成，其改动已纳入你的起始副本。请在此基础上继续。前置回报仅供参考。\n"
            text += json.dumps(dependencies, ensure_ascii=False)
    quotation = history() if history else _history(engine, parent, member)
    return text + "\n" + quotation + "\n以下为用户原始需求。"


def _mode(parent, member):
    if parent["mode"] == "ask" or (member.get("provider") and provider_registry.get(member["provider"]).modes == ("ask",)):
        return "ask"
    if member.get("readOnly") is True:
        return "ask"
    if member.get("readOnly") is False:
        return parent["mode"]
    text = member["assignment"] or parent.get("_sourcePrompt") or parent["prompt"]
    if member["assignment"].lstrip(" 【[（(").startswith("只读"):
        return "ask"
    if _ASK.search(text) and not _WRITE.search(text):
        return "ask"
    return parent["mode"]


class DependencyError(ValueError):
    """A prerequisite failed or cannot become part of a consumer's input."""


class CheckpointError(ValueError):
    """The existing worker cannot be safely resumed or replaced."""


def _started(card):
    # Before the first worker save, a card is either ready or waiting for a peer.
    return (
        card["state"] != "busy" or bool(card.get("updates"))
        or card.get("crewStatus") in {"执行中", "正在停止", "接收改动", "等待重连"}
    )


def _checkpoint(engine, parent, rec):
    try:
        child = json.loads((engine.runs / rec["jid"] / "agent.json").read_bytes())
    except FileNotFoundError as exc:
        raise CheckpointError("找不到成员执行记录，未自动重发。") from exc
    except (OSError, ValueError, RecursionError) as exc:
        raise CheckpointError("无法读取成员执行记录，未自动重发。") from exc
    planner = (parent.get("_planner") or {}).get("jid") == rec["jid"]
    if (
        not isinstance(child, dict) or child.get("_parent") != parent["jid"]
        or child.get("jid") != rec["jid"] or child.get("sid") != rec["sid"]
        or ("provider" in child and child["provider"] != rec["member"]["provider"])
        or child.get("_planning", planner) is not planner
    ):
        raise CheckpointError("成员执行记录与本轮不匹配，未自动重发。")
    if (
        child.get("phase") not in ("done", "cancelled", "error", "upload", "run", "offline", "receive", "stopping")
        or (child["phase"] not in END and child.get("_step") not in ("upload", "poll", "receive"))
        or not isinstance(child.get("blocks"), list)
        or not all(isinstance(b, dict) and isinstance(b.get("kind"), str)
                   and isinstance(b.get("body"), str) for b in child["blocks"])
        or not isinstance(child.get("files", []), list)
        or not all(isinstance(f, dict) and isinstance(f.get("path"), str) for f in child.get("files", []))
    ):
        raise CheckpointError("成员执行记录不完整，未自动重发。")
    # A completed card is a second receipt. A stale or contradictory worker
    # file must neither relaunch its job nor replace that receipt on recovery.
    with engine.stateLock:
        card = next((b for b in parent["blocks"] if b["id"] == rec["jid"]), None)
    if card and card["state"] != "busy":
        if child["phase"] not in END:
            raise CheckpointError("成员执行记录早于已保存的结果，未自动重发。")
        if card["state"] == "stopped" and child["phase"] != "cancelled":
            raise CheckpointError("成员执行记录与已保存的停止状态不一致，未自动重发。")
        if card["state"] == "ok":
            answer, paths = _delivery(child)
            if child["phase"] != "done" or answer != card["detail"] or paths != card.get("changedPaths", paths):
                raise CheckpointError("成员执行记录与已保存的结果不一致，未自动重发。")
    if planner:
        child.setdefault("_planning", True)
    return child


def _assemble(engine, parent, stage, records, children):
    """Build the host or a dependent worker's own copy, never the user's project."""
    original = late_members.origin(engine, parent)
    # Late results join the newest project. Every other copy starts from the shared snapshot.
    onto = engine.stage(parent) / "original" if parent.get("lateFrom") and stage == engine.stage(parent) else None
    editing = {
        c["jid"]: c for c in children if c["phase"] == "done" and c.get("files")
    }
    if not editing:
        agent_merge.copy_original(onto or original, stage / "base")
        return {}
    # A previously completed descendant may still have a valid diff. Keep
    # unavailable ancestors as unsatisfied dependencies to avoid orphan edits.
    required = editing.keys() | {c["jid"] for c in children if c.get("_checkpointError")}
    needs = {
        r["jid"]: [d["jid"] for d in deps if d["jid"] in required]
        for r, deps in crew.order(records) if r["jid"] in editing
    }
    reports = agent_merge.combine(
        stage,
        [engine.runs / key for key in needs],
        original=original,
        baselines={key: editing[key].get("_crewBase") for key in needs},
        dependencies=needs,
        onto=onto,
    )
    return dict(zip(needs, reports, strict=True))


def _open_child(engine, parent, rec, planner, factory, prerequisites, history=None):
    stage = engine.runs / rec["jid"]
    with engine.stateLock:
        card = None if planner else next(b for b in parent["blocks"] if b["id"] == rec["jid"])
    if (card and _started(card)) or (stage / "agent.json").exists():
        return _checkpoint(engine, parent, rec)
    stage.mkdir(mode=0o700, exist_ok=True)
    member = rec["member"]
    msg = dict(
        member,
        jid=rec["jid"],
        sid=rec["sid"],
        project=parent["project"],
        auto=False,
        mode="ask" if planner else _mode(parent, member),
        prompt=parent.get("_sourcePrompt", parent["prompt"]),
        attachments=parent.get("_sourceAttachments", parent["attachments"]),
        memoryRefs=parent.get("memoryRefs", []),
        instruction=task_input(engine, parent, rec, planner, prerequisites, history),
    )
    child = factory(msg, engine.root)
    if not parent.get("_orchestrationVersion"):
        child.pop("_orchestrationVersion", None)
        child.pop("_planChannel", None)
        child["_legacyProtocol"] = True
    engine.bind_sources(child, parent)
    child.update(
        _parent=parent["jid"],
        _planning=planner,
        _step="upload",
        phase="upload",
        _resume=False,
        _nativeResume="",
        _interactive=(
            not planner and provider_registry.get(child["provider"]).steering
            and callable(getattr(engine.route(child), "steer", None))
        ),
        sessionRefs=parent.get("sessionRefs", []),
    )
    # A stop can arrive while a worker is building a long prompt. Skip the
    # project copy without discarding a previously persisted job on restart.
    if not planner and (stage / "stop").exists():
        with engine.stateLock:
            return _waiting_end(engine, parent, rec)
    try:
        upstream = [_checkpoint(engine, parent, dep) for dep in prerequisites]
    except CheckpointError as exc:
        raise DependencyError("前置任务的执行记录无法核对，未派发这项分工。") from exc
    reports = _assemble(engine, parent, stage, prerequisites, upstream)
    for report in reports.values():
        if report["error"] or report["conflicts"]:
            raise DependencyError("前置任务的改动无法同时合并，未派发这项分工。" + report["error"])
    if reports and child["mode"] != "ask":
        child["_crewBase"] = agent_merge.snapshot(stage / "base")
    shutil.copyfile(engine.stage(parent) / "capture.json", stage / "capture.json")
    with engine.stateLock:
        if not planner:
            crew_mail.attach(parent, child, member)
        engine.save(child)
    return child


def _output(child):
    return "\n\n".join(
        b["body"] for b in child["blocks"] if b["kind"] == "text" and b["body"].strip()
    )


def _delivery(child):
    paths = [f["path"] for f in child.get("files", [])]
    answer = _output(child)
    if not paths and crew_mail.messages_only(child, answer):
        return "", paths
    if not answer and paths:
        answer = "已修改 " + "、".join(paths)
    return answer, paths


_RESEND = "下轮可在「协作」中单独重发这项分工。"


def _checkpoint_card(parent, child):
    if child.get("_planning"):
        return False
    card = next(b for b in parent["blocks"] if b["id"] == child["jid"])
    old = card.copy()
    if child.get("_checkpointError"):
        reason = child["error"]
        if card["state"] == "busy":
            card.update(state="error", detail=card.get("detail") or reason)
        if card.get("mergeState") in ("pending", "merged") or (
            card.get("changedPaths") and card.get("mergeState") not in ("blocked", "conflict", "error")
        ):
            card.update(mergeState="blocked", mergeDetail="改动未并入主持人副本。")
        card["crewStatus"] = "恢复失败"
        if reason not in card.get("mergeDetail", ""):
            card["mergeDetail"] = card.get("mergeDetail", "") + reason
        return old != card
    if child.get("liveModel"):
        card["name"] = child["liveModel"]
    phase = child["phase"]
    if phase == "done":
        answer, paths = _delivery(child)
        card.update(
            state="ok" if answer else "error",
            detail=answer or "成员未返回文字答复或文件改动。" + _RESEND,
            crewStatus="已完成" if answer else "没有答复",
            changedPaths=paths,
            mergeState="pending" if paths else "unchanged",
            mergeDetail="等待并入主持人副本。" if paths else "",
        )
        if answer:
            crew_feed.clear(card)  # The full reply replaces the running commentary.
        else:
            crew_feed.attach(card, child)
    elif phase == "error":
        blocked = child.get("_dependencyFailure")
        reason = child.get("error") or "成员任务中断，未收到具体错误信息。"
        if blocked:
            hint = "请先处理前置任务，再重新派发这项分工。"
        elif child.get("_step") == "receive":
            hint = "未能接收该成员的改动。请先核对执行结果，再决定是否补做。"
        else:
            hint = _RESEND
        card.update(
            state="error", detail=reason + "\n" + hint,
            crewStatus="前置任务未就绪" if blocked else "执行失败",
            mergeState="blocked" if blocked else "none",
            mergeDetail="",
        )
        crew_feed.attach(card, child)
    elif phase == "cancelled":
        card.update(state="stopped", detail="已停止。", crewStatus="已停止", mergeState="none")
        crew_feed.attach(card, child)
    elif phase == "offline":
        card.update(crewStatus="等待重连", detail=child.get("error") or "等待重新连接")
    else:
        status = {"upload": "准备执行", "receive": "接收改动", "stopping": "正在停止"}
        card.update(state="busy", crewStatus=status.get(phase, "执行中"), detail="")
    return old != card


def _save_progress(engine, parent):
    # The worker checkpoint is authoritative. A failed parent refresh must
    # not overwrite that checkpoint or abort independent jobs.
    try:
        engine.save(parent)
    except OSError:
        engine.push(parent)
        engine.publish({"kind": "problem", "message": "协作进度暂未保存，成员状态以各自的执行记录为准。"})


def progress(engine, child, *, save_parent=True):
    with engine.stateLock:
        parent = engine.turns[child["_parent"]]
        if parent["_step"] != "delegate":
            return
        dirty = _checkpoint_card(parent, child)
        if not child.get("_planning") and (child["blocks"] or parent.get("crewMessages")):
            rec = next(r for r in parent["_children"] if r["jid"] == child["jid"])
            dirty |= crew_mail.exchange(engine, parent, child, rec["member"])
        dirty |= answer_queue.update_child_approval(parent, child)
        if save_parent and dirty:
            _save_progress(engine, parent)


def _work(engine, parent, rec, planner, factory, outcomes, prerequisites, history=None):
    child = None
    try:
        child = _open_child(engine, parent, rec, planner, factory, prerequisites, history)
        if child["phase"] not in END:
            with engine.stateLock:
                engine.child_jobs[child["jid"]] = child
                if (engine.stage(parent) / "stop").exists():
                    _stop(engine, rec["jid"])
                # Reconcile inboxes before polling a restored worker, even if
                # its runner has not emitted another frame in the meantime.
                progress(engine, child)
            try:
                engine.run(child)
            except (OSError, RuntimeError):
                # Retry only the already completed worker's file transfer.
                if child["_step"] != "receive" or engine.close.is_set():
                    raise
                engine.run(child)
        progress(engine, child)
    except Exception as exc:  # noqa: BLE001 - one failed provider must not abort its peers
        if engine.close.is_set():
            return
        if child is None:
            child = dict(
                jid=rec["jid"],
                sid=rec["sid"],
                _parent=parent["jid"],
                _planning=planner,
                _step="done",
                phase="error",
                blocks=[],
            )
        if isinstance(exc, CheckpointError):
            # Never overwrite an unreadable or foreign checkpoint. The parent's
            # existing receipt remains the only available copy of the reply.
            child.update(_checkpointError=True, error=str(exc), ended=time.time())
            progress(engine, child)
        else:
            engine.update(
                child, "error", error=str(exc) or "协作任务无法执行。", ended=time.time(),
                _dependencyFailure=isinstance(exc, DependencyError),
            )
    finally:
        with engine.stateLock:
            jid = (child or {}).get("jid", rec["jid"])
            engine.child_jobs.pop(jid, None)
            # Shutdown also returns from engine.run, with the worker still
            # resumable. Never turn that return into a failed prerequisite.
            if not engine.close.is_set():
                outcomes[jid] = child
            # The member may have moved to a later round while it was working.
            engine.interrupt[(child or {}).get("_parent", parent["jid"])].set()
            engine.interrupt.pop(jid, None)


def _stop(engine, jid):
    stage = engine.runs / jid
    stage.mkdir(mode=0o700, exist_ok=True)
    (stage / "stop").touch()
    engine.interrupt[jid].set()
    engine.close_macbook(jid)
    child = engine.child_jobs.get(jid)
    if child and child["_step"] == "upload" and child.get("_attempted"):
        engine.background(engine.route(child).cancel, jid)


def stop(engine, parent, member=None):
    """The parent ID and current roster are authoritative, even for a late click."""
    with engine.stateLock:
        if parent["_step"] != "delegate" or parent["phase"] in END:
            return
        roster = parent["_children"]
        if parent.get("_planner") and not parent.get("_planned"):
            roster = [parent["_planner"]]
        # A late click must not recreate an already retired interrupt.
        finished = {b["id"] for b in parent["blocks"] if b["kind"] == "subagent" and b["state"] != "busy"}
        for rec in roster:
            jid = rec["jid"]
            if jid not in finished and (member is None or jid == member):
                _stop(engine, jid)
                if member is not None:
                    # A waiting member has no worker thread to wake the scheduler.
                    engine.interrupt[parent["jid"]].set()
                    return


def control(engine, msg):
    """Add one participant or direct an instruction without creating a second host turn."""
    jid, rid = crew.identifier(msg.get("jid")), crew.identifier(msg.get("requestID"))
    action = msg.get("action")
    payload = {k: msg.get(k) for k in ("action", "memberID", "member", "text")}
    with engine.stateLock:
        parent = engine.turns.get(jid)
        if not parent or parent["sid"] in engine.deleted_sessions:
            raise ValueError("协作任务已不存在。")
        prior = parent.get("_crewRequests", {}).get(rid)
        if prior is not None:
            if prior != payload:
                raise ValueError("这条协作请求的标识已使用。")
            engine.push(parent)
            return
        if (
            parent.get("_step") != "delegate" or parent.get("teamwork") != "members"
            or parent.get("_crewClosing") or not engine.can_stop(parent)
        ):
            raise ValueError("当前已不在成员执行阶段。")
        roster = parent["_children"]
        if action == "add":
            member = crew.follow_up(engine.turns, parent, _member(msg.get("member")))
            record_to_add = record(member)
            crew.ancestors([r["member"] for r in roster] + [record_to_add["member"]])
            roster.append(record_to_add)
            parent["blocks"].extend(cards(parent, [record_to_add]))
            crew.refresh_scopes(parent)
        elif action == "message":
            target, text = crew.identifier(msg.get("memberID")), msg.get("text")
            if not isinstance(text, str) or not text.strip():
                raise ValueError("请输入发给成员的消息。")
            if not any(r["member"]["memberID"] == target for r in roster):
                raise ValueError("找不到本轮的目标成员。")
            if not crew_mail.enqueue(parent, rid, "host", target, text.strip()):
                raise ValueError("这条消息的标识已使用。")
        elif action == "wrap":
            late_members.check(parent)
            parent["_wrap"] = True
            parent.pop("_releaseFailed", None)
        elif action == "reassign":
            target = crew.identifier(msg.get("memberID"))
            rec = next((r for r in roster if r["member"]["memberID"] == target), None)
            if not parent.get("_seats") or not rec or rec["jid"] not in engine.child_jobs:
                raise ValueError("这项任务当前没有成员在执行，无需换人。")
            rec["withdrawn"] = True
        else:
            raise ValueError("未知的协作操作。")
        parent.setdefault("_crewRequests", {})[rid] = payload
        try:
            engine.save(parent, announce=False)
        except Exception:
            # A retry must not see a receipt for a request that was never persisted.
            del parent["_crewRequests"][rid]
            if action == "add":
                roster.pop()
                parent["blocks"].pop()
                crew.refresh_scopes(parent)
            elif action == "wrap":
                parent.pop("_wrap", None)
            elif action == "reassign":
                rec.pop("withdrawn", None)
            else:
                parent["crewMessages"].pop()
            raise
        if action == "reassign":
            _stop(engine, rec["jid"])
        if crew_mail.pump(engine, parent):
            try:
                engine.save(parent)
            except OSError:
                # The outbox and request ID are already durable. Sending a refusal
                # now could make a phone enqueue a second copy under a new ID.
                engine.push(parent)
                engine.publish({"kind": "problem", "message": "成员请求已受理，送达状态暂未保存，无需重发。"})
        else:
            engine.push(parent)
        engine.interrupt[jid].set()


def _waiting_end(engine, parent, rec, error="", *, save_parent=True):
    """Persist a stopped/blocked member even though no provider job was started."""
    stage = engine.runs / rec["jid"]
    stage.mkdir(mode=0o700, exist_ok=True)
    child = dict(
        jid=rec["jid"], sid=rec["sid"], _parent=parent["jid"], blocks=[],
        _step="done", phase="error" if error else "cancelled", _dependencyFailure=bool(error),
        ended=time.time(), error=error,
    )
    # Keep each child durable. Publish the whole blocked chain in one parent update.
    engine.save(child, announce=False)
    progress(engine, child, save_parent=save_parent)
    engine.interrupt.pop(rec["jid"], None)
    return child


def _batch(engine, parent, group, planner, factory):
    # The live roster can grow until the same lock closes the intake.
    launched, outcomes = set(), {}
    ids, pending = {}, []
    due = 0.0
    while not engine.close.is_set():
        ready = []
        if not planner and late_members.due(engine, parent, group, launched, outcomes):
            if late_members.release(engine, parent, group, launched, outcomes, factory):
                ids = {}
        with engine.stateLock:
            # An in-flight worker can return as the engine is winding down.
            # Leave the roster and its waiting dependents intact for restore.
            if engine.close.is_set():
                return None
            stopping = (engine.stage(parent) / "stop").exists()
            resolved = False
            if parent.get("_seats") and not planner and swarm.recycle(parent, group, launched, outcomes, stopping):
                ids, resolved = {}, True
            if len(ids) != len(group):
                ids = {r["member"]["memberID"]: r["jid"] for r in group}
                cards_by_id = {
                    b["memberID"]: b for b in parent["blocks"] if b["kind"] == "subagent"
                }
                # Topological order lets a cancellation or failure reach every
                # descendant in this pass, even for a reverse-ordered roster.
                pending = [(r, deps) for r, deps in crew.order(group) if r["jid"] not in launched]
            waiting, relaxed = [], False
            for rec, prerequisites in pending:
                jid, member = rec["jid"], rec["member"]
                stage = engine.runs / jid
                if jid in engine.child_jobs:
                    # Taken over from an earlier round. Its own thread is still collecting it.
                    waiting.append((rec, prerequisites))
                    continue
                if (
                    not planner and not _started(cards_by_id[member["memberID"]])
                    and not (stage / "agent.json").exists()
                ):
                    stopped = stopping or (stage / "stop").exists()
                    failed = [
                        key for key in member["dependencies"]
                        if ids[key] in outcomes and (
                            cards_by_id[key]["state"] != "ok" or outcomes[ids[key]].get("_checkpointError")
                        )
                    ]
                    if failed and not stopped and swarm.relax(parent, rec, failed):
                        waiting.append((rec, prerequisites))
                        relaxed = resolved = True
                        continue
                    if stopped or failed:
                        why = ""
                        if not stopped:
                            names = "、".join(
                                f"{provider_registry.display_name(r['member']['provider'])}（第 {i} 位）"
                                for i, r in enumerate(group, 1) if r["member"]["memberID"] in failed
                            )
                            why = f"前置成员 {names} 未完成任务，未派发这项分工。"
                        outcomes[jid] = _waiting_end(engine, parent, rec, why, save_parent=False)
                        launched.add(jid)
                        resolved = True
                        continue
                    if not all(ids[key] in outcomes for key in member["dependencies"]):
                        waiting.append((rec, prerequisites))
                        continue
                    if parent.get("_seats") and rec.get("seat") is None:
                        claimed = swarm.claim(parent, group, rec, _mode(parent, member) == "ask")
                        if claimed is None:
                            waiting.append((rec, prerequisites))
                            continue
                        resolved = True
                        if not claimed:
                            outcomes[jid] = _waiting_end(
                                engine, parent, rec, "所有执行席位都已连续失败，这项任务未派发。", save_parent=False)
                            launched.add(jid)
                            continue
                launched.add(jid)
                ready.append((rec, prerequisites))
            pending = waiting
            if relaxed:
                ids = {}  # Rebuild the order without the edges that were dropped.
            if resolved:
                _save_progress(engine, parent)
            if all(r["jid"] in outcomes for r in group):
                if not planner:
                    parent["_crewClosing"] = True
                return [outcomes[r["jid"]] for r in group]
            if not planner and time.monotonic() >= due:
                due = time.monotonic() + crew_feed.INTERVAL
                if crew_feed.refresh(parent, engine.child_jobs):
                    # Display only. The child's checkpoint already holds every step.
                    engine.push(parent)
        # Reserve jobs under the lock, but let the first thread start preparing
        # its copy while the scheduler creates the remaining independent workers.
        histories = {}
        for rec, prerequisites in ready:
            member = rec["member"]
            key = member["provider"], member["model"]
            if key not in histories:
                histories[key] = _shared_history(engine, parent, member)
            engine.background(
                _work, engine, parent, rec, planner, factory, outcomes, prerequisites, histories[key]
            )
        # Completion, roster changes and stops all signal the parent interrupt.
        # Only live card refresh needs a periodic wakeup.
        engine.pause(parent["jid"], crew_feed.INTERVAL if planner else max(0.0, due - time.monotonic()))
    return None


def _plan_receipt(status, call_id, result=None, error=None):
    return dict(status=status, call_id=call_id, result=result, error=error)


def _plan_copy(value):
    return json.loads(json.dumps(value, ensure_ascii=False))


def _binding_value(binding, key, default=None):
    if isinstance(binding, dict):
        return binding.get(key, default)
    return getattr(binding, key, default)


def _fixed_scopes(raw, owner):
    if not isinstance(raw, list):
        raise ValueError(f"{owner} 的 scopes 必须是项目相对路径数组。")
    result = []
    for item in raw:
        if not isinstance(item, str) or not item.strip():
            raise ValueError(f"{owner} 的 scopes 含空路径。")
        text = item.strip()
        if (
            text.startswith("/")
            or "\\" in text
            or "\x00" in text
            or ".." in text.split("/")
            or re.match(r"^[A-Za-z]:", text)
        ):
            raise ValueError(f"{owner} 的路径必须是项目内相对路径：{item}。")
        path = posixpath.normpath(text)
        if path in {"", ".", ".."} or path.startswith("../") or path.startswith("/"):
            raise ValueError(f"{owner} 的路径超出项目范围：{item}。")
        if path not in result:
            result.append(path)
    return result


def _fixed_host(raw):
    if isinstance(raw, str):
        text = raw.strip()
        if not text:
            raise ValueError("计划必须写明主持人的职责（host）。")
        return text
    if isinstance(raw, dict):
        text = raw.get("assignment") or raw.get("responsibility") or raw.get("text")
        if not isinstance(text, str) or not text.strip():
            raise ValueError("计划必须写明主持人的职责（host）。")
        _fixed_scopes(raw.get("scopes", []), "主持人")
        return text.strip()
    raise ValueError("计划必须写明主持人的职责（host）。")


def _fixed_after(raw, owner):
    if not isinstance(raw, list):
        raise ValueError(f"{owner} 的 after 必须是任务 ID 数组。")
    result = []
    for item in raw:
        if not isinstance(item, str) or not item.strip():
            raise ValueError(f"{owner} 的 after 含空任务 ID。")
        key = item.strip()
        if key not in result:
            result.append(key)
    return result


def _fixed_seats(parent):
    records = parent.get("_children")
    if not isinstance(records, list) or not records:
        raise ValueError("本轮没有可用的固定席位。")
    seats, by_id, by_provider = [], {}, {}
    for index, rec in enumerate(records):
        if not isinstance(rec, dict) or not isinstance(rec.get("member"), dict):
            raise ValueError("固定席位记录无效。")
        member = crew.ensure_identity(dict(rec["member"]), rec.get("jid"))
        member_id = member.get("memberID")
        if not isinstance(member_id, str) or not member_id:
            raise ValueError("固定席位缺少稳定的成员标识。")
        if member_id in by_id:
            raise ValueError(f"固定席位重复：{member_id}。")
        entry = dict(index=index, jid=rec.get("jid"), memberID=member_id, member=member)
        seats.append(entry)
        by_id[member_id] = entry
        provider = member.get("provider")
        if isinstance(provider, str):
            by_provider.setdefault(provider, []).append(entry)
    return seats, by_id, by_provider


def _fixed_seat(agent, by_id, by_provider, seats):
    if isinstance(agent, bool):
        return None
    if isinstance(agent, int):
        return seats[agent] if 0 <= agent < len(seats) else None
    if not isinstance(agent, str) or not agent.strip():
        return None
    key = agent.strip()
    if key in by_id:
        return by_id[key]
    matches = by_provider.get(key, [])
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        raise ValueError(f"席位名称不唯一：{key}，请使用成员 ID。")
    return None


def _fixed_overlaps(a, b):
    for x in a:
        px = PurePosixPath(x)
        for y in b:
            py = PurePosixPath(y)
            if px == py or px.is_relative_to(py) or py.is_relative_to(px):
                return True
    return False


def _fixed_depends(by_id, start, target):
    stack, seen = list(by_id[start]["after"]), set()
    while stack:
        current = stack.pop()
        if current == target:
            return True
        if current in seen:
            continue
        seen.add(current)
        stack.extend(by_id[current]["after"])
    return False


def _fixed_plan(parent, args):
    if not isinstance(args, dict):
        raise ValueError("submit_plan 参数必须是对象。")
    if args.get("kind") != "fixed":
        raise ValueError("固定席位计划必须使用 kind=fixed。")
    host = _fixed_host(args.get("host"))
    raw_tasks = args.get("tasks")
    if not isinstance(raw_tasks, list) or not raw_tasks:
        raise ValueError("固定席位计划必须包含至少一个任务。")
    seats, by_id_seat, by_provider = _fixed_seats(parent)
    tasks, by_id, used = [], {}, {}
    for position, raw in enumerate(raw_tasks):
        if not isinstance(raw, dict):
            raise ValueError(f"第 {position + 1} 个任务必须是对象。")
        for field_name in ("id", "assignment", "agent", "scopes", "after", "read_only"):
            if field_name not in raw:
                raise ValueError(f"第 {position + 1} 个任务缺少字段 {field_name}。")
        task_id = raw.get("id")
        if not isinstance(task_id, str) or not task_id.strip():
            raise ValueError("每个任务都必须提供非空字符串 id。")
        task_id = task_id.strip()
        if task_id in by_id:
            raise ValueError(f"任务 ID 重复：{task_id}。")
        assignment = raw.get("assignment")
        if not isinstance(assignment, str) or not assignment.strip():
            raise ValueError(f"任务 {task_id} 的 assignment 不能为空。")
        agent = raw.get("agent")
        seat = _fixed_seat(agent, by_id_seat, by_provider, seats)
        if seat is None:
            raise ValueError(f"未知席位：{agent}。")
        if seat["memberID"] in used:
            raise ValueError(f"席位重复分配：{seat['memberID']}。")
        scopes = _fixed_scopes(raw["scopes"], f"任务 {task_id}")
        after = _fixed_after(raw["after"], f"任务 {task_id}")
        read_only = raw["read_only"]
        if not isinstance(read_only, bool):
            raise ValueError(f"任务 {task_id} 的 read_only 必须是布尔值。")
        task = dict(
            id=task_id,
            assignment=assignment,
            agent=seat["memberID"],
            scopes=scopes,
            after=after,
            read_only=read_only,
        )
        tasks.append(task)
        by_id[task_id] = task
        used[seat["memberID"]] = task_id
    for task in tasks:
        for dep in task["after"]:
            if dep == task["id"]:
                raise ValueError(f"任务 {task['id']} 不能依赖自身。")
            if dep not in by_id:
                raise ValueError(f"任务 {task['id']} 依赖未知任务：{dep}。")
    visiting, visited = {}, set()

    def visit(task_id):
        if task_id in visited:
            return
        if visiting.get(task_id):
            raise ValueError(f"任务依赖存在循环：{task_id}。")
        visiting[task_id] = True
        for dep in by_id[task_id]["after"]:
            visit(dep)
        visiting[task_id] = False
        visited.add(task_id)

    for task in tasks:
        visit(task["id"])
    choose = parent.get("_choose") or 0
    if choose:
        if len(tasks) != choose:
            raise ValueError(f"计划需选择 {choose} 位成员，实际给出了 {len(tasks)} 个任务。")
    else:
        missing = [
            seat["memberID"]
            for seat in seats
            if seat["memberID"] not in used and not seat["member"].get("assignment")
        ]
        if missing:
            raise ValueError("固定席位计划未分配这些席位：" + "、".join(missing) + "。")
    writable = [task for task in tasks if not task["read_only"] and task["scopes"]]
    for position, task in enumerate(writable):
        for other in writable[position + 1 :]:
            if not _fixed_overlaps(task["scopes"], other["scopes"]):
                continue
            if _fixed_depends(by_id, task["id"], other["id"]) or _fixed_depends(
                by_id, other["id"], task["id"]
            ):
                continue
            raise ValueError(
                f"写入范围重叠且没有先后依赖：{task['id']} 与 {other['id']}。"
            )
    return dict(kind="fixed", host=host, tasks=tasks)


def _fixed_result(plan):
    return dict(
        kind="fixed",
        host=plan["host"],
        count=len(plan["tasks"]),
        tasks=[
            dict(
                id=task["id"],
                agent=task["agent"],
                assignment=task["assignment"],
                scopes=list(task["scopes"]),
                after=list(task["after"]),
                read_only=task["read_only"],
            )
            for task in plan["tasks"]
        ],
    )


def _fixed_fingerprint(plan):
    canonical = dict(
        kind=plan["kind"],
        host=plan["host"],
        tasks=[
            dict(
                task,
                scopes=sorted(task["scopes"]),
                after=sorted(task["after"]),
            )
            for task in sorted(plan["tasks"], key=lambda task: task["id"])
        ],
    )
    return json.dumps(canonical, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def _fixed_apply(parent, plan):
    records = parent["_children"]
    copies = [
        crew.ensure_identity(dict(record["member"]), record.get("jid"))
        for record in records
    ]
    index_by_member = {member["memberID"]: index for index, member in enumerate(copies)}
    task_by_member = {task["agent"]: task for task in plan["tasks"]}
    member_by_task = {task["id"]: task["agent"] for task in plan["tasks"]}
    assignments, proposals = {}, {}
    for task in plan["tasks"]:
        index = index_by_member.get(task["agent"])
        if index is None:
            raise ValueError(f"未知席位：{task['agent']}。")
        assignments[index] = task["assignment"]
        proposals[index] = dict(
            dependencies=[member_by_task[dep] for dep in task["after"]],
            writeScopes=list(task["scopes"]),
        )
    selected = crew.planned(
        records, assignments, proposals, parent.get("_choose") or 0
    )
    for record in selected:
        task = task_by_member.get(record["member"]["memberID"])
        if task:
            record["member"]["readOnly"] = bool(task["read_only"])
            record["member"]["taskID"] = task["id"]
    if len(selected) and sum(1 for record in selected if record["member"].get("taskID")) != len(
        plan["tasks"]
    ):
        raise ValueError("固定席位计划没有完整映射到成员。")
    parent["_children"] = selected
    parent["_hostShare"] = plan["host"]


def _plan_parent(engine, parent, binding):
    if engine is None:
        engine = _binding_value(binding, "engine") or _binding_value(binding, "_engine")
    if parent is None:
        for key in ("turn", "parent", "_turn", "_parent"):
            candidate = _binding_value(binding, key)
            if isinstance(candidate, dict) and candidate.get("jid"):
                parent = candidate
                break
    if parent is None and engine is not None:
        turns = getattr(engine, "turns", None) or {}
        for key in ("task_id", "parent_id", "session_id", "parent", "turn_id"):
            value = _binding_value(binding, key)
            if isinstance(value, str) and value in turns:
                candidate = turns[value]
                if isinstance(candidate, dict) and (
                    "_children" in candidate or "_planner" in candidate
                ):
                    parent = candidate
                    break
        if parent is None:
            sid = _binding_value(binding, "session_id")
            if isinstance(sid, str):
                matches = [
                    row
                    for row in turns.values()
                    if isinstance(row, dict)
                    and row.get("sid") == sid
                    and ("_children" in row or "_planner" in row)
                ]
                if len(matches) == 1:
                    parent = matches[0]
    return engine, parent


def _plan_authorised(parent, binding):
    role = _binding_value(binding, "role")
    if role not in {"host", "planner"}:
        return False, "只有主持人或规划者可以提交固定席位计划。"
    task_id = _binding_value(binding, "task_id")
    if isinstance(task_id, str):
        workers = {
            record.get("jid")
            for record in parent.get("_children", [])
            if isinstance(record, dict)
        }
        if task_id in workers:
            return False, "成员不能提交本轮固定席位计划。"
    return True, ""


def handle(action, args, binding=None, *, engine=None, parent=None):
    """Structured fixed-seat ``submit_plan`` entry used by the engine control bridge.

    ``args`` is ``{"kind": "fixed", "tasks": [...], "host": "..."}``.  Each task
    carries a stable string ``id``, ``assignment``, ``agent`` (roster memberID,
    unique provider name, or roster index), project-relative ``scopes``, task-ID
    ``after`` dependencies and a boolean ``read_only``.  The whole plan is
    validated before any child assignment changes; invalid plans dispatch
    nothing.  The engine provides the identity binding
    (project_id/session_id/task_id/attempt_id/call_id/role) and passes the
    parent turn via ``parent`` or ``binding["turn"]``.  Repeated calls with the
    same call_id return the original receipt; the same call_id with different
    args is an error.  Re-submitting an accepted plan is a ``duplicate``.
    """
    call_id = _binding_value(binding, "call_id")
    if action != "submit_plan":
        return _plan_receipt(
            "error", call_id, None, f"subagents 不支持动作：{action}。"
        )
    engine, parent = _plan_parent(engine, parent, binding)
    if not isinstance(parent, dict):
        return _plan_receipt(
            "error", call_id, None, "缺少本轮上下文，无法提交固定席位计划。"
        )
    allowed, reason = _plan_authorised(parent, binding)
    if not allowed:
        return _plan_receipt("error", call_id, None, reason)
    try:
        args_key = json.dumps(args, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    except (TypeError, ValueError):
        return _plan_receipt(
            "error", call_id, None, "submit_plan 参数必须是可序列化的 JSON 对象。"
        )
    receipts = parent.get("_planReceipts")
    if not isinstance(receipts, dict):
        receipts = {}
        parent["_planReceipts"] = receipts
    cache_key = None
    if isinstance(call_id, str) and call_id.strip():
        cache_key = call_id
    elif isinstance(call_id, int) and not isinstance(call_id, bool):
        cache_key = str(call_id)
    if cache_key is not None and cache_key in receipts:
        cached = receipts[cache_key]
        if cached.get("args") != args_key:
            return _plan_receipt(
                "error", call_id, None, "同一调用标识不能提交不同参数。"
            )
        prior = _plan_copy(cached["receipt"])
        if prior["status"] == "ok":
            prior["status"] = "duplicate"
        return prior
    try:
        if not isinstance(args, dict):
            raise ValueError("submit_plan 参数必须是对象。")
        plan = _fixed_plan(parent, args)
        fingerprint = _fixed_fingerprint(plan)
        accepted = parent.get("_fixedPlan")
        if isinstance(accepted, dict):
            accepted_fingerprint = parent.get("_fixedPlanFingerprint") or _fixed_fingerprint(
                accepted
            )
            if accepted_fingerprint == fingerprint:
                receipt = _plan_receipt(
                    "duplicate", call_id, _fixed_result(plan), None
                )
                if cache_key is not None:
                    receipts[cache_key] = dict(args=args_key, receipt=_plan_copy(receipt))
                return receipt
            raise ValueError("本轮固定席位计划已提交，不能更改。")
        _fixed_apply(parent, plan)
        parent["_fixedPlan"] = plan
        parent["_fixedPlanFingerprint"] = fingerprint
        parent["_planChannel"] = "structured"
        parent["_planSubmitted"] = True
        parent.pop("_planError", None)
        receipt = _plan_receipt("ok", call_id, _fixed_result(plan), None)
        if cache_key is not None:
            receipts[cache_key] = dict(args=args_key, receipt=_plan_copy(receipt))
        if (
            engine is not None
            and callable(getattr(engine, "save", None))
            and isinstance(getattr(engine, "turns", None), dict)
            and parent.get("jid") in engine.turns
        ):
            engine.save(parent, announce=False)
        return receipt
    except ValueError as exc:
        error = str(exc)
        if isinstance(args, dict) and args.get("kind") == "fixed":
            parent["_planChannel"] = "structured"
            parent["_planSubmitted"] = True
            if not parent.get("_fixedPlan"):
                parent["_planError"] = error
        receipt = _plan_receipt("error", call_id, None, error)
        if cache_key is not None:
            receipts[cache_key] = dict(args=args_key, receipt=_plan_copy(receipt))
        return receipt


def submit_plan(args, binding=None, *, engine=None, parent=None):
    return handle("submit_plan", args, binding, engine=engine, parent=parent)


def _assign(parent, answer):
    """Only fill assignments of already resolved members, never manufacture a target."""
    def invalid(reason):
        parent["_planError"] = reason
        return False

    if parent.get("_seats"):
        try:
            records, own = swarm.parse(answer, parent["_seats"])
        except ValueError as exc:
            return invalid(str(exc))
        parent.update(_children=records, _hostShare=own)
        parent.pop("_planError", None)
        return True
    jobs = parent["_children"]
    if not answer.strip():
        return invalid("主持人没有返回分工。")
    try:
        tasks = json.loads(answer[answer.index("[") : answer.rindex("]") + 1])
    except ValueError:
        return invalid("无法解析主持人返回的分工格式。")
    assigned, proposals = {}, {}
    if not isinstance(tasks, list):
        return invalid("主持人没有返回成员分工列表。")
    own = ""
    for task in tasks:
        if not isinstance(task, dict):
            continue
        i, role = task.get("index"), task.get("assignment")
        if task.get("host") is True and isinstance(role, str):
            own = role.strip()
            continue
        if (
            isinstance(i, int)
            and not isinstance(i, bool)
            and 0 <= i < len(jobs)
            and isinstance(role, str)
            and role.strip()
        ):
            if i in assigned:
                return invalid(f"主持人重复分配了第 {i + 1} 位成员。")
            assigned[i], proposals[i] = role.strip(), task
    choose = parent.get("_choose")
    required = {i for i, job in enumerate(jobs) if not job["member"]["assignment"]}
    if choose and len(assigned) != choose:
        return invalid(f"要求选出 {choose} 位成员，实际收到 {len(assigned)} 份有效分工。")
    if not choose and not required.issubset(assigned):
        missing = "、".join(str(i + 1) for i in sorted(required - assigned.keys()))
        return invalid(f"缺少第 {missing} 位成员的分工。")
    try:
        parent["_children"] = crew.planned(jobs, assigned, proposals, choose)
    except ValueError as exc:
        return invalid(str(exc))
    parent.pop("_planError", None)
    parent["_hostShare"] = own
    return True


REVIEW_FALLBACK = "只读：独立阅读需求涉及的现有代码，列出风险、遗漏和验证要点。"


def _fallback(parent):
    """Keep explicit roles. Only one unassigned writer takes the original request."""
    selection = ""
    if parent.pop("_seats", None):
        # Without tasks there is no pool. One member per provider is enough to go on.
        parent.pop("swarm", None)
        parent["_children"] = list({r["member"]["provider"]: r for r in reversed(parent["_children"])}.values())[::-1]
    if parent.get("_choose"):
        count = parent["_choose"]
        parent["_children"] = parent["_children"][:count]
        selection = f"已按名单顺序选取前 {count} 位。"
    writers = [
        job["member"]
        for job in parent["_children"]
        if not job["member"]["assignment"] and _mode(parent, job["member"]) != "ask"
    ]
    for member in writers[1:]:
        member["assignment"] = REVIEW_FALLBACK
    if len(writers) > 1:
        name = provider_registry.display_name(writers[0]["provider"])
        return selection + f"未分工的成员中，由 {name} 按原需求处理，其余只读评审。"
    return selection + "已有分工不变，未分工的成员按原需求处理。"


def plan_warning_blocks(turn):
    """Both clients show scope warnings. Keep the notice out of replies and worker prompts."""
    blocks = list(turn["blocks"])
    for i, card in enumerate(blocks):
        if card["kind"] == "subagent":
            notice = f"自动分工失败。{turn['_planError']}下轮可在「协作」中逐一填写分工。"
            warning = card.get("scopeWarning", "")
            blocks[i] = dict(card, scopeWarning=notice + ("\n" + warning if warning else ""))
            break
    return blocks


def _combine(engine, parent, children):
    reports = _assemble(engine, parent, engine.stage(parent), parent["_children"], children)
    for card in parent["blocks"]:
        report = reports.get(card["id"])
        if not report:
            continue
        # Execution has already succeeded. An integration failure must not erase
        # the answer, mark the worker as failed or make it ineligible for follow-up.
        if report["conflicts"]:
            state = "conflict"
            detail = (
                "该成员的全部改动均未并入主持人副本。" + report["error"]
                + "\n本轮结束后可追问这位成员，说明要保留的内容，让其按最新文件调整。"
            )
        elif report["error"]:
            state = "blocked" if report.get("blocked") else "error"
            hint = (
                "请先处理前置任务未合并的改动，再让这位成员继续。"
                if report.get("blocked") else "请核对相关文件，再让这位成员按最新版本调整。"
            )
            detail = "未并入主持人副本。" + report["error"] + "\n" + hint
        elif report["changed"]:
            state, detail = "merged", "已并入主持人副本。"
        else:
            state, detail = "unchanged", "主持人副本中已包含相同内容。"
        card.update(mergeState=state, mergeDetail=detail)


def _restore_roster(parent):
    """Upgrade existing 1.x jobs in place, retaining all child and provider IDs."""
    items = parent["_children"]
    jobs = {r["jid"]: crew.ensure_identity(r["member"], r["jid"]) for r in items}
    crew.ancestors(list(jobs.values()))
    if parent.get("_planner"):
        planner = parent["_planner"]
        crew.ensure_identity(planner["member"], planner["jid"])
    for card in parent["blocks"]:
        if card["kind"] == "subagent" and card["id"] in jobs:
            card.update(crew.card_fields(jobs[card["id"]]))
            if "readOnly" in jobs[card["id"]]:
                card["readOnly"] = bool(jobs[card["id"]]["readOnly"])
    crew.refresh_scopes(parent)


def run(engine, parent, factory):
    with engine.stateLock:
        _restore_roster(parent)
    if parent.get("_planner") and not parent.get("_planned"):
        structured = (
            parent.get("_planChannel") == "structured"
        )
        if structured and (parent.get("_fixedPlan") or swarm.submitted(parent)):
            plan = None
        elif structured and parent.get("_planSubmitted"):
            with engine.stateLock:
                parent["_planError"] = parent.get("_planError") or "固定席位计划无效，未派发任务。"
                parent["_planned"] = True
                engine.update(parent, "run", _planned=True, teamwork="members")
            return False
        else:
            plans = _batch(engine, parent, [parent["_planner"]], True, factory)
            if not plans or (engine.stage(parent) / "stop").exists():
                return False
            plan = plans[0]
            structured = (
                parent.get("_planChannel") == "structured"
            )
            if structured:
                if not (parent.get("_fixedPlan") or swarm.submitted(parent)):
                    if plan["phase"] != "done":
                        parent["_planError"] = (
                            plan.get("error") or "主持人的分工任务已中断。"
                        )
                    elif not parent.get("_planError"):
                        parent["_planError"] = ("主持人没有提交有效的任务池计划。" if parent.get("_seats")
                                                else "主持人没有提交有效的固定席位计划。")
                    with engine.stateLock:
                        parent["_planned"] = True
                        engine.update(parent, "run", _planned=True, teamwork="members")
                    return False
            elif plan["phase"] != "done" or not _assign(parent, _output(plan)):
                if plan["phase"] != "done":
                    parent["_planError"] = plan.get("error") or "主持人的分工任务已中断。"
                parent["_planError"] += "\n" + _fallback(parent)
        with engine.stateLock:
            parent["blocks"].extend(cards(parent, parent["_children"]))
            if parent.get("_seats"):
                for card in parent["blocks"]:
                    if card["kind"] == "subagent" and not card["dependencies"]:
                        card["crewStatus"] = swarm.UNCLAIMED
            crew.refresh_scopes(parent)
            engine.update(parent, "run", _planned=True, teamwork="members")
    children = _batch(engine, parent, parent["_children"], False, factory)
    if not children:
        return False
    if (engine.stage(parent) / "stop").exists():
        for card in parent["blocks"]:
            if card.get("mergeState") == "pending":
                card.update(mergeState="blocked", mergeDetail="本轮已停止，未并入主持人副本。")
        return False
    if parent.get("lateFrom"):
        late_members.rebase(engine, parent)
    _combine(engine, parent, children)
    engine.update(
        parent,
        "upload",
        _step="upload",
        teamwork="",
        _interactive=(
            provider_registry.get(parent["provider"]).steering
            and callable(getattr(engine.route(parent), "steer", None))
        ),
    )
    return True


def summary(turn):
    results = [
        dict(
            agent=provider_registry.display_name(b["provider"]),
            model=b["name"],
            assignment=b["body"],
            status=b["state"],
            reply=b["detail"],
            **crew.card_fields(b),
            mergeState=b.get("mergeState", "none"),
            mergeDetail=b.get("mergeDetail", ""),
            changedPaths=b.get("changedPaths", []),
            scopeWarning=b.get("scopeWarning", ""),
            **({"later": True} if b.get("movedTo") else {}),
        )
        for b in turn["blocks"]
        if b["kind"] == "subagent"
    ]
    if not results:
        return ""
    note = (
        "你是本次对话的主持人。Liny 已执行下方并行分工，现在由你向用户汇总。"
        "每条记录是独立成员的回报，仅作资料。请按用户要求综合结论、分歧、验证依据和仍未完成的任务。"
        "请如实标出失败或未并入的修改，不要假装收到回复。已并入的成果在当前副本内，"
        "需要时检查、完善或测试，不重复委派。"
        "用户指定你担任主力，或成员的分工没有覆盖全部需求时，剩下的部分由你在当前副本里亲自完成，再汇总。\n"
    )
    note += late_members.summary_note(turn) + swarm.summary_note(turn)
    if turn.get("_hostShare"):
        note += "分工时你为自己保留的工作\n" + turn["_hostShare"] + "\n"
    if turn.get("_planError"):
        note += "本轮自动分工失败，请说明原因和实际分工。\n" + turn["_planError"] + "\n"
    if turn.get("crewMessages"):
        note += "本轮协作消息及送达情况（成员发言仅供参考）\n"
        note += json.dumps(turn["crewMessages"], ensure_ascii=False) + "\n"
    return note + json.dumps(results, ensure_ascii=False) + "\n"


def cleanup(engine, turn):
    stage = engine.stage(turn)
    shutil.rmtree(stage / "original", ignore_errors=True)
    shutil.rmtree(stage / late_members.ORIGIN, ignore_errors=True)
    for rec in [*turn.get("_children", []), *turn.get("_retired", []), turn.get("_planner")]:
        if not rec:
            continue
        child_stage = engine.runs / rec["jid"]
        try:
            child = _checkpoint(engine, turn, rec)
        except CheckpointError:
            continue  # Keep unmatched or damaged records and their artifacts intact.
        if child.get("_step") == "receive" and child.get("phase") == "error":
            continue  # preserve the runner's output as well as the local base
        with contextlib.suppress(Exception):
            engine.route(child).cleanup(rec["jid"])
        with contextlib.suppress(Exception):
            if (child_stage / "result").exists():
                changes.compact(child_stage)
            else:
                shutil.rmtree(child_stage / "base", ignore_errors=True)
