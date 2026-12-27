// node --test Android/test/apk-flow.test.mjs. No emulator, ports or services.
import assert from "node:assert/strict";
import test from "node:test";
import { subtle } from "node:crypto";
import { visibleNodes } from "./apk-flow.mjs";
import { card, exchangeFixture, item, question, scenario } from "./apk-flow-peer.mjs";

const get = path => ({ method: "GET", path });
const answer = { method: "POST", path: "/answer",
  body: { requestID: "a".repeat(32), id: question.id, jid: question.jid, choice: "keep" } };
const send = { method: "POST", path: "/send", body: { requestID: "b".repeat(32), sid: item.id,
  pid: item.pid, auto: false, prompt: card.draft + card.tail,
  targets: [{ provider: "demo", model: "offline", mode: "edit", effort: "", botID: "" }] } };
const read = get("/session?id=" + item.id + "&details=1");

test("APK accessibility nodes exclude suggestions and invisible controls", () => {
  const xml = `<hierarchy><node package="org.liny.phone" bounds="[0,10][100,40]" resource-id="org.liny.phone:id/link"
    class="android.widget.EditText" text="test &amp; &#65;" content-desc="test &amp; A" />
    <node package="org.liny.phone" bounds="[0,0][0,0]" text="不能点击"/>
    <node package="org.liny.phone" bounds="[0,0][10,10]" visible-to-user="false"/>
    <node package="keyboard" bounds="[0,20][100,40]" text="保留备注"/>
    <node package="org.liny.phone" bounds="[10,10][100,50]" content-desc="发送消息" enabled="false"/>
  </hierarchy>`;
  const nodes = visibleNodes(xml);
  assert.equal(nodes.length, 2);
  assert.deepEqual(nodes[0], { id: "link", text: "test & A", name: "test & A", editable: true,
    enabled: true, x: 50, y: 25 });
  assert.equal(nodes[1].enabled, false);
  assert.equal(nodes[1].name, "发送消息");
});

test("offline draft, dropped acceptance, same request confirmation and one isolated write", () => {
  let disk = card.before;
  const flow = scenario(next => { disk = next; });
  const call = flow.handle;
  const initial = call(get("/state"));
  assert.equal(initial.projects[0].name, initial.projects[1].name);
  assert.equal(initial.questions.length, 0);
  flow.leave();
  assert.deepEqual(call(get("/state")).questions, [question]);
  assert.ok(call(answer).ok);
  assert.equal(call(read).turns.at(-1).answer, card.answered);
  flow.disconnect();
  assert.equal(call(read), null);
  flow.resume();
  assert.equal(call(send), null);
  assert.equal(call(get("/state")), null);
  flow.resume();
  const receipt = call(get("/receipt?id=" + send.body.requestID));
  assert.equal(receipt.found, true);
  assert.deepEqual(flow.report.lookups, [send.body.requestID]);
  assert.deepEqual(flow.report.sends, [send.body.requestID]);
  // A deliberate retry at the host layer must stay idempotent too.
  assert.deepEqual(call(structuredClone(send)).jids, receipt.jids);
  assert.deepEqual(receipt.sids, [item.id]);
  assert.equal(flow.report.executions, 1);
  assert.deepEqual(flow.report.sends, [send.body.requestID, send.body.requestID]);
  const result = call(read).turns.at(-1);
  assert.equal(result.id, receipt.jids[0]);
  assert.equal(result.answer, card.result);
  assert.ok(call(get("/diff?id=" + result.id + "&path=" + card.path)).text.includes(card.after));
  assert.equal(disk, card.before);
  const apply = { method: "POST", path: "/action", body: { id: result.id, action: "apply" } };
  assert.ok(call(apply).ok);
  assert.equal(disk, card.after);
  assert.equal(call(read).turns.at(-1).canUndo, true);
  assert.throws(() => call(apply));
  assert.equal(flow.report.writes, 1);
});

test("peer detects mismatched question, wrong project, truncated prompt and receipt drift", () => {
  const flow = scenario();
  const call = flow.handle;
  flow.leave();
  assert.throws(() => call({ ...answer, body: { ...answer.body, jid: "c".repeat(32) } }));
  call(answer);
  const changed = extra => ({ ...send, body: { ...send.body, ...extra } });
  assert.throws(() => call(changed({ pid: call(get("/state")).projects[1].id })));
  assert.throws(() => call(changed({ prompt: card.draft })));
  call(send);
  flow.resume();
  assert.throws(() => call(changed({ requestID: "c".repeat(32) })));
  assert.throws(() => call(changed({ prompt: "changed" })));
  assert.equal(flow.report.executions, 1);
});

test("fresh Android pairing and device token work across the fixture's native envelopes", async () => {
  const { code, exchange } = exchangeFixture(scenario());
  async function call(secret, body) {
    const id = crypto.randomUUID().replaceAll("-", "");
    const raw = Buffer.from(secret, "base64url");
    const channel = Buffer.from(await subtle.digest("SHA-256", raw)).toString("hex");
    const key = await subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
    const options = (iv, dir) => ({ name: "AES-GCM", iv,
      additionalData: Buffer.from(["minicode1", dir, channel, id].join("|")) });
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const sealed = await subtle.encrypt(options(iv, "in"), key, Buffer.from(JSON.stringify(body)));
    const packet = Buffer.concat([iv, Buffer.from(sealed)]).toString("base64url");
    const reply = exchange({ id, channel, packet });
    assert.equal(reply.id, id);
    assert.equal(reply.channel, channel);
    const bytes = Buffer.from(reply.packet, "base64url");
    const opened = await subtle.decrypt(options(bytes.subarray(0, 12), "out"), key, bytes.subarray(12));
    return JSON.parse(Buffer.from(opened));
  }
  const pair = await call(code, { method: "POST", path: "/pair", body: { code, name: "Android" } });
  const response = await call(pair.body.token, get("/state"));
  assert.equal(response.status, 200);
  assert.equal(response.body.selected, item.id);
});
