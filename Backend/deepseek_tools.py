"""API function calls over a single Liny working copy and its MCP session."""

from __future__ import annotations

import copy
import json
import os
import re
import stat
import subprocess
import tempfile
import threading
import uuid
from collections.abc import Callable
from contextlib import ExitStack
from pathlib import Path

import mcp_hub
import provider_registry as providers
from frames import _diagnostic, _save_output


def environment() -> dict[str, str]:
    """Only desktop/runtime settings cross into the detached worker and its tools."""
    keep = {
        "HOME",
        "USER",
        "LOGNAME",
        "SHELL",
        "LANG",
        "TMPDIR",
        "TEMP",
        "TMP",
        "__CF_USER_TEXT_ENCODING",
        "XPC_FLAGS",
        "XPC_SERVICE_NAME",
        "SECURITYSESSIONID",
        "DEVELOPER_DIR",
        "SDKROOT",
        "SSL_CERT_FILE",
        "SSL_CERT_DIR",
    }
    env = {k: v for k, v in os.environ.items() if k in keep or k.startswith("LC_")}
    paths = [
        str(Path.home() / ".local/bin"),
        "/opt/homebrew/bin",
        "/usr/local/bin",
        *os.environ.get("PATH", os.defpath).split(os.pathsep),
    ]
    env.update(
        PATH=os.pathsep.join(dict.fromkeys(paths)), PYINSTALLER_RESET_ENVIRONMENT="1"
    )
    return env


def _schema(name, description, parameters):
    return {
        "type": "function",
        "function": {
            "name": name,
            "description": description,
            "parameters": parameters,
        },
    }


def _tool(name, description, required, **optional):
    return _schema(
        name,
        description,
        {
            "type": "object",
            "properties": {key: {"type": "string"} for key in required} | optional,
            "required": required,
            "additionalProperties": False,
        },
    )


_DIR = {"type": "string", "default": "."}
_LINE = {"type": "integer", "minimum": 1}
_TOOLS = {
    "ask": [
        _tool(
            "list_directory", "列出项目副本内指定相对目录的直接子项。", [], path=_DIR
        ),
        _tool(
            "read_file",
            "读项目相对路径的 UTF-8 文件。可指定首尾行号（从 1 开始，含首尾）。",
            ["path"],
            start_line=_LINE,
            end_line=_LINE,
        ),
        _tool(
            "search_files",
            "在项目相对目录下递归查找包含指定字面文本的行，返回路径、行号和内容。",
            ["query"],
            path=_DIR,
        ),
    ],
    "edit": [
        _tool(
            "write_file",
            "在项目副本内按相对路径新建或覆盖一个 UTF-8 文件，自动创建父目录。",
            ["path", "content"],
        ),
        _tool(
            "replace_text",
            "将相对路径文件中唯一一处完整匹配的 old_text 换为 new_text。",
            ["path", "old_text", "new_text"],
        ),
    ],
    "agent": [
        _tool(
            "run_command",
            "在本机的项目副本中运行非交互式 zsh 命令。cwd 是项目相对目录。",
            ["command"],
            cwd=_DIR,
        ),
    ],
}

_OUTPUT_TOOLS = (
    _tool(
        "read_tool_output",
        "从本轮已保存的工具输出中读取原文。按字符或按行指定区间，从 1 开始，含首尾。"
        "长行可用 start_char 和 end_char 分页。",
        ["output_id"],
        start_char=_LINE,
        end_char=_LINE,
        start_line=_LINE,
        end_line=_LINE,
    ),
    _tool(
        "search_tool_output",
        "在本轮完整工具输出中查找字面文本，返回匹配处的字符位置和上下文。"
        "start_char 从 1 开始。",
        ["output_id", "query"],
        start_char=_LINE,
    ),
)
_IMAGE_TOOLS = (
    _tool(
        "list_history_images",
        "列出当前对话的历史图片编号和附近原文。按需查看旧图时使用。start 从 1 开始。",
        [],
        start=_LINE,
    ),
    _tool(
        "load_history_image",
        "调取指定编号的一张历史图片。只在当前问题需要原图时调用。",
        ["image_id"],
    ),
)
_READ_ONLY = {
    "read_file", "list_directory", "search_files",
    "read_tool_output", "search_tool_output", "list_history_images",
}

CONTROL_STATUSES = ("ok", "waiting", "error", "cancelled", "duplicate")
ROLES = ("host", "planner", "worker", "summarizer", "solo")
_READ_ACTIONS = ("get_workspace", "get_context", "get_workflow", "task_status")
ROLE_ACTIONS = {
    "host": ("ask_user", "propose_team", "send_message", *_READ_ACTIONS),
    "planner": ("submit_plan", "ask_user", *_READ_ACTIONS),
    "worker": ("send_message", *_READ_ACTIONS),
    "summarizer": ("ask_user", *_READ_ACTIONS),
    "solo": ("ask_user", *_READ_ACTIONS),
}
_CAPABILITY_FLAGS = {
    "ask_user": ("ask_user", "questions"),
    "propose_team": ("propose_team", "team_proposal"),
    "submit_plan": ("submit_plan", "structured_plan", "planning"),
    "send_message": ("send_message", "crew_mail", "messaging"),
    "get_workspace": ("get_workspace", "context_queries"),
    "get_context": ("get_context", "context_queries"),
    "get_workflow": ("get_workflow", "context_queries"),
    "task_status": ("task_status", "context_queries"),
}
_BINDING_REQUIRED = ("project_id", "session_id", "task_id", "attempt_id")
_BINDING_ALLOWED = (
    "project_id",
    "session_id",
    "task_id",
    "attempt_id",
    "role",
    "member_id",
    "team_id",
    "provider",
)
_CONTROL_CHAR = re.compile(r"[\x00-\x1f\x7f\ud800-\udfff]")

_CONTROL_SPECS = {
    "ask_user": _schema(
        "ask_user",
        "向用户提出一至多个需要决定或补充信息的问题，每题需提供稳定 id，支持可选项或自由输入。",
        {
            "type": "object",
            "properties": {
                "questions": {
                    "type": "array",
                    "minItems": 1,
                    "items": {
                        "type": "object",
                        "properties": {
                            "id": {"type": "string", "minLength": 1},
                            "question": {"type": "string", "minLength": 1},
                            "options": {
                                "type": "array",
                                "items": {"type": "string", "minLength": 1},
                            },
                            "allow_free_text": {"type": "boolean"},
                        },
                        "required": ["id", "question"],
                        "additionalProperties": False,
                    },
                },
            },
            "required": ["questions"],
            "additionalProperties": False,
        },
    ),
    "propose_team": _schema(
        "propose_team",
        "向用户提议多模型协作方案，包含共同目标、主持人职责，以及互斥的成员列表 members 或文档路径 docs。",
        {
            "type": "object",
            "properties": {
                "task": {"type": "string", "minLength": 1},
                "host": {"type": "string"},
                "members": {
                    "type": "array",
                    "minItems": 1,
                    "items": {
                        "type": "object",
                        "properties": {
                            "agent": {"type": "string", "minLength": 1},
                            "assignment": {"type": "string", "minLength": 1},
                            "scopes": {
                                "type": "array",
                                "items": {"type": "string", "minLength": 1},
                            },
                            "after": {
                                "type": "array",
                                "items": {"type": "integer", "minimum": 1},
                            },
                            "read_only": {"type": "boolean"},
                        },
                        "required": ["agent", "assignment"],
                        "additionalProperties": False,
                    },
                },
                "docs": {
                    "type": "array",
                    "minItems": 1,
                    "items": {"type": "string", "minLength": 1},
                },
            },
            "required": ["task"],
            "additionalProperties": False,
        },
    ),
    "submit_plan": _schema(
        "submit_plan",
        "规划回合提交完整的固定席位（fixed）或任务池（pool）执行计划，由引擎校验后派发。",
        {
            "type": "object",
            "properties": {
                "kind": {"type": "string", "enum": ["fixed", "pool"]},
                "host": {"type": "string"},
                "tasks": {
                    "type": "array",
                    "minItems": 1,
                    "items": {
                        "type": "object",
                        "properties": {
                            "id": {"type": "string", "minLength": 1},
                            "assignment": {"type": "string", "minLength": 1},
                            "agent": {"type": "string", "minLength": 1},
                            "scopes": {
                                "type": "array",
                                "items": {"type": "string", "minLength": 1},
                            },
                            "after": {
                                "type": "array",
                                "items": {"type": "string", "minLength": 1},
                            },
                            "read_only": {"type": "boolean"},
                        },
                        "required": ["id", "assignment"],
                        "additionalProperties": False,
                    },
                },
            },
            "required": ["kind", "tasks"],
            "additionalProperties": False,
        },
    ),
    "send_message": _schema(
        "send_message",
        "向当前团队中的另一位成员发送协作资料或补充要求，发送者身份由引擎绑定。",
        {
            "type": "object",
            "properties": {
                "to": {"type": "string", "minLength": 1},
                "text": {"type": "string", "minLength": 1},
            },
            "required": ["to", "text"],
            "additionalProperties": False,
        },
    ),
    "get_workspace": _schema(
        "get_workspace",
        "按需查询当前项目工作区信息，如分支、文件摘要或指定相对路径状态。",
        {
            "type": "object",
            "properties": {
                "include": {
                    "type": "array",
                    "items": {"type": "string", "minLength": 1},
                },
                "path": {"type": "string", "minLength": 1},
            },
            "additionalProperties": False,
        },
    ),
    "get_context": _schema(
        "get_context",
        "按需查询带来源的项目记忆、引用、目标或交接上下文片段。要查此前对话的原话，"
        "传 kinds=[\"history\"]，topic 填关键词或「第 5 轮」，不填则列出用户说过的话。",
        {
            "type": "object",
            "properties": {
                "topic": {"type": "string", "minLength": 1},
                "kinds": {
                    "type": "array",
                    "items": {"type": "string", "minLength": 1},
                },
                "limit": {"type": "integer", "minimum": 1},
            },
            "additionalProperties": False,
        },
    ),
    "get_workflow": _schema(
        "get_workflow",
        "按需查询当前适用工作流的规范、文档模板、验收或交接要求。",
        {
            "type": "object",
            "properties": {
                "name": {"type": "string", "minLength": 1},
                "topic": {"type": "string", "minLength": 1},
            },
            "additionalProperties": False,
        },
    ),
    "task_status": _schema(
        "task_status",
        "按需查询当前团队、成员或任务池的执行状态与汇总进度。",
        {
            "type": "object",
            "properties": {
                "member_id": {"type": "string", "minLength": 1},
                "item_id": {"type": "string", "minLength": 1},
                "include_results": {"type": "boolean"},
            },
            "additionalProperties": False,
        },
    ),
}
CONTROL_ACTIONS = tuple(_CONTROL_SPECS)


def _check_text(value, label, *, allow_empty=False, single_line=False):
    if not isinstance(value, str) or "\0" in value:
        raise _Error(f"{label}应为有效文本。")
    if single_line and _CONTROL_CHAR.search(value):
        raise _Error(f"{label}不能包含换行或控制字符。")
    if not allow_empty and not value.strip():
        raise _Error(f"{label}不能为空。")
    return value


def _check_relpath(value, label):
    _check_text(value, label, single_line=True)
    raw = value.strip()
    path = Path(raw)
    if (
        raw.startswith(("/", "~"))
        or path.is_absolute()
        or ".." in path.parts
    ):
        raise _Error(f"{label}必须是项目内的相对路径。")
    return raw


def _validate_schema(value, schema, label="参数"):
    expected = schema.get("type")
    if expected == "object":
        if not isinstance(value, dict):
            raise _Error(f"{label}应为对象。")
        props = schema.get("properties", {})
        required = schema.get("required", [])
        missing = [k for k in required if k not in value]
        if missing:
            raise _Error(f"{label}缺少必填字段：{', '.join(missing)}。")
        if schema.get("additionalProperties") is False:
            extra = [k for k in value if k not in props]
            if extra:
                raise _Error(f"{label}包含不支持的字段：{', '.join(extra)}。")
        for key, item in value.items():
            if key in props:
                _validate_schema(item, props[key], f"{label}.{key}")
    elif expected == "array":
        if not isinstance(value, list):
            raise _Error(f"{label}应为数组。")
        if "minItems" in schema and len(value) < schema["minItems"]:
            raise _Error(f"{label}至少需要 {schema['minItems']} 项。")
        item_schema = schema.get("items")
        if item_schema:
            for index, item in enumerate(value):
                _validate_schema(item, item_schema, f"{label}[{index}]")
    elif expected == "string":
        allow_empty = schema.get("minLength", 0) == 0
        _check_text(value, label, allow_empty=allow_empty)
        if "enum" in schema and value not in schema["enum"]:
            raise _Error(f"{label}只能为 {', '.join(schema['enum'])}。")
    elif expected == "integer":
        if not isinstance(value, int) or isinstance(value, bool):
            raise _Error(f"{label}应为整数。")
        if "minimum" in schema and value < schema["minimum"]:
            raise _Error(f"{label}不能小于 {schema['minimum']}。")
    elif expected == "boolean":
        if not isinstance(value, bool):
            raise _Error(f"{label}应为布尔值。")


def _validate_control_args(action: str, args: dict, mode: str) -> None:
    if not isinstance(args, dict):
        raise _Error("请提供对象形式的业务参数。")
    _validate_schema(args, _CONTROL_SPECS[action]["function"]["parameters"], action)
    if action == "ask_user":
        seen = set()
        for index, item in enumerate(args["questions"]):
            qid = _check_text(item["id"], f"questions[{index}].id", single_line=True).strip()
            if qid in seen:
                raise _Error(f"问题编号 {qid} 重复。")
            seen.add(qid)
            options = item.get("options")
            if options is not None:
                seen_opts = set()
                for opt_i, opt in enumerate(options):
                    text = _check_text(opt, f"questions[{index}].options[{opt_i}]").strip()
                    if text in seen_opts:
                        raise _Error(f"问题 {qid} 存在重复选项。")
                    seen_opts.add(text)
            if item.get("allow_free_text") is False and not options:
                raise _Error(f"问题 {qid} 禁用自由输入时必须提供至少一个选项。")
    elif action == "propose_team":
        has_members = "members" in args
        has_docs = "docs" in args
        if has_members == has_docs:
            raise _Error("propose_team 必须且只能提供 members 或 docs 之一。")
        if has_docs:
            if mode == "ask":
                raise _Error("问答模式不支持文档提案，请仅提议成员分工。")
            for index, doc in enumerate(args["docs"]):
                _check_relpath(doc, f"docs[{index}]")
        else:
            for index, member in enumerate(args["members"]):
                _check_text(member["agent"], f"members[{index}].agent", single_line=True)
                for s_i, scope in enumerate(member.get("scopes", [])):
                    _check_relpath(scope, f"members[{index}].scopes[{s_i}]")
    elif action == "submit_plan":
        kind = args["kind"]
        if kind == "pool" and mode == "ask":
            raise _Error("问答模式不支持任务池计划。")
        seen_ids = set()
        for index, task in enumerate(args["tasks"]):
            tid = _check_text(task["id"], f"tasks[{index}].id", single_line=True).strip()
            if tid in seen_ids:
                raise _Error(f"任务编号 {tid} 重复。")
            seen_ids.add(tid)
            if kind == "fixed" and not task.get("agent", "").strip():
                raise _Error(f"固定席位计划的任务 {tid} 必须指定 agent。")
            if "agent" in task:
                _check_text(task["agent"], f"tasks[{index}].agent", single_line=True)
            for s_i, scope in enumerate(task.get("scopes", [])):
                _check_relpath(scope, f"tasks[{index}].scopes[{s_i}]")
            for a_i, dep in enumerate(task.get("after", [])):
                _check_text(dep, f"tasks[{index}].after[{a_i}]", single_line=True)
    elif action == "send_message":
        _check_text(args["to"], "to", single_line=True)
    elif action == "get_workspace":
        if "path" in args:
            _check_relpath(args["path"], "path")
        for index, item in enumerate(args.get("include", [])):
            _check_text(item, f"include[{index}]", single_line=True)
    elif action == "get_context":
        for index, kind in enumerate(args.get("kinds", [])):
            _check_text(kind, f"kinds[{index}]", single_line=True)
    elif action == "get_workflow":
        if "name" in args:
            _check_text(args["name"], "name", single_line=True)
    elif action == "task_status":
        for field in ("member_id", "item_id"):
            if field in args:
                _check_text(args[field], field, single_line=True)


def _action_set(value, label):
    if value is None:
        return None
    if not isinstance(value, (list, tuple, set, frozenset)) or not all(
        isinstance(item, str) for item in value
    ):
        raise ValueError(f"capabilities.{label} 应为动作名称列表。")
    return set(value)


def _normalize_capabilities(capabilities, has_control: bool) -> dict:
    if capabilities is None:
        return {
            "tools": True,
            "internal_tools": has_control,
            "mcp": None,
            "allowed_actions": None,
            "disabled_actions": set(),
            "flags": {},
        }
    if not isinstance(capabilities, dict):
        raise ValueError("capabilities 应为字典。")
    tools = capabilities.get("tools", True)
    if not isinstance(tools, bool):
        raise ValueError("capabilities.tools 应为布尔值。")
    internal = capabilities.get("internal_tools", has_control)
    if not isinstance(internal, bool):
        raise ValueError("capabilities.internal_tools 应为布尔值。")
    mcp = capabilities.get("mcp")
    if mcp is not None and not isinstance(mcp, bool):
        raise ValueError("capabilities.mcp 应为布尔值。")
    allowed = _action_set(
        capabilities.get("actions", capabilities.get("allowed_actions")), "actions"
    )
    disabled = _action_set(capabilities.get("disabled_actions"), "disabled_actions") or set()
    flags = {}
    for action, keys in _CAPABILITY_FLAGS.items():
        for key in keys:
            if key in capabilities:
                if not isinstance(capabilities[key], bool):
                    raise ValueError(f"capabilities.{key} 应为布尔值。")
                if not capabilities[key]:
                    flags[action] = False
    return {
        "tools": tools,
        "internal_tools": tools and internal,
        "mcp": mcp,
        "allowed_actions": allowed,
        "disabled_actions": disabled,
        "flags": flags,
    }


def _normalize_binding(binding, role: str | None) -> tuple[str, dict]:
    if binding is not None and not isinstance(binding, dict):
        raise ValueError("binding 应为字典。")
    raw_role = binding.get("role") if binding else None
    if raw_role is not None and raw_role not in ROLES:
        raise ValueError("不支持的调度角色。")
    if role is not None and role not in ROLES:
        raise ValueError("不支持的调度角色。")
    if role is not None and raw_role is not None and role != raw_role:
        raise ValueError("工具角色与绑定身份不一致。")
    resolved_role = role or raw_role or "host"
    clean = {}
    if binding:
        for key in _BINDING_ALLOWED:
            if key not in binding or binding[key] is None:
                continue
            value = binding[key]
            if (
                not isinstance(value, str)
                or not value.strip()
                or _CONTROL_CHAR.search(value)
            ):
                raise ValueError(f"绑定身份字段 {key} 无效。")
            clean[key] = value
    clean["role"] = resolved_role
    return resolved_role, clean


def exposed_control_actions(
    role: str = "host",
    mode: str = "edit",
    capabilities: dict | None = None,
    *,
    has_control: bool = True,
) -> tuple[str, ...]:
    """Return the internal orchestration actions visible for this role, mode and capabilities."""
    if mode not in _TOOLS:
        raise ValueError("请选择问答、编辑或开发模式。")
    if role not in ROLES:
        raise ValueError("不支持的调度角色。")
    caps = _normalize_capabilities(capabilities, has_control)
    if not caps["tools"] or not caps["internal_tools"]:
        return ()
    allowed = caps["allowed_actions"]
    disabled = caps["disabled_actions"]
    flags = caps["flags"]
    actions = []
    for action in ROLE_ACTIONS[role]:
        if allowed is not None and action not in allowed:
            continue
        if action in disabled or flags.get(action) is False:
            continue
        actions.append(action)
    return tuple(actions)


def control_schemas(
    role: str = "host",
    mode: str = "edit",
    capabilities: dict | None = None,
    *,
    has_control: bool = True,
) -> list[dict]:
    """Build OpenAI-style function declarations for the exposed internal orchestration actions."""
    specs = []
    for name in exposed_control_actions(
        role, mode, capabilities, has_control=has_control
    ):
        spec = copy.deepcopy(_CONTROL_SPECS[name])
        if mode == "ask" and not (capabilities or {}).get("pool_planner"):
            props = spec["function"]["parameters"]["properties"]
            if name == "propose_team":
                props.pop("docs", None)
                spec["function"]["description"] = (
                    "向用户提议只读多模型协作方案，包含共同目标、主持人职责和成员列表 members。"
                )
            elif name == "submit_plan":
                props["kind"]["enum"] = ["fixed"]
                spec["function"]["description"] = (
                    "规划回合提交固定席位（fixed）只读执行计划，由引擎校验后派发。"
                )
        specs.append(spec)
    return specs


def _receipt(status: str, call_id: str, result=None, error=None) -> dict:
    return {
        "status": status,
        "call_id": call_id,
        "result": copy.deepcopy(result),
        "error": copy.deepcopy(error),
    }


def format_receipt(receipt: dict) -> str:
    return json.dumps(
        receipt, ensure_ascii=False, separators=(",", ":"), allow_nan=False
    )


def _fingerprint(action: str, args) -> str:
    try:
        encoded = json.dumps(
            args, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False
        )
    except (TypeError, ValueError):
        encoded = repr(args)
    return f"{action}:{encoded}"


def _json_safe(value):
    return json.loads(json.dumps(value, ensure_ascii=False, allow_nan=False))


def _sanitize_error(value):
    if isinstance(value, str):
        return _diagnostic(value)
    if isinstance(value, dict):
        return {k: _sanitize_error(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_sanitize_error(v) for v in value]
    return value


def excerpt(text, limit, key=None, size=None, *, display=False):
    if len(text) <= limit:
        return text
    size = size or len(text)
    if not key:
        note = "完整输出未能保存，请检查本机存储空间。"
    elif display:
        note = "可展开查看完整输出。"
    else:
        note = f"可用 read_tool_output 或 search_tool_output 回读，output_id={key}。"
    marker = f"\n…（共 {size} 字符，已省略中间部分。{note}）…\n"
    room = limit - len(marker)
    return text[:room // 2] + marker + text[-(room - room // 2):]


class _Error(Exception):
    pass


class Tools:
    def __init__(
        self, workspace: Path, stage: Path, mode: str, cancelled: Callable[[], bool],
        *, budget=65536, history=None, provider="deepseek",
        role: str | None = None, capabilities: dict | None = None,
        binding: dict | None = None, control=None,
    ):
        if mode not in _TOOLS:
            raise ValueError("请选择问答、编辑或开发模式。")
        self.root = workspace.resolve(strict=True)
        self.stage = stage
        self.mode = mode
        self.pool_planner = bool((capabilities or {}).get("pool_planner"))
        self.history = history
        self.outputs = {}
        self.inline = max(1024, min(16384, budget // 6))
        self.total = max(self.inline, budget // 3)
        self.cancelled = cancelled
        self.control = control
        self.role, self.binding = _normalize_binding(binding, role)
        self.capabilities = _normalize_capabilities(capabilities, control is not None)
        self.tools_enabled = self.capabilities["tools"]
        self._orchestration_active = (
            control is not None or capabilities is not None or binding is not None or role is not None
        )
        self.local = {}
        self.control_tools = {}
        self.schemas = []
        if self.tools_enabled:
            # Each mode includes the tools of the preceding ones.
            for level in ("ask", "edit", "agent"):
                for spec in _TOOLS[level]:
                    self.local[spec["function"]["name"]] = spec
                if level == mode:
                    break
            self.schemas = list(self.local.values())
            for spec in control_schemas(
                self.role, mode, capabilities, has_control=control is not None
            ):
                name = spec["function"]["name"]
                self.control_tools[name] = spec
                self.schemas.append(spec)
            if history and history.images:
                self._enable(_IMAGE_TOOLS)
        allow_mcp = (
            self.tools_enabled
            and (
                providers.supports_mcp(provider, mode)
                if self.capabilities["mcp"] is None
                else (self.capabilities["mcp"] and mode == "agent")
            )
        )
        self.servers = (
            mcp_hub.services(stage.parent.parent, provider) if allow_mcp else []
        )
        self.stack = ExitStack()
        self.remote = set()
        self.receipts: dict[str, dict] = {}
        self.waiting_calls: list[str] = []
        self._control_cache: dict[str, tuple[str, dict]] = {}
        self._in_flight: dict[str, tuple[str, threading.Event]] = {}
        self._control_lock = threading.Lock()

    def _enable(self, specs):
        if not self.tools_enabled:
            return
        for spec in specs:
            name = spec["function"]["name"]
            if name not in self.local:
                self.local[name] = spec
                self.schemas.append(spec)

    def parallel(self, name):
        return (
            self.tools_enabled
            and name in _READ_ONLY
            and name in self.local
            and name not in self.remote
            and name not in _CONTROL_SPECS
        )

    def is_control(self, name: str) -> bool:
        return isinstance(name, str) and name in _CONTROL_SPECS

    def __enter__(self):
        if self.tools_enabled and self.servers and not self.cancelled():
            try:
                self.hub = self.stack.enter_context(mcp_hub.Session(self.servers))
                for item in self._rpc("tools/list", {}).get("tools", []):
                    schema = item.get("inputSchema")
                    if not isinstance(schema, dict) or schema.get("type") != "object":
                        continue
                    name = item["name"]
                    if (
                        name in self.local
                        or name in _CONTROL_SPECS
                        or any(
                            name == spec["function"]["name"]
                            for spec in _OUTPUT_TOOLS + _IMAGE_TOOLS
                        )
                    ):
                        continue
                    description = item.get("description")
                    if not isinstance(description, str) or not description:
                        description = name
                    self.schemas.append(_schema(name, description, schema))
                    self.remote.add(name)
            except (OSError, _Error):
                # A missing optional MCP service must not disable project tools.
                self.stack.close()
        return self

    def __exit__(self, *exc):
        self.stack.close()

    def _check(self):
        if self.cancelled():
            raise _Error("本轮已停止。")

    def _rpc(self, method, params):
        # Some MCP tools wait indefinitely. Cancellation closes the session on exit.
        reply = {}

        def request():
            try:
                reply.update(
                    self.hub.respond({"id": 1, "method": method, "params": params})
                )
            except (OSError, mcp_hub.ToolError, KeyError, TypeError, ValueError):
                pass

        thread = threading.Thread(target=request, daemon=True)
        thread.start()
        while thread.is_alive():
            thread.join(0.08)
            self._check()
        if "result" not in reply:
            raise _Error("MCP 工具未返回结果。")
        return reply["result"]

    def _mcp(self, name, args):
        # Chat tool replies carry text. LinyVision can omit the image and
        # still supply OCR text plus screen coordinates.
        if name == "desktop_read_screen":
            args = {"image": False, **args}
        result = self._rpc("tools/call", {"name": name, "arguments": args})
        parts = [
            piece["text"]
            for piece in result.get("content", [])
            if isinstance(piece, dict) and isinstance(piece.get("text"), str)
        ]
        if not parts and "structuredContent" in result:
            parts.append(json.dumps(result["structuredContent"], ensure_ascii=False))
        if result.get("isError"):
            raise _Error("\n".join(parts) or "MCP 工具调用失败。")
        return "\n".join(parts) or "MCP 工具已执行，未返回文本。"

    def _control_handler(self):
        if self.control is None:
            return None
        if callable(self.control):
            return self.control
        handle = getattr(self.control, "handle", None)
        return handle if callable(handle) else None

    def _cancel_control(self, call_id: str) -> None:
        cancel = getattr(self.control, "cancel", None)
        if callable(cancel):
            try:
                cancel(call_id)
            except Exception:
                pass

    def _normalize_receipt(self, raw, call_id: str) -> dict:
        if not isinstance(raw, dict):
            return _receipt("error", call_id, None, "内部控制入口返回了无效回执。")
        status = raw.get("status")
        if status not in CONTROL_STATUSES:
            return _receipt("error", call_id, None, "内部控制入口返回了未知回执状态。")
        returned_id = raw.get("call_id")
        if returned_id is not None and returned_id != call_id:
            return _receipt("error", call_id, None, "控制回执的 call_id 与本次调用不匹配。")
        try:
            result = _json_safe(raw.get("result"))
            error = _json_safe(raw.get("error"))
        except (TypeError, ValueError):
            return _receipt("error", call_id, None, "内部控制回执包含无法序列化的数据。")
        if status == "error" and not error:
            error = "内部控制调用失败。"
        if status == "cancelled" and not error:
            error = "本轮已停止。"
        if error is not None:
            error = _sanitize_error(error)
        return _receipt(status, call_id, result, error)

    def _dispatch_control(self, action: str, args: dict, call_binding: dict) -> dict:
        call_id = call_binding["call_id"]
        handler = self._control_handler()
        if handler is None:
            return _receipt("error", call_id, None, "内部控制入口未连接。")
        box: dict = {}

        def invoke():
            try:
                box["reply"] = handler(
                    action, copy.deepcopy(args), dict(call_binding)
                )
            except Exception as exc:
                box["exc"] = exc

        thread = threading.Thread(target=invoke, daemon=True)
        thread.start()
        while thread.is_alive():
            thread.join(0.05)
            if self.cancelled():
                self._cancel_control(call_id)
                return _receipt("cancelled", call_id, None, "本轮已停止。")
        if self.cancelled():
            self._cancel_control(call_id)
            return _receipt("cancelled", call_id, None, "本轮已停止。")
        if "exc" in box:
            message = _diagnostic(str(box["exc"]) or "内部控制调用失败。")
            return _receipt("error", call_id, None, message)
        return self._normalize_receipt(box.get("reply"), call_id)

    def call_control(
        self, name: str, args: dict, *, call_id: str | None = None
    ) -> dict:
        """Execute one orchestration action through the bound control entry."""
        if call_id is None:
            cid = "ctrl-" + uuid.uuid4().hex
        elif (
            not isinstance(call_id, str)
            or not call_id.strip()
            or _CONTROL_CHAR.search(call_id)
        ):
            return _receipt("error", "", None, "无效的 call_id。")
        else:
            cid = call_id

        def finish(receipt: dict, *, overwrite: bool = True) -> dict:
            with self._control_lock:
                if overwrite or cid not in self.receipts:
                    self.receipts[cid] = copy.deepcopy(receipt)
                if receipt["status"] == "waiting" and cid not in self.waiting_calls:
                    self.waiting_calls.append(cid)
            return copy.deepcopy(receipt)

        if self.cancelled():
            return finish(_receipt("cancelled", cid, None, "本轮已停止。"), overwrite=False)
        if not isinstance(name, str) or name not in _CONTROL_SPECS:
            return finish(_receipt("error", cid, None, "不支持的内部调度动作。"))
        if not self.tools_enabled:
            return finish(_receipt("error", cid, None, "当前配置未启用工具。"))
        if not self.capabilities["internal_tools"]:
            return finish(_receipt("error", cid, None, "当前配置未启用内部调度工具。"))
        if name not in ROLE_ACTIONS[self.role]:
            return finish(
                _receipt("error", cid, None, f"当前角色 {self.role} 不允许调用 {name}。")
            )
        if name not in self.control_tools:
            return finish(_receipt("error", cid, None, f"当前能力配置未开放 {name}。"))

        fp = _fingerprint(name, args)
        validated = False
        done = threading.Event()
        while True:
            wait_event = None
            early = None
            with self._control_lock:
                cached = self._control_cache.get(cid)
                if cached is not None:
                    cached_fp, cached_receipt = cached
                    if cached_fp != fp:
                        early = _receipt(
                            "error",
                            cid,
                            None,
                            "同一 call_id 不能用于不同的动作或参数。",
                        )
                    else:
                        early = _receipt(
                            "duplicate",
                            cid,
                            cached_receipt["result"],
                            cached_receipt["error"],
                        )
                else:
                    flight = self._in_flight.get(cid)
                    if flight is not None:
                        flight_fp, wait_event = flight
                        if flight_fp != fp:
                            early = _receipt(
                                "error",
                                cid,
                                None,
                                "同一 call_id 不能用于不同的动作或参数。",
                            )
                    elif validated:
                        self._in_flight[cid] = (fp, done)
                        break
            if early is not None:
                return finish(early, overwrite=False)
            if wait_event is not None:
                while not wait_event.wait(0.05):
                    if self.cancelled():
                        return finish(
                            _receipt("cancelled", cid, None, "本轮已停止。"),
                            overwrite=False,
                        )
                continue
            try:
                _validate_control_args(name, args, "edit" if name == "submit_plan" and self.pool_planner else self.mode)
            except _Error as exc:
                return finish(_receipt("error", cid, None, str(exc)))
            missing_identity = [
                k for k in _BINDING_REQUIRED if not self.binding.get(k)
            ]
            if missing_identity:
                return finish(
                    _receipt(
                        "error",
                        cid,
                        None,
                        f"缺少引擎绑定的调用身份：{', '.join(missing_identity)}。",
                    )
                )
            validated = True

        call_binding = {**self.binding, "role": self.role, "call_id": cid}
        try:
            receipt = self._dispatch_control(name, args, call_binding)
            with self._control_lock:
                self._control_cache[cid] = (fp, copy.deepcopy(receipt))
            return finish(receipt)
        finally:
            with self._control_lock:
                self._in_flight.pop(cid, None)
            done.set()

    def execute_tool_call(self, call: dict) -> tuple[dict, dict | None]:
        """Execute a protocol tool call and return the paired tool message and receipt."""
        if not isinstance(call, dict):
            raise ValueError("无效的工具调用对象。")
        call_id = call.get("id")
        fn = call.get("function") or {}
        name = fn.get("name")
        raw_args = fn.get("arguments")
        if isinstance(raw_args, dict):
            args = raw_args
        elif isinstance(raw_args, str):
            try:
                args = json.loads(raw_args or "{}")
            except ValueError:
                args = None
        else:
            args = None
        if isinstance(name, str) and name in _CONTROL_SPECS and (
            self._orchestration_active or call_id is not None
        ):
            receipt = self.call_control(name, args, call_id=call_id)
            content = format_receipt(receipt)
            return (
                {"role": "tool", "tool_call_id": call_id, "content": content},
                receipt,
            )
        content = self.call(name, args, call_id=call_id)
        return {"role": "tool", "tool_call_id": call_id, "content": content}, None

    def call(self, name: str, args: dict, *, call_id: str | None = None) -> str:
        if isinstance(name, str) and name in _CONTROL_SPECS and (
            self._orchestration_active or call_id is not None
        ):
            return format_receipt(self.call_control(name, args, call_id=call_id))
        try:
            self._check()
            if not self.tools_enabled:
                raise _Error("当前配置未启用工具。")
            if not isinstance(name, str) or not isinstance(args, dict):
                raise _Error("请提供工具名和对象参数。")
            if name in self.remote:
                return self._mcp(name, args)
            if name not in self.local:
                raise _Error("当前模式没有该工具。")
            params = self.local[name]["function"]["parameters"]
            if (
                set(params["required"]) - args.keys()
                or args.keys() - params["properties"].keys()
            ):
                raise _Error("工具参数不完整或存在多余字段。")
            for key, value in args.items():
                if params["properties"][key]["type"] == "integer":
                    if (
                        not isinstance(value, int)
                        or isinstance(value, bool)
                        or value < 1
                    ):
                        raise _Error("行号和位置应为正整数。")
                elif not isinstance(value, str) or "\0" in value:
                    raise _Error("请提供有效的文本参数。")
            return getattr(self, "_" + name)(**args)
        except _Error as exc:
            return "错误：" + str(exc)
        except UnicodeError:
            return "错误：需要 UTF-8 文本。"
        except (OSError, RuntimeError, ValueError, TypeError):
            return "错误：操作失败，请核对路径、权限和工具参数。"

    def _path(self, path):
        if not path or Path(path).is_absolute():
            raise _Error("请使用项目相对路径。")
        target = (self.root / path).resolve()
        if not target.is_relative_to(self.root):
            raise _Error("路径超出项目副本。")
        return target

    def preview(self, text, limit=None, key=None):
        """Main thread only. Remember only outputs actually produced by this job."""
        limit = self.inline if limit is None else limit
        if len(text) <= limit:
            return text, key
        if key is None:
            key = _save_output(self.stage, text)
            if key:
                self.outputs[key] = len(text)
                self._enable(_OUTPUT_TOOLS)
        return excerpt(text, limit, key, self.outputs.get(key)), key

    def _open_output(self, key):
        if key not in self.outputs:
            raise _Error("找不到本轮的工具输出，请核对 output_id。")
        directory = self.stage / "ToolOutput"
        path = directory / (key + ".txt")
        if directory.is_symlink() or path.is_symlink() or not path.is_file():
            raise _Error("完整工具输出已不可用。")
        return path.open(encoding="utf-8", newline="")

    def _read_tool_output(
        self, output_id, start_char=None, end_char=None, start_line=None, end_line=None
    ):
        by_line = start_line is not None or end_line is not None
        if by_line and (start_char is not None or end_char is not None):
            raise _Error("请只选择字符区间或行号区间。")
        if end_char is not None and end_char < (start_char or 1):
            raise _Error("结束位置不能早于起始位置。")
        if end_line is not None and end_line < (start_line or 1):
            raise _Error("结束行不能早于起始行。")
        with self._open_output(output_id) as source:
            pos, stop = 0, self.outputs[output_id]
            if by_line:
                for _ in range((start_line or 1) - 1):
                    self._check()
                    line = source.readline()
                    if not line:
                        break
                    pos += len(line)
            else:
                skip = min((start_char or 1) - 1, stop)
                while pos < skip:
                    self._check()
                    text = source.read(min(65536, skip - pos))
                    if not text:
                        break
                    pos += len(text)
                if end_char is not None:
                    stop = min(stop, end_char)
            room = min(self.inline - 128, max(0, stop - pos))
            if by_line and end_line is not None:
                lines = []
                for _ in range(end_line - (start_line or 1) + 1):
                    self._check()
                    line = source.readline(room + 1)
                    if not line:
                        break
                    lines.append(line[:room])
                    room -= len(line)
                    if room < 0:
                        break
                else:
                    stop = pos + sum(map(len, lines))
                text = "".join(lines)
            else:
                text = source.read(room)
        if not text:
            return "所选范围没有内容。"
        if pos + len(text) < stop:
            text += f"\n…（后续原文从 start_char={pos + len(text) + 1} 继续读取。）"
        return text

    def _search_tool_output(self, output_id, query, start_char=1):
        if not query:
            raise _Error("请提供要查找的文本。")
        rows, room = [], self.inline - 128
        with self._open_output(output_id) as source:
            # Preserve enough overlap to match Unicode text across chunks,
            # without bringing the full log back into memory for each search.
            offset, scan, buf = 0, start_char - 1, ""
            while True:
                self._check()
                chunk = source.read(65536)
                buf += chunk
                boundary = len(buf) - len(query) - 80 if chunk else len(buf)
                while scan - offset < boundary:
                    match = buf.find(query, scan - offset)
                    if match < 0 or match >= boundary:
                        break
                    position = offset + match + 1
                    snippet = buf[max(0, match - 80):match + min(len(query), 160) + 80]
                    row = f"第 {position} 个字符 ｜{snippet}"
                    if len(row) >= room:
                        rows.append(f"还有更多匹配，请从 start_char={position} 继续。")
                        return "\n".join(rows)
                    rows.append(row)
                    room -= len(row) + 1
                    scan = position
                if not chunk:
                    break
                scan = max(scan, offset + boundary)
                trim = min(len(buf), max(0, scan - offset - 80))
                offset += trim
                buf = buf[trim:]
        return "\n".join(rows) or "未找到匹配的文本。"

    def _list_history_images(self, start=1):
        return self.history.list_images(start, self.inline)

    def _load_history_image(self, image_id):
        return self.history.load(image_id)

    def _list_directory(self, path="."):
        directory = self._path(path)
        return (
            "\n".join(
                p.name + ("@" if p.is_symlink() else "/" if p.is_dir() else "")
                for p in sorted(directory.iterdir())
            )
            or "空目录。"
        )

    def _read_file(self, path, start_line=1, end_line=None):
        target = self._path(path)
        if not target.is_file():
            raise _Error("找不到该文件。")
        if end_line is not None and end_line < start_line:
            raise _Error("结束行不能早于起始行。")
        lines = []
        with target.open(encoding="utf-8", newline="") as source:
            for i, line in enumerate(source, 1):
                if not i % 256:
                    self._check()
                if i >= start_line:
                    if "\0" in line:
                        raise _Error("无法读取二进制文件。")
                    lines.append(line)
                if i == end_line:
                    break
        return "".join(lines) or "所选范围没有内容。"

    def _search_files(self, query, path="."):
        start = self._path(path)
        if not query or not start.is_dir():
            raise _Error("请提供要查找的文本和项目相对目录。")
        hits = []
        for directory, folders, files in os.walk(start):
            folders.sort()
            for name in sorted(files):
                self._check()
                file = Path(directory) / name
                if file.is_symlink() or not file.is_file():
                    continue
                try:
                    with file.open(encoding="utf-8") as source:
                        for i, line in enumerate(source, 1):
                            if not i % 256:
                                self._check()
                            if "\0" in line:
                                break
                            if query in line:
                                hits.append(
                                    f"{file.relative_to(self.root)}:{i}:{line.rstrip()}"
                                )
                except (OSError, UnicodeError):
                    continue
        return "\n".join(hits) or "未找到匹配的文本。"

    def _write_file(self, path, content):
        target = self._path(path)
        target.parent.mkdir(parents=True, exist_ok=True)
        mode = stat.S_IMODE(target.stat().st_mode) if target.is_file() else 0o644
        with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as tmp:
            pending = Path(tmp.name)
            try:
                tmp.write(content.encode("utf-8"))
                tmp.flush()
                os.fchmod(tmp.fileno(), mode)
                self._check()
                pending.replace(target)
            finally:
                pending.unlink(missing_ok=True)
        return f"已写入 {path}。"

    def _replace_text(self, path, old_text, new_text):
        target = self._path(path)
        if not target.is_file() or not old_text:
            raise _Error("请提供已有文件和非空原文。")
        content = target.read_bytes().decode("utf-8")
        if (
            "\0" in content
            or old_text not in content
            or content.find(old_text) != content.rfind(old_text)
        ):
            raise _Error("原文未唯一匹配，请读取文本文件并补充上下文。")
        return self._write_file(path, content.replace(old_text, new_text, 1))

    def _run_command(self, command, cwd="."):
        from provider_cli import _stop

        directory = self._path(cwd)
        if not directory.is_dir() or not command.strip():
            raise _Error("请提供命令和有效的项目相对目录。")
        # Keep output on disk while running so a silent child or full pipe
        # cannot block cancellation. _stop handles the entire process group.
        with tempfile.TemporaryFile() as output:
            proc = subprocess.Popen(
                ["/bin/zsh", "-f", "-c", command],
                cwd=directory,
                env={**environment(), "PWD": str(directory), "NO_COLOR": "1"},
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
            try:
                while True:
                    self._check()
                    try:
                        code = proc.wait(timeout=0.08)
                        break
                    except subprocess.TimeoutExpired:
                        continue
            finally:
                _stop(proc)
            output.seek(0)
            text = output.read().decode("utf-8", "replace")
            return ("错误：" if code else "") + f"退出码 {code}\n{text}"
