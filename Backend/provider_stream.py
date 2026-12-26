"""Translate only public CLI events into the display protocol consumed by frames."""

from __future__ import annotations

import json
import re
import time
import uuid
from pathlib import Path

import provider_registry as providers


class PublicError(RuntimeError):
    """A diagnostic written here, never the original CLI output or exception."""


def _obj(value):
    return value if isinstance(value, dict) else {}


def _text(value):
    return value if isinstance(value, str) else ""


def _visible(content):
    if isinstance(content, list):
        return "\n".join(
            _text(entry.get("text"))
            for entry in content
            if isinstance(entry, dict) and entry.get("type") == "text"
        )
    return _text(content)


def _count(amount, factor=1):
    return (
        int(amount * factor) if isinstance(amount, (float, int)) and amount >= 0 else 0
    )


def _label(value):
    return value if re.fullmatch(r"[\w.:+-]+", _text(value)) else ""


_NAMES = {
    "command_execution": "Bash",
    "run_command": "Bash",
    "bash": "Bash",
    "shell": "Bash",
    "read_file": "Read",
    "view_file": "Read",
    "read": "Read",
    "write_file": "Write",
    "write_to_file": "Write",
    "write": "Write",
    "edit_file": "Edit",
    "replace_file_content": "Edit",
    "edit": "Edit",
    "grep_search": "Grep",
    "grep": "Grep",
    "find_by_name": "Glob",
    "glob": "Glob",
    "web_search": "WebSearch",
    "search_web": "WebSearch",
    "web_fetch": "WebFetch",
}
# Only concise, user-visible tool inputs cross the wire. In particular, never
# forward internal metadata, full edit payloads, reasoning or raw MCP objects.
_INPUTS = {
    "file_path": (
        "file_path",
        "FilePath",
        "Path",
        "path",
        "TargetFile",
        "AbsolutePath",
    ),
    "command": ("command", "Command", "CommandLine", "cmd", "shell_command"),
    "pattern": ("pattern", "Pattern"),
    "query": ("query", "Query", "SearchTerm"),
    "url": ("url", "URL", "Url"),
    "description": ("description", "Description"),
}


def _inputs(raw):
    if isinstance(raw, str):
        try:
            raw = json.loads(raw)
        except ValueError:
            return {}
    payload = _obj(raw)
    visible = {}
    for key, aliases in _INPUTS.items():
        for alias in aliases:
            val = _text(payload.get(alias))
            if val:
                visible[key] = val
                break
    return visible


class Stream:
    def __init__(self, provider, model, native, emit, images=(), *, prefix=""):
        self.provider = provider
        self.parse = providers.get(provider).parse
        self.model = model
        self.expected = native
        self.native = ""
        self.emit = emit
        # Separate CLI invocations can reuse step indexes and tool IDs.
        self.prefix = prefix
        self.user_input = False
        self.in_flight = set()
        self.started = time.monotonic()
        self.result = None
        self.failed = False
        self.texts = {}
        self.tools = {}
        self.delta_key = None
        self.images = {path.resolve() for path in images}
        self.reads = {}

    def _init(self, native, model=None):
        if not providers.is_custom(self.provider) and "claude" in _text(model).lower():
            raise PublicError(
                "该客户端返回了 Claude 模型，请改用 Claude Code 订阅连接。"
            )
        try:
            sid = str(uuid.UUID(_text(native)))
        except ValueError:
            raise PublicError("本机智能体未返回有效的会话编号。") from None
        if (self.expected and self.expected != sid) or (
            self.native and self.native != sid
        ):
            raise PublicError("返回的会话编号与原对话不同，本轮未写回。")
        if not self.native:
            self.native = sid
            self.model = _label(model) or self.model
            self.emit(
                dict(type="system", subtype="init", session_id=sid, model=self.model)
            )

    def _assistant(self, key, block):
        self.delta_key = None
        key = self.prefix + key
        message = dict(id=key, role="assistant", content=[block])
        if self.model:
            message["model"] = self.model
        self.emit(dict(type="assistant", uuid=key, message=message))

    def _answer(self, key, text):
        text = _text(text)
        if not text.strip() or text == self.texts.get(key):
            return
        self.texts[key] = text
        self._assistant(key, dict(type="text", text=text))

    def _delta(self, key, text):
        if not _text(text):
            return
        if self.delta_key != key:
            self.emit(
                dict(
                    type="stream_event",
                    event=dict(
                        type="message_start", message=dict(id=self.prefix + key)
                    ),
                )
            )
            self.delta_key = key
        self.emit(
            dict(
                type="stream_event",
                event=dict(
                    type="content_block_delta",
                    index=0,
                    delta=dict(type="text_delta", text=text),
                ),
            )
        )
        self.texts[key] = self.texts.get(key, "") + text

    def _tool(self, key, name, args):
        if not key:
            return
        name = _label(name) or self.tools.get(key) or "Tool"
        name = _NAMES.get(name.lower(), name)
        fields = _inputs(args)
        if key in self.tools and not fields:
            return
        self.tools[key] = name
        self.in_flight.add(key)
        self._assistant(
            "tool-" + key,
            dict(type="tool_use", id=self.prefix + key, name=name, input=fields),
        )

    def _output(self, key, value, error=False):
        if key in self.tools:
            self.in_flight.discard(key)
            block = dict(
                type="tool_result",
                tool_use_id=self.prefix + key,
                content=_visible(value),
                is_error=bool(error),
            )
            self.emit(dict(type="user", message=dict(role="user", content=[block])))

    def _complete(self, result, response=""):
        usage = _obj(result.get("usage"))
        response = _text(response).strip()
        if response and response not in (s.strip() for s in self.texts.values()):
            joined = "\n".join(self.texts.values()).strip()
            if response != joined:
                self._answer("answer", response)
        self.result = dict(
            type="result",
            subtype="success",
            is_error=False,
            result="",
            session_id=self.native,
            num_turns=_count(result.get("num_turns")) or 1,
            duration_ms=(
                _count(result.get("duration_ms"))
                or _count(result.get("duration_seconds"), 1000)
                or int(1000 * (time.monotonic() - self.started))
            ),
            usage=dict(
                input_tokens=_count(usage.get("input_tokens")),
                output_tokens=_count(usage.get("output_tokens")),
                cache_read_input_tokens=_count(
                    usage.get("cache_read_input_tokens")
                    or usage.get("cached_input_tokens")
                    or usage.get("cache_read_tokens")
                ),
                cache_creation_input_tokens=_count(
                    usage.get("cache_creation_input_tokens")
                    or usage.get("cache_write_input_tokens")
                ),
            ),
        )

    def line(self, line):
        try:
            event = _obj(json.loads(line))
        except (ValueError, UnicodeError):
            # CLIs may print banners or diagnostics. These must never be shown.
            return
        if self.parse:
            self.parse(self, event)

    def codex_item(self, item, done):
        tag = _label(item.get("id"))
        if not tag:
            return
        typ = item.get("type")
        bad = item.get("status") in {"failed", "error", "declined"}
        if typ == "agentMessage" and done:
            self._answer(tag, item.get("text"))
        elif typ == "commandExecution":
            self._tool(tag, "Bash", item)
            if done:
                self._output(
                    tag, item.get("aggregatedOutput"), bad or item.get("exitCode")
                )
        elif typ == "fileChange":
            for i, change in enumerate(item.get("changes") or []):
                row = _obj(change)
                key = f"{tag}.{i}"
                name = {"add": "Write", "delete": "Delete"}.get(
                    _obj(row.get("kind")).get("type"), "Edit"
                )
                self._tool(key, name, row)
                if done:
                    self._output(key, "", bad)
        elif typ == "webSearch":
            self._tool(tag, "WebSearch", item)
            if done:
                self._output(tag, "", bad)
        elif typ == "mcpToolCall":
            self._tool(tag, item.get("tool"), item.get("arguments"))
            if done:
                self._output(tag, _obj(item.get("result")).get("content"), bad)

    def _agy(self, event):
        kind = event.get("event")
        body = _obj(event.get(kind))
        if kind == "init":
            self._init(event.get("conversation_id"), body.get("model"))
        elif kind == "step_update":
            if body.get("conversation_id"):
                self._init(body["conversation_id"])
            key = "step-" + str(_count(body.get("step_index")))
            if body.get("step_type") == "user_input" and body.get("state") == "DONE":
                self.user_input = True
            elif body.get("step_type") == "agent_response":
                self._delta(key, body.get("text_delta"))
            elif body.get("step_type") == "tool":
                info = _obj(body.get("tool_info"))
                name = body.get("tool_name") or info.get("name")
                inputs = _inputs(info.get("parameters"))
                path = inputs.get("file_path")
                if self.images and path and name in {"read_file", "view_file"}:
                    image = Path(path)
                    if image.is_absolute() and image.resolve() in self.images:
                        self.reads[key] = image.resolve()
                        inputs["file_path"] = image.name
                self._tool(key, name, inputs)
                status = body.get("state")
                if status in {"DONE", "ERROR", "FAILED", "CANCELLED"}:
                    bad = status != "DONE" or info.get("is_error") or info.get("error")
                    self._output(key, info.get("output"), bad)
                    if not bad and key in self.reads:
                        self.images.discard(self.reads[key])
        elif kind == "result":
            if body.get("conversation_id"):
                self._init(body["conversation_id"])
            if body.get("status") == "SUCCESS":
                self._complete(body, body.get("response"))
            else:
                self.failed = True
        elif kind == "error":
            self.failed = True

    def _grok(self, event):
        kind = event.get("type")
        if kind in {"system", "init", "session_start"} and event.get("session_id"):
            self._init(event["session_id"], event.get("model"))
        elif kind in {"assistant", "user", "message"}:
            msg = _obj(event.get("message")) or event
            role = msg.get("role") or kind
            content = msg.get("content")
            tag = _label(msg.get("id")) or f"msg-{len(self.texts)}"
            if role == "assistant":
                self._answer(tag, _visible(content))
            for row in content if isinstance(content, list) else []:
                part = _obj(row)
                if role == "assistant" and part.get("type") == "tool_use":
                    self._tool(
                        _label(part.get("id")), part.get("name"), part.get("input")
                    )
                elif part.get("type") == "tool_result":
                    self._output(
                        _label(part.get("tool_use_id")),
                        part.get("content"),
                        part.get("is_error"),
                    )
        elif kind in {"tool_use", "tool_call"}:
            self._tool(
                _label(event.get("id")),
                event.get("name"),
                event.get("input") or event.get("arguments"),
            )
        elif kind == "tool_result":
            self._output(
                _label(event.get("tool_use_id")),
                event.get("content"),
                event.get("is_error"),
            )
        elif kind == "result":
            self._init(event.get("session_id") or self.expected, event.get("model"))
            if (
                event.get("is_error")
                or event.get("subtype", "success") != "success"
                or event.get("error")
            ):
                self.failed = True
            else:
                self._complete(event, event.get("result") or event.get("response"))
        elif kind == "error":
            self.failed = True

    def finish(self, code):
        if code or self.failed:
            raise PublicError("本机智能体执行失败，请检查登录、模型可用性和账户用量。")
        if self.images:
            raise PublicError(
                f"Antigravity 未确认读取其中 {len(self.images)} 张图片，本轮未写回。请重试或切换到支持直接附图的模型。"
            )
        if (
            not self.result
            or not self.native
            or not any(t.strip() for t in self.texts.values())
        ):
            raise PublicError("本机智能体未返回完整答复，本轮未写回。")
        self.emit(self.result)
