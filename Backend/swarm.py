"""A shared task pool for one host turn. Seats claim work instead of owning it up front.

The host submits one structured plan through ``handle("submit_plan", args, binding)``.
Every seat then takes the next ready task as soon as it is free, so a slow task
occupies one seat and never the rest of the pool. New turns never rebuild a plan
from an answer array or a text prefix; ``parse`` is kept only for old queue records.
All state lives in the parent turn, under stateLock.
"""

from __future__ import annotations

import hashlib
import json
import re
import uuid

import agent_routing
import crew
import crew_feed
import provider_registry

SEATS = 6
TASKS = 40
ATTEMPTS = 3
UNCLAIMED = "等待领取"
_SEAT_FIELDS = ("provider", "model", "effort", "codexAccess", "codexFast", "codexAccount")

_PRD = re.compile(r"(?<![a-z])prd(?![a-z])|产品需求|需求文档|需求说明|需求规格", re.I)
_TODO = re.compile(r"(?<![a-z])to[-_ ]?do(?![a-z])|待办|任务清单|开发清单|任务列表|(?<![a-z])(?:task[-_ ]?list|backlog)", re.I)
_SENTENCE = re.compile(r"[^。！？!?；;\n]+[？?]?")
_POLITE = r"(?:(?:请|麻烦|帮我|给我|现在|直接|先|然后|继续|你)\s*)*"
# The sentence has to open as an instruction. A discussion about swarms or
# about the documents must reach the host as an ordinary message.
_NAMED = re.compile(
    rf"{_POLITE}(?:(?:开启|启动|启用|开始|使用|采用|进入|切换到?|用|以|按|走)\s*)?(?:蜂群|swarm)\s*"
    r"(?:模式|方式|协作|智能体)?\s*(?:来|去)?\s*"
    r"(?:$|[，,：:]|执行|开发|推进|完成|处理|干活|拆解|拆分|分派|领取|实现|做)", re.I,
)
_FOLLOW = re.compile(rf"{_POLITE}(?:按照?|根据|依据|依照|遵照|照着|对照|参照|把)")
_DISPATCH = re.compile(r"拆解|拆分|拆成|分派|派发|分给|分工|并行|领取|多个?(?:智能体|模型|成员|开发|agent)", re.I)
# Asking for the documents comes before working from them.
_DRAFT = re.compile(
    r"(?:(?:拆解?|拆分|整理|写|转|转换|变|改|归纳|梳理|汇总)成|写|生成|输出|起草|制定|产出|创建|新建)"
    r"(?:出|好|一[份个]|两份|[份个]|新的?|完整的?|对应的?|详细的?|开发|产品|\s)*"
    rf"(?:{_PRD.pattern}|{_TODO.pattern})", re.I,
)
_BEGIN = re.compile(
    rf"{_POLITE}(?:按照?|根据|依据|依照|遵照|照着|对照|参照|把|拆|分派|派发|开始|开工|开发|推进|执行|完成|实现|落地|做|干)"
)


def requested(msg):
    """Whether this message should start a task pool. Explicit fields always win."""
    if (
        msg.get("solo") or msg.get("goalCommand") or msg.get("mode", "edit") == "ask"
        or "agentPresets" not in msg or msg.get("steerTo")
    ):
        return False
    members = msg.get("members") or []
    # Someone who already divided the work wants exactly that division.
    if any(m.get(key) for m in members if isinstance(m, dict)
           for key in ("assignment", "followUpJID", "dependencies")):
        return False
    if msg.get("swarm") is True:
        return True
    prompt = msg.get("prompt", "")
    if not isinstance(prompt, str):
        return False
    sentences = [
        s[0].strip() for s in _SENTENCE.finditer(agent_routing._QUOTED.sub(" ", prompt))
        if s[0].strip() and s[0][-1] not in "?？" and not agent_routing._NEGATIVE.search(s[0])
    ]
    if any(map(_DRAFT.search, sentences)):
        return False
    if any(_NAMED.match(s) for s in sentences):
        return True
    names = [a["name"] for a in msg.get("attachments") or []
             if isinstance(a, dict) and isinstance(a.get("name"), str)]
    if any(map(_PRD.search, names)) and any(map(_TODO.search, names)):
        return not prompt.strip() or any(_BEGIN.match(s) for s in sentences)
    return any(
        _FOLLOW.match(s) and _PRD.search(s) and _TODO.search(s) and _DISPATCH.search(s) for s in sentences
    )


def seats(turn, available):
    """Resolve who may claim. Naming, exclusions and headcounts keep their usual meaning."""
    if turn.get("_members"):
        return [dict(m, assignment="") for m in turn["_members"]]
    available = set(available)
    group = agent_routing.plan(
        # An empty invitation asks the shared parser for every eligible guest.
        agent_routing._QUOTED.sub(" ", turn["prompt"]) + "\n你来分工", turn["provider"], turn["model"],
        available, turn["_presets"], turn["_catalog"], [],
    )
    group = [dict(m, assignment="") for m in group if m["provider"] in available and not m.get("dependencies")]
    if not group:
        preset = next((p for p in turn["_presets"] if p["provider"] == turn["provider"]), {})
        group = [dict(preset, provider=turn["provider"], model=turn["model"],
                      effort=turn.get("effort", ""), assignment="")]
    if agent_routing.requested_count(turn["prompt"]):
        return group
    # Two seats per provider keep a small roster busy without opening a long
    # queue of parallel sessions on the same subscription.
    return [dict(m) for m in (group * 2)[:max(SEATS, len(group))]]


def plan_prompt(roster):
    names = "、".join(dict.fromkeys(provider_registry.display_name(m["provider"]) for m in roster))
    return (
        "你是主持人，现在只制定工作分工，不要开始实现，稍后由你汇总。"
        "先读完用户附上或提到的需求文档和任务清单，再对照现有代码，把尚未完成的部分拆成一个任务池。"
        "没有文档时直接按用户的需求拆分。"
        f"共有 {len(roster)} 个执行席位（{names}），席位空闲时自动领取下一项就绪的任务，做完再领。\n"
        "拆分要求：\n"
        "1. 清单里已完成的不要再列。每项任务可以由一位成员独立完成并验证，控制在一次能做完的大小。\n"
        "2. assignment 写清目标、对应的需求编号、范围、验收方法和交回内容。成员看不到你的分析。\n"
        "3. scopes 是计划修改的项目相对路径。各任务尽量互不重叠。重叠的任务会自动改为先后执行。\n"
        "4. 只有确实要用到前一项的代码时才写 after，少写依赖才能并行。\n"
        "5. 调研、评审、核对类任务写 read_only=true，并且不要写 scopes。\n"
        "6. 需要用户决定、真机、发布或账号权限的事项不要列入 tasks，写进 host。\n"
        f"7. 最多 {TASKS} 项，按优先级排列。\n"
        "提交方式：调用 submit_plan，只传业务参数。回答正文和 JSON 数组不会被当作计划。\n"
        '参数形如 {"kind":"pool","host":"…","tasks":[{"id":"T1","assignment":"…","scopes":["相对路径"],'
        '"after":[],"read_only":false,"agent":"可选，仅在某个平台明显更合适时填写"}]}。'
        "host 写明任务完成后由你自己承担的整合、验证和待用户确认的事项。"
    )


def _reach(members):
    return {key: set(deps) for key, deps in crew.ancestors(members).items()}


def _paths(member):
    if member.get("readOnly") is True:
        return []
    # 旧队列里的记录没有结构化只读属性，保留旧的文字判定；新计划一律只看 readOnly。
    if "readOnly" not in member and member["assignment"].lstrip(" 【[（(").startswith("只读"):
        return []
    return [crew._path_key(path) for path in member.get("writeScopes", ())]


def _overlap(a, b):
    return any(x.is_relative_to(y) or y.is_relative_to(x) for x in a for y in b)


def parse(answer, roster):
    """Return (records, host share). Raises ValueError when there is nothing usable to run.

    仅用于旧队列记录恢复：新回合一律用 submit_plan 结构化提交计划，
    不再从回答数组、「只读：」前缀或 host 行推断。
    """
    try:
        rows = json.loads(answer[answer.index("[") : answer.rindex("]") + 1])
    except (ValueError, RecursionError):
        raise ValueError("无法解析主持人返回的任务清单。") from None
    if not isinstance(rows, list):
        raise ValueError("主持人没有返回任务清单。")
    lookup = {}
    for provider, labels in provider_registry.aliases().items():
        for label in (provider, *labels):
            lookup.setdefault(label.casefold(), provider)
    own, tasks, later = [], [], []
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("assignment"), str):
            continue
        text = row["assignment"].strip()
        if not text:
            continue
        if row.get("host") is True:
            own.append(text)
        elif len(tasks) < TASKS:
            tasks.append((row, text))
        else:
            later.append(text)
    if not tasks:
        raise ValueError("主持人没有列出可执行的任务。")
    names, records = {}, []
    for index, (row, text) in enumerate(tasks):
        paths = []
        for value in row.get("scopes") if isinstance(row.get("scopes"), list) else []:
            try:
                paths.append(crew._scope(value))
            except ValueError:
                continue
        # A provisional owner keeps older clients readable until someone claims it.
        member = dict({k: v for k, v in roster[index % len(roster)].items() if k in _SEAT_FIELDS},
                      memberID=uuid.uuid4().hex, assignment=text, dependencies=[],
                      writeScopes=list(dict.fromkeys(paths)))
        if isinstance(row.get("id"), str | int):
            names.setdefault(str(row["id"]), member["memberID"])
        rec = dict(jid=uuid.uuid4().hex, sid=uuid.uuid4().hex, member=member)
        wish = row.get("agent")
        if isinstance(wish, str) and wish.strip().casefold() in lookup:
            rec["prefer"] = lookup[wish.strip().casefold()]
        records.append(rec)
    members = [r["member"] for r in records]
    for (row, _), member in zip(tasks, members):
        after = row.get("after") if isinstance(row.get("after"), list) else []
        deps = [names[str(key)] for key in after if isinstance(key, str | int) and str(key) in names]
        member["dependencies"] = [key for key in dict.fromkeys(deps) if key != member["memberID"]]
    crew.break_cycles(members)
    _serialize(records)
    if later:
        own.append("以下事项超出单轮上限，列为下一批，本轮不必完成\n" + "\n".join(later))
    return records, "\n".join(own)


def _serialize(records):
    """Run overlapping writers one after another. Such an order is soft: it may be dropped."""
    ordered = [rec for rec, _ in crew.order(records)]
    reach = _reach([r["member"] for r in records])
    for index, rec in enumerate(ordered):
        member, mine = rec["member"], _paths(rec["member"])
        if not mine:
            continue
        key = member["memberID"]
        for earlier in reversed(ordered[:index]):
            other = earlier["member"]["memberID"]
            if other in reach[key] or not _overlap(mine, _paths(earlier["member"])):
                continue
            member["dependencies"].append(other)
            rec.setdefault("soft", []).append(other)
            reach[key] |= {other} | reach[other]
            for later in ordered[index + 1:]:
                follower = later["member"]["memberID"]
                if key in reach[follower]:
                    reach[follower] |= reach[key]


def _card(parent, rec):
    return next(b for b in parent["blocks"] if b["kind"] == "subagent" and b["id"] == rec["jid"])


def relax(parent, rec, failed):
    """A failed neighbour only blocks tasks that need its code, not ones merely queued behind it."""
    soft = set(rec.get("soft", ()))
    if not failed or not soft.issuperset(failed):
        return False
    member = rec["member"]
    member["dependencies"] = [key for key in member["dependencies"] if key not in failed]
    rec["soft"] = [key for key in rec["soft"] if key not in failed]
    card = _card(parent, rec)
    card["dependencies"] = list(member["dependencies"])
    return True


def claim(parent, group, rec, readonly):
    """Bind one ready task to a free seat. None means wait, False means nobody is left."""
    roster, benched = parent["_seats"], set(parent.get("_benched", ()))
    open_seats = [i for i in range(len(roster)) if i not in benched]
    if not readonly:
        able = [i for i in open_seats if provider_registry.get(roster[i]["provider"]).modes != ("ask",)]
        open_seats = able or open_seats
    if not open_seats:
        return False
    # Prefer a provider that has not failed this task, when there still is one.
    avoid = set(rec.get("avoid", ()))
    open_seats = [i for i in open_seats if roster[i]["provider"] not in avoid] or open_seats
    states = {b["id"]: b["state"] for b in parent["blocks"] if b["kind"] == "subagent"}
    occupied = {r["seat"] for r in group if r.get("seat") is not None and states.get(r["jid"]) == "busy"}
    free = [i for i in open_seats if i not in occupied]
    card = _card(parent, rec)
    if not free:
        card["crewStatus"] = UNCLAIMED
        return None
    seat = next((i for i in free if roster[i]["provider"] == rec.get("prefer")), free[0])
    rec["seat"] = seat
    member = rec["member"]
    for key in _SEAT_FIELDS:
        member.pop(key, None)
    member.update({k: v for k, v in roster[seat].items() if k in _SEAT_FIELDS})
    card.update(provider=member["provider"], name=member["model"], crewStatus="准备执行")
    return True


def recycle(parent, group, launched, outcomes, stopping):
    """Return failed or withdrawn tasks to the pool. Every attempt keeps its own job and copy."""
    changed = False
    for rec in group:
        child = outcomes.get(rec["jid"])
        if child is None or rec.get("scored") == rec["jid"]:
            continue
        card = _card(parent, rec)
        rec["scored"] = rec["jid"]
        withdrawn = bool(rec.pop("withdrawn", False)) and child["phase"] == "cancelled"
        failed = card["state"] == "error" and not (
            child.get("_dependencyFailure") or child.get("_checkpointError")
            # The work is finished and only its files are missing. Keep it for the user.
            or child.get("_step") == "receive"
        )
        seat = rec.get("seat")
        if seat is not None and (failed or card["state"] == "ok"):
            fails = parent.setdefault("_seatFails", {})
            count = fails[str(seat)] = fails.get(str(seat), 0) + 1 if failed else 0
            if count >= 2 and seat not in parent.setdefault("_benched", []):
                parent["_benched"].append(seat)
        attempts = card.get("attempts", 1)
        if stopping or not (withdrawn or failed and attempts < ATTEMPTS):
            continue
        reason = "用户要求换人" if withdrawn else (card.get("detail") or "没有答复").splitlines()[0]
        name = provider_registry.display_name(rec["member"]["provider"])
        parent.setdefault("_retired", []).append(
            dict(jid=rec["jid"], sid=rec["sid"], member=dict(rec["member"])))
        rec.setdefault("avoid", []).append(rec["member"]["provider"])
        rec["handover"] = f"{name} 未完成。{reason}"
        launched.discard(rec["jid"])
        del outcomes[rec["jid"]]
        rec.update(jid=uuid.uuid4().hex, sid=uuid.uuid4().hex)
        rec.pop("seat", None)
        crew_feed.clear(card)
        card.update(id=rec["jid"], state="busy", detail="", crewStatus=UNCLAIMED, attempts=attempts + 1,
                    lastFailure=rec["handover"], mergeState="none", mergeDetail="", changedPaths=[])
        changed = True
    return changed


def handover(rec):
    if not rec.get("handover"):
        return ""
    return (
        "\n这项任务此前由其他成员执行，" + rec["handover"]
        + "\n你的副本不含对方未交付的改动，请完整完成这项分工。"
        "对方可能已执行过会影响副本以外的操作，涉及这类步骤时先核对现状，不要重复执行。"
    )


def summary_note(turn):
    if not turn.get("swarm"):
        return ""
    return (
        "本轮按任务池执行，各项由空闲的席位领取。整合时请逐项对照需求文档和任务清单，"
        "在当前副本里运行可用的检查。清单中只勾选已有验证证据的条目，成员自报与亲自复核的结果分开写明。"
        "最后列出仍未完成的条目和需要用户决定的事项。\n"
    )


# --- 结构化计划入口：新回合只通过 submit_plan 提交任务池计划，不再从回答数组或文字前缀推断。---

ACTION = "submit_plan"
KIND = "pool"
_PLAN = "_plan"
_PLAN_CALLS = "_planCalls"
_PLAN_FIELDS = ("kind", "tasks", "host")
_TASK_FIELDS = ("id", "assignment", "scopes", "after", "read_only", "agent")
_HOST_ROLES = {"host", "主持人", "planner", "规划者"}
_TURNS = {}


def _lookup():
    lookup = {}
    for provider, labels in provider_registry.aliases().items():
        for label in (provider, *labels):
            lookup.setdefault(label.casefold(), provider)
    return lookup


def register(parent):
    """登记本轮宿主回合，供 submit_plan 用引擎绑定的身份找到它。"""
    if isinstance(parent, dict) and isinstance(parent.get("jid"), str):
        _TURNS[(parent.get("sid"), parent["jid"])] = parent
    return parent


def forget(parent):
    """回合结束或清理时撤销登记。"""
    jid = parent.get("jid") if isinstance(parent, dict) else parent
    for key in [key for key, value in list(_TURNS.items()) if value.get("jid") == jid]:
        _TURNS.pop(key, None)


def submitted(parent):
    """已接受的结构化计划返回 (records, host share)，否则 None。旧队列记录不在这里推断。"""
    if not isinstance(parent, dict):
        return None
    plan, children = parent.get(_PLAN), parent.get("_children")
    if not isinstance(plan, dict) or not isinstance(children, list) or not children:
        return None
    return children, parent.get("_hostShare", "")


def _stopped(parent):
    return parent.get("phase") in ("cancelled", "stopped") or bool(
        parent.get("_stopped") or parent.get("cancelled")
    )


def _host_role(role):
    if role in (None, ""):
        return True
    return isinstance(role, str) and role.strip().casefold() in _HOST_ROLES


def _host_turn(binding):
    parent = binding.get("turn") or binding.get("parent")
    sid, tid = binding.get("session_id"), binding.get("task_id")
    if not isinstance(parent, dict):
        if not isinstance(tid, str) or not tid:
            return None, "引擎没有绑定任务身份，无法提交任务池计划。"
        parent = _TURNS.get((sid, tid)) if sid not in (None, "") else None
        parent = parent or _TURNS.get((None, tid))
        if not isinstance(parent, dict):
            parent = next((p for p in list(_TURNS.values()) if p.get("jid") == tid), None)
        if not isinstance(parent, dict):
            return None, "没有找到本轮回合，无法提交任务池计划。"
    if isinstance(sid, str) and sid and parent.get("sid") != sid:
        return None, "调用身份与本轮回合不一致，未提交计划。"
    if isinstance(tid, str) and tid and parent.get("jid") != tid:
        return None, "调用身份与本轮回合不一致，未提交计划。"
    return parent, ""


def _digest(args):
    try:
        blob = json.dumps(args, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    except (TypeError, ValueError):
        blob = repr(args)
    return hashlib.sha256(blob.encode("utf-8")).hexdigest()


def _receipt(call_id, status, result=None, error=None):
    return dict(status=status, call_id=call_id, result=result, error=error)


def _remember(calls, call_id, digest, receipt):
    if isinstance(call_id, str) and call_id:
        calls[call_id] = dict(
            digest=digest, status=receipt["status"], result=receipt["result"], error=receipt["error"]
        )
    return receipt


def _cycle(tasks):
    graph = {item["id"]: list(item["after"]) for item in tasks}
    marks, trail = {}, []

    def walk(key):
        marks[key] = 1
        trail.append(key)
        for dep in graph.get(key, ()):
            if marks.get(dep) == 1:
                return trail[trail.index(dep) :] + [dep]
            if dep in graph and dep not in marks:
                found = walk(dep)
                if found:
                    return found
        trail.pop()
        marks[key] = 2
        return None

    for item in tasks:
        if item["id"] not in marks:
            found = walk(item["id"])
            if found:
                return found
    return []


def _rows(args):
    """整份校验业务参数；任一项不合格都抛 ValueError，绝不留下半份计划。"""
    if not isinstance(args, dict):
        raise ValueError("提交内容必须是对象，包含 kind、tasks 和 host。")
    extra = sorted(str(key) for key in args if key not in _PLAN_FIELDS)
    if extra:
        raise ValueError("提交内容有不认识的字段：" + "、".join(extra) + "。")
    if args.get("kind") != KIND:
        raise ValueError("任务池计划的 kind 必须是 pool。")
    host = args.get("host")
    if not isinstance(host, str) or not host.strip():
        raise ValueError("缺少主持人职责：host 要写明你承担的整合、验证和待用户确认的事项。")
    rows = args.get("tasks")
    if not isinstance(rows, list) or not rows:
        raise ValueError("主持人没有列出可执行的任务。")
    if len(rows) > TASKS:
        raise ValueError(f"任务数 {len(rows)} 超过单轮上限 {TASKS}，请合并后再提交。")
    lookup, plan, seen = _lookup(), [], {}
    for position, row in enumerate(rows, start=1):
        if not isinstance(row, dict):
            raise ValueError(f"第 {position} 项任务必须是对象。")
        extra = sorted(str(key) for key in row if key not in _TASK_FIELDS)
        if extra:
            raise ValueError(f"第 {position} 项任务有不认识的字段：" + "、".join(extra) + "。")
        raw = row.get("id")
        if isinstance(raw, bool) or not isinstance(raw, (str, int)):
            raise ValueError(f"第 {position} 项任务缺少稳定的 id。")
        key = str(raw).strip()
        if not key:
            raise ValueError(f"第 {position} 项任务的 id 为空。")
        if key in seen:
            raise ValueError(f"任务 id {key} 重复。")
        text = row.get("assignment")
        if not isinstance(text, str) or not text.strip():
            raise ValueError(f"任务 {key} 缺少 assignment。")
        read_only = row.get("read_only", False)
        if not isinstance(read_only, bool):
            raise ValueError(f"任务 {key} 的 read_only 必须是 true 或 false。")
        values = row.get("scopes")
        if values is None:
            values = []
        if not isinstance(values, list):
            raise ValueError(f"任务 {key} 的 scopes 必须是项目相对路径数组。")
        paths = []
        for value in values:
            if not isinstance(value, str) or not value.strip():
                raise ValueError(f"任务 {key} 的 scopes 只能包含项目相对路径。")
            try:
                paths.append(crew._scope(value))
            except ValueError as exc:
                raise ValueError(f"任务 {key} 的写入范围 {value!r} 无效：{exc}") from None
        paths = list(dict.fromkeys(paths))
        if read_only and paths:
            raise ValueError(f"只读任务 {key} 不能声明写入范围：" + "、".join(paths) + "。")
        order = row.get("after")
        if order is None:
            order = []
        elif isinstance(order, (str, int)) and not isinstance(order, bool):
            order = [order]
        if not isinstance(order, list):
            raise ValueError(f"任务 {key} 的 after 必须是前置任务 id 数组。")
        deps = []
        for value in order:
            if isinstance(value, bool) or not isinstance(value, (str, int)):
                raise ValueError(f"任务 {key} 的 after 含无效的前置任务。")
            target = str(value).strip()
            if not target:
                raise ValueError(f"任务 {key} 的 after 含空的前置任务。")
            if target not in deps:
                deps.append(target)
        wish = row.get("agent")
        agent = None
        if wish not in (None, ""):
            if not isinstance(wish, str) or not wish.strip():
                raise ValueError(f"任务 {key} 的 agent 必须是平台名称。")
            agent = lookup.get(wish.strip().casefold())
            if agent is None:
                raise ValueError(f"任务 {key} 指定了未知平台 {wish!r}。")
        item = dict(
            id=key, assignment=text.strip(), scopes=paths, after=deps, read_only=read_only, agent=agent
        )
        seen[key] = item
        plan.append(item)
    for item in plan:
        for dep in item["after"]:
            if dep == item["id"]:
                raise ValueError(f"任务 {item['id']} 不能依赖自己。")
            if dep not in seen:
                raise ValueError(f"任务 {item['id']} 依赖了计划里没有的任务 {dep}。")
    loop = _cycle(plan)
    if loop:
        raise ValueError("任务依赖存在循环：" + " → ".join(loop) + "。")
    return dict(kind=KIND, host=host.strip(), tasks=plan)


def _records(plan, roster):
    """把已校验的计划变成可领取的记录，沿用既有席位偏好、写入范围和重叠排序。"""
    if not isinstance(roster, list) or not roster:
        raise ValueError("本轮没有可用执行席位，无法提交任务池计划。")
    names = {item["id"]: uuid.uuid4().hex for item in plan["tasks"]}
    records = []
    for index, item in enumerate(plan["tasks"]):
        agent = item.get("agent")
        if agent is not None and not any(seat.get("provider") == agent for seat in roster):
            raise ValueError(
                f"任务 {item['id']} 指定的平台 {provider_registry.display_name(agent)} 当前没有可用席位。"
            )
        seat = roster[index % len(roster)]
        member = dict(
            {key: value for key, value in seat.items() if key in _SEAT_FIELDS},
            memberID=names[item["id"]],
            assignment=item["assignment"],
            dependencies=[names[dep] for dep in item["after"]],
            writeScopes=[] if item["read_only"] else list(item["scopes"]),
            readOnly=item["read_only"],
        )
        rec = dict(jid=uuid.uuid4().hex, sid=uuid.uuid4().hex, member=member, taskID=item["id"])
        if agent is not None:
            rec["prefer"] = agent
        records.append(rec)
    crew.ancestors([rec["member"] for rec in records])
    _serialize(records)
    return records


def _result(plan, records):
    names = {rec["member"]["memberID"]: rec["taskID"] for rec in records}
    rows = []
    for item, rec in zip(plan["tasks"], records):
        row = dict(
            id=item["id"],
            jid=rec["jid"],
            member_id=rec["member"]["memberID"],
            assignment=item["assignment"],
            scopes=list(item["scopes"]),
            after=list(item["after"]),
            read_only=item["read_only"],
        )
        if item.get("agent"):
            row["agent"] = item["agent"]
        rows.append(row)
    warnings = [
        f"任务 {rec['taskID']} 与任务 {names[key]} 写入范围重叠，已排在它之后执行。"
        for rec in records
        for key in rec.get("soft", ())
        if key in names
    ]
    return dict(kind=KIND, host=plan["host"], tasks=rows, warnings=warnings)


def handle(action, args, binding=None):
    """任务池的结构化控制入口，只处理 submit_plan，返回统一回执。

    binding 由引擎提供：project_id、session_id、task_id、attempt_id、call_id、role。
    引擎还可以在 binding 里附上宿主回合（turn 或 parent）、本轮席位（roster）和保存回调（save），
    这些都不来自模型。args 只含业务参数：kind=pool、tasks、host。
    回执为 {status, call_id, result, error}，status 取 ok、waiting、error、cancelled、duplicate。
    """
    binding = binding if isinstance(binding, dict) else {}
    call_id = binding.get("call_id")
    name = action.strip().casefold() if isinstance(action, str) else action
    if name != ACTION:
        return _receipt(call_id, "error", None, f"任务池只处理 {ACTION}，不认识动作 {action!r}。")
    if not _host_role(binding.get("role")):
        return _receipt(call_id, "error", None, "只有主持人可以提交任务池计划。")
    parent, problem = _host_turn(binding)
    if problem:
        return _receipt(call_id, "error", None, problem)
    if _stopped(parent):
        return _receipt(call_id, "cancelled", None, "本轮已停止，任务计划未采用。")
    if isinstance(parent.get("_children"), list) and parent["_children"] and not isinstance(
        parent.get(_PLAN), dict
    ):
        return _receipt(call_id, "error", None, "本轮回合已有旧队列计划，不能再提交新计划。")
    calls = parent.get(_PLAN_CALLS)
    if not isinstance(calls, dict):
        calls = parent[_PLAN_CALLS] = {}
    digest = _digest(args)
    if isinstance(call_id, str) and call_id:
        previous = calls.get(call_id)
        if isinstance(previous, dict):
            if previous.get("digest") != digest:
                return _receipt(call_id, "error", None, "同一调用 ID 已提交过不同参数，本次未采用。")
            return _receipt(call_id, "duplicate", previous.get("result"), previous.get("error"))
    accepted = parent.get(_PLAN)
    if isinstance(accepted, dict):
        if accepted.get("digest") != digest:
            return _receipt(call_id, "error", None, "本轮任务计划已提交，不能替换。")
        receipt = _receipt(call_id, "duplicate", accepted.get("result"), None)
        return _remember(calls, call_id, digest, receipt)
    try:
        plan = _rows(args)
        records = _records(plan, binding.get("roster") or parent.get("_seats"))
    except ValueError as exc:
        parent["_planError"] = str(exc)
        receipt = _receipt(call_id, "error", None, str(exc))
        return _remember(calls, call_id, digest, receipt)
    parent["_children"] = records
    parent["_hostShare"] = plan["host"]
    parent.pop("_planError", None)
    result = _result(plan, records)
    parent[_PLAN] = dict(digest=digest, call_id=call_id, result=result)
    receipt = _receipt(call_id, "ok", result, None)
    _remember(calls, call_id, digest, receipt)
    save = binding.get("save")
    if callable(save):
        save()
    return receipt


def submit_plan(args, binding=None):
    """submit_plan 的直调别名；引擎按动作名分发时用 handle。"""
    return handle(ACTION, args, binding)
