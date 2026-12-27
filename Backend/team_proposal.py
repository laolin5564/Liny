"""A host may suggest a division of labor. Liny dispatches it only after the user agrees.

The suggestion is the last line of a finished host answer. It is parsed once,
kept with that turn, and started from any device by the turn's jid. No model
can start members by itself, apart from a single round the sender opted into.
"""

from __future__ import annotations

import hashlib
import json
import re
import uuid

import agent_routing
import crew
import provider_registry
import questions

_MARKER = re.compile(r" {0,3}LINY_TEAM[ \t]+(\{.+\})[ \t]*")
_SPACE = re.compile(r"\s+")
_HOST = {"host", "主持人", "主持", "我", "自己", "本人"}
_SOURCE_FIELDS = (
    "sid", "project", "provider", "model", "effort", "mode", "auto",
    "botID", "botName", "codexAccess", "codexFast",
)


def _key(name):
    return re.sub(r"[ ._-]+", "", name.casefold())


def _providers():
    lookup = {}
    for provider, labels in provider_registry.aliases().items():
        for label in (provider, *labels):
            lookup.setdefault(_key(label), provider)
    return lookup


def configure(msg):
    """Fields of a new turn that concern suggestions."""
    result = {}
    if msg.get("autoTeam") is True:
        result["_autoTeam"] = True
    source = msg.get("proposalSource")
    if source not in (None, ""):
        result["proposalFrom"] = crew.identifier(source)
    return result


def _others(engine, turn):
    return [
        provider
        for provider in provider_registry.ids()
        if provider in engine.enabled and provider != turn.get("provider", "claude")
    ]


def _eligible(turn):
    return not (
        not isinstance(turn, dict)
        or turn.get("_parent")
        or turn.get("groupID")
        or turn.get("teamFlow")
        or turn.get("assignment")
        or turn.get("goal")
        or turn.get("_solo")
        or turn.get("_legacyConsult")
    )


def guidance(engine, turn):
    if not _eligible(turn):
        return ""
    names = provider_registry.names()
    others = [names[p] for p in _others(engine, turn)]
    if not others:
        return ""
    example = json.dumps(
        dict(
            task="共同目标",
            members=[dict(agent=others[0], assignment="目标、范围和交回内容", scopes=["相对路径"])],
            host="你自己承担的部分",
        ),
        ensure_ascii=False,
        separators=(",", ":"),
    )
    return (
        "你是本次对话的主持人，不能自己调用其他模型。仅当用户希望多模型协作，"
        "或任务明显能拆成互不重叠、可并行的几块时，先完成这一轮能做的调查，"
        "再在回复最后单独一行提议分工，不加代码围栏。用户确认后由 Liny 派发，成员结果交回你汇总。\n"
        "LINY_TEAM " + example + "\n"
        "可选成员为 " + "、".join(others) + "。成员在各自的独立副本里工作，能看到本对话记录。"
        "各成员的 scopes 互不重叠。只读任务的 assignment 以「只读：」开头。"
        '需要接在第 N 位成员之后的加 "after":[N]。'
        + ("当前是问答模式，成员只做只读分析。" if turn.get("mode") == "ask" else "")
        + "小任务或拆不开时不要提议。"
    )


def _text(value, limit):
    if not isinstance(value, str) or re.search(r"[\x00-\x08\x0b-\x1f\x7f\ud800-\udfff]", value):
        return ""
    return _SPACE.sub(" ", value).strip()[:limit]


def _normalize(payload, host):
    try:
        item = json.loads(payload)
    except (ValueError, RecursionError):
        return None
    if not isinstance(item, dict) or not isinstance(item.get("members"), list):
        return None
    lookup = _providers()
    share = _text(item.get("host"), 2000)
    members, positions = [], {}
    for number, row in enumerate(item["members"], 1):
        if not isinstance(row, dict):
            continue
        assignment = _text(row.get("assignment"), 2000)
        name = _text(row.get("agent"), 80)
        if not assignment or assignment in ("...", "…", "目标、范围和交回内容"):
            continue
        provider = lookup.get(_key(name))
        if name.casefold() in _HOST or provider == host:
            # The host never invites itself. Its own part stays with the summary.
            share = share or assignment
            continue
        if not provider:
            continue
        scopes = []
        for value in row.get("scopes") if isinstance(row.get("scopes"), list) else []:
            try:
                scopes.append(crew._scope(value))
            except ValueError:
                continue
        after = row.get("after") if isinstance(row.get("after"), list) else []
        positions[number] = len(members)
        members.append(
            dict(
                memberID=uuid.uuid4().hex,
                provider=provider,
                assignment=assignment,
                writeScopes=list(dict.fromkeys(scopes)),
                dependencies=[n for n in after if isinstance(n, int) and not isinstance(n, bool)],
            )
        )
    if not members:
        return None
    for index, member in enumerate(members):
        member["dependencies"] = list(dict.fromkeys(
            members[positions[n]]["memberID"]
            for n in member["dependencies"]
            if n in positions and positions[n] != index
        ))
    try:
        crew.ancestors(members)
    except ValueError:
        # Only edges inside a cycle fall back to parallel work. Compute all
        # paths before editing the graph so the result ignores roster order.
        reachable = {m["memberID"]: set(m["dependencies"]) for m in members}
        for via, parents in reachable.items():
            for deps in reachable.values():
                if via in deps:
                    deps.update(parents)
        for member in members:
            member["dependencies"] = [
                dep for dep in member["dependencies"] if member["memberID"] not in reachable[dep]
            ]
    return dict(task=_text(item.get("task"), 2000), host=share, members=members)


def _find(lines):
    """Parse one contiguous trailer before rendering either kind of marker."""
    found, rows = None, []
    for index in reversed(range(len(lines))):
        line = lines[index].rstrip("\r\n")
        if not line.strip():
            continue
        if match := questions._MARKER.fullmatch(line):
            item = questions._parse(match[1])
            if not item:
                return None
            rows.append((index, item))
        elif match := _MARKER.fullmatch(line):
            if found:
                return None
            found = index, match[1]
        else:
            break
        first = index
    if not found or questions._in_example(lines, first):
        return None
    return *found, list(reversed(rows))


def display(proposal, host):
    names = provider_registry.names()
    positions = {m["memberID"]: i for i, m in enumerate(proposal["members"], 1)}
    rows = ["建议分工" + ("：" + proposal["task"] if proposal["task"] else "")]
    for number, member in enumerate(proposal["members"], 1):
        row = f"{number}. {names.get(member['provider'], member['provider'])}：{member['assignment']}"
        if member["writeScopes"]:
            row += "（范围 " + "、".join(member["writeScopes"]) + "）"
        if member["dependencies"]:
            order = map(str, sorted(positions[key] for key in member["dependencies"]))
            row += "（接在第 " + "、".join(order) + " 位之后）"
        rows.append(row)
    if proposal["host"]:
        rows.append(f"{names.get(host, host)}（主持）：{proposal['host']}")
    # The closing line also keeps a member's wording from being read as a question to the user.
    rows.append(f"确认后由 Liny 派发给成员，结果交回 {names.get(host, host)} 汇总。")
    return "\n".join(rows)


def capture(engine, turn):
    if "teamProposal" in turn or not _eligible(turn) or turn.get("error"):
        return
    blocks = questions.public_blocks(turn.get("blocks", []))
    if not any("LINY_TEAM" in block["body"] for block in blocks):
        return
    # Treat block boundaries as new lines, but keep the original blocks and line endings.
    chunks = [block["body"].splitlines(keepends=True) for block in blocks]
    lines = [line for chunk in chunks for line in chunk]
    found = _find(lines)
    if not found:
        return
    index, payload, rows = found
    proposal = _normalize(payload, turn["provider"])
    if not proposal:
        return
    identity = json.dumps([turn["jid"], payload], ensure_ascii=False).encode()
    proposal.update(id=hashlib.sha256(identity).hexdigest()[:32], state="open")
    raw = lines[index]
    ending = raw[len(raw.rstrip("\r\n")):]
    lines[index] = display(proposal, turn["provider"]).replace("\n", ending or "\n") + ending
    if rows and "questions" not in turn:
        turn["questions"] = questions.records(turn["jid"], rows)
        turn["_explicitQuestion"] = True
        for position, _ in rows:
            lines[position] = questions.display_text(lines[position])
    offset = 0
    for block, chunk in zip(blocks, chunks):
        block["body"] = "".join(lines[offset:offset + len(chunk)])
        offset += len(chunk)
    turn["teamProposal"] = proposal


def _prompt(proposal):
    parts = ["按上一轮提出的分工开始协作，成员完成后由你汇总。"]
    if proposal["task"]:
        parts.append("共同目标\n" + proposal["task"])
    if proposal["host"]:
        parts.append("你自己承担的部分\n" + proposal["host"])
    return "\n\n".join(parts)


def _check_members(engine, proposal):
    if not proposal.get("members"):
        raise ValueError("分工中没有成员，请点「调整」重新选择。")
    names = provider_registry.names()
    stopped = [names.get(m["provider"], m["provider"]) for m in proposal["members"] if m["provider"] not in engine.enabled]
    if stopped:
        raise ValueError(
            "、".join(dict.fromkeys(stopped))
            + " 已停用，协作未开始。请在「模型与智能体」中启用，或点「调整」换一位成员。"
        )


def message(engine, source):
    proposal = source["teamProposal"]
    _check_members(engine, proposal)
    presets = {p["provider"]: p for p in source.get("_presets", [])}
    members = []
    for member in proposal["members"]:
        preset = presets.get(member["provider"], {})
        row = dict(member, model=preset.get("model", ""), effort=preset.get("effort", ""))
        row.update(agent_routing.codex_speed(member["provider"], preset))
        if preset.get("codexAccess") is not None:
            row["codexAccess"] = preset["codexAccess"]
        members.append(row)
    request = {key: source[key] for key in _SOURCE_FIELDS if key in source}
    request.update(
        op="send",
        jid=proposal["startedJID"],
        instruction=source.get("_instruction", ""),
        prompt=_prompt(proposal),
        attachments=[],
        members=members,
        agentPresets=source.get("_presets", []),
        modelCatalog=source.get("_catalog", {}),
        memoryRefs=source.get("memoryRefs", []),
        proposalSource=source["jid"],
    )
    if source.get("provider") == "deepseek":
        request.update(
            consultModel=source.get("_consultModel", ""),
            consultEffort=source.get("_consultEffort", ""),
        )
    return request


def _open(turn):
    proposal = turn.get("teamProposal") if turn else None
    if not proposal or turn["phase"] != "done":
        raise ValueError("这份分工建议已不存在，请刷新。")
    return proposal


def validate_link(engine, turn):
    """Called while holding the enqueue lock, before any new turn is saved."""
    if "proposalFrom" not in turn:
        return
    source = engine.turns.get(turn["proposalFrom"])
    proposal = _open(source)
    if source["sid"] != turn["sid"] or source["project"] != turn["project"]:
        raise ValueError("这份分工不属于当前对话，请回到原对话调整。")
    if proposal["state"] == "started":
        if not source.get("_proposalPending") or proposal.get("startedJID") != turn["jid"]:
            raise ValueError("这份分工已开始，未重复派发。请查看原对话里的协作进展。")
    elif proposal["state"] != "open":
        raise ValueError("这份分工建议已处理，请刷新。")
    _check_members(engine, dict(members=turn.get("_members")))
    # Only a confirmed start or its replay has a reserved JID. Adjusted drafts own their selections.
    if proposal["state"] == "started" and source.get("sessionRefs"):
        turn["sessionRefs"] = source["sessionRefs"]


def linked(engine, turn):
    """Once the new turn is durable, its proposalFrom is the source of truth."""
    source = engine.turns.get(turn.get("proposalFrom"))
    proposal = source.get("teamProposal") if source else None
    if not proposal or source["sid"] != turn["sid"] or source["project"] != turn["project"]:
        return
    if proposal["state"] == "started" and not source.get("_proposalPending"):
        return
    proposal.update(state="started", startedJID=turn["jid"])
    source.pop("_proposalPending", None)
    source.pop("_autoTeamPending", None)
    try:
        engine.save(source)
    except OSError:
        # Never strand the saved round or suggest sending it again. Restore can
        # rebuild this secondary record from the new turn after a crash.
        engine.push(source)
        engine.publish({"kind": "problem", "message": "协作已排队，原卡片保存失败。重启后会自动核对，无需重发。"})
    engine.team_changed.notify_all()


def start(engine, turn):
    """Queue the suggested round once. A repeated request finds the same new turn."""
    with engine.team_changed:
        proposal = _open(turn)
        if proposal["state"] == "started":
            if not turn.get("_proposalPending"):
                return
            target = engine.turns.get(proposal["startedJID"])
            if target:
                linked(engine, target)
                return
            engine.enqueue(message(engine, turn))
            return
        if proposal["state"] != "open":
            raise ValueError("这份分工建议已处理，请刷新。")
        engine.require_enabled(turn)
        before = dict(proposal)
        proposal.update(state="started", startedJID=uuid.uuid4().hex)
        turn["_proposalPending"] = True
        turn.pop("_autoTeamPending", None)
        try:
            request = message(engine, turn)
            engine.save(turn, False)
            engine.enqueue(request)
        except Exception:
            if proposal["startedJID"] not in engine.turns:
                turn["teamProposal"] = before
                turn.pop("_proposalPending", None)
                engine.save(turn)
            raise


def handle(engine, msg):
    action = msg.get("action")
    with engine.team_changed:
        turn = engine.turns.get(msg.get("jid"))
        if not turn or turn["sid"] in engine.deleted_sessions:
            raise ValueError("原任务已不存在。")
        if action == "start":
            start(engine, turn)
        elif action in ("dismiss", "reopen"):
            proposal = _open(turn)
            before, after = ("open", "dismissed") if action == "dismiss" else ("dismissed", "open")
            if proposal["state"] == before:
                proposal["state"] = after
                pending = turn.pop("_autoTeamPending", None)
                try:
                    engine.save(turn)
                except OSError:
                    # A retry must still write the decision, not report a
                    # successful no-op while the old state remains on disk.
                    proposal["state"] = before
                    if pending is not None:
                        turn["_autoTeamPending"] = pending
                    raise
            elif proposal["state"] != after:
                raise ValueError("这份分工建议已处理，请刷新。")
        else:
            raise ValueError("无法识别的操作。")


def prepare_autostart(turn):
    """Persist the one-hop decision in the same checkpoint as phase=done."""
    proposal = turn.get("teamProposal")
    if (
        proposal
        and proposal["state"] == "open"
        and turn.get("_autoTeam")
        and not turn.get("proposalFrom")
        and not turn.get("_children")
        and not turn.get("mergeError")
        and not turn.get("conflicts")
        and not any(not q.get("answer") and not q.get("dismissed") for q in turn.get("questions", []))
    ):
        turn["_autoTeamPending"] = True


def autostart(engine, turn):
    with engine.team_changed:
        if not turn.pop("_autoTeamPending", False):
            return
        try:
            start(engine, turn)
        except (ValueError, OSError, RuntimeError, KeyError, TypeError):
            # A stopped host or member leaves the card open for manual adjustment.
            try:
                engine.save(turn)
            except OSError:
                engine.publish({"kind": "problem", "message": "分工状态保存失败，请检查本机存储。"})


def restore(engine):
    """Repair links first, then resume only explicitly recorded decisions."""
    with engine.team_changed:
        turns = [t for t in engine.turns.values() if t["sid"] not in engine.deleted_sessions]
        for turn in turns:
            if turn.get("proposalFrom"):
                linked(engine, turn)
        for turn in turns:
            if turn["phase"] != "done":
                continue
            if turn.get("_proposalPending"):
                try:
                    start(engine, turn)
                except (ValueError, OSError, RuntimeError, KeyError, TypeError) as exc:
                    proposal = turn["teamProposal"]
                    if proposal.get("startedJID") in engine.turns:
                        linked(engine, engine.turns[proposal["startedJID"]])
                        continue
                    proposal["state"] = "open"
                    proposal.pop("startedJID", None)
                    turn.pop("_proposalPending", None)
                    engine.save(turn)
                    engine.publish({"kind": "problem", "message": "分工尚未开始，可重新点「开始协作」。" + str(exc)})
            elif turn.get("_autoTeamPending"):
                autostart(engine, turn)
