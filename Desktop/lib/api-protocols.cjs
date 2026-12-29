"use strict";

const { APIError, check, expect, object, output } = require("./api-common.cjs");

function messages(rows, gemini) {
  const key = gemini ? "parts" : "content";
  const out = [];
  for (const item of rows) {
    const role = item.role === "assistant" ? (gemini ? "model" : "assistant") : "user";
    const last = out.at(-1);
    if (!last || last.role !== role) out.push({ role, [key]: [] });
    const parts = out.at(-1)[key];
    if (item.role === "tool") {
      const { call, content } = item;
      const error = content.startsWith("错误：");
      if (gemini) {
        const response = { name: call.name, response: { [error ? "error" : "output"]: content } };
        if (call.id) response.id = call.id;
        parts.push({ functionResponse: response });
      } else {
        parts.push({ type: "tool_result", tool_use_id: call.id, content, is_error: error });
      }
    } else if (item.native) {
      // Some model versions require the original signed blocks with tool results.
      for (const part of item.native) parts.push(part);
    } else {
      parts.push(gemini ? { text: item.content } : { type: "text", text: item.content });
      for (const url of item.images || []) {
        const [meta, data] = url.split(",");
        const mimeType = meta.slice(5, -7);
        parts.push(gemini ? { inlineData: { mimeType, data } }
          : { type: "image", source: { type: "base64", media_type: mimeType, data } });
      }
    }
  }
  return out;
}

function payload(profile, model, rows, tools) {
  const { protocol, stream } = profile;
  if (protocol === "openai") {
    const body = {
      model, stream,
      messages: rows.map(row => row.role === "tool"
        ? { role: "tool", content: row.content, tool_call_id: row.call.id }
        : row.images ? {role: row.role, content: [{type: "text", text: row.content},
            ...row.images.map(url => ({type: "image_url", image_url: {url}}))]} : row),
    };
    if (stream) body.stream_options = { include_usage: true };
    if (tools.length) body.tools = tools.map(fn => ({ type: "function", function: fn }));
    return { path: "/chat/completions", body };
  }
  if (protocol === "anthropic") {
    const body = { model, max_tokens: profile.maxTokens, stream, messages: messages(rows, false) };
    if (tools.length) body.tools = tools.map(({ name, description, parameters }) =>
      ({ name, description, input_schema: parameters }));
    return { path: "/messages", body };
  }
  const method = stream ? "streamGenerateContent?alt=sse" : "generateContent";
  const id = model.replace(/^models\//, "").split("/").map(encodeURIComponent).join("/");
  const body = { contents: messages(rows, true) };
  if (tools.length) {
    body.tools = [{ functionDeclarations: tools.map(({ name, description, parameters }) =>
      ({ name, description, parametersJsonSchema: parameters })) }];
  }
  return { path: "/models/" + id + ":" + method, body };
}

function count(value) {
  return Number.isSafeInteger(value) && value >= 0 ? value : 0;
}

function finish(reason, allowed) {
  if (["length", "max_tokens", "MAX_TOKENS"].includes(reason)) {
    throw new APIError("模型达到单次输出上限，回复未完成。");
  }
  if (!allowed.includes(reason)) throw new APIError("模型回复未正常结束，请检查模型和接口协议。");
}

async function openai(events, write) {
  const parts = new Map();
  const usage = {};
  let stop, reasoning = "";
  for await (const event of events) {
    Object.assign(usage, event.usage);
    const choice = event.choices?.find((item, i) => (item.index ?? i) === 0);
    if (!choice) continue;
    const delta = choice.delta || choice.message || {};
    stop = choice.finish_reason || stop;
    if (!stop && choice.message && !delta.tool_calls?.length) stop = "stop";
    if (Array.isArray(delta.content)) {
      for (const part of delta.content) if (part.type === "text") write(part.text);
    } else if (delta.content) {
      write(delta.content);
    }
    if (typeof delta.reasoning_content === "string") reasoning += delta.reasoning_content;
    for (const [ordinal, item] of (delta.tool_calls || []).entries()) {
      const index = item.index ?? ordinal;
      expect(Number.isSafeInteger(index) && index >= 0);
      const entry = parts.get(index) || { id: "", name: "", json: "" };
      if (item.id) {
        expect(!entry.id || entry.id === item.id);
        entry.id = item.id;
      }
      const fn = item.function || {};
      if (fn.name) {
        expect(typeof fn.name === "string");
        if (entry.name !== fn.name) entry.name += fn.name;
      }
      if (fn.arguments != null) {
        expect(typeof fn.arguments === "string" || object(fn.arguments));
        entry.json += object(fn.arguments) ? JSON.stringify(fn.arguments) : fn.arguments;
      }
      parts.set(index, entry);
    }
  }
  finish(stop, parts.size ? ["tool_calls", "stop"] : ["stop"]);
  const calls = [...parts.keys()].sort((a, b) => a - b).map(index => {
    const { id, name, json } = parts.get(index);
    return { id, name, args: JSON.parse(json || "{}") };
  });
  const extra = {};
  if (calls.length) {
    extra.tool_calls = calls.map(({ id, name, args }) => ({
      id, type: "function", function: { name, arguments: JSON.stringify(args) },
    }));
    if (reasoning) extra.reasoning_content = reasoning;
  }
  return {
    calls, extra,
    usage: {
      inputTokens: count(usage.prompt_tokens),
      outputTokens: count(usage.completion_tokens),
      cachedTokens: count(usage.prompt_tokens_details?.cached_tokens || usage.prompt_cache_hit_tokens),
    },
  };
}

async function anthropic(events, write) {
  const blocks = new Map(), active = new Map(), usage = {};
  let stop, complete = false;
  for await (const event of events) {
    const { type, index, delta } = event;
    if (type === "message_start") {
      Object.assign(usage, event.message.usage);
    } else if (type === "content_block_start") {
      expect(Number.isSafeInteger(index) && index >= 0 && !blocks.has(index));
      const block = event.content_block;
      blocks.set(index, block);
      active.set(index, "");
      if (block.type === "text") write(block.text || "");
    } else if (type === "content_block_delta") {
      expect(active.has(index));
      const block = blocks.get(index);
      if (delta.type === "text_delta") {
        expect(block.type === "text");
        write(delta.text);
        block.text = (block.text || "") + delta.text;
      } else if (delta.type === "input_json_delta") {
        expect(block.type === "tool_use" && typeof delta.partial_json === "string");
        active.set(index, active.get(index) + delta.partial_json);
      } else if (delta.type === "thinking_delta") {
        block.thinking = (block.thinking || "") + delta.thinking;
      } else if (delta.type === "signature_delta") {
        block.signature = (block.signature || "") + delta.signature;
      }
    } else if (type === "content_block_stop") {
      expect(active.has(index));
      if (active.get(index)) blocks.get(index).input = JSON.parse(active.get(index));
      active.delete(index);
    } else if (type === "message_delta") {
      stop = delta.stop_reason || stop;
      Object.assign(usage, event.usage);
    } else if (type === "message_stop") {
      complete = true;
    } else if (type === "message" || (event.content && event.stop_reason)) {
      expect(!blocks.size && Array.isArray(event.content));
      for (const [i, block] of event.content.entries()) {
        blocks.set(i, block);
        if (block.type === "text") write(block.text);
      }
      stop = event.stop_reason;
      Object.assign(usage, event.usage);
      complete = true;
    }
  }
  expect(complete && !active.size);
  const native = [...blocks.keys()].sort((a, b) => a - b).map(index => blocks.get(index));
  const calls = native.filter(item => item.type === "tool_use")
    .map(item => ({ id: item.id, name: item.name, args: item.input }));
  finish(stop, calls.length ? ["tool_use"] : ["end_turn", "stop_sequence"]);
  return {
    calls, extra: { native },
    usage: {
      inputTokens: count(usage.input_tokens), outputTokens: count(usage.output_tokens),
      cachedTokens: count(usage.cache_read_input_tokens), writeTokens: count(usage.cache_creation_input_tokens),
    },
  };
}

async function gemini(events, write) {
  const native = [], calls = [], usage = {};
  let stop;
  for await (const event of events) {
    Object.assign(usage, event.usageMetadata);
    const candidate = event.candidates?.find((item, i) => (item.index ?? i) === 0);
    if (!candidate) continue;
    stop = candidate.finishReason || stop;
    for (const part of candidate.content?.parts || []) {
      native.push(part);
      if (part.thought) continue;
      if (part.text) write(part.text);
      const call = part.functionCall;
      if (call) calls.push({ id: call.id, name: call.name, args: call.args ?? {} });
    }
  }
  finish(stop, ["STOP"]);
  return {
    calls, extra: { native },
    usage: {
      inputTokens: count(usage.promptTokenCount),
      outputTokens: count(usage.candidatesTokenCount) + count(usage.thoughtsTokenCount),
      cachedTokens: count(usage.cachedContentTokenCount),
    },
  };
}

const parsers = { openai, anthropic, gemini };

async function parse(profile, events, signal, onText) {
  const shown = output(profile.apiKey, onText, signal);
  let result;
  try {
    result = await parsers[profile.protocol](events, shown.write);
  } catch (error) {
    // A truncated stream can still end in ordinary text matching a key prefix.
    if (!signal?.aborted && error?.name !== "AbortError") {
      try { shown.finish(); } catch { /* Preserve the original stream error. */ }
    }
    throw error;
  }
  check(signal);
  const { calls, extra, usage } = result;
  const content = shown.finish();
  if (!calls.length && !content.trim()) throw new APIError("模型没有返回可显示的回复。");
  // Validate the entire batch before executing even its first operation.
  const ids = new Set();
  for (const call of calls) {
    expect(object(call.args) && typeof call.name === "string" && call.name.trim());
    if (profile.protocol !== "gemini" || call.id != null) {
      expect(typeof call.id === "string" && call.id.trim() && !ids.has(call.id));
      ids.add(call.id);
    }
    if (profile.apiKey && JSON.stringify(call.args).includes(JSON.stringify(profile.apiKey).slice(1, -1))) {
      throw new APIError("接口在工具参数中返回了密钥，本次调用没有执行。");
    }
  }
  return { message: { role: "assistant", content, ...extra }, calls, usage };
}

module.exports = { payload, parse };
