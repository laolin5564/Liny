"use strict";

const { APIError, check, failure, object, redact, modelID } = require("./api-common.cjs");
const { packets } = require("./api-http.cjs");

const printable = value => typeof value === "string" && value.trim() && !/[\p{C}\p{Zl}\p{Zp}]/u.test(value);

function validateModel(value) {
  const id = typeof value === "string" ? value.trim() : "";
  if (!modelID(id)) throw new APIError("模型 ID 无效，请检查名称、路径和版本标签。");
  return id;
}

function modelTitle(titles, id, key = "") {
  if (!object(titles) || id === "__proto__" || id === "constructor" || id === "prototype") return id;
  const label = Object.getOwnPropertyDescriptor(titles, id)?.value;
  return printable(label) && !(key && label.includes(key)) ? label.trim() : id;
}

function address(value) {
  const base = value.trim().replace(/\/+$/, "");
  try {
    const authority = base.match(/^https?:\/\/([^/]+)/i)?.[1];
    if (!authority || authority.endsWith(":") || /[\p{C}\s\\?#@]/u.test(base)) throw new Error();
    const url = new URL(base);
    if (!url.hostname || url.username || url.password || url.port === "0") throw new Error();
  } catch {
    throw new APIError("请填写 HTTP 或 HTTPS 根地址，去掉账号、密码、查询参数和片段。");
  }
  return base;
}

function validate(profile, { requireModels = true } = {}) {
  if (!object(profile) || ["id", "title", "baseURL", "protocol"].some(k => typeof profile[k] !== "string")) {
    throw new APIError("模型提供商配置不完整。");
  }
  const id = profile.id.trim(), title = profile.title.trim(), protocol = profile.protocol.trim();
  if (!/^[a-z][a-z0-9_-]*$/.test(id)) {
    throw new APIError("提供商 ID 以小写字母开头，可使用小写字母、数字、下划线和短横线。");
  }
  if (!printable(title)) throw new APIError("请输入单行显示名称。");
  if (!["openai", "anthropic", "gemini"].includes(protocol)) {
    throw new APIError("请选择 OpenAI、Anthropic 或 Gemini 协议。");
  }
  const { apiKey = "", models = [], stream = true, tools = true, maxTokens = 8192 } = profile;
  if (typeof apiKey !== "string" || !/^[!-~]*$/.test(apiKey.trim())) {
    throw new APIError("API 密钥含有空格或无效字符，请重新粘贴。");
  }
  if (typeof stream !== "boolean" || typeof tools !== "boolean") {
    throw new APIError("请检查流式回复和工具调用设置。");
  }
  if (!Array.isArray(models) || (requireModels && models.length === 0)) {
    throw new APIError("请添加至少一个模型 ID。");
  }
  const result = {
    id, title, baseURL: address(profile.baseURL), protocol, apiKey: apiKey.trim(),
    models: [...new Set(Array.from(models, validateModel))], stream, tools,
  };
  const titles = Object.getOwnPropertyDescriptor(profile, "modelTitles")?.value;
  if (object(titles)) {
    const selected = {};
    for (const model of result.models) {
      const label = modelTitle(titles, model, result.apiKey);
      if (label !== model) selected[model] = label;
    }
    if (Object.keys(selected).length) result.modelTitles = selected;
  }
  if (protocol === "anthropic") {
    if (!Number.isSafeInteger(maxTokens) || maxTokens < 1) throw new APIError("最大输出 token 数应为正整数。");
    result.maxTokens = maxTokens;
  }
  return result;
}

// Discovery is explicit. Saved models also work with endpoints lacking GET /models.
async function directory(profile, { signal } = {}) {
  check(signal);
  const cfg = validate({ ...profile, models: [] }, { requireModels: false });
  const gemini = cfg.protocol === "gemini";
  const found = new Map(), seen = new Set();
  let cursor = "";
  try {
    while (!seen.has(cursor)) {
      check(signal);
      seen.add(cursor);
      const paging = gemini ? "?pageToken=" : "?after_id=";
      const path = "/models" + (cursor ? paging + encodeURIComponent(cursor) : "");
      let page;
      for await (const packet of packets(cfg, path, null, signal)) page = packet;
      const rows = gemini ? page?.models : page?.data;
      if (!Array.isArray(rows)) throw new APIError("未识别模型目录，可以手动添加模型 ID。");
      for (const row of rows) {
        if (!object(row)) continue;
        const methods = row.supportedGenerationMethods;
        if (gemini && Array.isArray(methods) && !methods.includes("generateContent")) continue;
        const raw = gemini ? row.name : row.id;
        if (typeof raw !== "string") continue;
        const id = gemini ? raw.trim().replace(/^models\//, "") : raw.trim();
        if (!modelID(id) || found.has(id) || (cfg.apiKey && id.includes(cfg.apiKey))) continue;
        const label = gemini ? row.displayName : row.display_name || row.name;
        const title = printable(label) && !(cfg.apiKey && label.includes(cfg.apiKey)) ? label.trim() : id;
        found.set(id, { id, title });
      }
      cursor = gemini ? page.nextPageToken :
        cfg.protocol === "anthropic" && page.has_more === true ? page.last_id : null;
      if (!cursor || typeof cursor !== "string" || (cfg.apiKey && cursor.includes(cfg.apiKey))) break;
    }
    return [...found.values()];
  } catch (error) {
    throw failure(error, signal);
  }
}

async function run({
  profile, model = "", prompt, images = [], history = [], cwd, mode = "ask", signal,
  onText = () => {}, onStep = () => {},
}) {
  const { payload, parse } = require("./api-protocols.cjs");
  const { projectTools } = require("./api-tools.cjs");
  check(signal);
  const cfg = validate(profile, { requireModels: !model });
  const selected = model ? validateModel(model) : cfg.models[0];
  if (typeof prompt !== "string" || !prompt.trim()) throw new APIError("请输入消息。");
  if (!["ask", "edit", "agent"].includes(mode)) throw new APIError("请选择问答、编辑或开发模式。");
  if (!Array.isArray(history)) throw new APIError("无法读取历史对话。");
  // Never forward stored IDs, private reasoning, hidden roles or raw tool transcripts.
  const messages = history.filter(m => ["user", "assistant"].includes(m?.role) &&
      typeof m.content === "string" && m.content.trim())
    .map(m => ({ role: m.role, content: redact(m.content, cfg.apiKey) }));
  messages.push({ role: "user", content: redact(prompt, cfg.apiKey), ...(images.length ? {images} : {}) });
  const tools = cfg.tools && cwd ? await projectTools({ cwd, mode, signal, onStep, key: cfg.apiKey }) : null;
  const usage = { inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0 };
  let text = "";
  try {
    for (;;) {
      check(signal);
      const { path, body } = payload(cfg, selected, messages, tools?.schemas() || []);
      let first = true;
      const answer = await parse(cfg, packets(cfg, path, body, signal), signal, value => {
        const delta = first && text ? "\n\n" + value : value;
        first = false;
        text += delta;
        onText(delta);
      });
      for (const field of Object.keys(usage)) usage[field] += answer.usage[field] || 0;
      check(signal);
      if (!answer.calls.length) return { text, usage };
      if (!tools) throw new APIError("接口返回了工具调用，请检查项目目录和工具设置。");
      messages.push(answer.message);
      for (const call of answer.calls) {
        check(signal);
        const content = await tools.call(call.name, call.args);
        check(signal);
        messages.push({ role: "tool", content, call });
      }
    }
  } catch (error) {
    throw failure(error, signal);
  }
}

module.exports = { validate, directory, run, modelTitle };
