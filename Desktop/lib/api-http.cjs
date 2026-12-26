"use strict";

const http = require("node:http");
const https = require("node:https");
const tls = require("node:tls");
const { APIError, check, expect, object } = require("./api-common.cjs");

function headers(profile, body) {
  const values = { Accept: "application/json" };
  if (body) {
    values["Content-Type"] = "application/json";
    values["Content-Length"] = Buffer.byteLength(body);
    if (profile.stream) values.Accept = "text/event-stream, application/json";
  }
  if (profile.protocol === "anthropic") values["anthropic-version"] = "2023-06-01";
  if (profile.apiKey) {
    if (profile.protocol === "anthropic") values["x-api-key"] = profile.apiKey;
    else if (profile.protocol === "gemini") values["x-goog-api-key"] = profile.apiKey;
    else values.Authorization = "Bearer " + profile.apiKey;
  }
  return values;
}

function statusError(status) {
  let detail = "请检查模型服务状态。";
  if (status >= 300 && status < 400) detail = "接口返回重定向，请填写最终的 API 地址。";
  if (status === 401 || status === 403) detail = "请检查密钥和模型访问权限。";
  if (status === 404) detail = "请检查 API 地址、版本前缀和模型 ID。";
  if (status === 400 || status === 422) detail = "请检查协议、模型、工具和流式回复设置。";
  if (status === 429) detail = "请求过于频繁或额度不足，请检查账户。";
  return new APIError("模型接口请求失败（HTTP " + status + "）。" + detail);
}

function request(profile, path, payload, signal) {
  check(signal);
  const url = new URL(profile.baseURL + path);
  const secure = url.protocol === "https:";
  const body = payload ? JSON.stringify(payload) : undefined;
  const options = {
    method: body ? "POST" : "GET", headers: headers(profile, body), signal, agent: false,
  };
  if (secure) {
    options.rejectUnauthorized = true;
    // Use machine roots alongside Node's usual trust store on supported runtimes.
    if (typeof tls.getCACertificates === "function") {
      options.ca = [...new Set([...tls.getCACertificates(), ...tls.getCACertificates("system")])];
    }
  }
  // Native HTTP keeps redirects and credentials under the caller's control.
  return new Promise((resolve, reject) => {
    const client = (secure ? https : http).request(url, options, resolve);
    client.once("error", reject);
    client.end(body);
  });
}

function parsed(value) {
  try {
    return JSON.parse(value);
  } catch {
    throw new APIError("模型服务返回了无法解析的 JSON，请检查接口地址和协议。");
  }
}

function valid(packet) {
  expect(object(packet) && !packet.error && packet.type !== "error");
  return packet;
}

// Servers sometimes ignore stream=true. Decide from the first nonempty byte.
// setEncoding carries partial UTF-8 sequences across TCP and chunk boundaries.
async function* decode(response, signal) {
  response.setEncoding("utf8");
  let plain;
  let buffer = "";
  let partial = "";
  for await (const chunk of response) {
    check(signal);
    buffer += chunk;
    if (plain === undefined) {
      buffer = buffer.trimStart();
      if (!buffer) continue;
      plain = buffer.startsWith("{") || buffer.startsWith("[");
    }
    if (plain) continue;
    let end;
    while ((end = buffer.indexOf("\n")) >= 0) {
      const line = buffer.slice(0, end).trim();
      buffer = buffer.slice(end + 1);
      if (!line) {
        expect(!partial);
        continue;
      }
      if (!line.startsWith("data:")) continue;
      const row = partial + line.slice(5).trim();
      if (row === "[DONE]") return;
      if (!row) continue;
      let event;
      try {
        event = JSON.parse(row);
      } catch {
        // SSE permits multiple data lines in a single event.
        partial = row + "\n";
        continue;
      }
      partial = "";
      yield valid(event);
    }
  }
  check(signal);
  if (plain) {
    const data = parsed(buffer);
    for (const item of Array.isArray(data) ? data : [data]) yield valid(item);
    return;
  }
  if (buffer.startsWith("data:")) {
    const row = partial + buffer.slice(5).trim();
    if (row !== "[DONE]") yield valid(parsed(row));
  } else {
    expect(!partial);
  }
}

async function* packets(profile, path, body, signal) {
  let response;
  try {
    response = await request(profile, path, body, signal);
    check(signal);
    if (response.statusCode !== 200) throw statusError(response.statusCode);
    yield* decode(response, signal);
  } catch (error) {
    check(signal);
    if (error instanceof APIError) throw error;
    if (/CERT|TLS|SSL|UNABLE_TO_VERIFY/.test(error.code || "")) {
      throw new APIError("无法验证模型接口的 TLS 证书，请检查域名和受信任证书。");
    }
    throw new APIError("无法连接模型接口或连接已中断，请检查地址、网络和服务状态。");
  } finally {
    response?.destroy();
  }
}

module.exports = { packets };
