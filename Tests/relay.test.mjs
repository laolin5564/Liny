// node --test Tests/relay.test.mjs
// The shipped browser bridge and an independent HTTP peer both use the real
// relay on a loopback-only, kernel-assigned port. All keys exist only in memory.
import assert from "node:assert/strict";
import { createCipheriv, createDecipheriv, createHash, randomBytes, webcrypto } from "node:crypto";
import { EventEmitter, once } from "node:events";
import { copyFileSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { request } from "node:http";
import { tmpdir } from "node:os";
import { join, sep } from "node:path";
import test from "node:test";
import { pathToFileURL } from "node:url";
import { runInNewContext } from "node:vm";
import { relay, serve } from "../Relay/server.mjs";
import { configure } from "../Relay/setup.mjs";

const assets = new URL("../Mobile/", import.meta.url);
const hash = (data) => createHash("sha256").update(data).digest("hex");
const device = () => {
  const key = randomBytes(32);
  return { key, token: key.toString("base64url"), channel: hash(key) };
};
const channels = (devices) => devices.map((d) => d.channel);

test("a fresh self-hosted relay uses only the verifier, supports rotation and rejects partial TLS settings", async t => {
  const folder = mkdtempSync(join(tmpdir(), "Liny 配置 "));
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  const file = join(folder, "private", "host.sha256");
  const env = { PORT: "0", MINICODE_DIGEST: file };
  const a = device().token, b = device().token;
  assert.throws(() => serve(env), /密钥摘要/);
  assert.throws(() => configure(a, file), /密钥摘要/);
  configure(hash(a), file);
  assert.throws(() => configure(b, file), /密钥摘要/);
  assert.equal(readFileSync(file, "utf8").trim(), hash(a));
  assert.throws(() => serve({ ...env, LINY_TLS_CERT: "missing" }), /LINY_TLS_KEY/);
  configure(hash(b), file);
  const server = serve(env);
  await once(server, "listening");
  t.after(() => { server.close(); server.closeAllConnections(); });
  const origin = "http://127.0.0.1:" + server.address().port;
  const poll = token => fetch(origin + "/link/poll", { method: "POST",
    headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
    body: JSON.stringify({ channels: [], hello: true }) });
  assert.equal((await poll(a)).status, 401);
  assert.equal((await poll(b)).status, 200);
  assert.equal((await fetch(origin + "/private/host.sha256")).status, 404);
  assert.equal((await fetch(origin + "/bridge.js")).status, 200);
});

// Match PhoneBox.open/seal (CryptoKit combined format) using Node's native
// crypto implementation, independent of the browser's WebCrypto code.
function openEnvelope(phone, envelope) {
  const { id, channel, packet } = envelope;
  assert.deepEqual(Object.keys(envelope).sort(), ["channel", "id", "packet"]);
  assert.equal(channel, phone.channel);
  assert.match(id, /^[a-f0-9]{32}$/);
  assert.match(packet, /^[A-Za-z0-9_-]+$/);
  const bytes = Buffer.from(packet, "base64url");
  const reader = createDecipheriv("aes-256-gcm", phone.key, bytes.subarray(0, 12));
  reader.setAAD(Buffer.from(["minicode1", "in", channel, id].join("|")));
  reader.setAuthTag(bytes.subarray(-16));
  return JSON.parse(Buffer.concat([reader.update(bytes.subarray(12, -16)), reader.final()]).toString());
}

function replyEnvelope(phone, { id, channel }, body, status = 200) {
  const iv = randomBytes(12);
  const writer = createCipheriv("aes-256-gcm", phone.key, iv);
  writer.setAAD(Buffer.from(["minicode1", "out", channel, id].join("|")));
  const bytes = writer.update(JSON.stringify({ status, body }), "utf8");
  const packet = Buffer.concat([iv, bytes, writer.final(), writer.getAuthTag()]).toString("base64url");
  return { id, channel, packet };
}

async function json(pending, expected = 200) {
  const response = await pending;
  assert.equal(response.status, expected);
  assert.match(response.headers.get("content-type"), /^application\/json/);
  const value = await response.json();
  if (expected >= 400) assert.match(value.error, /[\u4e00-\u9fff]/);
  return value;
}

async function fixture(t) {
  const folder = mkdtempSync(join(tmpdir(), "MiniCode 中继 "));
  t.after(() => rmSync(folder, { force: true, recursive: true }));
  for (const name of ["index.html", "bridge.js", "app.js", "app.css", "touch.png"])
    copyFileSync(new URL(name, assets), join(folder, name));

  const hostToken = device().token;
  const server = relay(hash(hostToken), pathToFileURL(folder + sep));
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => new Promise((resolve) => {
    server.close(resolve);
    server.closeAllConnections();
  }));
  const { address: host, port } = server.address();
  assert.equal(host, "127.0.0.1");
  const origin = "http://" + host + ":" + port;

  function http(path, { method = "GET", token, body, type = "application/json; charset=utf-8" } = {}) {
    return new Promise((resolve, reject) => {
      const data = typeof body === "string" ? body : JSON.stringify(body);
      const headers = {};
      if (data !== undefined) {
        headers["Content-Type"] = type;
        headers["Content-Length"] = Buffer.byteLength(data);
      }
      if (token) headers.Authorization = "Bearer " + token;
      const req = request({ host, port, path, method, headers, agent: false }, (res) => {
        const parts = [];
        res.on("data", (part) => parts.push(part));
        res.on("error", reject);
        res.on("end", () => resolve(new Response(Buffer.concat(parts), {
          status: res.statusCode, headers: res.headers,
        })));
      });
      req.on("error", reject);
      req.setTimeout(5000, () => req.destroy(Error("Local relay timed out")));
      req.end(data);
    });
  }

  const hostPost = (path, body) => http("/link/" + path, { method: "POST", token: hostToken, body });
  const hello = async (devices) => {
    assert.deepEqual(await json(hostPost("poll", { channels: channels(devices), hello: true })), { ok: true });
  };
  const poll = (devices) => json(hostPost("poll", { channels: channels(devices), hello: false }));
  const reply = (envelope, devices) => hostPost("reply", {
    ...envelope, ...(devices ? { channels: channels(devices) } : {}),
  });

  // Wait for the specific HTTP request, rather than sleeping to guess when
  // a long poll or a pending device request has reached the server.
  const arrived = (path) => new Promise((resolve) => {
    const observe = (req, res) => {
      if (req.url !== path) return;
      server.off("request", observe);
      req.once("end", () => setImmediate(() => resolve(res)));
    };
    server.on("request", observe);
  });

  const window = {};
  const wire = [];
  const bridge = await http("/bridge.js");
  assert.equal(bridge.status, 200);
  runInNewContext(await bridge.text(), {
    window, crypto: webcrypto, TextEncoder, TextDecoder, Headers, Response, atob, btoa, Uint8Array,
    fetch(path, options) {
      assert.equal(path, "/link/request");
      assert.equal(options.method, "POST");
      assert.equal(options.cache, "no-store");
      assert.equal(options.credentials, "omit");
      assert.equal(options.redirect, "error");
      assert.deepEqual([...new Headers(options.headers).keys()], ["content-type"]);
      const envelope = JSON.parse(options.body);
      assert.deepEqual(Object.keys(envelope).sort(), ["channel", "id", "packet"]);
      wire.push(envelope);
      return fetch(origin + path, { ...options, signal: options.signal ?? AbortSignal.timeout(5000) });
    },
  }, { filename: "Mobile/bridge.js" });

  const mobile = (phone, path, body, signal) => window.miniRequest(path, {
    headers: phone ? { Authorization: "Bearer " + phone.token } : {},
    ...(body === undefined ? {} : { method: "POST", body: JSON.stringify(body) }),
    signal,
  });
  return { http, hello, poll, reply, arrived, mobile, wire };
}

test("static mobile files and health support GET and bodyless HEAD", async (t) => {
  const { http } = await fixture(t);
  for (const [route, name, mime] of [
    ["/", "index.html", "text/html"], ["/index.html", "index.html", "text/html"],
    ["/bridge.js", "bridge.js", "text/javascript"], ["/app.js", "app.js", "text/javascript"],
    ["/app.css", "app.css", "text/css"], ["/apple-touch-icon.png", "touch.png", "image/png"],
    ["/favicon.ico", "touch.png", "image/png"], ["/health", null, "application/json"],
  ]) {
    const get = await http(route);
    const head = await http(route, { method: "HEAD" });
    assert.equal(get.status, 200);
    assert.equal(head.status, get.status);
    assert.ok(get.headers.get("content-type").startsWith(mime));
    assert.equal((await head.arrayBuffer()).byteLength, 0);
    for (const key of ["content-type", "cache-control", "content-security-policy", "x-frame-options", "referrer-policy"])
      assert.equal(head.headers.get(key), get.headers.get(key));
    assert.match(get.headers.get("cache-control"), /no-store/);
    if (name) assert.deepEqual(Buffer.from(await get.arrayBuffer()), readFileSync(new URL(name, assets)));
    else assert.deepEqual(await get.json(), { ok: true });
  }
  await json(http("/link/poll"), 404);
  await json(http("/missing"), 404);
});

test("WebCrypto pairing replaces the temporary channel; sends and replies round-trip through HTTP", async (t) => {
  const { hello, poll, mobile, reply, wire } = await fixture(t);
  const pair = device(), phone = device();
  await hello([pair]);
  const info = { name: "模拟 iPhone", code: pair.token };
  const pending = mobile(null, "/pair", info);
  const envelope = await poll([pair]);
  assert.deepEqual(openEnvelope(pair, envelope), { path: "/pair", method: "POST", body: info });
  assert.deepEqual(await json(reply(replyEnvelope(pair, envelope, { token: phone.token }), [phone])), { ok: true });
  assert.deepEqual(await json(pending), { token: phone.token });
  await json(mobile(null, "/pair", info), 401);

  const body = {
    requestID: randomBytes(16).toString("hex"), pid: "scratch", sid: "", auto: false,
    prompt: "中继合成消息 🌲\n第二行".repeat(1200),
    targets: [{ provider: "codex", mode: "ask", model: "", effort: "" }],
  };
  const waiting = poll([phone]);
  const sent = mobile(phone, "/send", body);
  const letter = await waiting;
  assert.deepEqual(openEnvelope(phone, letter), { path: "/send", method: "POST", body });
  const result = { sids: ["1".repeat(32)], jids: ["2".repeat(32)] };
  await json(reply(replyEnvelope(phone, letter, result), [phone]));
  assert.deepEqual(await json(sent), result);
  assert.equal(wire.length, 3);
  assert.equal(new Set(wire.map(({ id }) => id)).size, wire.length);
  for (const value of [pair.token, phone.token, body.requestID, "中继合成消息", "/send"])
    assert.equal(JSON.stringify(wire).includes(value), false);
});

test("no local token, offline host, expired heartbeat and unknown channel are distinct", async (t) => {
  const { hello, mobile, wire } = await fixture(t);
  const phone = device();
  await json(mobile(null, "/state"), 401);
  await json(mobile(null, "/pair", { code: "incomplete" }), 401);
  assert.equal(wire.length, 0);
  assert.match((await json(mobile(phone, "/state"), 503)).error, /Liny/);
  await hello([]);
  await json(mobile(phone, "/state"), 401);
  await hello([phone]);
  const later = Date.now() + 31000;
  t.mock.method(Date, "now", () => later);
  assert.match((await json(mobile(phone, "/state"), 503)).error, /Liny/);
});

test("parallel phones receive their own replies in reverse order, including a desktop error", async (t) => {
  const { hello, mobile, poll, reply, http } = await fixture(t);
  const a = device(), b = device(), devices = [a, b];
  await hello(devices);
  const path = "/diff?id=" + "1".repeat(32) + "&path=" + encodeURIComponent("合成 目录/a+b.swift");
  const first = mobile(a, path), second = mobile(b, "/state");
  const messages = [await poll(devices), await poll(devices)];
  const patch = { text: "+本机返回文本\n".repeat(5000) };
  const failure = { error: "模拟项目不存在。" };
  for (const envelope of messages.reverse()) {
    const phone = envelope.channel === a.channel ? a : b;
    assert.deepEqual(openEnvelope(phone, envelope), { path: phone === a ? path : "/state", method: "GET", body: {} });
    await json(http("/link/request", { method: "POST", body: envelope }), 409);
    const response = replyEnvelope(phone, envelope, phone === a ? patch : failure, phone === a ? 200 : 400);
    await json(reply({ ...response, channel: phone === a ? b.channel : a.channel }), 410);
    await json(reply(response, devices));
    await json(reply(response), 410);
  }
  assert.deepEqual(await json(first), patch);
  assert.deepEqual(await json(second, 400), failure);
});

test("revocation acknowledges the caller and retires only its channel, including queued requests", async (t) => {
  const { hello, mobile, poll, reply, arrived } = await fixture(t);
  const a = device(), b = device();
  await hello([a, b]);
  const logout = mobile(a, "/revoke", {});
  const envelope = await poll([a, b]);
  assert.deepEqual(openEnvelope(a, envelope), { path: "/revoke", method: "POST", body: {} });
  const enqueued = arrived("/link/request");
  const pending = mobile(a, "/state");
  await enqueued;
  await json(reply(replyEnvelope(a, envelope, { ok: true }), [b]));
  assert.deepEqual(await json(logout), { ok: true });
  await json(pending, 401);
  await json(mobile(a, "/state"), 401);
  const active = mobile(b, "/state");
  const more = await poll([b]);
  assert.equal(openEnvelope(b, more).path, "/state");
  await json(reply(replyEnvelope(b, more, { revision: 3 }), [b]));
  assert.deepEqual(await json(active), { revision: 3 });
});

test("replacing a long poll and aborting a mobile request release their original HTTP responses", async (t) => {
  const { hello, mobile, poll, reply, arrived } = await fixture(t);
  const phone = device();
  const connected = arrived("/link/poll");
  const previous = poll([phone]);
  await connected;
  await hello([phone]);
  assert.deepEqual(await previous, {});
  const abort = new AbortController();
  const arrivedPhone = arrived("/link/request");
  const pending = mobile(phone, "/state", undefined, abort.signal);
  const response = await arrivedPhone;
  const closed = once(response, "close");
  const envelope = await poll([phone]);
  assert.equal(openEnvelope(phone, envelope).path, "/state");
  const rejected = assert.rejects(pending, { name: "AbortError" });
  abort.abort();
  await rejected;
  await closed;
  await json(reply(replyEnvelope(phone, envelope, { revision: 1 })), 410);
});

test("idle host poll expires cleanly; unanswered phone request times out and releases its route", async (t) => {
  const { mobile, poll, reply, arrived } = await fixture(t);
  // Trigger just the relay deadlines, without changing any production timeout
  // or advancing the HTTP client's clocks.
  const timers = new Map();
  const schedule = globalThis.setTimeout;
  t.mock.method(globalThis, "setTimeout", (fn, delay, ...args) => {
    const timer = schedule(fn, delay, ...args);
    if (delay === 19000 || delay === 25000) {
      timers.set(delay, () => {
        clearTimeout(timer);
        fn(...args);
      });
    }
    return timer;
  });
  const phone = device();
  const connected = arrived("/link/poll");
  const idle = poll([phone]);
  await connected;
  timers.get(19000)();
  assert.deepEqual(await idle, {});

  const pending = mobile(phone, "/state");
  const message = await poll([phone]);
  assert.equal(openEnvelope(phone, message).path, "/state");
  timers.get(25000)();
  await json(pending, 504);
  await json(reply(replyEnvelope(phone, message, { revision: 1 })), 410);
});

test("invalid host authorization, media type, JSON and envelope shape give protocol errors", async (t) => {
  const { http } = await fixture(t);
  const post = (path, body, extra = {}) => http(path, { method: "POST", body, ...extra });
  for (const path of ["/link/poll", "/link/reply"]) {
    await json(post(path, {}), 401);
    await json(post(path, {}, { token: device().token }), 401);
  }
  await json(post("/state", {}), 404);
  await json(post("/link/request", {}, { type: "text/plain" }), 415);
  await json(post("/link/request", "{"), 400);
  await json(post("/link/request", {}), 400);
  await json(post("/link/request", { id: "1".repeat(32), channel: "2".repeat(64), packet: "short" }), 400);
});

function relayStreams() {
  // Invoke the handler with deterministic streams, with no listening sockets.
  const host = device();
  const [handle] = relay(hash(host.token)).listeners("request");
  return (path, data) => {
    const res = Object.assign(new EventEmitter(), {
      setTimeout() {},
      writeHead(status) { this.status = status; this.headersSent = true; },
      end(body) { this.body = JSON.parse(body); this.writableFinished = this.writableEnded = true; this.emit("close"); }
    });
    const done = handle({
      method: "POST", url: "/link/" + path,
      headers: { "content-type": "application/json", authorization: "Bearer " + host.token },
      async *[Symbol.asyncIterator]() { yield Buffer.from(JSON.stringify(await data)); }
    }, res);
    return { res, done };
  };
}

test("a late poll body cannot retire a new phone or restore a stale route", async () => {
  const incoming = relayStreams(), old = device(), current = device();
  const hello = phone => ({ channels: [phone.channel], hello: true });
  const msg = phone => ({ channel: phone.channel, id: randomBytes(16).toString("hex"), packet: "a".repeat(40) });
  const delayed = Promise.withResolvers();
  const stale = incoming("poll", delayed.promise);
  const newer = incoming("poll", hello(current));
  await newer.done;
  assert.equal(newer.res.status, 200);
  const waiting = incoming("request", msg(current));
  await waiting.done;
  try {
    delayed.resolve(hello(old));
    await stale.done;
    assert.equal(stale.res.status, 200);
    assert.equal(waiting.res.status, undefined, "current phone still waiting for the desktop");
    const removed = incoming("request", msg(old));
    await removed.done;
    try { assert.equal(removed.res.status, 401); }
    finally { removed.res.emit("close"); }
  } finally { waiting.res.emit("close"); }
});

test("a late poll body cannot roll back the channels published by a pairing reply", async () => {
  const incoming = relayStreams(), code = device(), phone = device();
  const host = incoming("poll", { channels: [code.channel] });
  await host.done;
  const request = incoming("request", {
    id: randomBytes(16).toString("hex"), channel: code.channel, packet: "a".repeat(40)
  });
  await request.done;
  const delayed = Promise.withResolvers();
  const stale = incoming("poll", delayed.promise);
  const reply = incoming("reply", {
    ...replyEnvelope(code, host.res.body, { token: phone.token }), channels: [phone.channel]
  });
  await reply.done;
  assert.equal(request.res.status, 200);
  assert.equal(reply.res.status, 200);
  delayed.resolve({ channels: [code.channel], hello: true });
  await stale.done;
  const read = incoming("request", {
    id: randomBytes(16).toString("hex"), channel: phone.channel, packet: "a".repeat(40)
  });
  await read.done;
  try { assert.equal(read.res.status, undefined, "the newly paired phone remains routable"); }
  finally { read.res.emit("close"); }
});
