"""A host may suggest a division of labor. Liny dispatches it only after the user agrees.

The suggestion is the last line of a finished host answer. It is parsed once,
kept with that turn, and started from any device by the turn's jid. No model
can start members by itself, apart from a single round the sender opted into.
"""

from __future__ import annotations

import copy
import hashlib
import json
import re
import uuid
from contextlib import nullcontext
from pathlib import Path

import agent_routing
import crew
import provider_registry
import questions
import swarm

_MARKER = re.compile(r" {0,3}LINY_TEAM[ \t]+(\{.+\})[ \t]*")
_SPACE = re.compile(r"\s+")
_HOST = {"host", "主持人", "主持", "我", "自己", "本人"}
_SOURCE_FIELDS = (
    "sid", "project", "provider", "model", "effort", "mode", "auto",
    "botID", "botName", "codexAccess", "codexFast", "codexAccount",
)
ACTION = "propose_team"
_BINDING_FIELDS = ("project_id", "session_id", "task_id", "attempt_id", "call_id", "role")
_TOP_FIELDS = frozenset({"task", "host", "members", "docs"})
_MEMBER_FIELDS = frozenset({"id", "agent", "assignment", "scopes", "after", "read_only"})
_UNMERGED_STATES = frozenset({"preview", "conflict", "partial", "reverted", "undoConflict"})
_PROTOCOL_KEYS = ("_orchestrationVersion", "orchestrationVersion", "_protocolVersion", "protocolVersion")
_INVALID_TEXT = re.compile(r"[\x00-\x08\x0b-\x1f\x7f\ud800-\udfff]")
_INVALID_SINGLE_LINE = re.compile(r"[\x00-\x1f\x7f-\x9f\ud800-\udfff]")

TOOL_SCHEMA = {
    "name": ACTION,
    "description": "提议本轮多模型协作分工或基于已落盘文档的任务池。提案仅创建待确认卡片，不直接派发成员。",
    "inputSchema": {
        "type": "object",
        "additionalProperties": False,
        "required": ["task"],
        "properties": {
            "task": {"type": "string", "minLength": 1, "maxLength": 2000},
            "host": {"type": "string", "maxLength": 2000},
            "members": {
                "type": "array",
                "minItems": 1,
                "items": {
                    "type": "object",
                    "additionalProperties": False,
                    "required": ["agent", "assignment"],
                    "properties": {
                        "id": {"type": "string", "minLength": 1},
                        "agent": {"type": "string", "minLength": 1, "maxLength": 80},
                        "assignment": {"type": "string", "minLength": 1, "maxLength": 2000},
                        "scopes": {"type": "array", "items": {"type": "string"}},
                        "after": {
                            "type": "array",
                            "items": {"oneOf": [{"type": "integer", "minimum": 1}, {"type": "string"}]},
                        },
                        "read_only": {"type": "boolean"},
                    },
                },
            },
            "docs": {
                "type": "array",
                "minItems": 1,
                "maxItems": 6,
                "items": {"type": "string", "minLength": 1},
            },
        },
        "oneOf": [{"required": ["members"]}, {"required": ["docs"]}],
    },
}


class _ProposalError(ValueError):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code
        self.message = message


def _is_structured_turn(turn) -> bool:
    if not isinstance(turn, dict):
        return False
    if turn.get("_legacyMarkers") is False:
        return True
    if turn.get("_structuredControls") is True or turn.get("_structuredControl") is True:
        return True
    if turn.get("_proposalCalls"):
        return True
    for key in _PROTOCOL_KEYS:
        version = turn.get(key)
        if type(version) is int and version >= 1:
            return True
    return False


def _allow_legacy_capture(turn, legacy=None) -> bool:
    if legacy is False:
        return False
    if legacy is True:
        return True
    return not _is_structured_turn(turn)


def _key(name):
    return re.sub(r"[ ._-]+", "", name.casefold())


def _providers():
    lookup = {}
    for provider, labels in provider_registry.aliases().items():
        for label in (provider, *labels):
            lookup.setdefault(_key(label), provider)
    return lookup


CLAIMS = "从任务池领取任务"
_DOCS = (
    "\n用户希望把需求整理成 PRD 和 TODO，或想把一个较大的需求交给多位成员完成而还没有文档时，"
    "先对照现有代码，把两份 Markdown 写入项目的 docs 目录，文件名分别包含 PRD 和 TODO。"
    "已有对应文档就在原文件上补充，保留无关内容。"
    "PRD 写目标、范围、不做的事和验收标准。TODO 每条是能独立完成并验证的任务，写清验收方法、依赖和涉及路径。"
    "缺少会改变方案的决定时先提问，不要自行编造，也不要在这一轮实现功能。"
    "写完后在回复最后单独一行输出以下格式，不列 members。用户确认后由 Liny 组织成员领取任务。\n"
    'LINY_TEAM {"task":"共同目标","docs":["PRD 的相对路径","TODO 的相对路径"],"host":"你自己承担的部分"}'
)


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
    if not _eligible(turn) or _is_structured_turn(turn):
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
        + (_DOCS if turn.get("mode") != "ask" else "")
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
    crew.break_cycles(members)
    return dict(task=_text(item.get("task"), 2000), host=share, members=members)


def _pool(engine, turn, payload):
    """Documents the host just wrote. Seats claim the tasks once the user agrees."""
    try:
        item = json.loads(payload)
    except (ValueError, RecursionError):
        return None
    if (
        not isinstance(item, dict) or not isinstance(item.get("docs"), list)
        or item.get("members") or turn.get("mode") == "ask"
    ):
        return None
    docs = []
    for value in item["docs"]:
        try:
            docs.append(crew._scope(value))
        except ValueError:
            return None
    docs = list(dict.fromkeys(docs))
    if not 1 <= len(docs) <= 6 or any(name.endswith("的相对路径") for name in docs):
        return None
    source = dict(turn, _members=[], _presets=turn.get("_presets", []), _catalog=turn.get("_catalog", {}))
    members = [
        dict(memberID=uuid.uuid4().hex, provider=seat["provider"], model=seat.get("model", ""),
             assignment=CLAIMS, writeScopes=[], dependencies=[])
        for seat in swarm.seats(source, engine.enabled)
    ]
    return dict(task=_text(item.get("task"), 2000), host=_text(item.get("host"), 2000), docs=docs, members=members)


def _unmerged_turn_paths(turn):
    files = turn.get("files") if isinstance(turn.get("files"), list) else []
    staged = {
        row["path"]
        for row in files
        if isinstance(row, dict) and isinstance(row.get("path"), str) and row.get("kind") != "deleted"
    }
    deleted = {
        row["path"]
        for row in files
        if isinstance(row, dict) and isinstance(row.get("path"), str) and row.get("kind") == "deleted"
    }
    batches = turn.get("_batches") if isinstance(turn.get("_batches"), dict) else {}
    accounted = {
        path
        for batch in batches.values()
        if isinstance(batch, dict) and batch.get("status") in {"applied", "unchanged"}
        for path in batch.get("paths", ())
        if isinstance(path, str)
    }
    written = {path for path in (turn.get("written") or ()) if isinstance(path, str)}
    conflicts = {path for path in (turn.get("conflicts") or ()) if isinstance(path, str)}
    merge_state = turn.get("merge")
    unmerged = set(conflicts)
    for path in staged:
        if path not in accounted and path not in written:
            unmerged.add(path)
        elif merge_state in _UNMERGED_STATES and path not in written:
            unmerged.add(path)
    return staged, deleted, unmerged


def _check_no_symlink_escape(root: Path, rel_path: str, label: str):
    candidate = root / rel_path
    try:
        exists = candidate.exists() or candidate.is_symlink()
    except OSError as exc:
        raise _ProposalError("invalid_path", f"{label}无法访问：{rel_path}。") from exc
    if not exists:
        return None
    try:
        resolved = candidate.resolve()
    except OSError as exc:
        raise _ProposalError("invalid_path", f"{label}无法解析：{rel_path}。") from exc
    if not resolved.is_relative_to(root):
        raise _ProposalError("invalid_path", f"{label}超出目录范围：{rel_path}。")
    return resolved


def _inspect_docs(engine, turn, docs, workspace=None):
    project = turn.get("project")
    if not isinstance(project, str) or not project.strip():
        raise _ProposalError("invalid_binding", "缺少有效的项目目录。")
    root = Path(project).resolve()
    work_roots = []
    if workspace not in (None, ""):
        work_root = Path(workspace).resolve()
        if work_root != root and work_root.is_dir():
            work_roots.append(work_root)
    if engine is not None and hasattr(engine, "stage"):
        try:
            staged_result = (engine.stage(turn) / "result").resolve()
        except (OSError, KeyError, TypeError, ValueError):
            staged_result = None
        if staged_result and staged_result != root and staged_result.is_dir() and staged_result not in work_roots:
            work_roots.append(staged_result)
    staged, deleted, unmerged_paths = _unmerged_turn_paths(turn)
    missing, unmerged = [], []
    for name in docs:
        resolved_project = _check_no_symlink_escape(root, name, "文档路径")
        in_project = bool(resolved_project and resolved_project.is_file())
        in_workspace = False
        for work_root in work_roots:
            resolved_work = _check_no_symlink_escape(work_root, name, "文档路径")
            if resolved_work and resolved_work.is_file():
                in_workspace = True
        on_disk = in_project or in_workspace or (name in staged)
        if not on_disk:
            missing.append(name)
            continue
        if not in_project or name in unmerged_paths or (name in deleted and not in_project):
            unmerged.append(name)
    return missing, unmerged


def _references(source):
    """The round works from files on disk, so an unmerged draft cannot start it."""
    root = Path(source["project"]).resolve()
    _, _, unmerged_paths = _unmerged_turn_paths(source)
    rows, missing, unmerged = [], [], []
    for name in source["teamProposal"]["docs"]:
        path = (root / name).resolve()
        if not (path.is_file() and path.is_relative_to(root)):
            missing.append(name)
        elif name in unmerged_paths:
            unmerged.append(name)
        else:
            rows.append(dict(id=uuid.uuid4().hex, kind="reference", name=path.name, path=str(path)))
    if missing:
        raise ValueError("项目里还没有 " + "、".join(missing) + "。请先合并上一轮的改动，再开始开发。")
    if unmerged:
        raise ValueError("文档改动尚未合并：" + "、".join(unmerged) + "。请先合并上一轮的改动，再开始开发。")
    return rows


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
    if proposal.get("docs"):
        team = "、".join(dict.fromkeys(names.get(m["provider"], m["provider"]) for m in proposal["members"]))
        rows = ["需求已整理成文档" + ("：" + proposal["task"] if proposal["task"] else "")]
        rows += ["- " + name for name in proposal["docs"]]
        if proposal["host"]:
            rows.append(f"{names.get(host, host)}（主持）：{proposal['host']}")
        rows.append(f"确认后按文档拆成任务池，由 {team} 领取执行，结果交回 {names.get(host, host)} 整合。")
        return "\n".join(rows)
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


def capture(engine, turn, *, legacy=None):
    if "teamProposal" in turn or not _eligible(turn) or turn.get("error"):
        return
    if not _allow_legacy_capture(turn, legacy=legacy):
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
    proposal = _pool(engine, turn, payload) or _normalize(payload, turn["provider"])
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
    parts = ["按上一轮整理的需求文档和任务清单拆解任务，开始开发。" if proposal.get("docs")
             else "按上一轮提出的分工开始协作，成员完成后由你汇总。"]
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
        if proposal.get("docs"):
            row.update(model=member.get("model") or row["model"], assignment="", writeScopes=[], dependencies=[])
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
    if proposal.get("docs"):
        request.update(swarm=True, attachments=_references(source))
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


def _adjusted_scopes(members, plan):
    # The paired phone knows roster positions, not private assignments or
    # member IDs. Keep both identities and the rest of the original proposal.
    if not isinstance(plan, list) or len(plan) != len(members):
        raise ValueError("成员列表已变化，请刷新。")
    adjusted = []
    for member, row in zip(members, plan):
        deps = row.get("dependencies") if isinstance(row, dict) else None
        if not isinstance(deps, list) or any(type(i) is not int or not 0 <= i < len(members) for i in deps):
            raise ValueError("请重新选择前置成员。")
        fields = crew.fields(dict(writeScopes=row.get("writeScopes"),
                                  dependencies=[members[i]["memberID"] for i in deps]))
        adjusted.append(dict(member, **fields))
    crew.ancestors(adjusted)
    return adjusted


def start(engine, turn, scope_plan=None):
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
        if scope_plan is not None:
            proposal["members"] = _adjusted_scopes(proposal["members"], scope_plan)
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


def control(engine, msg):
    action = msg.get("action")
    with engine.team_changed:
        turn = engine.turns.get(msg.get("jid"))
        if not turn or turn["sid"] in engine.deleted_sessions:
            raise ValueError("原任务已不存在。")
        if action == "start":
            start(engine, turn, msg.get("scopePlan"))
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


def _receipt(status: str, call_id: str, result=None, error=None) -> dict:
    return {
        "status": status,
        "call_id": call_id,
        "result": result,
        "error": error,
    }


def _error_receipt(call_id: str, code: str, message: str, *, status: str = "error") -> dict:
    return _receipt(status, call_id, result=None, error={"code": code, "message": message})


def _strict_text(value, field: str, limit: int, *, required: bool = False) -> str:
    if value is None:
        if required:
            raise _ProposalError("invalid_args", f"缺少必填字段 {field}。")
        return ""
    if not isinstance(value, str):
        raise _ProposalError("invalid_args", f"{field} 必须为字符串。")
    if _INVALID_TEXT.search(value):
        raise _ProposalError("invalid_args", f"{field} 包含非法控制字符。")
    cleaned = _SPACE.sub(" ", value).strip()
    if len(cleaned) > limit:
        raise _ProposalError("invalid_args", f"{field} 长度不能超过 {limit} 个字符。")
    if required and not cleaned:
        raise _ProposalError("invalid_args", f"{field} 不能为空。")
    return cleaned


def _safe_rel_path(value, *, for_doc: bool = False) -> str:
    label = "文档路径" if for_doc else "工作范围"
    if not isinstance(value, str) or not value.strip():
        raise _ProposalError("invalid_path", f"{label}请填写项目内的相对路径。")
    if "\\" in value or _INVALID_SINGLE_LINE.search(value):
        raise _ProposalError("invalid_path", f"{label}包含非法字符：{value!r}。")
    try:
        normalized = crew._scope(value)
    except ValueError as exc:
        raise _ProposalError("invalid_path", f"{label}请填写项目内的相对路径：{value}。") from exc
    if for_doc and (normalized in ("", ".") or normalized.endswith("的相对路径")):
        raise _ProposalError("invalid_path", f"{label}无效：{value}。")
    return normalized


def _project_matches(turn: dict, project_id: str) -> bool:
    candidates = set()
    project = turn.get("project")
    if isinstance(project, str) and project:
        candidates.add(project)
        try:
            candidates.add(str(Path(project).resolve()))
        except OSError:
            pass
    if isinstance(turn.get("projectID"), str) and turn["projectID"]:
        candidates.add(turn["projectID"])
    if project_id in candidates:
        return True
    try:
        return str(Path(project_id).resolve()) in candidates
    except OSError:
        return False


def _validate_binding(binding) -> tuple[dict, str]:
    if not isinstance(binding, dict):
        raise _ProposalError("invalid_binding", "缺少有效的调用身份绑定。")
    raw_call_id = binding.get("call_id")
    call_id = raw_call_id.strip() if isinstance(raw_call_id, str) else ""
    identity = {}
    for field in _BINDING_FIELDS:
        value = binding.get(field)
        if not isinstance(value, str) or not value.strip() or _INVALID_SINGLE_LINE.search(value):
            raise _ProposalError("invalid_binding", f"调用身份缺少有效字段 {field}。")
        identity[field] = value.strip()
    return identity, call_id


def _fingerprint(action: str, args, identity: dict) -> str:
    payload = {"action": action, "args": args, "identity": identity}
    try:
        encoded = json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    except (TypeError, ValueError, RecursionError) as exc:
        raise _ProposalError("invalid_args", "参数无法序列化为 JSON。") from exc
    return hashlib.sha256(encoded.encode("utf-8")).hexdigest()


def _validate_members_args(turn: dict, raw_members, host_provider: str, enabled) -> list[dict]:
    if not isinstance(raw_members, list) or not raw_members:
        raise _ProposalError("invalid_args", "members 必须为非空数组。")
    lookup = _providers()
    names = provider_registry.names()
    root = Path(turn["project"]).resolve() if isinstance(turn.get("project"), str) and turn["project"] else None
    members = []
    by_id = {}
    raw_after = []
    for index, row in enumerate(raw_members, 1):
        if not isinstance(row, dict):
            raise _ProposalError("invalid_args", f"第 {index} 位成员必须是对象。")
        unknown = sorted(set(row) - _MEMBER_FIELDS)
        if unknown:
            raise _ProposalError("invalid_args", f"第 {index} 位成员包含不支持的字段：{', '.join(unknown)}。")
        agent_name = _strict_text(row.get("agent"), f"members[{index - 1}].agent", 80, required=True)
        assignment = _strict_text(row.get("assignment"), f"members[{index - 1}].assignment", 2000, required=True)
        if assignment in ("...", "…", "目标、范围和交回内容"):
            raise _ProposalError("invalid_args", f"第 {index} 位成员的 assignment 不能使用占位符。")
        provider = lookup.get(_key(agent_name))
        if agent_name.casefold() in _HOST or provider == host_provider:
            raise _ProposalError("invalid_member", "不能将主持人自己列为协作成员，请在 host 字段填写主持人职责。")
        if not provider:
            raise _ProposalError("unknown_member", f"未知协作成员：{agent_name}。")
        if enabled is not None and provider not in enabled:
            display_name = names.get(provider, provider)
            raise _ProposalError(
                "disabled_member",
                f"{display_name} 已停用，无法纳入分工。请在「模型与智能体」中启用，或更换其他成员。",
            )
        local_id = None
        if "id" in row and row["id"] is not None:
            local_id = _strict_text(row["id"], f"members[{index - 1}].id", 80, required=True)
            if local_id in by_id:
                raise _ProposalError("duplicate_member_id", f"成员标识重复：{local_id}。")
        read_only = None
        if "read_only" in row and row["read_only"] is not None:
            if type(row["read_only"]) is not bool:
                raise _ProposalError("invalid_args", f"第 {index} 位成员的 read_only 必须为布尔值。")
            read_only = row["read_only"]
        raw_scopes = row.get("scopes", [])
        if raw_scopes is None:
            raw_scopes = []
        if not isinstance(raw_scopes, list):
            raise _ProposalError("invalid_args", f"第 {index} 位成员的 scopes 必须为数组。")
        scopes = []
        for value in raw_scopes:
            rel = _safe_rel_path(value, for_doc=False)
            if root is not None:
                _check_no_symlink_escape(root, rel, "工作范围")
            scopes.append(rel)
        after = row.get("after", [])
        if after is None:
            after = []
        if not isinstance(after, list):
            raise _ProposalError("invalid_args", f"第 {index} 位成员的 after 必须为数组。")
        member = {
            "memberID": uuid.uuid4().hex,
            "provider": provider,
            "assignment": assignment,
            "writeScopes": list(dict.fromkeys(scopes)),
            "dependencies": [],
        }
        if read_only is True:
            member["readOnly"] = True
        if local_id is not None:
            by_id[local_id] = len(members)
        members.append(member)
        raw_after.append(after)

    for index, (member, after) in enumerate(zip(members, raw_after)):
        deps = []
        for ref in after:
            if type(ref) is int:
                if not 1 <= ref <= len(members):
                    raise _ProposalError("invalid_dependency", f"第 {index + 1} 位成员的前置依赖越界：{ref}。")
                target_index = ref - 1
            elif isinstance(ref, str) and ref.strip() in by_id:
                target_index = by_id[ref.strip()]
            else:
                raise _ProposalError("invalid_dependency", f"第 {index + 1} 位成员引用了未知前置依赖：{ref!r}。")
            if target_index == index:
                raise _ProposalError("invalid_dependency", f"第 {index + 1} 位成员不能依赖自己。")
            deps.append(members[target_index]["memberID"])
        member["dependencies"] = list(dict.fromkeys(deps))

    try:
        crew.ancestors(members)
    except ValueError as exc:
        raise _ProposalError("dependency_cycle", str(exc)) from exc
    return members


def _validate_docs_args(engine, turn: dict, raw_docs, enabled, workspace=None) -> tuple[list[str], list[dict], list[str]]:
    if turn.get("mode") == "ask":
        raise _ProposalError("invalid_mode", "问答模式下不支持基于文档创建任务池。")
    if not isinstance(raw_docs, list) or not raw_docs:
        raise _ProposalError("invalid_args", "docs 必须为 1 至 6 个项目相对路径的数组。")
    docs = list(dict.fromkeys(_safe_rel_path(value, for_doc=True) for value in raw_docs))
    if not 1 <= len(docs) <= 6:
        raise _ProposalError("invalid_args", "docs 数量必须在 1 至 6 个之间。")
    missing, unmerged = _inspect_docs(engine, turn, docs, workspace=workspace)
    if missing:
        raise _ProposalError(
            "missing_docs",
            "项目或工作副本中尚未找到文档：" + "、".join(missing) + "。请先将文档落盘后再提议。",
        )
    available = set(enabled) if enabled is not None else set(provider_registry.ids())
    if not available:
        raise _ProposalError("disabled_member", "当前没有已启用的协作成员，无法创建任务池。")
    source = dict(
        turn,
        prompt=turn.get("prompt", ""),
        model=turn.get("model", ""),
        _members=[],
        _presets=turn.get("_presets", []),
        _catalog=turn.get("_catalog", {}),
    )
    seats = swarm.seats(source, available)
    if not seats or any(seat["provider"] not in available for seat in seats):
        raise _ProposalError("disabled_member", "当前没有可用的已启用成员席位，无法创建任务池。")
    members = [
        dict(
            memberID=uuid.uuid4().hex,
            provider=seat["provider"],
            model=seat.get("model", ""),
            assignment=CLAIMS,
            writeScopes=[],
            dependencies=[],
        )
        for seat in seats
    ]
    return docs, members, unmerged


def _proposal_result(proposal: dict, host_provider: str, unmerged_docs=None) -> dict:
    result = {
        "proposal_id": proposal["id"],
        "kind": "docs" if proposal.get("docs") else "members",
        "state": proposal["state"],
        "task": proposal["task"],
        "host": proposal["host"],
        "member_count": len(proposal["members"]),
        "members": [
            {
                "memberID": member["memberID"],
                "provider": member["provider"],
                "assignment": member["assignment"],
                "writeScopes": list(member["writeScopes"]),
                "dependencies": list(member["dependencies"]),
                **({"readOnly": True} if member.get("readOnly") else {}),
            }
            for member in proposal["members"]
        ],
        "summary": display(proposal, host_provider),
    }
    if proposal.get("docs"):
        unmerged = list(unmerged_docs or [])
        result.update(
            docs=list(proposal["docs"]),
            docs_merged=not unmerged,
            unmerged_docs=unmerged,
        )
    return result


def _handle_tool(action, args, binding, *, engine=None, turn=None) -> dict:
    raw_call_id = binding.get("call_id") if isinstance(binding, dict) else ""
    call_id = raw_call_id.strip() if isinstance(raw_call_id, str) else ""
    if action != ACTION:
        return _error_receipt(call_id, "unsupported_action", f"不支持的操作：{action!r}。")
    try:
        identity, call_id = _validate_binding(binding)
    except _ProposalError as exc:
        return _error_receipt(call_id, exc.code, exc.message)

    bound_engine = engine if engine is not None else binding.get("engine") or binding.get("_engine")
    bound_turn = turn if turn is not None else binding.get("turn")
    if bound_engine is None and bound_turn is None:
        return _error_receipt(call_id, "missing_context", "缺少任务上下文，无法记录分工提案。")

    lock = bound_engine.team_changed if bound_engine is not None and hasattr(bound_engine, "team_changed") else nullcontext()
    with lock:
        if bound_engine is not None:
            target = bound_engine.turns.get(identity["task_id"])
            if not target or target["sid"] in bound_engine.deleted_sessions:
                return _error_receipt(call_id, "turn_not_found", "原任务已不存在或所属对话已删除。")
        else:
            target = bound_turn
            if not isinstance(target, dict) or target.get("jid") != identity["task_id"]:
                return _error_receipt(call_id, "turn_not_found", "原任务与绑定标识不匹配。")

        if target.get("sid") != identity["session_id"] or not _project_matches(target, identity["project_id"]):
            return _error_receipt(call_id, "binding_mismatch", "调用绑定与当前任务的会话或项目不一致。")

        active_attempt = target.get("_attemptID") or target.get("attemptID") or target.get("attempt_id")
        if isinstance(active_attempt, str) and active_attempt and active_attempt != identity["attempt_id"]:
            return _error_receipt(call_id, "stale_attempt", "调用来自过期的执行尝试，已忽略。")

        if identity["role"] != "host":
            return _error_receipt(call_id, "unauthorized_role", "只有主持人可以提议团队分工。")

        if not isinstance(args, dict):
            return _error_receipt(call_id, "invalid_args", "args 必须为对象。")

        try:
            digest = _fingerprint(action, args, identity)
        except _ProposalError as exc:
            return _error_receipt(call_id, exc.code, exc.message)

        calls = target.get("_proposalCalls")
        if isinstance(calls, dict) and call_id in calls:
            existing = calls[call_id]
            if existing.get("fingerprint") == digest:
                return _receipt("duplicate", call_id, result=copy.deepcopy(existing.get("result")), error=None)
            return _error_receipt(call_id, "call_conflict", "相同的调用标识不能使用不同的参数重复提交。")

        phase = target.get("phase")
        if phase in ("cancelled", "stopping") or target.get("_cancelled") is True:
            return _error_receipt(call_id, "turn_cancelled", "当前回合已停止，未记录分工提案。", status="cancelled")
        if phase in ("done", "error") or target.get("error"):
            return _error_receipt(call_id, "turn_closed", "当前回合已结束，无法再提交分工提案。")
        if not _eligible(target):
            return _error_receipt(call_id, "ineligible_turn", "当前回合不允许提议团队分工。")
        if "teamProposal" in target:
            return _error_receipt(call_id, "already_proposed", "本轮已存在分工提案，不能重复提议。")

        unknown = sorted(set(args) - _TOP_FIELDS)
        if unknown:
            return _error_receipt(call_id, "invalid_args", f"存在不支持的参数字段：{', '.join(unknown)}。")

        has_members = "members" in args and args["members"] is not None
        has_docs = "docs" in args and args["docs"] is not None
        if has_members and has_docs:
            return _error_receipt(call_id, "mutually_exclusive", "members 和 docs 互斥，不能同时提供。")
        if not has_members and not has_docs:
            return _error_receipt(call_id, "invalid_args", "必须提供 members 或 docs 之一。")

        enabled = getattr(bound_engine, "enabled", None) if bound_engine is not None else binding.get("enabled")
        host_provider = target.get("provider", "claude")
        try:
            task = _strict_text(args.get("task"), "task", 2000, required=True)
            host_share = _strict_text(args.get("host"), "host", 2000, required=False)
            unmerged_docs = []
            if has_docs:
                docs, members, unmerged_docs = _validate_docs_args(
                    bound_engine, target, args["docs"], enabled, workspace=binding.get("workspace")
                )
                proposal = dict(task=task, host=host_share, docs=docs, members=members)
            else:
                members = _validate_members_args(target, args["members"], host_provider, enabled)
                proposal = dict(task=task, host=host_share, members=members)
        except _ProposalError as exc:
            return _error_receipt(call_id, exc.code, exc.message)

        identity_bytes = json.dumps([target["jid"], call_id, digest], ensure_ascii=False).encode("utf-8")
        proposal.update(id=hashlib.sha256(identity_bytes).hexdigest()[:32], state="open")
        result = _proposal_result(proposal, host_provider, unmerged_docs=unmerged_docs)

        previous_calls = copy.deepcopy(calls) if isinstance(calls, dict) else None
        target["teamProposal"] = proposal
        target.setdefault("_proposalCalls", {})[call_id] = {
            "action": action,
            "fingerprint": digest,
            "result": copy.deepcopy(result),
        }
        if bound_engine is not None:
            try:
                bound_engine.save(target)
            except OSError as exc:
                target.pop("teamProposal", None)
                if previous_calls is None:
                    target.pop("_proposalCalls", None)
                else:
                    target["_proposalCalls"] = previous_calls
                return _error_receipt(call_id, "storage_error", f"分工提案保存失败：{exc}")
        return _receipt("ok", call_id, result=copy.deepcopy(result), error=None)


def bind(engine):
    """Return a 3-argument handle(action, args, binding) bound to an Engine instance."""
    def _bound(action, args, binding):
        return handle(action, args, binding, engine=engine)
    return _bound


def handle(action, args, binding=None, *, engine=None, turn=None):
    """Structured entry handle(action, args, binding), keeping legacy handle(engine, msg)."""
    if (
        binding is None
        and engine is None
        and turn is None
        and not isinstance(action, str)
        and isinstance(args, dict)
    ):
        return control(action, args)
    return _handle_tool(action, args, binding, engine=engine, turn=turn)


def prepare_autostart(turn):
    """Persist the one-hop decision in the same checkpoint as phase=done."""
    proposal = turn.get("teamProposal")
    if not (
        proposal
        and proposal["state"] == "open"
        and turn.get("_autoTeam")
        and not turn.get("proposalFrom")
        and not turn.get("_children")
        and not turn.get("mergeError")
        and not turn.get("conflicts")
        and not any(not q.get("answer") and not q.get("dismissed") for q in turn.get("questions", []))
    ):
        return
    if proposal.get("docs"):
        try:
            _references(turn)
        except (ValueError, OSError, KeyError):
            return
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
