"""Stable participant identities, dependency order and scope hints for one host turn."""

from __future__ import annotations

import heapq
import re
import unicodedata
import uuid
from collections import defaultdict
from pathlib import PurePosixPath


def identifier(value):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9a-f]{32}", value):
        raise ValueError("协作成员或任务标识有误。")
    return value


def _scope(value):
    if not isinstance(value, str) or not value.strip() or re.search(r"[\x00-\x1f\x7f-\x9f\ud800-\udfff]", value):
        raise ValueError("工作范围请填写项目内的相对路径。")
    path = PurePosixPath(value.strip())
    if path.is_absolute() or ".." in path.parts:
        raise ValueError("工作范围请填写项目内的相对路径。")
    return path.as_posix()


def fields(item):
    result = {}
    for key in ("memberID", "followUpJID"):
        if item.get(key) not in (None, ""):
            result[key] = identifier(item[key])
    for key, normalize in (("dependencies", identifier), ("writeScopes", _scope)):
        values = item.get(key, [])
        if not isinstance(values, list):
            raise ValueError("依赖和工作范围需要使用列表。")
        result[key] = list(dict.fromkeys(normalize(value) for value in values))
    return result


def ensure_identity(member, fallback=None):
    # In a pre-2.0 checkpoint the original child jid is already globally unique.
    if not member.get("memberID"):
        member["memberID"] = fallback or uuid.uuid4().hex
    member.setdefault("dependencies", [])
    member.setdefault("writeScopes", [])
    return member


def ancestors(members):
    """Validate a roster and return each participant's prerequisites in merge order."""
    jobs = {m["memberID"]: set(m["dependencies"]) for m in members}
    if len(jobs) != len(members):
        raise ValueError("本轮有重复的协作成员，请为每个分工使用独立的成员标识。")
    for key, deps in jobs.items():
        if key in deps or not deps.issubset(jobs):
            raise ValueError("协作依赖只能指向本轮的其他成员。")
    # A newly unlocked job can precede an already ready sibling in roster order.
    waiting = {key: len(deps) for key, deps in jobs.items()}
    consumers = defaultdict(list)
    ready = []
    for index, deps in enumerate(jobs.values()):
        if not deps:
            ready.append(index)
        for key in deps:
            consumers[key].append(index)
    result, rank = {}, {}
    while ready:
        key = members[heapq.heappop(ready)]["memberID"]
        required = jobs[key].copy()
        for dep in jobs[key]:
            required.update(result[dep])
        rank[key] = len(result)
        result[key] = sorted(required, key=rank.__getitem__)
        for index in consumers.get(key, ()):
            child = members[index]["memberID"]
            waiting[child] -= 1
            if waiting[child] == 0:
                heapq.heappush(ready, index)
    if len(result) != len(jobs):
        raise ValueError("协作成员之间存在循环依赖，请调整前置任务。")
    return result


def order(records):
    # The scheduler launches and counts outcomes by child job, independently
    # of member IDs. Two owners of the same checkpoint can never both finish.
    if len({r["jid"] for r in records}) != len(records):
        raise ValueError("本轮有重复的协作任务编号，无法区分成员的执行记录。")
    jobs = {r["member"]["memberID"]: r for r in records}
    graph = ancestors([r["member"] for r in records])
    return [(jobs[key], [jobs[parent] for parent in deps]) for key, deps in graph.items()]


def card_fields(member):
    return {
        k: member[k]
        for k in ("memberID", "dependencies", "writeScopes", "followUpJID")
        if k in member
    }


def _path_key(path):
    return PurePosixPath(unicodedata.normalize("NFC", path).casefold())


def refresh_scopes(parent):
    """An overlap is advisory, including when two consecutive edits are intentional."""
    cards = [b for b in parent["blocks"] if b["kind"] == "subagent"]
    # Index path components, not string prefixes (src and src2 are siblings).
    # A directory can cover several of a peer's paths but warrants just one warning.
    owners, below = defaultdict(set), defaultdict(set)
    scopes = []
    for index, card in enumerate(cards):
        paths = [(name, _path_key(name).parts) for name in card.get("writeScopes", [])]
        scopes.append(paths)
        for _, parts in paths:
            owners[parts].add(index)
            for depth in range(len(parts)):
                below[parts[:depth]].add(index)
    for index, (card, paths) in enumerate(zip(cards, scopes)):
        matches = defaultdict(list)
        for name, parts in paths:
            peers = owners[parts].union(below.get(parts, ()))
            for depth in range(len(parts)):
                peers.update(owners.get(parts[:depth], ()))
            peers.discard(index)
            for peer in peers:
                matches[peer].append(name)
        overlaps = [
            f"{name}（{cards[peer]['memberID'][:8]}）"
            for peer in sorted(matches) for name in matches[peer]
        ]
        card["scopeWarning"] = (
            "工作范围重叠，合并时将检查冲突：" + "、".join(overlaps) if overlaps else ""
        )


_LEGACY_MERGE = "\n\n未并入主持人的副本。"


def answered(card):
    """1.x appended a merge failure to an otherwise successful reply."""
    return card["state"] == "ok" or (
        card["state"] == "error"
        and "mergeState" not in card
        and _LEGACY_MERGE in card.get("detail", "")
    )


def lookup(turns, turn, child_id):
    """Resolve a specific card without trusting client-supplied history or model data."""
    for prior in reversed(turns.values()):
        if prior["sid"] != turn["sid"] or prior["started"] >= turn["started"]:
            continue
        if turn.get("project") and prior["project"] != turn["project"]:
            continue
        rec = next((r for r in prior.get("_children", []) if r["jid"] == child_id), None)
        if rec is None:
            continue
        card = next(
            (b for b in prior["blocks"] if b["kind"] == "subagent" and b["id"] == child_id),
            None,
        )
        if card:
            source = ensure_identity(dict(rec["member"]), child_id)
            # 1.x cards omit memberID. A later card must still belong to
            # the same participant, even when several share a model.
            if any(card.get(key) and card[key] != source[key] for key in ("provider", "memberID")):
                raise ValueError("追问卡片与原成员记录不一致。")
            return source, card, prior
    raise ValueError("在本对话中找不到要追问的成员记录。")


def _follow_up_source(turns, turn, member):
    # Recheck at dispatch: automatic follow-ups and restored jobs may not
    # have passed through the explicit invitation path in this process.
    source, card, prior = lookup(turns, turn, member["followUpJID"])
    if member["provider"] != source["provider"] or (
        member.get("memberID") and member["memberID"] != source["memberID"]
    ):
        raise ValueError("追问对象与原成员记录不一致。")
    return source, card, prior


def follow_up(turns, turn, member):
    if not member.get("followUpJID"):
        return ensure_identity(dict(member))
    source, _, _ = _follow_up_source(turns, turn, member)
    # Do not import an old round's graph. A single original card can be addressed alone.
    return dict(
        source,
        followUpJID=member["followUpJID"],
        assignment=member["assignment"],
        dependencies=member["dependencies"],
        writeScopes=member["writeScopes"],
    )


def prior_context(turns, turn, member):
    if not member.get("followUpJID"):
        return None
    source, card, prior = _follow_up_source(turns, turn, member)
    state, reply, merge = card["state"], card["detail"], card.get("mergeDetail", "")
    if state == "error" and answered(card):
        state = "ok"  # Only integration failed. Keep its note separate from the answer.
        reply, marker, reason = reply.rpartition(_LEGACY_MERGE)
        merge = merge or marker.lstrip() + reason
    return {
        "memberID": source["memberID"],
        "原问题": prior["prompt"],
        "原分工": card["body"],
        "执行状态": state,
        "原答复": reply,
        "原改动": card.get("changedPaths", []),
        "原合并情况": merge,
    }


def planned(records, assignments, tasks, choose):
    """Check the complete proposed plan before replacing any user-selected roles."""
    selected = []
    members = [ensure_identity(dict(r["member"]), r.get("jid")) for r in records]
    for index, rec in enumerate(records):
        if choose and index not in assignments:
            continue
        member, task = members[index], tasks.get(index, {})
        if not member["assignment"]:
            member["assignment"] = assignments[index]
        deps = member["dependencies"] or task.get("dependencies", [])
        scopes = member["writeScopes"] or task.get("writeScopes", [])
        if not isinstance(deps, list):
            raise ValueError("依赖应为数组。")
        # The host can refer to an unambiguous roster index instead of retyping a UUID.
        values = [
            members[dep]["memberID"] if type(dep) is int and 0 <= dep < len(members) else dep
            for dep in deps
        ]
        member.update(fields(dict(dependencies=values, writeScopes=scopes)))
        selected.append(dict(rec, member=member))
    ancestors([r["member"] for r in selected])
    return selected
