"""Translate only public CLI events into the display protocol consumed by frames."""

from __future__ import annotations

import json
import re
import time
import uuid
from collections.abc import MutableMapping
from io import StringIO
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
    if not isinstance(amount, (float, int)) or isinstance(amount, bool):
        return 0
    scaled = amount * factor
    return int(scaled) if 0 <= scaled < 2**63 else 0


def token_count(value):
    """Validate each optional counter before adding it or selecting an alias."""
    return value if type(value) is int and 0 <= value < 2**63 else 0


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


class _Replies(MutableMapping):
    """Ordered public text by message. Materialize only the reply being read."""

    def __init__(self):
        self._data = {}

    def append(self, key, text):
        value = self._data.get(key)
        if value is None:
            self._data[key] = text
            return
        if isinstance(value, str):
            buffer = StringIO()
            buffer.write(value)
            self._data[key] = value = buffer
        value.write(text)

    def __getitem__(self, key):
        value = self._data[key]
        if isinstance(value, StringIO):
            self._data[key] = value = value.getvalue()
        return value

    def __setitem__(self, key, value):
        self._data[key] = value

    def __delitem__(self, key):
        del self._data[key]

    def __len__(self):
        return len(self._data)

    def __iter__(self):
        return iter(self._data)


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
        self.spoke = None
        self.started = time.monotonic()
        self.result = None
        self.failed = False
        self.texts = _Replies()
        self.completed_messages = set()
        self.tools = {}
        self.tool_inputs = {}
        self.pending_outputs = {}
        self.output_states = {}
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
        # A step can announce the session before init reports the actual model.
        reported = _label(model) if model else ""
        if not self.native or (reported and reported != self.model):
            self.native = sid
            self.model = reported or self.model
            self.emit(
                dict(type="system", subtype="init", session_id=sid, model=self.model)
            )

    def busy(self):
        """Whether a command may be running, which has to settle before a redirect."""
        if self.spoke is None:
            return bool(self.in_flight)
        # Grok does not report its tools. None is running while it is speaking.
        return time.monotonic() - self.spoke > 0.3

    def _assistant(self, key, block):
        self.delta_key = None
        key = self.prefix + key
        message = dict(id=key, role="assistant", content=[block])
        if self.model:
            message["model"] = self.model
        self.emit(dict(type="assistant", uuid=key, message=message))

    def _answer(self, key, text, *, allow_delta=False):
        text = _text(text)
        if not text or text.isspace():
            return
        previous = self.texts.get(key)
        if text == previous:
            return
        self.texts[key] = text
        # An assistant frame already selects its message in the reducer. Only
        # append while that same message is current. Tools, switches and edits
        # need the full frame to restore the cursor or replace the text.
        if (
            allow_delta and self.delta_key == key and previous and text.startswith(previous)
        ):
            self._emit_text_delta(text[len(previous) :])
            return
        self._assistant(key, dict(type="text", text=text))
        if allow_delta:
            self.delta_key = key

    def _delta(self, key, text):
        if not _text(text) or key in self.completed_messages:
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
        self._emit_text_delta(text)
        self.texts.append(key, text)

    def _emit_text_delta(self, text):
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

    def _tool(self, key, name, args):
        if not key:
            return
        name = _label(name) or self.tools.get(key) or "Tool"
        name = _NAMES.get(name.lower(), name)
        fields = {**self.tool_inputs.get(key, {}), **_inputs(args)}
        if self.tools.get(key) == name and self.tool_inputs.get(key) == fields:
            return
        # A second wrapper may add metadata to a completed call. Updating
        # its label must not reopen the call and block queued steering.
        if key not in self.tools:
            self.in_flight.add(key)
        self.tools[key] = name
        self.tool_inputs[key] = fields
        self._assistant(
            "tool-" + key,
            dict(type="tool_use", id=self.prefix + key, name=name, input=fields),
        )
        if key in self.pending_outputs:
            self._emit_output(key, *self.pending_outputs.pop(key))

    def _output(self, key, value, error=False):
        if not key:
            return
        content = _visible(value)
        error = bool(error)
        if error:
            # A detached worker persists this event before the display reducer runs.
            from frames import _diagnostic

            content = _diagnostic(content)
        # Accept richer final details after a bare status, without letting a
        # replay erase output or turn a reported failure into success.
        state = (error, len(content))
        if state <= self.output_states.get(key, ()):
            return
        self.output_states[key] = state
        if key not in self.tools:
            # Grok can wrap calls and results in separate messages. The
            # reducer can attach a result only after seeing its tool_use.
            self.pending_outputs[key] = (content, error)
            return
        self._emit_output(key, content, error)

    def _emit_output(self, key, content, error):
        self.in_flight.discard(key)
        # An unnamed wrapper can precede the actual call. The display reducer
        # hides successful output for "Tool", so replay it once the name arrives.
        if self.tools[key] == "Tool" and content and not error:
            self.pending_outputs[key] = (content, error)
        else:
            self.pending_outputs.pop(key, None)
        block = dict(
            type="tool_result",
            tool_use_id=self.prefix + key,
            content=content,
            is_error=error,
        )
        self.emit(dict(type="user", message=dict(role="user", content=[block])))

    def _complete(self, result, response="", *, response_key="answer"):
        usage = _obj(result.get("usage"))
        response = _text(response).strip()
        if response and response not in (s.strip() for s in self.texts.values()):
            if len(self.texts) < 2 or response != "\n".join(self.texts.values()).strip():
                self._answer(response_key, response)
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
                input_tokens=token_count(usage.get("input_tokens")),
                output_tokens=token_count(usage.get("output_tokens")),
                cache_read_input_tokens=(
                    token_count(usage.get("cache_read_input_tokens"))
                    or token_count(usage.get("cached_input_tokens"))
                    or token_count(usage.get("cache_read_tokens"))
                ),
                cache_creation_input_tokens=(
                    token_count(usage.get("cache_creation_input_tokens"))
                    or token_count(usage.get("cache_write_input_tokens"))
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
            # The final snapshot may exactly match the streamed prefix.
            # Ignore delayed deltas even when _answer emitted no new frame.
            if tag in self.texts:
                self.completed_messages.add(tag)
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
                if self.result is None:
                    # A new step can have no deltas and deliver text only at
                    # completion. Its snapshot must not overwrite prior progress.
                    if self.delta_key != key:
                        self.delta_key = None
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
                # A lone active reply may be corrected by the final snapshot.
                # After a tool or multiple replies, keep independent summaries.
                key = self.delta_key if len(self.texts) == 1 else None
                self._complete(body, body.get("response"), response_key=key or "answer")
            else:
                self.failed = True
        elif kind == "error":
            self.failed = True

    def _grok(self, event):
        kind = event.get("type")
        if kind in {"text", "thought"}:
            # A chunk names neither its session nor its message. The first one
            # proves that the requested session exists. Only new reasoning marks
            # where the next message starts, and it is never shown.
            if not self.native:
                self._init(self.expected)
            self.user_input = True
            self.spoke = time.monotonic()
            text = _text(event.get("data"))
            if kind == "thought":
                self.delta_key = None
            elif self.delta_key or text.strip():
                self._delta(self.delta_key or f"msg~{len(self.texts)}", text)
        elif kind == "end":
            self._init(event.get("sessionId") or self.expected)
            reason = re.sub(r"[^a-z]", "", _text(event.get("stopReason")).lower())
            if reason == "cancelled":
                raise PublicError(
                    "Grok 想执行一步需要确认的操作，后台运行时无法确认，本轮已停止，未写回。"
                )
            if reason in {"", "endturn"}:
                self._complete(event)
        elif kind in {"system", "init", "session_start"} and event.get("session_id"):
            self._init(event["session_id"], event.get("model"))
        elif kind in {"assistant", "user", "message"}:
            msg = _obj(event.get("message")) or event
            role = msg.get("role") or kind
            content = msg.get("content")
            if role == "assistant":
                tag = _label(msg.get("id"))
                self._answer(
                    # "~" cannot occur in a provider ID accepted by _label.
                    tag or f"msg~{len(self.texts)}",
                    _visible(content),
                    allow_delta=bool(tag),
                )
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
            or not any(t and not t.isspace() for t in self.texts.values())
        ):
            raise PublicError("本机智能体未返回完整答复，本轮未写回。")
        self.emit(self.result)
