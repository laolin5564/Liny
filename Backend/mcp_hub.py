"""A task-scoped, stdio MCP toolbox shared by Liny's local CLIs and the mini.

Only the client pipe and a private per-turn Unix socket are exposed. Servers run
on the desktop, including for Claude, and share state across tool calls.

The internal scheduling tools (ask_user, propose_team, submit_plan, send_message,
get_workspace, get_context, get_workflow, task_status) are registered by the hub
itself, independent of desktop, browser and external services. They are trimmed
by role, mode, turn and provider capability, and every call is forwarded to the
engine-bound control entry with identity supplied by the engine, never by the
model.
"""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import queue
import re
import shlex
import signal
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

VERSION = "2025-06-18"
INFO = {"name": "liny", "version": "2.0.0"}
VISION = (
    Path(sys.executable).with_name("LinyVision")
    if getattr(sys, "frozen", False)
    else None
)
READ_SCREEN = {
    "name": "read_screen",
    "description": "Capture a Mac window or display. Returns the image and local OCR for Chinese and English, with global center coords for desktop_click. Use app or windowID to target a window. Defaults to the main screen.",
    "inputSchema": {
        "type": "object",
        "properties": {
            "app": {
                "type": "string",
                "description": "App name, bundle ID, PID:1234 or frontmost.",
            },
            "windowID": {
                "type": "integer",
                "description": "A visible window ID from desktop_list.",
            },
            "display": {
                "type": "integer",
                "description": "Zero-based display index, 0 is the primary display.",
            },
            "image": {
                "type": "boolean",
                "description": "Set false to return OCR text only.",
                "default": True,
            },
        },
        "additionalProperties": False,
    },
}


# 内部调度工具独立于桌面、浏览器和外部 MCP 服务注册。模型只提供业务参数，
# 调用身份（project/session/task/attempt/call/role）始终由引擎绑定。
INTERNAL = ("@liny", "internal")


def _reserved(name):
    return (INTERNAL, name)


INTERNAL_ACTIONS = (
    "ask_user",
    "propose_team",
    "submit_plan",
    "send_message",
    "get_workspace",
    "get_context",
    "get_workflow",
    "task_status",
)

# 模型不得自报身份或团队归属；命中即拒绝。
IDENTITY_KEYS = frozenset(
    {
        "project_id",
        "session_id",
        "task_id",
        "attempt_id",
        "call_id",
        "role",
        "team",
        "team_id",
        "sender",
        "member",
        "actor",
        "from",
        "binding",
    }
)

_QUERY_SCHEMA = {
    "type": "object",
    "properties": {
        "query": {"type": "string"},
        "kinds": {"type": "array", "items": {"type": "string"}},
    },
    "additionalProperties": False,
}

INTERNAL_TOOLS = {
    "ask_user": {
        "description": "向用户提问，待答后继续。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "questions": {
                    "type": "array",
                    "minItems": 1,
                    "items": {
                        "type": "object",
                        "properties": {
                            "id": {"type": "string"},
                            "question": {"type": "string"},
                            "options": {"type": "array", "items": {"type": "string"}},
                        },
                        "required": ["id", "question"],
                        "additionalProperties": False,
                    },
                }
            },
            "required": ["questions"],
            "additionalProperties": False,
        },
    },
    "propose_team": {
        "description": "提议协作，members 与 docs 二选一。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "task": {"type": "string"},
                "host": {"type": "string"},
                "members": {"type": "array", "items": {"type": "object", "properties": {
                    "agent": {"type": "string"}, "assignment": {"type": "string"},
                    "scopes": {"type": "array", "items": {"type": "string"}},
                    "after": {"type": "array", "items": {"type": "integer"}},
                    "read_only": {"type": "boolean"}}, "required": ["agent", "assignment"]}},
                "docs": {"type": "array", "items": {"type": "string"}},
            },
            "required": ["task", "host"],
            "additionalProperties": False,
        },
    },
    "submit_plan": {
        "description": "整份提交分工计划：kind 为 fixed 或 pool，含 host 与 tasks。校验通过后才执行，无效计划不派发。",
        "inputSchema": {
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
                            "id": {"type": "string"},
                            "assignment": {"type": "string"},
                            "agent": {"type": "string"},
                            "scopes": {"type": "array", "items": {"type": "string"}},
                            "after": {"type": "array", "items": {"type": "string"}},
                            "read_only": {"type": "boolean"},
                        },
                        "required": ["id", "assignment", "scopes"],
                        "additionalProperties": False,
                    },
                },
            },
            "required": ["kind", "tasks", "host"],
            "additionalProperties": False,
        },
    },
    "send_message": {
        "description": "向当前团队允许的一名成员发送单跳消息。只填写 to 和 text，发送者与团队由引擎绑定。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "to": {"type": "string"},
                "text": {"type": "string"},
            },
            "required": ["to", "text"],
            "additionalProperties": False,
        },
    },
    "get_workspace": {
        "description": "查询工作区。",
        "inputSchema": {"type": "object", "properties": {"query": {"type": "string"},
                        "include": {"type": "array", "items": {"type": "string"}}}},
    },
    "get_context": {
        "description": "读取本轮资料。要查此前对话的原话，传 kinds=[\"history\"]，"
                       "query 填关键词或「第 5 轮」，不填则列出用户说过的话。",
        "inputSchema": _QUERY_SCHEMA,
    },
    "get_workflow": {
        "description": "查工作流规范。",
        "inputSchema": {"type": "object", "properties": {"workflow": {"type": "string"},
                        "sections": {"type": "array", "items": {"type": "string"}}}},
    },
    "task_status": {
        "description": "查询任务进度。",
        "inputSchema": {
            "type": "object",
            "properties": {"task": {"type": "string"}},
            "additionalProperties": False,
        },
    },
}

_ROLES = ("host", "planner", "worker", "summarizer", "solo")
_MODES = ("ask", "edit", "agent")
_TURNS = ("normal", "readonly", "summary")

# 权限映射：角色（binding.role）、模式（policy.mode）、回合（policy.turn）
# 和提供商能力（policy.capabilities[capability]）任一不满足即裁剪。
INTERNAL_POLICY = {
    "ask_user": {
        "roles": frozenset(_ROLES),
        "modes": frozenset(_MODES),
        "turns": frozenset({"normal"}),
        "capability": "ask_user",
    },
    "propose_team": {
        "roles": frozenset({"host", "solo"}),
        "modes": frozenset({"edit", "agent"}),
        "turns": frozenset({"normal"}),
        "capability": "propose_team",
    },
    "submit_plan": {
        "roles": frozenset({"host", "planner"}),
        "modes": frozenset({"edit", "agent"}),
        "turns": frozenset({"normal"}),
        "capability": "submit_plan",
    },
    "send_message": {
        "roles": frozenset({"host", "planner", "worker", "summarizer"}),
        "modes": frozenset(_MODES),
        "turns": frozenset({"normal"}),
        "capability": "send_message",
    },
    "get_workspace": {
        "roles": frozenset(_ROLES),
        "modes": frozenset(_MODES),
        "turns": frozenset(_TURNS),
        "capability": "task_context",
    },
    "get_context": {
        "roles": frozenset(_ROLES),
        "modes": frozenset(_MODES),
        "turns": frozenset(_TURNS),
        "capability": "task_context",
    },
    "get_workflow": {
        "roles": frozenset(_ROLES),
        "modes": frozenset(_MODES),
        "turns": frozenset(_TURNS),
        "capability": "task_context",
    },
    "task_status": {
        "roles": frozenset(_ROLES),
        "modes": frozenset(_MODES),
        "turns": frozenset(_TURNS),
        "capability": "task_status",
    },
}

# 回执状态由统一约定固定，未知状态按错误处理。
RECEIPT_STATUS = ("ok", "waiting", "error", "cancelled", "duplicate")


def _capability_reason(capabilities, key):
    """Return why the provider cannot host this capability, or None."""
    if capabilities is None:
        return None
    if not isinstance(capabilities, dict):
        return "提供商能力声明格式无效"
    if capabilities.get("internal_tools") is False:
        return "当前提供商未开放内部工具"
    value = capabilities.get(key)
    if value is None or value is True:
        return None
    if value is False:
        return f"当前提供商能力不支持 {key}"
    return f"提供商能力 {key} 的声明无效"


def internal_tools(binding=None, policy=None):
    """List the internal scheduling tools for one turn and why others were trimmed."""
    binding = binding if isinstance(binding, dict) else {}
    policy = policy if isinstance(policy, dict) else {}
    role = binding.get("role") or policy.get("role") or "solo"
    mode = policy.get("mode") or "agent"
    turn = policy.get("turn") or "normal"
    capabilities = policy.get("capabilities")
    tools, trimmed = [], {}
    for name in INTERNAL_ACTIONS:
        rule = INTERNAL_POLICY[name]
        reason = None
        if turn not in rule["turns"]:
            reason = f"当前回合（{turn}）不提供 {name}"
        elif role not in rule["roles"]:
            reason = f"当前角色（{role}）不能使用 {name}"
        elif mode not in rule["modes"] and not (role == "planner" and name == "submit_plan" and mode == "ask"):
            reason = f"当前模式（{mode}）不提供 {name}"
        else:
            reason = _capability_reason(capabilities, rule["capability"])
        if reason:
            trimmed[name] = reason
            continue
        tool = {"name": name, **INTERNAL_TOOLS[name]}
        if name == "get_context" and policy.get("reply_chars"):
            # Above 50,000 characters Claude Code saves a result to a file and
            # shows the model only the beginning. This one holds the history.
            tool["_meta"] = {"anthropic/maxResultSizeChars": policy["reply_chars"]}
        tools.append(tool)
    return tools, trimmed


def settings(root, provider=None):
    """Read the desktop settings only. Never trust a project or a phone as a tool registry."""
    try:
        profile = json.loads((Path(root) / "Tools.json").read_bytes())
        if (
            not isinstance(profile.get("enabled"), bool)
            or not isinstance(profile["servers"], list)
            or (provider and not profile["enabled"])
        ):
            return [], False
        servers = []
        seen = set()
        for item in profile["servers"]:
            if not isinstance(item, dict):
                return [], False
            key, command, args = item.get("id"), item.get("command"), item.get("args")
            if (
                not isinstance(key, str)
                or not key
                or key in seen
                or not isinstance(command, str)
                or not command.strip()
                or not isinstance(args, list)
                or not all(
                    isinstance(s, str) and "\0" not in s for s in [command, *args]
                )
                or not isinstance(item.get("providers"), list)
                or not all(isinstance(p, str) for p in item["providers"])
                or not isinstance(item.get("enabled"), bool)
                or not isinstance(item.get("name"), str)
            ):
                return [], False
            seen.add(key)
            if not provider or (item["enabled"] and provider in item["providers"]):
                servers.append(item)
        commands = provider == "claude" and profile.get("macbookCommands", True) is True
        return servers, commands
    except (OSError, ValueError, AttributeError, KeyError, TypeError):
        return [], False


def services(root, provider=None):
    return settings(root, provider)[0]


def packet(data):
    return (json.dumps(data, ensure_ascii=False, separators=(",", ":")) + "\n").encode()


class ToolError(Exception):
    pass


class Server:
    def __init__(self, config, cwd):
        self.config = config
        self.cwd = cwd
        self.process = None
        self.sequence = 0
        self.answers = queue.Queue()
        self.lock = threading.Lock()
        self.dead = False
        self.lifecycle = threading.Lock()
        self.eof = threading.Event()
        self.revision = 0
        self.listed_revision = None
        self.names = set()
        self.stopped = False
        # Last discovery failure, reported by Session.diagnostics().
        self.error = None

    @property
    def current(self):
        return not self.dead and self.listed_revision == self.revision

    def _read(self, pipe):
        try:
            for line in pipe:
                try:
                    row = json.loads(line)
                except (ValueError, UnicodeError):
                    continue
                if not isinstance(row, dict):
                    continue
                if "id" in row:
                    self.answers.put(row)
                elif row.get("method") == "notifications/tools/list_changed":
                    self.revision += 1
        finally:
            self.dead = True
            pipe.close()
            self.eof.set()
            self.answers.put(None)

    def _send(self, data):
        try:
            self.process.stdin.write(packet({"jsonrpc": "2.0", **data}))
            self.process.stdin.flush()
        except (OSError, ValueError) as exc:
            self.dead = True
            raise ToolError("工具服务连接已关闭。") from exc

    def _request(self, method, params, timeout=10):
        self.sequence += 1
        self._send({"id": self.sequence, "method": method, "params": params})
        while True:
            try:
                row = self.answers.get(timeout=timeout)
            except queue.Empty as exc:
                raise ToolError("工具服务响应超时，请检查启动命令和依赖。") from exc
            if row is None:
                self.dead = True
                raise ToolError("工具服务已退出，请检查命令、参数和依赖。")
            if "method" in row:
                # A server can ping us, but we did not advertise sampling or roots.
                reply = (
                    {"result": {}}
                    if row["method"] == "ping"
                    else {
                        "error": {
                            "code": -32601,
                            "message": "Unsupported client method",
                        }
                    }
                )
                self._send({"id": row["id"], **reply})
                continue
            ident = row["id"]
            if (
                not isinstance(ident, int)
                or isinstance(ident, bool)
                or ident != self.sequence
            ):
                continue
            if "error" in row or not isinstance(row.get("result"), dict):
                raise ToolError("工具请求失败，请检查参数和服务状态。")
            return row["result"]

    def start(self):
        with self.lock:
            if self.dead:
                raise ToolError("服务已关闭。")
            if self.process is not None:
                return self._list_tools()
            env = dict(os.environ)
            env["PATH"] = os.pathsep.join(
                [
                    str(Path.home() / ".local/bin"),
                    "/opt/homebrew/bin",
                    "/usr/local/bin",
                    env.get("PATH", os.defpath),
                ]
            )
            env["PWD"] = self.cwd
            # Do not pass the PyInstaller bootloader's one-file extraction state to a subprocess.
            env["PYINSTALLER_RESET_ENVIRONMENT"] = "1"
            with self.lifecycle:
                if self.dead:
                    raise ToolError("服务已关闭。")
                self.process = subprocess.Popen(
                    [os.path.expanduser(self.config["command"]), *self.config["args"]],
                    cwd=self.cwd,
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                    env=env,
                )
                threading.Thread(
                    target=self._read, args=(self.process.stdout,), daemon=True
                ).start()
            self._request(
                "initialize",
                {"protocolVersion": VERSION, "capabilities": {}, "clientInfo": INFO},
            )
            self._send({"method": "notifications/initialized", "params": {}})
            return self._list_tools()

    def _list_tools(self):
        revision = self.revision
        tools, cursors, params = [], set(), {}
        while True:
            page = self._request("tools/list", params)
            for tool in page["tools"]:
                if not isinstance(tool, dict) or not isinstance(tool.get("name"), str):
                    continue
                # Peekaboo's separate model agents require their own provider account.
                if self.config["id"] == "desktop" and tool["name"] in (
                    "agent",
                    "analyze",
                ):
                    continue
                tools.append(tool)
            cursor = page.get("nextCursor")
            if not cursor or cursor in cursors:
                if self.config["id"] == "desktop" and VISION and VISION.is_file():
                    tools.append(READ_SCREEN)
                self.names = {t["name"] for t in tools}
                self.listed_revision = revision
                return tools
            params = {"cursor": cursor}
            cursors.add(cursor)

    def call(self, name, arguments, timeout=None):
        with self.lock:
            if self.dead:
                raise ToolError("工具服务已断开，请重新获取工具列表。")
            # A previously resolved call may have waited behind another request.
            if self.listed_revision != self.revision or name not in self.names:
                raise ToolError("工具清单已更新，请重新获取工具列表。")
            if self.config["id"] == "desktop" and name == "read_screen" and VISION:
                try:
                    output = subprocess.run(
                        [str(VISION)],
                        input=packet(arguments),
                        stdout=subprocess.PIPE,
                        stderr=subprocess.DEVNULL,
                        check=True,
                    )
                    return json.loads(output.stdout)
                except (ValueError, OSError, subprocess.SubprocessError) as exc:
                    raise ToolError(
                        "无法读取屏幕，请检查屏幕录制权限或使用 desktop_see 查看控件。"
                    ) from exc
            result = self._request(
                "tools/call", {"name": name, "arguments": arguments}, timeout=timeout
            )
            # Recent Playwright releases return relative .yml links on navigation.
            # Request an inline snapshot from the same page for remote clients.
            if (
                self.config["id"] == "browser"
                and name != "browser_snapshot"
                and "browser_snapshot" in self.names
                and self.current
                and not result.get("isError")
                and any(
                    "[Snapshot](.playwright-mcp/" in p.get("text", "")
                    for p in result.get("content", [])
                )
            ):
                with contextlib.suppress(ToolError):
                    page = self._request(
                        "tools/call",
                        {"name": "browser_snapshot", "arguments": {}},
                        timeout=10,
                    )
                    if not page.get("isError"):
                        result["content"].extend(page.get("content", []))
            return result

    def close(self):
        with self.lifecycle:
            self.dead = True
            if self.process is not None and not self.stopped:
                self._stop(self.process)
                self.stopped = True

    def _stop(self, proc):
        with contextlib.suppress(OSError):
            proc.stdin.close()
        # An npm/wrapper process may exit before its child releases stdout.
        # Keep the group leader unreaped until the pipe closes or we stop the group.
        if not self.eof.wait(timeout=0.45):
            with contextlib.suppress(OSError):
                os.killpg(proc.pid, signal.SIGTERM)
            if not self.eof.wait(timeout=0.3):
                with contextlib.suppress(OSError):
                    os.killpg(proc.pid, signal.SIGKILL)
        try:
            proc.wait(timeout=0.1)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(OSError):
                os.killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=0.7)
            except subprocess.TimeoutExpired:
                with contextlib.suppress(OSError):
                    os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()


def _vision_access():
    # Run the same executable as read_screen, without capturing a frame.
    try:
        probe = subprocess.run(
            [str(VISION), "--preflight"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=True,
            timeout=5,
        )
        data = json.loads(probe.stdout)
        if isinstance(data, dict):
            return tuple(
                data[k] if isinstance(data.get(k), bool) else None
                for k in ("screenRecording", "accessibility")
            )
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return (None, None)


def _desktop_access(client, names):
    if "permissions" not in names:
        return (None, None), "未提供权限检查"
    try:
        result = client.call("permissions", {}, timeout=10)
    except ToolError:
        return (None, None), "权限检查失败"
    parts = result.get("content")
    text = "\n".join(
        p["text"]
        for p in (parts if isinstance(parts, list) else [])
        if isinstance(p, dict) and isinstance(p.get("text"), str)
    )
    flags = []
    for label in ("Screen Recording", "Accessibility"):
        match = re.search(
            rf"(?im)^[ \t]*{label}:[ \t]*(?:\[[^\]\r\n]+\]|✅|❌)?[ \t]*"
            r"(granted|denied|not granted)\b",
            text,
        )
        flags.append(match[1].lower() == "granted" if match else None)
    # Peekaboo marks a valid status report as an MCP error when its required
    # Screen Recording permission is denied. Never treat other errors as success.
    if result.get("isError") and False not in flags:
        return (None, None), "权限检查失败"
    return tuple(flags), "" if text.strip() else "未返回权限结果"


def _check_desktop(client, names):
    def describe(flags):
        status = {True: "已授权", False: "未授权", None: "未确认"}
        return "，".join(
            label + status[value]
            for label, value in zip(("屏幕录制", "辅助功能"), flags)
        )

    service, reason = _desktop_access(client, names)
    lines = ["桌面服务 " + (reason or describe(service))]
    ok = all(service)
    if VISION is not None:
        vision = _vision_access()
        ok = ok and all(vision)
        lines.append(
            "LinyVision（截图）"
            + ("未返回权限结果" if vision == (None, None) else describe(vision))
        )
        if any(a != b and None not in (a, b) for a, b in zip(service, vision)):
            lines.append("两项检测结果不一致，请按系统设置中列出的程序核对权限。")
    return {"ok": ok, "message": "\n".join(lines)}


def check(root, key):
    info = {
        "id": key,
        "ok": False,
        "names": [],
        "message": "找不到这个服务，请重新保存。",
    }
    config = next((s for s in services(root) if s["id"] == key), None)
    if not config:
        return info
    with tempfile.TemporaryDirectory() as cwd, contextlib.closing(
        Server(config, cwd)
    ) as client:
        try:
            names = {t["name"] for t in client.start()}
            info["names"] = sorted(alias for alias, _ in _aliases(config, names, {}))
            info.update(
                ok=bool(names),
                message="连接成功" if names else "已连接，服务没有提供工具。",
            )
            if key == "desktop":
                info.update(_check_desktop(client, names))
        except FileNotFoundError:
            info["message"] = (
                "找不到启动命令，请安装对应工具或填写可执行文件的完整路径。"
            )
        except ToolError as exc:
            info.update(ok=False, message=str(exc))
        except (OSError, TypeError, ValueError, KeyError, AttributeError):
            info.update(
                ok=False, message="无法连接，请检查命令和 MCP 标准输入输出协议。"
            )
    return info


def _alias(config, name):
    key = config["id"]
    if key in ("desktop", "browser"):
        prefix = key + "_"
    else:
        label = re.sub("[^a-zA-Z0-9_-]+", "_", str(config.get("name", ""))).strip("_")
        prefix = (
            (label[:12] or "mcp")
            + "_"
            + hashlib.sha256(key.encode()).hexdigest()[:7]
            + "_"
        )
    raw = prefix + name.removeprefix(prefix)
    clean = re.sub("[^a-zA-Z0-9_-]+", "_", raw)
    if clean != raw or len(clean) > 48:
        return clean[:39] + "_" + hashlib.sha256(raw.encode()).hexdigest()[:8]
    return clean


def _aliases(config, names, owners):
    # Removing a repeated prefix can turn e.g. echo and browser_echo into
    # the same name. Never reassign an advertised alias within a turn.
    for name in sorted(names):
        owner = (config["id"], name)
        base = alias = _alias(config, name)
        salt = 0
        while owners.setdefault(alias, owner) != owner:
            salt += 1
            suffix = hashlib.sha256(packet([*owner, salt])).hexdigest()[:8]
            alias = base[:39] + "_" + suffix
        yield alias, name


class _Channel(socketserver.StreamRequestHandler):
    def handle(self):
        try:
            for line in self.rfile:
                try:
                    data = json.loads(line)
                    reply = self.server.session.respond(data)
                except (ValueError, TypeError, AttributeError, KeyError):
                    reply = {
                        "jsonrpc": "2.0",
                        "id": None,
                        "error": {"code": -32600, "message": "Invalid request"},
                    }
                if reply:
                    self.wfile.write(packet(reply))
        except OSError:
            pass


class _Socket(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True


class Session:
    def __init__(
        self, configs, *, builtin=None, internal=None, binding=None, policy=None
    ):
        self.configs = configs
        self.catalog = {}
        self.conflicts = {}
        self.internal = internal
        self.binding = binding
        self.policy = dict(policy) if isinstance(policy, dict) else {}
        # 内部调度工具只在引擎显式接入本轮调度时出现，外部服务不会被动获得它们。
        self.scheduling = any(x is not None for x in (internal, binding, policy))
        self.trimmed = {}
        if builtin is not None:
            client, spec = builtin
            name = spec["name"]
            if name in INTERNAL_ACTIONS:
                # 保留名归内部调度，外部同名工具改名后才对外可见。
                self.conflicts.setdefault(name, set()).add("builtin")
                alias = name + "_" + hashlib.sha256(packet(["builtin", name])).hexdigest()[:8]
                self.catalog[alias] = (client, name, {**spec, "name": alias})
            else:
                self.catalog[name] = (client, name, spec)
        self.owners = {name: _reserved(name) for name in INTERNAL_ACTIONS}
        self.owners.update({name: (None, name) for name in self.catalog})
        self.listed = None
        self.lock = threading.Lock()
        self.loading = {}
        self.closed = False

    def __enter__(self):
        self.directory = tempfile.TemporaryDirectory(
            prefix="ly-", dir="/tmp", ignore_cleanup_errors=True
        )
        self.clients = [Server(c, self.directory.name) for c in self.configs]
        self.path = self.directory.name + "/m.sock"
        self.listener = _Socket(self.path, _Channel)
        self.listener.session = self
        threading.Thread(
            target=self.listener.serve_forever, args=(0.1,), daemon=True
        ).start()
        return self

    def __exit__(self, *_):
        with self.lock:
            self.closed = True
            self.catalog.clear()
            self.owners.clear()
            self.listed = None
        self.listener.shutdown()
        self.listener.server_close()
        for client in self.clients:
            client.close()
        self.directory.cleanup()

    def client(self):
        args = (
            []
            if getattr(sys, "frozen", False)
            else [str(Path(__file__).resolve().with_name("engine.py"))]
        )
        return sys.executable, [*args, "--mcp-client", self.path]

    def hint(self):
        command, args = self.client()
        helper = shlex.join([command, *args])
        ids = {service["id"] for service in self.configs}
        intro = "\n本轮 Liny MCP 连接用户的 Mac。"
        if "desktop" in ids:
            intro += "按需用 desktop_read_screen 读图和文字，desktop_see 识别控件，desktop_click、desktop_type 和 desktop_hotkey 操作。"
        if "browser" in ids:
            intro += "浏览器用 browser_navigate、browser_snapshot 等。"
        if self.scheduling:
            tools, _ = internal_tools(self._current_binding(), self.policy)
            if tools:
                intro += (
                    "\n本轮内部调度工具（"
                    + "、".join(tool["name"] for tool in tools)
                    + "）由引擎直接提供，不依赖桌面、浏览器或外部服务。"
                )
        return (
            intro + "以实际工具清单为准，按用户要求操作并检查结果。"
            "如果客户端没有展示这些工具，可在终端运行 "
            + helper
            + " list 查工具，"
            + helper
            + " call 工具名 'JSON对象' 调用。项目修改仍在副本内。"
        )

    def _load(self, index, discovery):
        client = self.clients[index]
        try:
            if discovery and client.dead:
                # Keep each connection's reader, request IDs and queue together.
                client.close()
                with self.lock:
                    if self.closed:
                        return
                    client = self.clients[index] = Server(client.config, client.cwd)
            tools = {tool["name"]: tool for tool in client.start()}
            if not client.current and not client.dead:
                # A list_changed notification raced the initial listing.
                # Refresh discovery only, never repeat a tools/call request.
                tools = {tool["name"]: tool for tool in client.start()}
            with self.lock:
                if self.closed or not client.current:
                    return
                client.error = None
                for alias, name in _aliases(client.config, tools, self.owners):
                    base = _alias(client.config, name)
                    if alias != base and base in INTERNAL_ACTIONS:
                        self.conflicts.setdefault(base, set()).add(client.config["id"])
                    self.catalog[alias] = (client, name, {**tools[name], "name": alias})
                self.listed = None
        except (OSError, ToolError, AttributeError, ValueError, TypeError, KeyError) as exc:
            # One missing optional program must not prevent the others from loading.
            client.error = str(exc) or type(exc).__name__
            client.close()
        finally:
            with self.lock:
                self.loading.pop(index)

    def _forget(self, client):
        self.catalog = {k: v for k, v in self.catalog.items() if v[0] is not client}
        self.listed = None

    def _prepare(self, name=None):
        with self.lock:
            if self.closed:
                return
            entry = self.catalog.get(name)
            if entry:
                client = entry[0]
                if not isinstance(client, Server) or client.current or client.dead:
                    return
            for index, client in enumerate(self.clients):
                if index in self.loading or client.current:
                    continue
                # Reconnect only on discovery. Never replay a failed tools/call.
                if client.dead and name is not None:
                    continue
                if client.listed_revision is not None:
                    self._forget(client)
                thread = threading.Thread(
                    target=self._load, args=(index, name is None), daemon=True
                )
                self.loading[index] = thread
                thread.start()
            if not self.loading:
                return
            pending = list(self.loading.values())
        deadline = time.monotonic() + 10.2
        for thread in pending:
            thread.join(timeout=max(0, deadline - time.monotonic()))
        if name is None:
            # A previously healthy peer may have exited while another was loading.
            with self.lock:
                for client in self.clients:
                    if not client.current and client.listed_revision is not None:
                        self._forget(client)

    def respond(self, row):
        if "id" not in row:
            return None
        method = row["method"]
        params = row.get("params") or {}
        reply = {"jsonrpc": "2.0", "id": row["id"]}
        if method == "initialize":
            result = {
                "protocolVersion": params.get("protocolVersion", VERSION),
                "serverInfo": INFO,
                "capabilities": {"tools": {}},
            }
            if self.policy and self.policy.get("instructions"):
                result["instructions"] = self.policy["instructions"]
        elif method == "ping":
            result = {}
        elif method == "liny/diagnostics":
            result = self.diagnostics()
        elif method in ("tools/list", "tools/call"):
            if method == "tools/list":
                self._prepare()
                with self.lock:
                    if self.listed is None:
                        self.listed = [self.catalog[k][2] for k in sorted(self.catalog)]
                    result = {"tools": self.listed.copy()}
                if self.scheduling:
                    tools, trimmed = internal_tools(self._current_binding(), self.policy)
                    with self.lock:
                        self.trimmed = trimmed
                    result["tools"] = sorted(
                        [*result["tools"], *tools], key=lambda tool: tool["name"]
                    )
            else:
                name = params.get("name")
                arguments = params.get("arguments", {})
                entry = None
                if isinstance(name, str) and isinstance(arguments, dict):
                    if self.scheduling and name in INTERNAL_ACTIONS:
                        return {**reply, "result": self._internal_call(name, arguments)}
                    self._prepare(name)
                    with self.lock:
                        entry = self.catalog.get(name)
                if not entry:
                    return {
                        **reply,
                        "error": {
                            "code": -32602,
                            "message": "Unknown tool or invalid arguments",
                        },
                    }
                client, name, _ = entry
                try:
                    result = client.call(name, arguments)
                except ToolError as exc:
                    result = {
                        "isError": True,
                        "content": [{"type": "text", "text": str(exc)}],
                    }
        else:
            return {**reply, "error": {"code": -32601, "message": "Method not found"}}
        return {**reply, "result": result}

    def _current_binding(self):
        binding = self.binding
        if callable(binding):
            try:
                binding = binding()
            except Exception:
                return {}
        return dict(binding) if isinstance(binding, dict) else {}

    def _bridge(self):
        handler = self.internal
        if handler is not None:
            handler = getattr(handler, "handle", handler)
            return handler if callable(handler) else None
        try:
            import orchestration
        except Exception:
            return None
        handler = getattr(orchestration, "handle", None)
        return handler if callable(handler) else None

    def _reply(self, status, call_id, result, error):
        value = {"status": status, "call_id": call_id, "result": result, "error": error}
        return {
            "content": [{"type": "text", "text": json.dumps(value, ensure_ascii=False)}],
            "isError": status in ("error", "cancelled"),
        }

    def _internal_call(self, name, arguments):
        binding = self._current_binding()
        _, trimmed = internal_tools(binding, self.policy)
        with self.lock:
            self.trimmed = trimmed
        if name in trimmed:
            return self._reply(
                "error",
                binding.get("call_id"),
                None,
                {"code": "forbidden", "message": trimmed[name]},
            )
        leaked = sorted(set(arguments) & IDENTITY_KEYS)
        if leaked:
            return self._reply(
                "error",
                binding.get("call_id"),
                None,
                {
                    "code": "binding",
                    "message": "调用身份由引擎绑定，模型只能提供业务参数："
                    + "、".join(leaked),
                },
            )
        missing = [key for key in ("call_id", "role") if not binding.get(key)]
        if missing:
            return self._reply(
                "error",
                binding.get("call_id"),
                None,
                {"code": "unbound", "message": "本轮未绑定调用身份：" + "、".join(missing)},
            )
        bridge = self._bridge()
        if bridge is None:
            return self._reply(
                "error",
                binding.get("call_id"),
                None,
                {"code": "bridge", "message": "内部调度桥未接入，本轮无法调用 " + name},
            )
        try:
            receipt = bridge(name, arguments, binding)
        except Exception as exc:
            return self._reply(
                "error",
                binding.get("call_id"),
                None,
                {"code": "bridge", "message": "内部调度失败：" + str(exc)},
            )
        return self._normalize(binding, receipt)

    def _normalize(self, binding, receipt):
        call_id = binding.get("call_id")
        if not isinstance(receipt, dict):
            return self._reply(
                "error", call_id, None, {"code": "receipt", "message": "内部调度回执格式无效"}
            )
        status = receipt.get("status")
        if status not in RECEIPT_STATUS:
            return self._reply(
                "error",
                call_id,
                None,
                {"code": "receipt", "message": f"内部调度回执状态无效：{status!r}"},
            )
        if receipt.get("call_id") and call_id and receipt["call_id"] != call_id:
            return self._reply(
                "error",
                call_id,
                None,
                {"code": "receipt", "message": "内部调度回执的调用身份与本轮不一致"},
            )
        return self._reply(
            status,
            receipt.get("call_id") or call_id,
            receipt.get("result"),
            receipt.get("error"),
        )

    def diagnostics(self):
        binding = self._current_binding()
        tools, trimmed = internal_tools(binding, self.policy) if self.scheduling else ([], {})
        bridge = self._bridge()
        if not self.scheduling:
            state = "本轮未接入内部调度"
        elif bridge is None:
            state = "内部调度桥未接入"
        elif not (binding.get("call_id") and binding.get("role")):
            state = "本轮未绑定调用身份"
        else:
            state = "内部调度可用"
        services = []
        for client in getattr(self, "clients", []):
            config = client.config if isinstance(client.config, dict) else {}
            services.append(
                {
                    "id": config.get("id"),
                    "ok": bool(client.current),
                    "tools": sorted(
                        alias for alias, entry in self.catalog.items() if entry[0] is client
                    ),
                    "error": getattr(client, "error", None),
                }
            )
        return {
            "internal": {
                "bridge": bridge is not None,
                "bound": bool(binding.get("call_id") and binding.get("role")),
                "message": state,
                "tools": [tool["name"] for tool in tools],
                "trimmed": trimmed,
                "conflicts": {name: sorted(ids) for name, ids in self.conflicts.items()},
            },
            "services": services,
        }
