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

function headers(res, status, mime = "application/json; charset=utf-8") {
  res.writeHead(status, {
    "Content-Type": mime,
    "Cache-Control": "private, no-store",
    "Content-Security-Policy": "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data: blob:; object-src 'none'; form-action 'none'; frame-ancestors 'none'; base-uri 'none'",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Permissions-Policy": "geolocation=(), microphone=(), camera=()",
  });
}

function answer(res, status, value, mime) {
  if (res.headersSent || res.writableEnded || res.destroyed) return;
  headers(res, status, mime);
  res.end(Buffer.isBuffer(value) ? value : JSON.stringify(value));
}
const fail = (res, status, error) => answer(res, status, { error });

// All three values have already passed the ASCII envelope checks. Keep the
// routing table private and avoid a second full JSON copy on slow connections.
function forward(res, id, channel, packet) {
  const step = res.writableHighWaterMark || 64 * 1024;
  if (packet.length <= step) return answer(res, 200, { id, channel, packet });
  const prefix = `{"id":"${id}","channel":"${channel}","packet":"`;
  const suffix = '"}';
  res.setHeader("Content-Length", prefix.length + packet.length + suffix.length);
  headers(res, 200);
  let offset = 0;
  const pump = () => {
    while (!res.destroyed && !res.writableEnded) {
      if (offset === packet.length) return res.end(suffix);
      const part = packet.slice(offset, offset + step);
      offset += part.length;
      if (!res.write(part)) return res.once("drain", pump);
    }
  };
  res.once("close", () => res.off("drain", pump));
  if (res.write(prefix)) pump();
  else res.once("drain", pump);
}

async function read(req, limit) {
  if (Number(req.headers["content-length"]) > limit) throw Error();
  let size = 0;
  const data = [];
  for await (const chunk of req) {
    if ((size += chunk.length) > limit) throw Error();
    data.push(chunk);
  }
  return JSON.parse((data.length === 1 ? data[0] : Buffer.concat(data, size)).toString("utf8"));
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
  // Rotate nonempty channels, keeping FIFO order within each device. Sent
  // requests stay addressable by ID, but never block the next host poll.
  const ready = new Map();
  let routes = new Set();
  let generation = 0;
  let pollOrder = 0, publishedPoll = 0;
  let poll = null;
  let last = 0;
  const release = (item) => {
    if (waiting.get(item.id) !== item) return false;
    waiting.delete(item.id);
    clearTimeout(item.timer);
    const queue = ready.get(item.channel);
    if (queue?.delete(item) && !queue.size) ready.delete(item.channel);
    if (item.host && !item.host.writableFinished) item.host.destroy();
    return true;
  };
  const reject = (item, status, reason) => {
    if (release(item)) fail(item.res, status, reason);
  };
  const takePoll = () => {
    const current = poll;
    poll = null;
    clearTimeout(current.timer);
    return current.res;
  };
  const deliver = () => {
    while (poll && ready.size) {
      const [channel, queue] = ready.entries().next().value;
      const item = queue.values().next().value;
      if (item.res.destroyed || item.res.writableEnded) {
        release(item);
        continue;
      }
      const host = takePoll();
      if (host.destroyed || host.writableEnded) return;
      ready.delete(channel);
      queue.delete(item);
      if (queue.size) ready.set(channel, queue);
      item.generation = generation;
      item.host = host;
      host.once("close", () => {
        item.host = null;
        // Never automatically replay an operation if delivery was interrupted.
        if (!host.writableFinished) reject(item, 503, "电脑已断开，正在重新连接。");
      });
      forward(host, item.id, channel, item.packet);
      item.packet = "";
    }
  };
  const setRoutes = (value, replying) => {
    if (!Array.isArray(value) || !value.every((s) => typeof s === "string" && tag.test(s))) throw Error();
    // Out-of-order replies may carry a routing table from before a revocation.
    if (replying && replying.generation !== generation) return;
    last = Date.now();
    const next = new Set(value);
    if (next.size === routes.size && value.every(channel => routes.has(channel))) return;
    routes = next;
    generation++;
    // A pairing or revocation reply supersedes polls already in transit.
    if (replying) publishedPoll = pollOrder;
    for (const item of waiting.values()) {
      // Pairing and self-revocation retire the caller's own channel.
      if (item !== replying && !item.res.headersSent && !routes.has(item.channel))
        reject(item, 401, "中继连接已更新，请核对电脑上的配对列表。");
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
        // Order by arrival of the headers. A slow old body must not undo
        // a newer publication or take the new desktop's long poll.
        const order = ++pollOrder;
        const data = await read(req, 512 * 1024);
        if (res.destroyed || res.writableEnded) return;
        if (order <= publishedPoll) return answer(res, 200, {});
        setRoutes(data.channels);
        publishedPoll = order;
        if (poll) answer(takePoll(), 200, {});
        if (data.hello) return answer(res, 200, {ok:true});
        const timer = setTimeout(() => { if (poll?.res === res) answer(takePoll(), 200, {}); }, 19000);
        poll = { res, timer };
        res.once("close", () => { if (poll?.res === res) takePoll(); });
        deliver();
        return;
      }
      const { id, channel, packet, channels } = await read(req, route === "/link/request" ? 8388608 : 67108864);
      if (![id,channel,packet].every(v => typeof v === "string") || !nonce.test(id) ||
          !tag.test(channel) || !payload.test(packet))
        return fail(res, 400, "消息格式不正确。");
      if (route === "/link/reply") {
        const item = waiting.get(id);
        if (item?.generation == null || item.channel !== channel || item.res.headersSent || item.res.destroyed)
          return fail(res, 410, "手机已断开。");
        if (channels) setRoutes(channels, item);
        clearTimeout(item.timer);
        // Reuse the request budget as an idle timeout while draining the reply.
        // Active transfers can take longer. A stalled reader cannot retain a slot forever.
        item.res.setTimeout(25000, () => {
          if (!item.res.writableFinished && release(item)) item.res.destroy();
        });
        forward(item.res, id, channel, packet);
        return answer(res, 200, { ok: true });
      }
      if (res.destroyed || res.writableEnded) return;
      if (Date.now() - last > 30000) return fail(res, 503, "暂时联系不上电脑，请检查 Liny 是否在运行。");
      if (!routes.has(channel)) return fail(res, 401, "中继未找到当前连接，请核对地址和电脑上的配对列表。");
      if (waiting.has(id)) return fail(res, 409, "正在接收这条消息。");
      if (waiting.size >= 128) return fail(res, 503, "连接繁忙，请稍后重试。");
      const item = { res, id, channel, packet, generation: null };
      item.timer = setTimeout(() => reject(item, 504, "电脑未响应，正在重新连接。"), 25000);
      res.once("close", () => release(item));
      waiting.set(id, item);
      if (!ready.has(channel)) ready.set(channel, new Set());
      ready.get(channel).add(item);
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
