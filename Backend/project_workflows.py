"""Project commands selected by the desktop, run against private candidates."""

from __future__ import annotations

import re
import uuid

import competition


def _identity(key, name):
    if (not isinstance(key, str) or not key.strip() or key.startswith(".")
            or any(c in key for c in ("/", "\\", "\x00"))):
        raise ValueError("项目工作流编号无效，请检查工作流文件名。")
    if not isinstance(name, str) or not name.strip() or "\x00" in name:
        raise ValueError("项目工作流缺少名称。")
    return dict(workflowID=key, workflowName=name)


def capture(message, turn):
    """Freeze the enabled commands on the queued turn, apart from the prompt."""
    if ("projectWorkflows" not in message or turn["mode"] == "ask"
            or turn.get("goal") or turn.get("groupID") or turn.get("revisionOf")
            or message.get("steerTo")):
        return
    rows = message["projectWorkflows"]
    if not isinstance(rows, list):
        raise ValueError("无法读取项目工作流列表。")
    plan = {}
    for row in rows:
        if not isinstance(row, dict) or row.get("trigger") != "afterChanges":
            raise ValueError("请选择文件改动后自动运行的项目工作流。")
        identity = _identity(row.get("id"), row.get("name"))
        key = identity["workflowID"]
        item = dict(
            command=competition.command_for(row.get("command")),
            workflow=dict(**identity, requestID=uuid.uuid5(uuid.UUID(turn["jid"]), key).hex),
        )
        if plan.setdefault(key, item) != item:
            raise ValueError("同一项目工作流有不同的执行配置。")
    if plan:
        turn["_projectWorkflows"] = list(plan.values())


def manual(message):
    """Plain verify requests keep their original wire format and retry semantics."""
    if not any(key in message for key in ("workflowID", "workflowName", "requestID")):
        return None
    identity = _identity(message.get("workflowID"), message.get("workflowName"))
    request = message.get("requestID")
    if not isinstance(request, str) or not re.fullmatch("[0-9a-f]{32}", request):
        raise ValueError("项目工作流请求编号无效。")
    competition.command_for(message.get("command"))
    return dict(**identity, requestID=request)


def run(engine, turn):
    """Run in submission order. Keep the merge pending if shutdown interrupts."""
    for item in turn["_projectWorkflows"]:
        if engine.close.is_set() or turn["sid"] in engine.deleted_sessions:
            return False
        engine.checks.start(turn, automatic=True, **item)
    if engine.close.is_set() or turn["sid"] in engine.deleted_sessions:
        return False
    engine.update(turn, "merge")
    return True
