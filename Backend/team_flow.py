"""Wire contract and source matching for ordered multi-agent submissions."""

from __future__ import annotations

import re

import competition
import workflow


def routing(message: dict) -> dict:
    name = message.get("teamFlow")
    inputs = message.get("teamInputs", [])
    if name is None and "teamInputs" not in message:
        return {}
    if (
        name not in ("relay", "synthesis", "review", "competition")
        or not message.get("groupID")
        or "steerTo" in message
        or not isinstance(inputs, list)
        or not all(isinstance(jid, str) and re.fullmatch("[0-9a-f]{32}", jid) for jid in inputs)
        or message["jid"] in inputs
        or len(set(inputs)) != len(inputs)
    ):
        raise ValueError("协作方式或前序任务编号不正确。")
    if name == "competition":
        if inputs or message.get("mode") == "ask":
            raise ValueError("竞赛成员独立提交方案，请选择编辑或开发模式。")
        return {
            "teamFlow": name, "teamInputs": [],
            "verificationCommand": competition.command_for(message.get("verificationCommand")),
        }
    return {"teamFlow": name, "teamInputs": inputs}


def resolved(source, turns):
    """Only explicit answers can continue a blocked task; manual retries remain separate."""
    seen = set()
    while source.get("responseJID"):
        jid = source["responseJID"]
        nxt = turns.get(jid)
        if (not nxt or jid in seen or nxt.get("questionSource") != source["jid"]
                or any(nxt.get(k) != source.get(k) for k in ("project", "sid", "groupID", "teamFlow"))):
            raise ValueError("问题答复和原任务不匹配。")
        seen.add(jid)
        source = nxt
    return source


def sources_for(turn: dict, turns: dict) -> list[dict]:
    """Match exact attempts, never the latest result in the session or project."""
    sources = []
    sessions = {turn["sid"]}
    inputs = turn.get("teamInputs", [])
    for index, jid in enumerate(inputs):
        source = turns.get(jid)
        if not source:
            raise ValueError("找不到前序任务，请检查本组成员是否都已发出。")
        source = resolved(source, turns)
        expected = []
        if turn["teamFlow"] == "relay":
            expected = inputs[:index]
        elif turn["teamFlow"] == "review" and index:
            expected = inputs[:1]
        if (
            source["sid"] in sessions
            or source["project"] != turn["project"]
            or source.get("groupID") != turn["groupID"]
            or source.get("teamFlow") != turn["teamFlow"]
            or [resolved(turns[j], turns)["jid"] if j in turns else j for j in source.get("teamInputs", [])]
            != [resolved(turns[j], turns)["jid"] if j in turns else j for j in expected]
        ):
            raise ValueError("前序任务的项目、分组或接力顺序不匹配。")
        sessions.add(source["sid"])
        sources.append(source)
    return sources


def public_source(source: dict) -> dict:
    """Pending paths must exclude batches already identical on the client Mac."""
    row = {key: value for key, value in source.items() if not key.startswith("_")}
    row["sourceAssignment"] = row.get("assignment", "")
    if source.get("merge") in {"preview", "partial", "conflict"} and "_batches" in source:
        row["pendingPaths"] = workflow._remaining(source)
    if source.get("merge") == "undoConflict":
        row["revertedPaths"] = [
            path for batch in source.get("_batches", {}).values()
            if batch["status"] == "reverted" for path in batch.get("paths", [])
        ]
    return row


def attachments_for(turn: dict, sources: list[dict]) -> list[dict]:
    result = list(turn["attachments"])
    seen = {item["id"] for item in result}
    for source in sources:
        for block in source["blocks"]:
            if block.get("kind") == "steer" and block.get("state") == "sent":
                for item in block.get("attachments") or []:
                    if item["id"] not in seen:
                        seen.add(item["id"])
                        result.append(item)
    return result


def snapshot_id(base) -> str:
    # Same byte and executable-bit identity used for existing mini snapshots.
    import transport

    try:
        return transport._tree_digest(base)
    except (ValueError, OSError, RuntimeError):
        # A local CLI may support symlinks outside the mini sync format.
        return ""
