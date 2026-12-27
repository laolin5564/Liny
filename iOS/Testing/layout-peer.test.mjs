import assert from "node:assert/strict";
import test from "node:test";
import { createLayoutPeer, layoutCode } from "./fixture.mjs";

test("layout peer separates two visually identical tasks and keeps the third project empty", () => {
  assert.equal(layoutCode, "bW1tbW1tbW1tbW1tbW1tbW1tbW1tbW1tbW1tbW1tbW0");
  const peer = createLayoutPeer();
  const get = path => peer({ method: "GET", path });
  const { projects, sessions, questions } = get("/state");
  assert.equal(projects.length, 3);
  assert.deepEqual(questions, []);
  assert.equal(projects[0].name, projects[1].name);
  assert.equal(sessions.length, 2);
  assert.equal(sessions[0].title, sessions[1].title);
  assert.match(sessions[0].title, /\n/);
  assert.deepEqual(sessions.map(s => s.status), ["未完成", "待合并"]);
  for (const [i, s] of sessions.entries()) {
    assert.equal(s.pid.length, 32);
    assert.equal(s.pid, projects[i].id);
    assert.equal(s.pid.slice(0, 10), "aaaaaaaaa" + (i + 1));
    const { session, turns } = get("/session?id=" + s.id);
    assert.equal(session.pid, s.pid);
    assert.equal(turns[0].id, s.attentionID);
    assert.match(turns[0].answer, new RegExp(s.pid.slice(0, 10)));
  }
  assert.throws(() => get("/session?id=unknown"), /找不到/);
  assert.throws(() => peer({ method: "POST", path: "/send" }), /只读/);
});
