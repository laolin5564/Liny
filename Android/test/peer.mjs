// Synthetic desktop peer for JVM interop and emulator UI checks. Listens only on loopback.
import { createCipheriv, createDecipheriv, createHash, randomBytes } from "node:crypto";
import { once } from "node:events";
import { readFileSync, writeFileSync } from "node:fs";
import { createServer as createTLS } from "node:https";
import { createServer as createTCP } from "node:net";
import { strict as assert } from "node:assert";

const [directory] = process.argv.slice(2);
const key = () => randomBytes(32);
const id = () => randomBytes(16).toString("hex");
const hash = value => createHash("sha256").update(value).digest("hex");
const channel = key();
let device, nextPair, nextRelayStatus;
const project = { id: id(), name: "旅途笔记" };
const provider = {
  id: "test-lab", title: "星图模型", available: true, host: "自定义 API", modes: ["ask", "agent"],
  message: "发送时连接", version: "", defaultModel: "lab/chat:v3",
  models: [{ id: "lab/chat:v3", title: "星图 V3", efforts: [] }, { id: "lab:8b", title: "星图 8B", efforts: [] }]
};
const options = { provider: provider.id, model: provider.defaultModel, mode: "ask", effort: "", auto: false, botID: "" };
const threads = new Map(), receipts = new Map();
function insert(sid, prompt, target, running = false) {
  const thread = threads.get(sid) ?? { turns: [] };
  const status = running ? "正在执行" : "已完成";
  thread.turns.push({
    ...target, id: id(), prompt, answer: running ? "正在整理沿途风景。" : "记录已保存，下一站是海边。",
    running, canCancel: running, canApply: false, canUndo: false, activity: "", error: "",
    status, phase: running ? "running" : "done", groupID: "", files: []
  });
  thread.session = {
    ...target, id: sid, pid: project.id, title: thread.turns[0].prompt, updated: Date.now() / 1000, status,
    summary: prompt, activeID: running ? thread.turns.at(-1).id : "", running, unread: false, groupID: ""
  };
  threads.set(sid, thread);
}
const existing = id();
insert(existing, "整理旅行清单", options);
const template = { id: id(), version: id(), kind: "skill", command: "/skill:trip",
  source: "项目 · .liny/skills/trip/SKILL.md", description: "制定旅行清单", hint: "目的地" };
function serve({ method, path, body }, envelope, secret) {
  const url = new URL(path, "https://unit.invalid");
  switch (method + " " + url.pathname) {
    case "POST /pair":
      assert.equal(body.code, secret.toString("base64url"));
      assert.equal(body.name, "Android");
      assert.ok(secret === channel || secret === nextPair);
      if (secret === nextPair) nextPair = undefined;
      device = key();
      return { token: device.toString("base64url") };
    case "POST /test/relay-interruption":
      assert.equal(secret, device);
      assert.ok([401, 503].includes(body.status));
      nextRelayStatus = body.status;
      return { ok: true };
    case "POST /test/fresh-code":
      assert.equal(secret, device);
      nextPair = key();
      return { code: nextPair.toString("base64url") };
    case "GET /state":
      return { projects: [project], sessions: [...threads.values()].reverse().map(t => t.session),
        providers: [provider], bots: [], selected: existing, liny2: true, promptTemplates: true, questions: [], teamPresets: [] };
    case "GET /session": return threads.get(url.searchParams.get("id"));
    case "GET /diff": return { text: "长消息".repeat(48000) };
    case "POST /prompts":
    case "POST /prompt":
      assert.equal(secret, device);
      assert.equal(body.pid, project.id);
      assert.ok(body.sid === "" || threads.has(body.sid));
      assert.ok(!("requestID" in body));
      if (path === "/prompts") return { items: [template] };
      assert.equal(body.id, template.id);
      assert.equal(body.version, template.version);
      return { text: "旅行清单\n" + body.args };
    case "POST /send":
    case "POST /work": {
      const { requestID, sid, pid, prompt, targets } = body;
      assert.match(requestID, /^[a-f0-9]{32}$/);
      if (receipts.has(requestID)) return receipts.get(requestID);
      assert.ok(!sid || threads.has(sid));
      assert.ok(pid === project.id || pid === "scratch");
      assert.equal(targets[0].provider, provider.id);
      assert.ok([provider.defaultModel, "lab:8b", ""].includes(targets[0].model));
      const result = sid || id();
      insert(result, prompt, targets[0], prompt === "running");
      const receipt = { sids: [result] };
      receipts.set(requestID, receipt);
      console.log("Sent", sid ? "follow-up" : "new", targets[0].model);
      return receipt;
    }
    case "POST /action":
      assert.equal(body.action, "cancel");
      for (const thread of threads.values()) {
        const turn = thread.turns.find(item => item.id === body.id);
        if (!turn) continue;
        assert.ok(turn.canCancel);
        Object.assign(turn, { status: "已停止", phase: "cancelled", running: false, canCancel: false, answer: "任务已停止。" });
        Object.assign(thread.session, { status: "已停止", running: false, activeID: "" });
        console.log("Cancelled");
        return { ok: true };
      }
      throw Error("未知操作");
    case "POST /revoke": device = undefined; console.log("Revoked"); return { ok: true };
    case "GET /mismatch": envelope.id = id(); return {};
    case "GET /corrupt": return {};
    case "GET /redirect": return {};
    default: return null;
  }
}

function incoming(bytes) {
  const envelope = JSON.parse(bytes.toString("utf8"));
  const { id, channel: route, packet } = envelope;
  assert.deepEqual(Object.keys(envelope).sort(), ["channel", "id", "packet"]);
  assert.match(id, /^[a-f0-9]{32}$/);
  const secret = [channel, device, nextPair].find(key => key && hash(key) === route);
  if (!secret) return {};
  const data = Buffer.from(packet, "base64url");
  const reader = createDecipheriv("aes-256-gcm", secret, data.subarray(0, 12));
  reader.setAAD(Buffer.from(["minicode1", "in", route, id].join("|")));
  reader.setAuthTag(data.subarray(-16));
  const request = JSON.parse(Buffer.concat([reader.update(data.subarray(12, -16)), reader.final()]));
  if (request.path === "/redirect") return { redirect: true };
  const loseReceipt = directory && request.path === "/send" && request.body.prompt === "模拟首次回执丢失"
    && !receipts.has(request.body.requestID);
  const body = serve(request, envelope, secret);
  if (loseReceipt) return { drop: true };
  const message = body ? { status: 200, body } : { status: 400, body: { error: "请求不存在。" } };
  const iv = randomBytes(12);
  const writer = createCipheriv("aes-256-gcm", secret, iv);
  writer.setAAD(Buffer.from(["minicode1", "out", route, id].join("|")));
  const sealed = Buffer.concat([iv, writer.update(JSON.stringify(message)), writer.final(), writer.getAuthTag()]);
  if (request.path === "/corrupt") sealed[sealed.length - 1] ^= 1;
  envelope.packet = sealed.toString("base64url");
  return { reply: Buffer.from(JSON.stringify(envelope)) };
}

const tcp = createTCP(socket => {
  let input = Buffer.alloc(0);
  socket.on("error", () => socket.destroy());
  socket.on("data", bytes => {
    input = Buffer.concat([input, bytes]);
    if (input.length < 4 || input.length < 4 + input.readUInt32BE()) return;
    assert.equal(input.length, 4 + input.readUInt32BE());
    const { reply } = incoming(input.subarray(4));
    if (!reply) return socket.end();
    const header = Buffer.alloc(4);
    header.writeUInt32BE(reply.length);
    socket.write(header);
    socket.end(reply);
  });
});
tcp.listen(0, "127.0.0.1");
await once(tcp, "listening");
let https = "";
if (directory) {
  const tls = createTLS({ cert: readFileSync(directory + "/cert.pem"), key: readFileSync(directory + "/key.pem") }, async (req, res) => {
    assert.equal(req.method, "POST");
    assert.equal(req.url, "/link/request");
    assert.equal(req.headers.authorization, undefined);
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    if (nextRelayStatus) {
      const status = nextRelayStatus;
      nextRelayStatus = undefined;
      return res.writeHead(status).end();
    }
    const { reply, redirect, drop } = incoming(Buffer.concat(chunks));
    if (drop) return res.destroy();
    if (redirect) return res.writeHead(307, { location: "/other" }).end();
    res.writeHead(reply ? 200 : 401, { "Content-Type": "application/json" });
    res.end(reply);
  });
  tls.listen(0, "127.0.0.1");
  await once(tls, "listening");
  https = "https://127.0.0.1:" + tls.address().port;
}
const endpoint = "liny://127.0.0.1:" + tcp.address().port;
const link = endpoint + "/#pair=" + channel.toString("base64url");
if (directory) writeFileSync(directory + "/peer.txt", link + "\n" + https + "\n");
else console.log(link);
