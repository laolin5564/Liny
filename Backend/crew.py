"""Stable participant identities, dependency order and scope hints for one host turn."""

from __future__ import annotations

import re
import unicodedata
import uuid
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
    result = {}
    while len(result) < len(jobs):
        # Always break ties in roster order, regardless of completion timing.
        ready = next(
            (key for key, deps in jobs.items() if key not in result and deps.issubset(result)),
            None,
        )
        if ready is None:
            raise ValueError("协作成员之间存在循环依赖，请调整前置任务。")
        required = jobs[ready].copy()
        for key in jobs[ready]:
            required.update(result[key])
        result[ready] = [key for key in result if key in required]
    return result


def order(records):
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
    scopes = {}
    cards = [b for b in parent["blocks"] if b["kind"] == "subagent"]
    for card in cards:
        scopes[card["id"]] = [(s, _path_key(s)) for s in card.get("writeScopes", [])]
    for card in cards:
        overlaps = []
        for peer in cards:
            if card is peer:
                continue
            for name, left in scopes[card["id"]]:
                if any(
                    left.is_relative_to(right) or right.is_relative_to(left)
                    for _, right in scopes[peer["id"]]
                ):
                    overlaps.append(f"{name}（{peer['memberID'][:8]}）")
        card["scopeWarning"] = (
            "工作范围重叠，合并时将检查冲突：" + "、".join(overlaps) if overlaps else ""
        )


def answered(card):
    """1.x appended a merge failure to an otherwise successful reply."""
    return card["state"] == "ok" or (
        card["state"] == "error"
        and "mergeState" not in card
        and "\n\n未并入主持人的副本。" in card.get("detail", "")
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
            return ensure_identity(dict(rec["member"]), child_id), card, prior
    raise ValueError("在本对话中找不到要追问的成员记录。")


def follow_up(turns, turn, member):
    if not member.get("followUpJID"):
        return ensure_identity(dict(member))
    source, _, _ = lookup(turns, turn, member["followUpJID"])
    if member["provider"] != source["provider"] or (
        member.get("memberID") and member["memberID"] != source["memberID"]
    ):
        raise ValueError("追问对象与原成员记录不一致。")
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
    source, card, prior = lookup(turns, turn, member["followUpJID"])
    return {
        "memberID": source["memberID"],
        "原问题": prior["prompt"],
        "原分工": card["body"],
        "执行状态": card["state"],
        "原答复": card["detail"],
        "原改动": card.get("changedPaths", []),
        "原合并情况": card.get("mergeDetail", ""),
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
