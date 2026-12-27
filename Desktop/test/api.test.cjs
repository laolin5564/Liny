"use strict";

// All transport tests use ephemeral loopback services, local fixtures and fake keys.
const { test } = require("node:test");
const assert = require("node:assert/strict");
const { randomUUID } = require("node:crypto");
const { once } = require("node:events");
const fs = require("node:fs/promises");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const { validate, directory, run } = require("../lib/api.cjs");

const chunk = (delta, reason) => ({ choices: [{ index: 0, delta, finish_reason: reason }] });
const answer = content => ({ choices: [{ message: { role: "assistant", content }, finish_reason: "stop" }] });
const tool = (id, name, args) => ({ id, type: "function", function: { name, arguments: JSON.stringify(args) } });
const sse = (...events) => events.map(e => "data: " + (typeof e === "string" ? e : JSON.stringify(e)) + "\r\n\r\n").join("");
const profile = { id: "demo-local", title: "本地模型", protocol: "openai",
  baseURL: "https://model.invalid/v1", models: ["owner/model:tag"] };

async function fixture(t, protocol = "openai") {
  const cwd = await fs.mkdtemp(path.join(os.tmpdir(), "Liny API 测试 "));
  const requests = [], replies = [];
  const server = http.createServer(async (req, res) => {
    let incoming = "";
    req.setEncoding("utf8");
    for await (const chunk of req) incoming += chunk;
    requests.push({ method: req.method, path: req.url, headers: req.headers, body: incoming && JSON.parse(incoming) });
    const next = replies.shift();
    if (typeof next === "function") return next(res);
    if (!next) return res.writeHead(500).end();
    res.setHeader("Content-Type", typeof next === "string" ? "text/event-stream" : "application/json");
    res.end(typeof next === "string" ? next : JSON.stringify(next));
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(async () => {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
    await fs.rm(cwd, { recursive: true, force: true });
  });
  const apiKey = "fixture-" + randomUUID();
  const config = { ...profile, protocol, apiKey, baseURL: "http://127.0.0.1:" + server.address().port + "/gateway/v1/" };
  const deltas = [], steps = [];
  const send = opts => run({ prompt: "执行样例任务", profile: config, cwd, mode: "ask",
    onText: value => deltas.push(value), onStep: value => steps.push(value), ...opts });
  return { requests, replies, config, cwd, send, deltas, steps, apiKey };
}

test("normalization, optional credentials, Anthropic limits and ID syntax", () => {
  const value = validate({ ...profile, id: " deepseek ", title: " 试用 ", baseURL: " http://[::1]:8090/v1/ ",
    models: ["Org/model:1", "Org/model:1", "test[1m]"], unknown: true });
  assert.deepEqual(value, {
    id: "deepseek", title: "试用", protocol: "openai", baseURL: "http://[::1]:8090/v1", stream: true,
    models: ["Org/model:1", "test[1m]"], tools: true, apiKey: "",
  });
  assert.deepEqual(validate({ ...profile, models: [] }, { requireModels: false }).models, []);
  assert.equal(validate({ ...profile, protocol: "anthropic" }).maxTokens, 8192);
  assert.equal(validate({ ...profile, protocol: "anthropic", maxTokens: 1024 }).maxTokens, 1024);
  assert.ok(!("maxTokens" in validate({ ...profile, protocol: "gemini", maxTokens: 100 })));
  for (const [field, invalid] of Object.entries({
    id: ["X", "1demo", "vendor/name", "..", ""], title: ["", "A\nB"], protocol: ["invalid"],
    models: [[], ["owner/../tag"], ["a//b"], ["bad?query"], [null], "name"],
    apiKey: ["fixture-private\nsecret", "中文"], stream: ["true"], tools: [1],
    baseURL: ["file:///tmp", "https://", "http:host", "https://host:99999", "http://host:0", "http://a:\\path",
      "http://host#fragment", "https://host?v=fixture-private", "http://u:fixture-private@example.test/", "http://host:"],
  })) {
    for (const bad of invalid) assert.throws(() => validate({ ...profile, [field]: bad }),
      error => /[\u4e00-\u9fa5]/.test(error.message) && !error.message.includes("fixture-private"));
  }
  for (const maxTokens of [null, true, 0, -5, 1.5]) {
    assert.throws(() => validate({ ...profile, protocol: "anthropic", maxTokens }), /正整数/);
  }
});

test("model titles preserve only selected printable labels and never enter protocol payloads", () => {
  const { payload } = require("../lib/api-protocols.cjs");
  const id = profile.models[0], apiKey = "fixture-private";
  const modelTitles = {
    __proto__: { inherited: "原型名称" },
    [id]: "  推理模型 🌿  ", removed: "未选择", same: " same ", blank: " ", number: 3,
    secret: "模型 " + apiKey, line: "名称\n", hidden: "名\u202e称", object: { title: "对象" },
    ["__proto__"]: "原型", constructor: "构造", prototype: "属性",
    get getter() { throw Error("不应访问"); },
  };
  const models = [" " + id + " ", id, "same", "blank", "number", "secret", "line", "hidden", "object",
    "__proto__", "constructor", "prototype", "inherited", "getter"];
  for (const protocol of ["openai", "anthropic", "gemini"]) {
    const cfg = validate({ ...profile, protocol, apiKey: " " + apiKey + " ", models, modelTitles });
    assert.deepEqual(cfg.modelTitles, { [id]: "推理模型 🌿" });
    const request = payload(cfg, cfg.models[0], [], []);
    if (protocol === "gemini") assert.match(request.path, /^\/models\/owner\/model%3Atag:/);
    else assert.equal(request.body.model, id);
    assert.ok(!JSON.stringify(request).includes("推理模型"));
  }
  for (const titles of [undefined, null, [], "名称", { [id]: id }, { extra: "不保留" }]) {
    assert.ok(!Object.hasOwn(validate({ ...profile, modelTitles: titles }), "modelTitles"));
  }
});

test("explicit model discovery, pagination and provider-specific headers", async t => {
  const { requests, replies, config, apiKey } = await fixture(t);
  replies.push(
    { data: [{ id: "owner/model:v1", name: "样例" }, { id: "owner/model:v1" }, {}, { id: "../bad" },
      { id: apiKey }, { id: "other", name: apiKey }] },
    { data: [{ id: "a", display_name: "模型 A" }], has_more: true, last_id: "a/b" },
    { data: [{ id: "b" }] },
    { models: [{ name: "models/embed", supportedGenerationMethods: ["embedContent"] },
      { name: "models/demo", displayName: "生成模型", supportedGenerationMethods: ["generateContent"] }], nextPageToken: "a&b" },
    { models: [{ name: "models/demo-2" }], nextPageToken: "a&b" },
  );
  assert.deepEqual(await directory(config), [{ id: "owner/model:v1", title: "样例" }, { id: "other", title: "other" }]);
  assert.deepEqual(await directory({ ...config, protocol: "anthropic" }), [{ id: "a", title: "模型 A" }, { id: "b", title: "b" }]);
  assert.deepEqual(await directory({ ...config, protocol: "gemini" }),
    [{ id: "demo", title: "生成模型" }, { id: "demo-2", title: "demo-2" }]);
  assert.equal(requests.length, 5);
  assert.equal(requests[0].headers.authorization, "Bearer " + apiKey);
  assert.equal(requests[2].path, "/gateway/v1/models?after_id=a%2Fb");
  assert.equal(requests[4].path, "/gateway/v1/models?pageToken=a%26b");
  for (const [i, req] of requests.entries()) {
    assert.equal(req.method, "GET");
    assert.ok(!req.path.includes(apiKey));
    if (i) {
      assert.equal(req.headers.authorization, undefined);
      assert.equal(req.headers[i < 3 ? "x-api-key" : "x-goog-api-key"], apiKey);
    }
  }
});

test("OpenAI stream renders before completion, assembles tool fragments and redacts split credentials", { timeout: 5000 }, async t => {
  const { send, cwd, requests, replies, steps, deltas, apiKey } = await fixture(t);
  let release;
  const received = new Promise(resolve => { release = resolve; });
  const first = { index: 0, id: "write", function: { name: "write_", arguments: '{"path":"sample",' } };
  const last = { index: 0, function: { name: "file", arguments: '"content":"蓝色"}' } };
  replies.push(async res => {
    res.writeHead(200, { "Content-Type": "text/event-stream" });
    const data = Buffer.from(": ping\n\n" + sse(chunk({ content: "先写入" })));
    const split = data.indexOf(Buffer.from("写")) + 1;
    res.write(data.subarray(0, split));
    setImmediate(() => res.write(data.subarray(split)));
    await received;
    res.end(sse(chunk({ tool_calls: [first], reasoning_content: "internal-only" }), chunk({ tool_calls: [last] }, "tool_calls"),
      { choices: [], usage: { prompt_tokens: 12, completion_tokens: 3 } }, "[DONE]"));
  }, sse(chunk({ content: "结果" + apiKey.slice(0, 10) }), chunk({ content: apiKey.slice(10) + "已保存" }, "stop"),
    { choices: [], usage: { prompt_tokens: 21, completion_tokens: 5, prompt_tokens_details: { cached_tokens: 7 } } }, "[DONE]"));
  const history = [
    { role: "user", content: "旧问题" }, { role: "assistant", content: "旧回答", reasoning_content: "never copied" },
    { role: "system", content: "hidden-role" },
  ];
  const result = await send({ mode: "edit", history, onText(value) { deltas.push(value); release(); } });
  assert.equal(await fs.readFile(path.join(cwd, "sample"), "utf8"), "蓝色");
  assert.equal(requests.length, 2);
  assert.equal(requests[0].path, "/gateway/v1/chat/completions");
  assert.equal(requests[0].body.stream_options.include_usage, true);
  assert.equal(requests[0].body.model, "owner/model:tag");
  assert.deepEqual(requests[0].body.messages.slice(0, 2), [history[0], { role: "assistant", content: "旧回答" }]);
  assert.equal(requests[0].body.messages.length, 3);
  assert.equal(requests[1].body.messages.at(-2).reasoning_content, "internal-only");
  assert.equal(requests[1].body.messages.at(-1).tool_call_id, "write");
  assert.match(requests[1].body.messages.at(-1).content, /已写入/);
  assert.deepEqual(result.usage, { inputTokens: 33, outputTokens: 8, cachedTokens: 7, writeTokens: 0 });
  assert.equal(result.text, deltas.join(""));
  assert.match(result.text, /先写入[\s\S]*结果〔密钥已隐藏〕已保存/);
  assert.match(steps.join(""), /写入文件/);
  assert.ok(!JSON.stringify([result, deltas, steps]).includes("internal-only"));
  assert.ok(!JSON.stringify([result, deltas, steps, ...requests.map(item => item.body)]).includes(apiKey));
});

test("truncated replies retain ordinary text after split secrets without executing tools", async t => {
  const { send, config, replies, requests, cwd, deltas, steps } = await fixture(t);
  config.apiKey = "fake-ABC1";
  const call = tool("stale", "write_file", { path: "stale", content: "unwanted" });
  for (const [reason, error] of [["length", /单次输出上限/], [undefined, /未正常结束/]]) {
    replies.push(sse(chunk({ content: "结果fake-" }), chunk({ content: "ABC1，末尾f" }),
      chunk({ content: "a", tool_calls: [call] }, reason)));
    await assert.rejects(send({ mode: "edit" }), error);
    assert.equal(deltas.splice(0).join(""), "结果〔密钥已隐藏〕，末尾fa");
  }
  assert.equal(requests.length, 2);
  assert.deepEqual(steps, []);
  assert.deepEqual(await fs.readdir(cwd), []);
});

test("interrupted streams preserve transport errors and never retry a failed text callback", async () => {
  const { parse } = require("../lib/api-protocols.cjs");
  const config = { ...profile, apiKey: "fake-ABC1" };
  const failure = new Error("断流");
  async function* interrupted() {
    yield chunk({ content: "片段fa" });
    throw failure;
  }
  const deltas = [];
  await assert.rejects(parse(config, interrupted(), undefined, value => deltas.push(value)), e => e === failure);
  assert.deepEqual(deltas, ["片段", "fa"]);
  let attempts = 0;
  await assert.rejects(parse(config, interrupted(), undefined, () => {
    attempts++;
    throw new Error("接收失败");
  }), /接收失败/);
  assert.equal(attempts, 1);
  await assert.rejects(parse(config, interrupted(), undefined, value => {
    if (value === "fa") throw new Error("末尾接收失败");
  }), e => e === failure);
});

test("ordinary JSON without credentials or a workspace can directly address an unlisted model", async t => {
  const { send, requests, replies, config } = await fixture(t);
  Object.assign(config, { stream: false, apiKey: "", tools: false });
  replies.push(answer("收到"));
  const result = await send({ model: "vendor/family:latest", cwd: undefined });
  assert.equal(result.text, "收到");
  assert.equal(requests.length, 1);
  assert.equal(requests[0].headers.authorization, undefined);
  assert.equal(requests[0].body.model, "vendor/family:latest");
  assert.equal(requests[0].body.stream, false);
  assert.equal(requests[0].body.stream_options, undefined);
  assert.equal(requests[0].body.tools, undefined);
});

test("Anthropic streaming tool JSON is committed only after message_stop, then ordinary response", async t => {
  const { send, config, cwd, requests, replies, apiKey, deltas } = await fixture(t, "anthropic");
  config.maxTokens = 4096;
  await fs.writeFile(path.join(cwd, "example"), "这里是样例");
  replies.push(sse(
    { type: "message_start", message: { usage: { input_tokens: 10, cache_creation_input_tokens: 5 } } },
    { type: "content_block_start", index: 0, content_block: { type: "thinking", thinking: "" } },
    { type: "content_block_delta", index: 0, delta: { type: "thinking_delta", thinking: "internal-only" } },
    { type: "content_block_delta", index: 0, delta: { type: "signature_delta", signature: "private-sig" } },
    { type: "content_block_stop", index: 0 },
    { type: "content_block_start", index: 1, content_block: { type: "tool_use", id: "t1", name: "read_file", input: {} } },
    { type: "content_block_delta", index: 1, delta: { type: "input_json_delta", partial_json: '{"path":' } },
    { type: "content_block_delta", index: 1, delta: { type: "input_json_delta", partial_json: '"example"}' } },
    { type: "content_block_stop", index: 1 },
    { type: "message_delta", delta: { stop_reason: "tool_use" }, usage: { output_tokens: 3 } },
    { type: "message_stop" }),
  { type: "message", content: [{ type: "text", text: "读好了" }], stop_reason: "end_turn", usage: { input_tokens: 4, output_tokens: 2 } });
  const result = await send({ history: [{ role: "user", content: "问题" }, { role: "assistant", content: "回答" }] });
  assert.equal(result.text, "读好了");
  assert.equal(deltas.join(""), "读好了");
  assert.deepEqual(result.usage, { inputTokens: 14, outputTokens: 5, cachedTokens: 0, writeTokens: 5 });
  const { headers, body } = requests[0];
  assert.equal(requests[0].path, "/gateway/v1/messages");
  assert.equal(headers["x-api-key"], apiKey);
  assert.equal(headers["anthropic-version"], "2023-06-01");
  assert.equal(body.max_tokens, 4096);
  assert.ok(body.tools[0].input_schema);
  assert.deepEqual(body.messages[1], { role: "assistant", content: [{ type: "text", text: "回答" }] });
  assert.equal(requests[1].body.messages.at(-2).content[0].signature, "private-sig");
  assert.deepEqual(requests[1].body.messages.at(-1).content[0], {
    type: "tool_result", tool_use_id: "t1", content: "这里是样例", is_error: false,
  });
});

test("Gemini signed multi-call parts, prior assistant role and nonstream endpoint", async t => {
  const { send, requests, replies, config, apiKey } = await fixture(t, "gemini");
  config.models = ["models/demo"];
  const parts = [
    { thought: true, text: "hidden-thought" },
    { thoughtSignature: "private-sig", functionCall: { name: "list_directory", args: {}, id: "f1" } },
    { functionCall: { name: "read_file", args: { path: "missing" } } },
  ];
  replies.push(sse({ candidates: [{ content: { parts }, finishReason: "STOP" }] }),
    sse({ candidates: [{ content: { parts: [{ text: "已经" }] } }] },
      { candidates: [{ content: { parts: [{ text: "核对" }] }, finishReason: "STOP" }],
        usageMetadata: { promptTokenCount: 14, thoughtsTokenCount: 5, candidatesTokenCount: 4, cachedContentTokenCount: 2 } }),
    { candidates: [{ content: { parts: [{ text: "普通回复" }] }, finishReason: "STOP" }] });
  const result = await send({ history: [{ role: "user", content: "问题" }, { role: "assistant", content: "回答" }] });
  assert.equal(result.text, "已经核对");
  assert.deepEqual(result.usage, { inputTokens: 14, outputTokens: 9, cachedTokens: 2, writeTokens: 0 });
  assert.equal(requests[0].path, "/gateway/v1/models/demo:streamGenerateContent?alt=sse");
  assert.equal(requests[0].headers["x-goog-api-key"], apiKey);
  assert.equal(requests[0].body.contents[1].role, "model");
  assert.ok(requests[0].body.tools[0].functionDeclarations[0].parametersJsonSchema);
  const second = requests[1].body.contents;
  assert.deepEqual(second.at(-2), { role: "model", parts });
  const [first, last] = second.at(-1).parts.map(p => p.functionResponse);
  assert.deepEqual(first, { id: "f1", name: "list_directory", response: { output: "空目录。" } });
  assert.ok(last.response.error);
  assert.ok(!("id" in last));
  config.stream = false;
  assert.equal((await send()).text, "普通回复");
  assert.equal(requests[2].path, "/gateway/v1/models/demo:generateContent");
});

test("server errors and redirects never leak credentials or repeat a request", async t => {
  const { send, config, requests, replies, apiKey } = await fixture(t);
  for (const status of [302, 401, 403, 404, 422, 429, 500]) {
    replies.push(res => res.writeHead(status, { Location: "/must-not-follow" }).end(apiKey));
    await assert.rejects(directory(config), err => err.message.includes(String(status)) && !err.message.includes(apiKey));
  }
  replies.push({ error: { details: apiKey } }, "data: invalid-" + apiKey + "\n\n");
  for (let i = 0; i < 2; i++) {
    await assert.rejects(send(), err => !String(err).includes(apiKey) && !String(err).includes(config.baseURL));
  }
  assert.equal(requests.length, 9);
  assert.ok(!requests.some(req => req.path.includes("must-not-follow")));
});

test("incomplete, duplicate and unsolicited tool batches never modify the project", async t => {
  const { send, config, replies, cwd, apiKey } = await fixture(t);
  const call = tool("op-1", "write_file", { path: "stale", content: "unwanted" });
  replies.push(
    sse(chunk({ tool_calls: [call] })),
    sse(chunk({ tool_calls: [call] }, "length"), "[DONE]"),
    sse(chunk({ tool_calls: [call, call] }, "tool_calls")),
    sse(chunk({ tool_calls: [call] }, "tool_calls"), { error: apiKey }),
    sse(chunk({ tool_calls: [call, tool("op-2", "write_file", { path: "unsafe", content: apiKey })] }, "tool_calls")),
  );
  for (let count = replies.length; count > 0; count--) await assert.rejects(send({ mode: "edit" }));
  assert.equal(replies.length, 0);
  config.apiKey = 'fixture-"quoted\\value';
  replies.push(sse(chunk({ tool_calls: [tool("write", "write_file",
    { path: "unsafe", content: config.apiKey })] }, "tool_calls")));
  await assert.rejects(send({ mode: "edit" }), /密钥/);
  config.apiKey = apiKey;
  config.protocol = "anthropic";
  replies.push(sse(
    { type: "content_block_start", index: 0, content_block: {
      type: "tool_use", id: "op-1", name: "write_file", input: { path: "stale", content: "incomplete" } } },
    { type: "content_block_stop", index: 0 }, { type: "message_delta", delta: { stop_reason: "tool_use" } }));
  await assert.rejects(send({ mode: "edit" }));
  config.protocol = "openai";
  config.tools = false;
  replies.push(sse(chunk({ tool_calls: [call] }, "tool_calls")));
  await assert.rejects(send(), /工具/);
  assert.deepEqual(await fs.readdir(cwd), []);
});

test("abort while waiting for headers, while streaming, and before a directory request", { timeout: 4000 }, async t => {
  const { send, config, replies, requests, apiKey, cwd } = await fixture(t);
  const ctrl = new AbortController();
  replies.push(() => ctrl.abort(apiKey));
  await assert.rejects(directory(config, { signal: ctrl.signal }), error =>
    error.name === "AbortError" && !error.message.includes(apiKey));
  await assert.rejects(directory(config, { signal: ctrl.signal }), { name: "AbortError" });
  const live = new AbortController();
  replies.push(res => res.write(sse(chunk({ content: "部分fi" }))));
  const received = [];
  await assert.rejects(send({ signal: live.signal, onText(value) { received.push(value); live.abort(); } }),
    { name: "AbortError" });
  assert.deepEqual(received, ["部分"]);
  const beforeWrite = new AbortController();
  const call = tool("none", "write_file", { path: "stale", content: "unwanted" });
  replies.push(sse(chunk({ tool_calls: [call] }, "tool_calls")));
  await assert.rejects(send({ mode: "edit", signal: beforeWrite.signal, onStep() { beforeWrite.abort(); } }),
    { name: "AbortError" });
  assert.equal(requests.length, 3);
  assert.deepEqual(await fs.readdir(cwd), []);
});
