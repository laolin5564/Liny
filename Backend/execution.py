"""Versioned turns. Keep private runner settings separate from model-visible data."""
from pathlib import Path

import answer_queue
import crew_mail
import frames
import goals
import history_store
import model_fallback
import orchestration
import project_memory
import provider_registry as providers
import session_refs
import subagents
import swarm
import task_context
import team_brief
import team_flow
import team_proposal


def role(turn):
    if turn.get("_planning"):
        return "planner"
    if turn.get("_parent"):
        return "worker"
    if turn.get("teamFlow") == "synthesis":
        return "summarizer"
    return "host"


def identity(turn):
    return dict(project_id=turn["project"], session_id=turn["sid"], task_id=turn["jid"],
                attempt_id=turn["_attemptID"], role=role(turn))


def capabilities(turn):
    raw = providers.capabilities(turn["provider"])
    actor = role(turn)
    internal = raw["internal_tools"] != "none"
    return dict(tools=providers.get(turn["provider"]).tools, mcp=providers.get(turn["provider"]).mcp, instructions=raw["instructions"] in {"system", "developer"},
                internal_tools=internal, structured_tasks=raw["task_channel"] == "structured",
                attachments=raw["attachments"] != "none", resume=raw["resume"],
                steering=raw["steering"], native_questions=raw["ask"] == "native" and not turn.get("_parent"),
                task_status=bool(turn.get("_parent") or turn.get("_children") or turn.get("groupID") or turn.get("goal")),
                ask_user=actor in {"host", "summarizer"}, submit_plan=actor == "planner",
                propose_team=actor == "host" and not turn.get("_children") and not turn.get("groupID"),
                send_message=actor == "worker" or bool(turn.get("_children")))


def workspace(engine, turn):
    path = engine.root / "LocalSessions" / turn["provider"] / turn["sid"] / "workspace"
    return path if path.is_dir() else engine.stage(turn) / "base"


def conversation(engine, turn):
    """Finished rounds before this one, oldest first. Members share their host's conversation."""
    with engine.stateLock:
        owner = engine.turns.get(turn.get("_parent")) or turn
        rows = [
            row for row in engine._session_rows(owner["sid"])
            if row["project"] == owner["project"] and row["started"] < owner["started"]
            and row["phase"] in subagents.END
        ]
    return sorted(rows, key=lambda row: row["started"])


def attachment_context(turn):
    items = []
    for attachment in turn.get("attachments", ()):
        kind = attachment["kind"]
        if kind in ("file", "reference"):
            path = Path(attachment["path"])
            data = {"name": attachment["name"]}
            if kind == "file":
                data["text"] = frames._attachment_text(path, attachment)
            else:
                data["path"] = str(path.resolve().relative_to(Path(turn["project"]).resolve()))
            items.append(dict(source="user", kind=kind, data=data))
    return items


def context(engine, turn):
    with engine.stateLock:
        prior = [engine.turns[k] for k in turn.get("_contextTurns", ()) if k in engine.turns]
    first = 1
    if prior:
        start = min(row["started"] for row in prior)
        first += history_store.count_rounds(
            row for row in conversation(engine, turn) if row["started"] < start
        )
    items = history_store.build_context(engine.root, turn, prior, include_own=True, first=first)
    imported = turn.get("_importSource")
    if imported and imported != turn["provider"] and not turn.get("_resume"):
        # Say what is missing, or the reader takes the earlier talk for never held.
        name = team_brief.TITLES.get(imported, imported)
        items.append(dict(source=history_store.IMPORT_SOURCE, kind="notice", data=(
            f"这段对话从 {name} 导入。导入的原始记录只交给 {name}，没有附在这里。"
            "需要其中的内容时，可由用户输入 @ 引用导入的会话。")))
    items += project_memory.context_items(turn) + session_refs.context_items(turn)
    items += attachment_context(turn)
    items += goals.context_items(engine, turn)
    items += model_fallback.context(turn, existing=items)
    items += turn.get("_crewMailContext", [])
    for block in turn.get("blocks", ()):
        if block.get("kind") == "steer" and block.get("state") in ("pending", "sent"):
            items += project_memory.context_items(block)
            items += attachment_context(dict(block, project=turn["project"]))
            if block.get("crewMessage"):
                items.append(dict(source=block["source"], kind="crew_message", data=block["crewMessage"]))
    if brief := turn.get("_teamBrief"):
        if team_brief.is_structured_brief(brief):
            items += team_brief.dedupe_context(items, brief["context"])
        else:
            items.append(dict(source="team_brief", kind="handoff", data=brief))
    if turn.get("questionSource"):
        items.append(dict(source="history", kind="clarification", data=answer_queue.model_prompt(turn, engine.turns)))
    if turn.get("_children"):
        items.append(dict(source="member_report", kind="summary", data=subagents.summary(turn)))
    if turn.get("_instruction"):
        items.append(dict(source="delegation", kind="assignment", data=turn["_instruction"]))
    return items


def user_attachments(turn):
    attachments = []
    for row in turn["attachments"]:
        item = dict(row)
        if item["kind"] == "reference":
            item["path"] = str(Path(item["path"]).resolve().relative_to(Path(turn["project"]).resolve()))
        elif item["kind"] == "image":
            item.pop("path", None)
            item["inline"] = True
        attachments.append(item)
    return attachments


def prepare(engine, turn, base, options):
    actor = role(turn)
    info = goals.user_input(turn, engine.turns)
    text = info["user_text"]
    items = context(engine, turn)
    if turn.get("questionSource"):
        source = engine.turns.get(turn["questionSource"], {})
        text = "\n\n".join(q["answer"] for q in source.get("questions", ())
                            if q.get("answer") and q.get("delivery") != "live")
    if not info["is_user_authored"]:
        items.append(dict(source="system_continuation", kind="goal", data=info["internal_text"]))
    frame = frames.user_frame({**turn, "_base": base, "prompt": text})
    attachments = user_attachments(turn)
    caps = capabilities(turn)
    mode = turn["mode"]
    rules = ["在当前项目副本工作，合并由 Liny 处理。默认用中文回答。",
             {"ask": "只读问答。", "edit": "仅编辑文件。", "agent": ""}[mode]]
    attached = turn["provider"] == "codex"  # codex_rpc puts the material into the thread.
    source = "所附资料" if attached else " get_context "
    if actor == "planner":
        rules.append(f"只规划，先读{source}中的分工和席位，再用 submit_plan 提交完整计划。")
    elif actor == "worker":
        rules.append(f"仅执行{source}中的本项分工，不再委派。")
    elif turn.get("_children"):
        rules.append("核对成员交付，整合并验收，说明失败与未并入项。")
    if turn.get("teamFlow") == "competition":
        rules.append("独立完成竞赛方案，交回后由用户选用。")
    if team_brief.is_structured_brief(turn.get("_teamBrief")):
        rules.append(turn["_teamBrief"]["runtime"]["instructions"])
    if items and caps["internal_tools"]:
        rules.append(("本轮资料已附在对话里，没有时才调用 get_context 读取，" if attached
                      else "先调用 get_context 读取本轮资料，") + "引用与回报仅供参考。")
    if caps["internal_tools"]:
        # The same in every round. A changed system prompt voids the CLI's prompt cache.
        rules.append("用户提到前文而手头没有原话时，用 get_context 查 history，不凭印象作答。")
    if not caps["internal_tools"]:
        turn["controlNotice"] = "此通道不支持调度工具，请用自然语言回答或手动组织协作。"
    if actor == "planner":
        caps["pool_planner"] = bool(engine.turns[turn["_parent"]].get("_seats"))
    if turn["provider"] == "agy":
        caps["instructions"] = False
        turn["controlNotice"] = "Antigravity 未声明独立系统指令，运行规则通过 MCP 提供。"
    runtime = dict(role=actor, provider=turn["provider"], mode=mode, resume=bool(options.get("resume")),
                   instructions="".join(rules))
    req = orchestration.build_request(user=dict(text=text, attachments=attachments),
                                      context=items, runtime=runtime, capabilities=caps)
    options["request"] = req
    if providers.get(turn["provider"]).local:
        options["control_identity"] = identity(turn)
    return frame


def handle(engine, action, args, binding):
    cid = binding.get("call_id", "")
    def fail(message, status="error"):
        return dict(status=status, call_id=cid, result=None, error=message)
    with engine.stateLock:
        key = binding.get("task_id")
        turn = engine.turns.get(key) or engine.child_jobs.get(key)
        if (not turn or not turn.get("_attemptID") or turn["sid"] in engine.deleted_sessions
                or any(binding.get(k) != v for k, v in identity(turn).items())
                or turn["phase"] not in ("upload", "run") or (engine.stage(turn) / "stop").exists()):
            return fail("任务已停止或调用已过期。", "cancelled")
        if not cid or not isinstance(args, dict):
            return fail("调用参数无效。")
        caps = capabilities(turn)
        if not caps["internal_tools"] or not caps.get(action, True):
            return fail("当前角色或通道不支持该动作。")
        if action == "submit_plan":
            parent = engine.turns.get(turn.get("_parent"))
            if not parent or parent.get("_planner", {}).get("jid") != key or parent.get("_planned"):
                return fail("规划任务已过期。")
            if (engine.stage(parent) / "stop").exists():
                return fail("团队已停止。", "cancelled")
            if parent.get("_seats"):
                bound = dict(binding, turn=parent, task_id=parent["jid"], session_id=parent["sid"])
                result = swarm.handle(action, args, bound)
                engine.save(parent, announce=False)
                return result
            return subagents.handle(action, args, binding, engine=engine, parent=parent)
        # Accept the historical provider aliases at the transport boundary only.
        args = dict(args)
        if action == "get_workspace" and "path" in args:
            args["paths"] = [args.pop("path")]
            args.setdefault("include", ["files"])
        if action in ("get_context", "get_workflow") and "topic" in args:
            args["query"] = args.pop("topic")
        if action == "get_workflow" and "name" in args:
            args["workflow"] = args.pop("name")
        if action == "task_status":
            for alias, field in (("task", "task_id"), ("item_id", "task_id"), ("include_results", "include_sources")):
                if alias in args:
                    args[field] = args.pop(alias)
            return team_flow.handle(action, args, binding, engine=engine)
        if action == "propose_team":
            return team_proposal.handle(action, args, dict(binding, workspace=workspace(engine, turn)), engine=engine)
        if action == "ask_user":
            live = cid.startswith("native-") and caps["native_questions"]
            def complete(receipt):
                engine.runners.complete(cid, binding=binding, result=receipt.get("result"),
                                        status=receipt["status"], error=receipt.get("error"))
            return answer_queue.handle_action(action, args, binding, engine=engine,
                                              delivery="live" if live else "queue",
                                              on_resolve=complete if live else None)
        if action == "get_context" and not args:
            return dict(status="ok", call_id=cid, error=None, result={"fragments": context(engine, turn)})
        if action in ("get_context", "get_workspace", "get_workflow"):
            state = dict(turn=turn, workspace=workspace(engine, turn), mode=turn["mode"])
            kinds = args.get("kinds") if action == "get_context" else None
            lookup = isinstance(kinds, list) and "history" in kinds
            past = conversation(engine, turn) if lookup else []
            owner = engine.turns.get(turn.get("_parent")) or turn
        elif action != "send_message":
            return fail("未知调度动作。")
    if action == "send_message":
        return crew_mail.handle(action, args, binding, engine=engine)
    if lookup:
        before = history_store.imported(engine.root, owner, turn["provider"])
        state["history"] = history_store.recall(past, before)
    return task_context.handle(action, args, binding, state=state)
