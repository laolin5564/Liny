// The relay only serves the mobile client and matches opaque envelopes to an
// outbound connection from Liny. There is no shell, database or model here.
import { createServer } from "node:http";
import { createServer as createSecureServer } from "node:https";
import { createHash, timingSafeEqual } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const digest = (s) => createHash("sha256").update(s).digest();
const tag = /^[a-f0-9]{64}$/;
const nonce = /^[a-f0-9]{32}$/;
const payload = /^[A-Za-z0-9_-]{38,}$/;
const assets = {
  "/": ["index.html", "text/html; charset=utf-8"],
  "/index.html": ["index.html", "text/html; charset=utf-8"],
  "/app.js": ["app.js", "text/javascript; charset=utf-8"],
  "/bridge.js": ["bridge.js", "text/javascript; charset=utf-8"],
  "/app.css": ["app.css", "text/css; charset=utf-8"],
  "/apple-touch-icon.png": ["touch.png", "image/png"],
  "/favicon.ico": ["touch.png", "image/png"],
};

function answer(res, status, value, mime = "application/json; charset=utf-8") {
  if (res.writableEnded || res.destroyed) return;
  res.writeHead(status, {
    "Content-Type": mime,
    "Cache-Control": "private, no-store",
    "Content-Security-Policy": "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data: blob:; object-src 'none'; form-action 'none'; frame-ancestors 'none'; base-uri 'none'",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Permissions-Policy": "geolocation=(), microphone=(), camera=()",
  });
  res.end(Buffer.isBuffer(value) ? value : JSON.stringify(value));
}
const fail = (res, status, error) => answer(res, status, { error });

async function read(req, limit) {
  if (Number(req.headers["content-length"]) > limit) throw Error();
  let size = 0;
  const data = [];
  for await (const chunk of req) {
    if ((size += chunk.length) > limit) throw Error();
    data.push(chunk);
  }
  return JSON.parse(Buffer.concat(data).toString("utf8"));
}

export function relay(secretHash, root = new URL("../Mobile/", import.meta.url), tls = null) {
  if (!tag.test(secretHash)) throw Error("Missing host digest");
  const authorized = (header) => {
    const value = /^Bearer ([\w-]{43})$/.exec(header ?? "");
    return value && timingSafeEqual(digest(value[1]), Buffer.from(secretHash, "hex"));
  };
  // Entries exist only for the life of the two HTTPS requests. The endpoint
  // that can dequeue a request and submit the answer requires the paired desktop host's key.
  const waiting = new Map();
  let routes = new Set();
  let poll = null;
  let last = 0;
  const deliver = () => {
    if (!poll) return;
    for (const item of waiting.values()) {
      if (item.sent || !routes.has(item.channel)) continue;
      item.sent = true;
      const current = poll;
      poll = null;
      answer(current, 200, { id: item.id, channel: item.channel, packet: item.packet });
      item.packet = "";
      break;
    }
  };
  const setRoutes = (value) => {
    if (!Array.isArray(value) || !value.every((s) => typeof s === "string" && tag.test(s))) throw Error();
    last = Date.now();
    routes = new Set(value);
    for (const item of waiting.values()) {
      if (!item.sent && !routes.has(item.channel)) fail(item.res, 401, "配对已更新，请重新扫码。");
    }
  };

  const handle = async (req, res) => {
    try {
      const route = req.url;
      // Node suppresses the response body for HEAD while retaining GET headers.
      const readOnly = req.method === "GET" || req.method === "HEAD";
      if (readOnly && route === "/health") return answer(res, 200, { ok: true });
      if (readOnly && Object.hasOwn(assets, route)) {
        const [filename, type] = assets[route];
        return answer(res, 200, readFileSync(new URL(filename, root)), type);
      }
      if (req.method !== "POST" || !["/link/poll", "/link/reply", "/link/request"].includes(route))
        return fail(res, 404, "页面不存在。");
      if (route !== "/link/request" && !authorized(req.headers.authorization))
        return fail(res, 401, "电脑未配对。");
      if (!/^application\/json(\s*;|$)/i.test(req.headers["content-type"] ?? ""))
        return fail(res, 415, "请更新客户端。");
      if (route === "/link/poll") {
        const data = await read(req, 512 * 1024);
        setRoutes(data.channels);
        if (poll) { answer(poll, 200, {}); poll = null; }
        if (data.hello) return answer(res, 200, {ok:true});
        poll = res;
        const timer = setTimeout(() => { if (poll === res) { poll = null; answer(res, 200, {}); } }, 19000);
        res.on("close", () => { clearTimeout(timer); if (poll === res) poll = null; });
        deliver();
        return;
      }
      const { id, channel, packet, channels } = await read(req, route === "/link/request" ? 8388608 : 67108864);
      if (![id,channel,packet].every(v => typeof v === "string") || !nonce.test(id) ||
          !tag.test(channel) || !payload.test(packet))
        return fail(res, 400, "消息格式不正确。");
      if (route === "/link/reply") {
        const item = waiting.get(id);
        if (!item?.sent || item.channel !== channel) return fail(res, 410, "手机已断开。");
        if (channels) setRoutes(channels);
        waiting.delete(id);
        answer(item.res, 200, { id, channel, packet });
        return answer(res, 200, { ok: true });
      }
      if (Date.now() - last > 30000) return fail(res, 503, "暂时联系不上电脑，请检查 Liny 是否在运行。");
      if (!routes.has(channel)) return fail(res, 401, "配对已失效，请在电脑上重新扫码。");
      if (waiting.has(id)) return fail(res, 409, "正在接收这条消息。");
      if (waiting.size >= 128) return fail(res, 503, "连接繁忙，请稍后重试。");
      const item = { res, id, channel, packet, sent: false };
      const timer = setTimeout(() => fail(res, 504, "电脑未响应，正在重新连接。"), 25000);
      res.on("close", () => {
        if (waiting.get(id) === item) waiting.delete(id);
        clearTimeout(timer);
      });
      waiting.set(id, item);
      deliver();
    } catch {
      fail(res, 400, "请求不完整，请刷新后重试。");
    }
  };
  const server = tls ? createSecureServer(tls, handle) : createServer(handle);
  server.requestTimeout = 30000;
  return server;
}

export function serve(env = process.env) {
  const localFile = new URL("./private/host.sha256", import.meta.url);
  const digestFile = env.MINICODE_DIGEST || (existsSync(localFile) ? localFile : "/run/host.sha256");
  const cert = env.LINY_TLS_CERT, key = env.LINY_TLS_KEY;
  if (Boolean(cert) !== Boolean(key)) throw Error("请同时配置 LINY_TLS_CERT 和 LINY_TLS_KEY。");
  const tls = cert ? { cert: readFileSync(cert), key: readFileSync(key) } : null;
  const port = Number(env.PORT || 8080);
  const bind = env.BIND || "127.0.0.1";
  if (!existsSync(digestFile)) throw Error("请先将电脑上的密钥摘要写入 Relay/private/host.sha256。");
  const server = relay(readFileSync(digestFile, "utf8").trim(), undefined, tls);
  return server.listen(port, bind);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) serve();
