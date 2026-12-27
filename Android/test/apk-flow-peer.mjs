// Loopback desktop for apk-flow.mjs. No personal desktop, model or account is involved.
import assert from "node:assert/strict";
import { createCipheriv, createDecipheriv, createHash, randomBytes } from "node:crypto";
import { once } from "node:events";
import { createServer } from "node:net";

export const card = {
  title: "核对沿途备注", question: "导出时保留备注吗", choice: "保留备注",
  answered: "已确认保留备注", draft: "draft126z", tail: "end9",
  result: "已生成备注补丁", path: "Note.kt", before: "val keep = false", after: "val keep = true"
};
const id = n => n.toString(16).padStart(32, "0");
const agent = { provider: "demo", model: "offline", mode: "edit", effort: "", botID: "" };
export const item = { ...agent, pid: id(1), id: id(2), title: card.title, auto: false, running: false, groupID: "" };
export const question = { id: "keep:1", jid: id(3), sid: item.id, pid: item.pid, kind: "clarification",
  member: "模拟助手", project: "路书", title: card.question, detail: "核对导出选项", acceptsText: true,
  choices: [{ id: "keep", label: card.choice }] };
const fileID = id(4);
const provider = { id: agent.provider, title: question.member, available: true, modes: ["edit"],
  defaultModel: agent.model, models: [{ id: agent.model, title: "本地样例", efforts: [] }] };
const other = { ...item, id: id(6), pid: id(5), title: "另一本路书", status: "导出失败", unread: true };
const turn = { ...agent, id: question.jid, prompt: "检查导出项", answer: "", phase: "done", running: false,
  canCancel: false, canApply: false, canUndo: false, files: [], activity: "", error: "" };

// Keep transport attempts, accepted work and actual file writes separate. Device restarts
// do not restart this peer. The first accepted send always loses its response.
export function scenario(writeFile) {
  const started = Date.now() / 1000 - 1800;
  const report = { answers: [], sends: [], lookups: [], executions: 0, writes: 0, diffs: 0, offlineRequests: 0, states: 0 };
  let away = false, offline = false, accepted, answered;
  const rows = () => {
    const pending = away && !answered;
    const turns = [{ ...turn, answer: answered ? card.answered : "", questions: pending ? [question] : [],
      status: pending ? "等你回答" : answered ? "已处理" : "已完成" }];
    if (accepted) turns.push({ ...turn, id: fileID, prompt: accepted.prompt, answer: card.result,
      files: [{ path: card.path, plus: 1, minus: 1 }], status: report.writes ? "已合并到电脑" : "待合并",
      canApply: !report.writes, canUndo: !!report.writes });
    return turns;
  };
  let unread = false;
  function handle({ method, path, body }) {
    const { pathname, searchParams } = new URL(path, "http://127.0.0.1");
    if (offline) {
      report.offlineRequests++;
      if (method !== "GET") {
        assert.ok(accepted && pathname === "/send", "断线期间发生未授权的提交");
        assert.deepEqual(body, accepted, "断线核对不能变更原请求");
      }
      return null;
    }
    const turns = rows();
    const status = turns.at(-1).status;
    const session = { ...item, status, unread, updated: started + (accepted ? 1800 : answered ? 1799 : away ? 1790 : 0),
      activeID: "", attentionID: turns[0].questions.length ? question.jid : turns.at(-1).canApply ? fileID : "" };
    switch (method + " " + pathname) {
      case "GET /state":
        report.states++;
        return { projects: [item, other].map(s => ({ id: s.pid, name: question.project })),
          sessions: [session, { ...other, updated: started - 60 }], selected: item.id,
          providers: [provider], bots: [], teamPresets: [], liny2: true, receiptLookup: true, questions: turns[0].questions };
      case "GET /session":
        assert.equal(searchParams.get("id"), item.id, "不应打开同名项目或在首页预读未打开的会话");
        unread = false;
        return { session: { ...session, unread }, turns };
      case "POST /answer":
        assert.ok(away);
        assert.match(body.requestID, /^[0-9a-f]{32}$/);
        assert.deepEqual(body, { requestID: body.requestID, id: question.id, jid: question.jid, choice: "keep" });
        report.answers.push(body.requestID);
        assert.ok(!answered, "收到重复答复");
        answered = true;
        return { ok: true };
      case "GET /receipt": {
        const requestID = searchParams.get("id");
        assert.ok(accepted);
        assert.equal(requestID, accepted.requestID, "核对的是另一份请求");
        report.lookups.push(requestID);
        return { found: true, requestID, hasImages: false, sids: [item.id], jids: [fileID] };
      }
      case "POST /send": {
        assert.ok(answered);
        assert.match(body.requestID, /^[0-9a-f]{32}$/);
        assert.notEqual(body.requestID, report.answers[0]);
        report.sends.push(body.requestID);
        if (accepted) {
          assert.deepEqual(body, accepted, "核对回执时更改了原请求或重复创建了任务");
          return { sids: [item.id], jids: [fileID] };
        }
        assert.equal(body.pid, item.pid);
        assert.equal(body.sid, item.id);
        assert.equal(body.prompt, card.draft + card.tail);
        assert.equal(body.auto, false);
        assert.equal(body.targets.length, 1);
        for (const [key, value] of Object.entries(agent)) assert.equal(body.targets[0][key], value);
        accepted = structuredClone(body);
        report.executions++;
        offline = true;
        return null;
      }
      case "GET /diff":
        assert.ok(accepted);
        assert.equal(searchParams.get("id"), fileID);
        assert.equal(searchParams.get("path"), card.path);
        report.diffs++;
        return { text: `--- a/${card.path}\n+++ b/${card.path}\n@@ -1 +1 @@\n-${card.before}\n+${card.after}\n` };
      case "POST /action":
        assert.ok(report.diffs && !report.writes, "意外操作或重复写回");
        assert.equal(body.id, fileID);
        assert.equal(body.action, "apply");
        writeFile(card.after);
        report.writes++;
        return { ok: true };
      default: throw Error("意外请求 " + method + " " + pathname);
    }
  }
  return { report, handle, leave() { away = unread = true; }, disconnect() { offline = true; }, resume() { offline = false; } };
}

// Same direct TCP frame as PhoneLink.java. Pair with a fresh code, then require
// the resulting device token for every request, including after process death.
export function exchangeFixture(flow) {
  const pairing = randomBytes(32), device = randomBytes(32);
  const channel = key => createHash("sha256").update(key).digest("hex");
  const code = pairing.toString("base64url");
  let paired = false;
  return {
    code,
    exchange({ id, channel: route, packet }) {
      const key = paired ? device : pairing;
      assert.ok(channel(key) === route, "设备配对未保留");
      const bytes = Buffer.from(packet, "base64url");
      const reader = createDecipheriv("aes-256-gcm", key, bytes.subarray(0, 12));
      reader.setAAD(Buffer.from(`minicode1|in|${route}|${id}`));
      reader.setAuthTag(bytes.subarray(-16));
      const request = JSON.parse(Buffer.concat([reader.update(bytes.subarray(12, -16)), reader.final()]));
      let body;
      if (!paired) {
        assert.ok(request.path === "/pair" && request.method === "POST" && request.body.code === code);
        paired = true;
        body = { token: device.toString("base64url") };
      } else body = flow.handle(request);
      if (body === null) return null;
      const iv = randomBytes(12);
      const writer = createCipheriv("aes-256-gcm", key, iv);
      writer.setAAD(Buffer.from(`minicode1|out|${route}|${id}`));
      const encrypted = writer.update(JSON.stringify({ status: 200, body }));
      return { id, channel: route, packet: Buffer.concat([iv, encrypted, writer.final(), writer.getAuthTag()]).toString("base64url") };
    }
  };
}

export async function listen(flow) {
  const { exchange, code } = exchangeFixture(flow);
  const sockets = new Set();
  let error;
  const server = createServer(socket => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    socket.on("error", () => socket.destroy());
    let input = Buffer.alloc(0);
    socket.on("data", bytes => {
      try {
        input = Buffer.concat([input, bytes]);
        if (input.length < 4 || input.length < input.readUInt32BE() + 4) return;
        assert.equal(input.length, input.readUInt32BE() + 4);
        const reply = exchange(JSON.parse(input.subarray(4)));
        if (!reply) return socket.end();
        const payload = Buffer.from(JSON.stringify(reply));
        const header = Buffer.alloc(4);
        header.writeUInt32BE(payload.length);
        socket.write(header);
        socket.end(payload);
      } catch (e) {
        error ??= e;
        socket.destroy();
      }
    });
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const port = server.address().port;
  return {
    port, link: `liny://127.0.0.1:${port}/#pair=${code}`,
    check() { if (error) throw error; },
    async close() {
      for (const socket of sockets) socket.destroy();
      await new Promise(resolve => server.close(resolve));
    }
  };
}
