"""Translate Codex app-server requests into selectable, serializable Liny cards."""

from __future__ import annotations

import re
import shlex


_DECISIONS = {
    "accept": ("accept", "允许一次"),
    "acceptForSession": ("session", "本次会话允许"),
    "decline": ("decline", "拒绝"),
    "cancel": ("cancel", "拒绝并停止"),
}
_LEGACY = {
    "accept": "approved",
    "acceptForSession": "approved_for_session",
    "decline": {"denied": {"rejection": "用户拒绝了本次操作。"}},
}
_ACCESS = {"read": "读取", "write": "写入", "deny": "禁止访问"}


def _display(text):
    # Display only selected fields. Keep secrets out of persisted card text even
    # for common literal credentials embedded in commands or headers.
    text = re.sub(r"(?i)(https?://)[^\s/@]+@", r"\1…@", text)
    text = re.sub(r"(?i)(\b(?:bearer|basic)\s+)[^\s'\";]+", r"\1…", text)
    return re.sub(
        r"""(?ix)(\b[\w-]*(?:password|passwd|secret|token|api[_-]?key|cookie)
            [\"']?\s*(?:[=:]\s*|\s+))("[^"]*"|'[^']*'|[^\s'\"&;]+)""",
        r"\1…",
        text,
    )


def _permissions(profile):
    network = profile.get("network") or {}
    if network.get("enabled") is True:
        yield "访问互联网"
    files = profile.get("fileSystem") or {}
    for access in ("read", "write"):
        for path in files.get(access) or []:
            yield f"{_ACCESS[access]}  {path}"
    for entry in files.get("entries") or []:
        access, path = entry["access"], entry["path"]
        if path["type"] == "special":
            value = path["value"]
            target = value.get("path") or value["kind"]
            if value.get("subpath"):
                target += "/" + value["subpath"]
        else:
            target = path.get("path") or path["pattern"]
        yield f"{_ACCESS[access]}  {target}"


def _changes(params, item):
    if params.get("grantRoot"):
        yield "申请写入目录  " + params["grantRoot"]
    paths = [(c["path"], c["kind"]) for c in item.get("changes", [])]
    paths.extend(params.get("fileChanges", {}).items())
    for path, change in paths:
        verb = {"add": "新增", "delete": "删除", "update": "修改"}[change["type"]]
        dest = change.get("move_path") or change.get("movePath")
        yield f"{verb}  {path}" + (f" → {dest}" if dest else "")


def _command(params, item, lines):
    network = params.get("networkApprovalContext")
    if network:
        lines.append(f"访问  {network['protocol']}  {network['host']}")
    command = params.get("command") or item.get("command")
    if command:
        lines.append(shlex.join(command) if isinstance(command, list) else command)
    lines.extend(_permissions(params.get("additionalPermissions") or {}))
    if params.get("kind") == "writeStdin":
        return "允许向终端输入内容吗？"
    return "允许访问网络吗？" if network else "允许执行这条命令吗？"


def _decisions(params, lines, legacy):
    # The server can restrict the menu. Do not add permissions to an explicit
    # list or turn a one-time approval into a persistent rule.
    available = params.get("availableDecisions")
    if available is None:
        available = ["accept", "acceptForSession", "decline"]
    for n, value in enumerate(available):
        if isinstance(value, str):
            if value in _DECISIONS:
                key, label = _DECISIONS[value]
                yield key, label, {"decision": _LEGACY[value] if legacy else value}
        elif "acceptWithExecpolicyAmendment" in value:
            prefix = value["acceptWithExecpolicyAmendment"]["execpolicy_amendment"]
            lines.append(f"始终允许的命令前缀  {shlex.join(prefix)}")
            yield f"rule_{n}", "始终允许此前缀", {"decision": value}
        elif "applyNetworkPolicyAmendment" in value:
            rule = value["applyNetworkPolicyAmendment"]["network_policy_amendment"]
            verb = {"allow": "始终允许", "deny": "始终拒绝"}[rule["action"]]
            lines.append(f"规则 {n+1} · {verb}访问  {rule['host']}")
            yield f"rule_{n}", f"{verb}规则 {n+1}", {"decision": value}


def _mcp(params, lines):
    if params.get("mode") not in ("form", "openai/form", "openaiForm"):
        return
    schema = params["requestedSchema"]
    properties = schema.get("properties", {})
    content = {}
    if properties:
        if len(properties) != 1:
            return
        key, field = next(iter(properties.items()))
        if field.get("type") != "boolean" or key.lower() not in {
            "allow",
            "confirm",
            "approve",
            "accept",
        }:
            return
        lines.extend([field.get("title"), field.get("description")])
        content[key] = True
    if set(schema.get("required", [])) - content.keys():
        return
    yield "accept", "允许一次", {"action": "accept", "content": content, "_meta": None}
    yield "decline", "拒绝", {"action": "decline", "content": None, "_meta": None}


def prepare(
    method: str, params: dict, item: dict | None = None
) -> tuple[dict, dict] | None:
    """Keep raw result objects in the worker. Only send the card to the UI."""
    if not isinstance(params, dict):
        return None
    item = item or {}
    try:
        lines = [params.get("reason")]
        if method in ("item/commandExecution/requestApproval", "execCommandApproval"):
            title = _command(params, item, lines)
            choices = _decisions(params, lines, method == "execCommandApproval")
        elif method in ("item/fileChange/requestApproval", "applyPatchApproval"):
            title = "允许修改文件吗？"
            lines.extend(_changes(params, item))
            choices = _decisions(params, lines, method == "applyPatchApproval")
        elif method == "item/permissions/requestApproval":
            title = "允许 Codex 使用这些权限吗？"
            profile = params["permissions"]
            grants = {
                k: profile[k]
                for k in ("network", "fileSystem")
                if profile.get(k) is not None
            }
            details = list(dict.fromkeys(_permissions(grants)))
            if not details:
                return None
            lines.extend(details)
            choices = [
                ("accept", "本轮允许", {"permissions": grants, "scope": "turn"}),
                (
                    "session",
                    "本次会话允许",
                    {"permissions": grants, "scope": "session"},
                ),
                ("decline", "拒绝", {"permissions": {}, "scope": "turn"}),
            ]
        elif method == "mcpServer/elicitation/request":
            title = "允许 MCP 工具执行此操作吗？"
            lines = [params["serverName"], params["message"]]
            choices = _mcp(params, lines)
        elif method == "item/tool/requestUserInput":
            (question,) = params["questions"]
            if question.get("isSecret") or not question.get("options"):
                return None
            title = question.get("header") or "请选择"
            lines = [question["question"]]
            choices = []
            for n, option in enumerate(question["options"]):
                label = option["label"]
                if option.get("description"):
                    lines.append(label + " · " + option["description"])
                answer = {"answers": {question["id"]: {"answers": [label]}}}
                choices.append((f"option_{n}", label, answer))
        else:
            return None

        buttons, answers = [], {}
        for key, label, answer in choices:
            if key not in answers:
                buttons.append({"id": key, "label": _display(label)})
                answers[key] = answer
        if not buttons:
            return None
        if params.get("cwd"):
            lines.append("工作目录  " + params["cwd"])
        return {
            "title": _display(title),
            "detail": _display("\n".join(filter(None, lines))),
            "choices": buttons,
        }, answers
    except (AttributeError, KeyError, TypeError, ValueError):
        # Unsupported schema. The transport replies with an RPC error.
        return None
