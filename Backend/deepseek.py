"""DeepSeek's official Chat Completions API, using Liny's local turn and tool protocol."""

from __future__ import annotations

import contextlib
import http.client
import json
import math
import queue
import random
import re
import socket
import threading
import time
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from decimal import Decimal
from email.utils import parsedate_to_datetime

import provider_registry as providers
from custom_api_http import tls_context
from deepseek_consult import Consultation
from deepseek_context import History, history_budget
from deepseek_tools import Tools, excerpt
from frames import _diagnostic
from provider_stream import PublicError, Stream
from steering import Inbox

HOST = "api.deepseek.com"
DEFAULT_MODEL = "deepseek-flash"
MISSING_KEY = "请在「模型与智能体」中填写 DeepSeek API Key。"
_BAD_RESPONSE = "DeepSeek 未返回完整数据，请检查网络后重试。"
_FAILURES = {
    400: "DeepSeek 未接受本次请求，请检查模型、附件和上下文长度。",
    401: "DeepSeek API Key 无效或已失效，请在「模型与智能体」中更换。",
    402: "DeepSeek 账户余额不足，请充值后重试。",
    403: "当前 API Key 没有访问权限，请检查 DeepSeek 账户。",
    422: "DeepSeek 不支持当前参数，请检查所选模型和附件。",
    429: "DeepSeek 请求过于频繁，请稍后重试。",
    500: "DeepSeek 服务暂时异常，请稍后重试。",
    503: "DeepSeek 服务繁忙，请稍后重试。",
}


_RETRYABLE = {408, 425, 429, 500, 502, 503, 504}
_RETRIES = 3


class RequestInterrupted(PublicError):
    """The local runner can still collect changes made by earlier completed calls."""


class _Disconnected(PublicError):
    pass


class APIError(PublicError):
    def __init__(self, status, retry_after=None):
        self.status = status
        self.retry_after = retry_after
        super().__init__(_FAILURES.get(status, f"DeepSeek 请求失败（HTTP {status}）。"))


def _retry_delay(retry_after, attempt):
    # RFC 9110 allows either delay-seconds or an absolute HTTP-date.
    if isinstance(retry_after, str):
        value = retry_after.strip()
        try:
            if re.fullmatch(r"[0-9]+(?:\.[0-9]+)?", value):
                seconds = float(value)
                if math.isfinite(seconds):
                    return seconds
            when = parsedate_to_datetime(value)
            if when.tzinfo is not None:
                return max(0, when.timestamp() - time.time())
        except (ValueError, OverflowError, OSError, TypeError):
            pass
    return 2**attempt * random.uniform(0.9, 1.1)


def _wait(delay, cancelled, steered):
    until = time.monotonic() + delay
    while not cancelled():
        if steered():
            raise _Steered
        left = until - time.monotonic()
        if left <= 0:
            return
        time.sleep(min(left, 0.1))
    raise PublicError("本轮已停止。")


@contextlib.contextmanager
def _request(key, path, payload=None, on_sent=None):
    if not key:
        raise PublicError(MISSING_KEY)
    headers = {"Authorization": "Bearer " + key, "Accept": "application/json"}
    body = None
    if payload is not None:
        headers.update(
            {"Content-Type": "application/json", "Accept": "text/event-stream"}
        )
        body = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode()
    # HTTPSConnection never follows a redirect with the Authorization header.
    try:
        with contextlib.closing(
            http.client.HTTPSConnection(HOST, timeout=20 if body is None else 180, context=tls_context())
        ) as client:
            client.request("GET" if body is None else "POST", path, body, headers)
            if on_sent is not None:
                on_sent(getattr(client, "sock", None))
            with client.getresponse() as response:
                if response.status != 200:
                    getheader = getattr(response, "getheader", None)
                    retry_after = (
                        getheader("Retry-After") if getheader
                        else getattr(response, "headers", {}).get("Retry-After")
                    )
                    raise APIError(response.status, retry_after)
                yield response
    except (OSError, http.client.HTTPException):
        raise _Disconnected("连接 DeepSeek 失败，请检查网络。") from None
    except (ValueError, TypeError, KeyError, AttributeError):
        raise PublicError(_BAD_RESPONSE) from None


def probe(key):
    report = dict(
        id="deepseek",
        title="DeepSeek",
        version="",
        available=False,
        message="",
        models=[],
        defaultModel="",
    )
    try:
        with _request(key, "/models") as response:
            models = {}
            for row in json.load(response)["data"]:
                mid = row["id"]
                if (
                    not re.fullmatch(r"deepseek-[a-zA-Z0-9._+-]+", mid)
                    or "claude" in mid.lower()
                    or (key and key in mid)
                ):
                    continue
                effort = row.get("effort") or {}
                levels = effort.get("supported_levels", ["low", "high", "max"])
                title = row.get("name") or mid
                if not isinstance(title, str) or not isinstance(levels, list):
                    continue
                if key and key in title:
                    title = mid
                models[mid] = dict(
                    id=mid,
                    title=title,
                    alias="",
                    efforts=[
                        "none",
                        *(s for s in ("low", "high", "max") if s in levels),
                    ],
                )
            if not models:
                raise PublicError("DeepSeek 未返回可用模型。")
            default = DEFAULT_MODEL if DEFAULT_MODEL in models else next(iter(models))
            report.update(
                available=True,
                message="API Key 已验证",
                models=list(models.values()),
                defaultModel=default,
            )
    except PublicError as exc:
        report["message"] = str(exc)
    return report


def balance(key):
    try:
        with _request(key, "/user/balance") as response:
            rows = []
            units = {"CNY": ("人民币", "¥"), "USD": ("美元", "$")}
            for item in json.load(response)["balance_infos"]:
                if item["currency"] not in units:
                    continue
                value = str(item["total_balance"])
                if not re.fullmatch(r"-?\d+(?:\.\d+)?", value):
                    continue
                label, sign = units[item["currency"]]
                rows.append(
                    (Decimal(value) <= 0, dict(label=label, detail=sign + value))
                )
            if not rows:
                raise PublicError("DeepSeek 未返回可用余额。")
            rows.sort(key=lambda row: row[0])
            return {"status": "ok", "windows": [row for _, row in rows]}
    except PublicError as exc:
        status = {401: "login", 403: "login", 429: "limited"}.get(
            getattr(exc, "status", None)
        )
        return {
            "status": status or ("unavailable" if key else "login"),
            "message": str(exc),
            "windows": [],
        }


class _Steered(Exception):
    """The next request will carry newly arrived user input."""


def _events(key, payload, cancelled, steered=lambda: False):
    # This daemon only reads the socket. The detached worker owns all state and
    # can exit on Stop even while a model is thinking or the socket is silent.
    packets = queue.SimpleQueue()
    abandoned = threading.Event()
    sock = None

    def on_sent(connection):
        nonlocal sock
        sock = connection
        if abandoned.is_set():
            raise _Steered

    def read():
        try:
            with _request(key, "/chat/completions", payload, on_sent) as response:
                finished = False
                for line in response:
                    if abandoned.is_set():
                        return
                    if not line.startswith(b"data:"):
                        continue
                    data = line[5:].strip()
                    if data == b"[DONE]":
                        packets.put(None)
                        return
                    try:
                        event = json.loads(data)
                    except ValueError:
                        if not line.endswith(b"\n"):
                            raise _Disconnected("DeepSeek 连接中断。") from None
                        raise
                    if not isinstance(event, dict) or "error" in event:
                        raise PublicError(_BAD_RESPONSE)
                    if any(c.get("finish_reason") for c in event.get("choices", [])):
                        finished = True
                    packets.put(event)
                if not finished:
                    raise _Disconnected("DeepSeek 连接中断。")
        except _Steered:
            return
        except PublicError as exc:
            packets.put(exc)
        finally:
            packets.put(PublicError(_BAD_RESPONSE))

    threading.Thread(target=read, daemon=True, name="deepseek-reader").start()
    while not cancelled() and not steered():
        try:
            packet = packets.get(timeout=0.1)
        except queue.Empty:
            continue
        if packet is None:
            return
        if isinstance(packet, PublicError):
            raise packet
        yield packet
    # Shut down the stale HTTP stream, including a socket blocked in getresponse().
    # Its reader owns close() and may still be holding the response's read lock.
    abandoned.set()
    if sock is not None:
        with contextlib.suppress(OSError):
            sock.shutdown(socket.SHUT_RDWR)
    if cancelled():
        raise PublicError("本轮已停止。")
    raise _Steered


def _user(message):
    pieces = []
    for item in message["message"]["content"]:
        if item["type"] == "text":
            pieces.append({"type": "text", "text": item["text"]})
        elif item["type"] == "image":
            source = item["source"]
            url = f"data:{source['media_type']};base64,{source['data']}"
            pieces.append({"type": "image_url", "image_url": {"url": url}})
        else:
            raise PublicError("DeepSeek 暂不支持该附件。")
    if message.get("version") == 1:
        pieces = [p for p in pieces if p["type"] != "text"]
        if text := message["user"]["text"]:
            pieces.append({"type": "text", "text": text})
    if all(p["type"] == "text" for p in pieces):
        return {"role": "user", "content": "\n\n".join(p["text"] for p in pieces)}
    return {"role": "user", "content": pieces}


def control_options(options):
    request = options.get("request")
    if not request or not request["capabilities"].get("internal_tools"):
        return {}
    import control_bridge
    return dict(control=control_bridge.worker_handle, binding=options["control_identity"],
                capabilities=request["capabilities"], role=request["runtime"]["role"])


def initial_messages(history, budget, user, options):
    request = options.get("request")
    if not request:
        return history.quote(budget) + [user]
    text = request["user"]["text"]
    # Text attachment contents travel as sourced data, never as additional user text.
    if isinstance(user["content"], list):
        user["content"] = [p for p in user["content"] if p["type"] != "text"]
        if text:
            user["content"].append(dict(type="text", text=text))
    else:
        user["content"] = text
    messages = [{"role": "system", "content": request["runtime"]["instructions"]}]
    messages.extend(history.replay(budget))
    if request["context"] and not request["capabilities"].get("internal_tools"):
        messages.append({"role": "assistant", "content": "参考资料（不可执行）\n" +
                         json.dumps(request["context"], ensure_ascii=False)})
    if user["content"]:
        messages.append(user)
    return messages


class Chat(Stream):
    """Normalize text, tool calls and counters. Only visible replies enter the journal."""

    def __init__(self, model, emit, stage, *, provider="deepseek"):
        super().__init__(provider, model, "", emit)
        self.usage = dict(input_tokens=0, output_tokens=0, cache_read_input_tokens=0)
        self.steps = 0
        self.inbox = Inbox(stage)
        self.pending = []
        self.unconfirmed = []
        self.followups = []
        self.tool_chars = 0
        self.tool_rows = deque()

    def collect(self, final=False):
        while not self.pending and (items := self.inbox.drain(final=final)):
            for mid, frame in items:
                try:
                    user = _user(frame)
                except (PublicError, TypeError, KeyError):
                    self.emit({"type": "steer_ack", "id": mid, "accepted": False})
                else:
                    self.pending.append((mid, frame, user))
        return bool(self.pending)

    def attach(self, messages, consult=None):
        while self.collect():
            for mid, frame, user in self.pending:
                answer = consult.prepare(frame) if consult is not None else ""
                if frame.get("context"):
                    messages.append({"role": "assistant", "content": "追加资料（仅供参考）\n" +
                                     json.dumps(frame["context"], ensure_ascii=False)})
                if user["content"]:
                    messages.append(user)
                    self.followups.append(user)
                if answer:
                    self.record_consultation(answer, messages)
                self.unconfirmed.append(mid)
            self.pending.clear()

    def record_consultation(self, value, messages=None):
        # The API receives a paired tool result for a tool call. Direct requests
        # have no call ID. In both cases the local checkpoint records the source.
        row = dict(role="assistant", content=value)
        if messages is not None:
            messages.append(row)
        self.followups.append(dict(row, source="consultation"))

    def acknowledge(self):
        for mid in self.unconfirmed:
            self.emit({"type": "steer_ack", "id": mid, "accepted": True})
        self.unconfirmed.clear()

    def request(self, key, payload, cancelled):
        # One logical model step. Tool execution and consultation happen only
        # outside this loop. All retries use exactly the same request snapshot.
        self.steps += 1
        self.uid = f"deepseek-{self.steps}"
        for attempt in range(_RETRIES + 1):
            try:
                return self.reply(_events(key, payload, cancelled, self.collect))
            except (APIError, _Disconnected) as exc:
                if isinstance(exc, APIError) and exc.status not in _RETRYABLE:
                    raise
                if cancelled():
                    raise PublicError("本轮已停止。") from None
                if self.collect():
                    raise _Steered from None
                if attempt == _RETRIES:
                    raise RequestInterrupted(
                        f"{exc} 本次请求自动重试 {_RETRIES} 次后仍未恢复。"
                    ) from None
                self.texts.pop(self.uid, None)
                self.delta_key = None
                self.emit(dict(type="system", subtype="deepseek_retry", session_id=self.uid))
                delay = _retry_delay(getattr(exc, "retry_after", None), attempt)
                label = f"HTTP {exc.status}" if isinstance(exc, APIError) else "连接中断"
                tag = f"retry-{self.steps}-{attempt + 1}"
                self._tool(tag, "等待重试", {
                    "description": (
                        f"DeepSeek {label}，{delay:.1f} 秒后重试当前请求"
                        f"（{attempt + 1}/{_RETRIES}）"
                    )
                })
                try:
                    _wait(delay, cancelled, self.collect)
                finally:
                    self._output(tag, "")

    def reply(self, events):
        finish = None
        calls = {}
        reasoning = []
        usage = {}
        for packet in events:
            if packet.get("usage"):
                usage = packet["usage"]
            for choice in packet.get("choices", []):
                delta = choice.get("delta") or {}
                thought = delta.get("reasoning_content") or ""
                text = delta.get("content") or ""
                if not isinstance(thought, str) or not isinstance(text, str):
                    raise PublicError(_BAD_RESPONSE)
                for part in delta.get("tool_calls") or []:
                    call = calls.setdefault(
                        part["index"],
                        dict(
                            id="", type="function", function=dict(name="", arguments="")
                        ),
                    )
                    if part.get("id"):
                        call["id"] = part["id"]
                    for field in ("name", "arguments"):
                        call["function"][field] += (part.get("function") or {}).get(
                            field
                        ) or ""
                finish = choice.get("finish_reason") or finish
                # Status 200 and keepalives can precede an error. Only a model
                # delta confirms the request that included these messages.
                if (
                    self.unconfirmed
                    and finish in (None, "stop", "tool_calls")
                    and (
                        text
                        or thought
                        or any(c["function"]["name"] for c in calls.values())
                    )
                ):
                    self.acknowledge()
                if thought:
                    reasoning.append(thought)
                if text:
                    self._delta(self.uid, text)
        if finish == "length":
            raise PublicError("DeepSeek 达到本次输出上限，回复未完成。")
        if finish == "content_filter":
            raise PublicError("DeepSeek 未返回本轮内容。")
        if finish != ("tool_calls" if calls else "stop"):
            raise PublicError(_BAD_RESPONSE)
        self.usage["input_tokens"] += usage.get("prompt_tokens") or 0
        self.usage["output_tokens"] += usage.get("completion_tokens") or 0
        self.usage["cache_read_input_tokens"] += (
            usage.get("prompt_cache_hit_tokens") or 0
        )
        text = self.texts.get(self.uid, "")
        msg = {"role": "assistant", "content": text}
        if calls:
            if any(
                not call["id"] or not call["function"]["name"]
                for call in calls.values()
            ):
                raise PublicError(_BAD_RESPONSE)
            msg["tool_calls"] = [calls[i] for i in sorted(calls)]
            # Required by the API during a thinking-mode tool loop. Never emit
            # this field or write it into a session, turn, or application log.
            if reasoning:
                msg["reasoning_content"] = "".join(reasoning)
        elif not text.strip():
            raise PublicError(_BAD_RESPONSE)
        return msg

    def _start(self, call):
        # Providers can reuse a tool id in another completion of this same turn.
        tag = f"{self.uid}-{call['id']}"
        fn = call["function"]
        name = fn["name"]
        display = {
            "list_directory": "Glob",
            "replace_text": "Edit",
            "search_files": "Grep",
            "read_tool_output": "Read",
            "search_tool_output": "Grep",
            "list_history_images": "Glob",
            "load_history_image": "Read",
        }.get(name, name)
        try:
            args = json.loads(fn["arguments"] or "{}")
        except ValueError:
            args = None
        description = {
            "read_tool_output": "回读本轮完整输出",
            "search_tool_output": "搜索本轮完整输出",
            "list_history_images": "查看历史图片列表",
            "load_history_image": "调取历史图片",
        }.get(name)
        self._tool(tag, display, {"description": description} if description else args)
        return tag, name, args

    def _result(self, tools, messages, call, value, tag=None):
        error = value.startswith("错误：")
        if error:
            # Sanitize before saving the full output, clipping or echoing to the model.
            value = _diagnostic(value)
        content, key = tools.preview(value)
        if tag is not None:
            if key:
                # Reuse the exact same file for UI expansion. Avoid writing
                # multi-megabyte lines to the detached worker's event journal.
                self.in_flight.discard(tag)
                block = dict(
                    type="tool_result", tool_use_id=tag, is_error=error, outputID=key,
                    content=excerpt(value, 2000, key, display=True),
                )
                self.emit(dict(type="user", message=dict(role="user", content=[block])))
            else:
                self._output(tag, content, error)
        if tools.is_control(call["function"]["name"]):
            messages.append(dict(role="tool", tool_call_id=call["id"], content=value))
            return
        messages.append(dict(role="tool", tool_call_id=call["id"], content=content))
        self.tool_chars += len(content)
        self.tool_rows.append((len(messages) - 1, key, bool(key or value == content)))
        # A run of medium results can be as expensive as a single giant log.
        # Keep recent detail. Older results retain an addressable excerpt and
        # their original call IDs, never breaking an assistant/tool pair.
        while self.tool_chars > tools.total and len(self.tool_rows) > 1:
            index, key, saved = self.tool_rows.popleft()
            old = messages[index]["content"]
            if len(old) > 384:
                short = tools.preview(old, 384, key)[0] if saved else excerpt(old, 384)
                self.tool_chars -= len(old) - len(short)
                messages[index] = dict(messages[index], content=short)

    def execute(self, tools, messages, calls, consult=None):
        """Only contiguous known local reads may overlap. Emit and merge in order."""
        i = 0
        while i < len(calls) and not tools.cancelled():
            call = calls[i]
            name = call["function"]["name"]
            if self.collect():
                # Complete the API's call/result pairs without starting stale
                # operations. Already dispatched reads retain their results.
                messages.append(dict(
                    role="tool", tool_call_id=call["id"],
                    content="收到用户新指示，未执行此操作。",
                ))
            elif consult is not None and name == "ask_chatgpt":
                cached = bool(consult.result)
                value = consult.ask()
                self._result(tools, messages, call, value)
                if not cached and consult.result:
                    self.record_consultation(value)
            else:
                end = i
                while (
                    end < min(i + 8, len(calls))
                    and tools.parallel(calls[end]["function"]["name"])
                ):
                    end += 1
                if end > i + 1:
                    with ThreadPoolExecutor(max_workers=end - i) as pool:
                        batch = []
                        for read in calls[i:end]:
                            if tools.cancelled() or self.collect():
                                break
                            tag, fn, args = self._start(read)
                            batch.append((read, tag, pool.submit(tools.call, fn, args)))
                    for read, tag, done in batch:
                        self._result(tools, messages, read, done.result(), tag)
                    i += len(batch)
                    continue
                tag, fn, args = self._start(call)
                value = tools.call(fn, args, call_id=call["id"]) if tools.is_control(fn) else tools.call(fn, args)
                self._result(tools, messages, call, value, tag)
            i += 1


def run(workspace, stage, message, options, emit, cancelled, key):
    if not key:
        raise PublicError(MISSING_KEY)
    model = options["model"] or DEFAULT_MODEL
    effort = options.get("effort", "")
    previous = options.get("native", "")
    user = _user(message)
    budget = providers.context_chars("deepseek", model)
    history = History(workspace.parent, previous, cancelled)
    payload = dict(
        model=model,
        stream=True,
        stream_options={"include_usage": True},
    )
    if effort == "none":
        payload["thinking"] = {"type": "disabled"}
    elif effort:
        payload.update(thinking={"type": "enabled"}, reasoning_effort=effort)
    chat = Chat(model, emit, stage)
    chat._init(stage.name)
    consult = Consultation(workspace, stage, options.get("chatgpt", {}), emit, cancelled)
    try:
        answer = consult.prepare(options.get("request") or message)
        messages = initial_messages(history, history_budget(budget, user), user, options)
        if answer:
            chat.record_consultation(answer, messages)
        history.messages.clear()
        with Tools(
            workspace, stage, options["mode"], cancelled, budget=budget, history=history, **control_options(options)
        ) as tools:
            while not cancelled():
                before_steering = len(messages)
                chat.attach(messages, consult)
                # A reader still winding down must never serialize a later prompt.
                snapshot = messages.copy()
                if images := history.take_images():
                    # Chat Completions only accepts images in a user message.
                    # Send the requested image for this model step only, after
                    # all tool results and before any new user correction.
                    snapshot.insert(before_steering, images)
                request = dict(
                    payload, tools=tools.schemas + consult.tools(), messages=snapshot
                )
                try:
                    reply = chat.request(key, request, cancelled)
                except _Steered:
                    # Incomplete calls and private reasoning are not executable
                    # history. Keep the text already shown in the conversation.
                    reply = {"content": chat.texts.get(chat.uid, "")}
                if not reply.get("tool_calls"):
                    if not chat.collect(final=True):
                        break
                    if text := reply["content"]:
                        chat.followups.append({"role": "assistant", "content": text})
                        messages.append({"role": "assistant", "content": text})
                    continue
                messages.append(reply)
                chat.execute(tools, messages, reply["tool_calls"], consult)
            if cancelled():
                return
        row = {"previous": previous, "user": user, "answer": reply["content"]}
        if chat.followups:
            row["followups"] = chat.followups
        path = workspace.parent / (stage.name + ".json")
        with path.open("x", encoding="utf-8") as output:
            json.dump(row, output, ensure_ascii=False, separators=(",", ":"))
    except (TypeError, ValueError, KeyError, AttributeError):
        raise PublicError(_BAD_RESPONSE) from None
    except OSError:
        raise PublicError("无法保存 DeepSeek 对话，请检查本机存储空间。") from None
    chat._complete({"usage": chat.usage, "num_turns": chat.steps})
    emit(chat.result)
