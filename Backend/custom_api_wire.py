"""Translate Chat Completions, Messages and generateContent to one Liny tool loop.

Liny keeps a visible, provider-independent session checkpoint. Protocol-specific
data such as Gemini signatures lives only in memory between adjacent tool calls.
"""

from __future__ import annotations

import json
from contextlib import suppress
from urllib.parse import quote

from provider_stream import PublicError, token_count


def _input(content, gemini):
    if isinstance(content, str):
        content = [{"type": "text", "text": content}]
    for item in content:
        if item["type"] == "text":
            yield {"text": item["text"]} if gemini else item
        else:
            mime, data = item["image_url"]["url"].removeprefix("data:").split(";base64,", 1)
            if gemini:
                yield {"inlineData": {"mimeType": mime, "data": data}}
            else:
                yield {"type": "image", "source": {"type": "base64", "media_type": mime, "data": data}}


def _messages(rows, gemini):
    """Group parallel tool results together before inserting subsequent user input."""
    field = "parts" if gemini else "content"
    messages = []
    calls = {}
    for row in rows:
        role = row["role"]
        if role == "assistant":
            if "_native" not in row:
                messages.append({"role": "model" if gemini else role, field: list(_input(row["content"], gemini))})
                continue
            calls = {call["id"]: call for call in row["tool_calls"]}
            messages.append({"role": "model" if gemini else role, field: row["_native"]})
            continue
        if not messages or messages[-1]["role"] != "user":
            messages.append({"role": "user", field: []})
        parts = messages[-1][field]
        text = row["content"]
        if role == "user":
            parts.extend(_input(text, gemini))
        elif gemini:
            call = calls[row["tool_call_id"]]
            result = {"error" if text.startswith("错误：") else "output": text}
            response = dict(name=call["function"]["name"], response=result)
            if call.get("_wire_id"):
                response["id"] = call["_wire_id"]
            parts.append({"functionResponse": response})
        else:
            parts.append(dict(
                type="tool_result", tool_use_id=row["tool_call_id"],
                content=text, is_error=text.startswith("错误："),
            ))
    return messages


def _declarations(tools, parameter_key):
    return [
        {"name": fn["name"], "description": fn["description"], parameter_key: fn["parameters"]}
        for fn in (item["function"] for item in tools)
    ]


def payload(profile, model, messages, tools):
    stream = profile["stream"]
    if profile["protocol"] == "openai":
        body = dict(model=model, messages=messages, stream=stream)
        if stream:
            body["stream_options"] = {"include_usage": True}
        if tools:
            body["tools"] = tools
        return "/chat/completions", body
    system = "\n".join(row["content"] for row in messages if row["role"] == "system")
    messages = [row for row in messages if row["role"] != "system"]
    if profile["protocol"] == "anthropic":
        body = dict(model=model, messages=_messages(messages, False), max_tokens=profile["maxTokens"], stream=stream)
        if system:
            body["system"] = system
        if tools:
            body["tools"] = _declarations(tools, "input_schema")
        return "/messages", body
    method = "streamGenerateContent?alt=sse" if stream else "generateContent"
    path = "/models/" + quote(model.removeprefix("models/"), safe="/") + ":" + method
    body = {"contents": _messages(messages, True)}
    if system:
        body["systemInstruction"] = {"parts": [{"text": system}]}
    if tools:
        body["tools"] = [{"functionDeclarations": _declarations(tools, "parametersJsonSchema")}]
    return path, body


def _check_echo(key, *values):
    # Check decoded strings. JSON encoding escapes quotes and backslashes,
    # so searching a serialized request can miss a key returned by a gateway.
    if not key:
        return
    pending = list(values)
    while pending:
        value = pending.pop()
        if isinstance(value, str) and key in value:
            raise PublicError("接口在工具调用中返回了密钥，本次调用没有执行。")
        if isinstance(value, dict):
            pending.extend(value)
            pending.extend(value.values())
        elif isinstance(value, list):
            pending.extend(value)


def _call(identifier, name, arguments, key="", **metadata):
    if not all(isinstance(item, str) and item.strip() and item.isprintable() for item in (identifier, name)):
        raise ValueError
    if isinstance(arguments, str):
        arguments = json.loads(arguments or "{}")
    if not isinstance(arguments, dict):
        raise ValueError
    _check_echo(key, identifier, name, arguments, *metadata.values())
    return dict(
        id=identifier, type="function",
        function=dict(name=name, arguments=json.dumps(arguments, ensure_ascii=False, allow_nan=False)),
        **metadata,
    )


def _finish(previous, reason):
    # A trailing success marker cannot make an interrupted call executable.
    if reason in ("length", "max_tokens", "MAX_TOKENS"):
        raise PublicError("模型达到本次输出上限，回复未完成。")
    if previous and reason and reason != previous:
        raise PublicError("模型接口返回的结束原因不一致，请检查接口和模型设置。")
    return reason or previous


def _stop(reason, expected):
    if reason not in expected:
        raise PublicError("模型没有正常结束本次回复，请检查接口和模型设置。")


def _add_usage(usage, packet):
    metadata = packet.get("usage")
    if isinstance(metadata, dict):
        usage.update(metadata)


def _openai(events, write, key=""):
    fragments = {}
    usage = {}
    finish = None
    reasoning = []
    for packet in events:
        _add_usage(usage, packet)
        for position, choice in enumerate(packet.get("choices", [])):
            if choice.get("index", position) != 0:
                continue
            delta = choice.get("delta") or choice.get("message") or {}
            text = delta.get("content") or ""
            if isinstance(text, list):
                text = "".join(part["text"] for part in text if part.get("type") == "text")
            write(text)
            if finish and delta.get("tool_calls"):
                raise ValueError
            finish = _finish(finish, choice.get("finish_reason"))
            if not finish and not fragments and choice.get("message") and not delta.get("tool_calls"):
                # Some local servers return an ordinary text reply without finish_reason.
                finish = "stop"
            if delta.get("reasoning_content"):
                reasoning.append(delta["reasoning_content"])
            for ordinal, item in enumerate(delta.get("tool_calls") or []):
                index = item.get("index", ordinal)
                if index not in fragments:
                    fragments[index] = dict(identifier="", name=[], arguments=[])
                call = fragments[index]
                if item.get("id"):
                    if call["identifier"] and call["identifier"] != item["id"]:
                        raise ValueError
                    call["identifier"] = item["id"]
                fn = item.get("function") or {}
                if fn.get("name"):
                    call["name"].append(fn["name"])
                arguments = fn.get("arguments")
                if isinstance(arguments, dict):
                    arguments = json.dumps(arguments)
                if arguments:
                    call["arguments"].append(arguments)
    _stop(finish, ("tool_calls", "stop") if fragments else ("stop",))
    calls = []
    for index in sorted(fragments):
        call = fragments[index]
        calls.append(_call(call["identifier"], "".join(call["name"]), "".join(call["arguments"]), key))
    extra = {"reasoning_content": "".join(reasoning)} if reasoning and calls else {}
    details = usage.get("prompt_tokens_details")
    cached = token_count(details.get("cached_tokens")) if isinstance(details, dict) else 0
    return calls, extra, dict(
        input_tokens=usage.get("prompt_tokens"),
        output_tokens=usage.get("completion_tokens"),
        cache_read_input_tokens=cached or token_count(usage.get("prompt_cache_hit_tokens")),
    )


_BLOCK_DELTAS = {
    "text_delta": "text", "input_json_delta": "partial_json",
    "thinking_delta": "thinking", "signature_delta": "signature",
}


def _anthropic(events, write, key=""):
    blocks = {}
    partial = {}
    active = set()
    usage = {}
    reason = None
    complete = False
    for packet in events:
        kind = packet.get("type")
        if kind == "message_start":
            _add_usage(usage, packet["message"])
        elif kind == "content_block_start":
            index = packet["index"]
            block = packet["content_block"].copy()
            if index in blocks or reason or complete:
                raise ValueError
            blocks[index] = block
            active.add(index)
            if block["type"] == "text":
                write(block.get("text", ""))
        elif kind == "content_block_delta":
            index = packet["index"]
            if index not in active or reason or complete:
                raise ValueError
            block = blocks[index]
            delta = packet["delta"]
            field = _BLOCK_DELTAS.get(delta["type"])
            if field:
                if field == "text":
                    if block["type"] != "text":
                        raise ValueError
                    write(delta[field])
                partial.setdefault((index, field), []).append(delta[field])
        elif kind == "content_block_stop":
            active.remove(packet["index"])
        elif kind == "message_delta":
            reason = _finish(reason, packet["delta"].get("stop_reason"))
            _add_usage(usage, packet)
        elif kind == "message_stop":
            complete = True
        elif kind == "message" or ("content" in packet and "stop_reason" in packet):
            # A complete JSON reply cannot replace a partially assembled block.
            if blocks or complete:
                raise ValueError
            for index, block in enumerate(packet["content"]):
                blocks[index] = block
                if block["type"] == "text":
                    write(block["text"])
            reason = _finish(reason, packet["stop_reason"])
            _add_usage(usage, packet)
            complete = True
    if not complete or active:
        raise ValueError
    native = [blocks[i] for i in sorted(blocks)]
    tools = [b for b in native if b["type"] == "tool_use"]
    _stop(reason, ("tool_use",) if tools else ("end_turn", "stop_sequence"))
    # Decode once the stop reason is known. A truncated JSON argument must
    # not hide a max_tokens response behind a generic decoding error.
    for (index, field), chunks in partial.items():
        block = blocks[index]
        value = "".join(chunks)
        if field == "partial_json":
            if value:
                block["input"] = json.loads(value)
        else:
            block[field] = block.get(field, "") + value
    calls = [_call(b["id"], b["name"], b["input"], key) for b in tools]
    fields = ("input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")
    return calls, {"_native": native}, {key: usage.get(key) for key in fields}


def _gemini(events, write, key=""):
    usage = {}
    native = []
    functions = []
    finish = None
    for packet in events:
        metadata = packet.get("usageMetadata")
        if isinstance(metadata, dict):
            usage.update(metadata)
        for position, candidate in enumerate(packet.get("candidates", [])):
            if candidate.get("index", position) != 0:
                continue
            for part in candidate.get("content", {}).get("parts", []):
                # Preserve the original part boundaries and thought signatures
                # for the next model request. Neither is a transcript field.
                native.append(part)
                if part.get("thought"):
                    continue
                if "text" in part:
                    write(part["text"])
                if "functionCall" in part:
                    if finish:
                        raise ValueError
                    functions.append(part["functionCall"])
            reason = candidate.get("finishReason")
            if reason != "FINISH_REASON_UNSPECIFIED":
                finish = _finish(finish, reason)
    _stop(finish, ("STOP",))
    calls = [
        _call(f"function-{index}", fn["name"], fn.get("args", {}), key, _wire_id=fn.get("id"))
        for index, fn in enumerate(functions)
    ]
    return calls, {"_native": native}, dict(
        input_tokens=usage.get("promptTokenCount"),
        output_tokens=(
            token_count(usage.get("candidatesTokenCount"))
            + token_count(usage.get("thoughtsTokenCount"))
        ),
        cache_read_input_tokens=usage.get("cachedContentTokenCount"),
    )


_PARSERS = {"openai": _openai, "anthropic": _anthropic, "gemini": _gemini}


def reply(profile, chat, events):
    """Only complete tool input and public text may reach the local runner."""
    key = profile["apiKey"]
    tail = ""

    def write(text):
        nonlocal tail
        if not isinstance(text, str):
            raise ValueError
        if not text:
            return
        chat.acknowledge()
        pending = ""
        if key:
            # Even a gateway echo split between two chunks must not enter the journal.
            text, tail = (tail + text).replace(key, "〔密钥已隐藏〕"), ""
            for n in range(min(len(text), len(key) - 1), 0, -1):
                if text.endswith(key[:n]):
                    text, pending = text[:-n], text[-n:]
                    break
        chat._delta(chat.uid, text)
        tail = pending

    try:
        calls, extra, usage = _PARSERS[profile["protocol"]](events, write, key)
    except Exception:
        # No further chunk can complete this prefix. Keep the original failure
        # even if the output channel also closes while flushing partial text.
        if tail:
            with suppress(Exception):
                chat._delta(chat.uid, tail)
        raise
    if tail:
        chat._delta(chat.uid, tail)
    text = chat.texts.get(chat.uid, "")
    if not calls and not text.strip():
        raise PublicError("模型接口没有返回可显示的内容。")
    for name, amount in usage.items():
        if count := token_count(amount):
            total = chat.usage.get(name, 0) + count
            if total < 2**63:
                chat.usage[name] = total
    result = {"role": "assistant", "content": text}
    if calls:
        ids = [c.get("_wire_id", c["id"]) for c in calls]
        ids = [value for value in ids if value is not None]
        if not all(isinstance(i, str) and i.strip() for i in ids) or len(set(ids)) != len(ids):
            raise ValueError
        chat.acknowledge()
        result.update(tool_calls=calls, **extra)
    return result
