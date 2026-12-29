// node --test iOS/Testing/fixture.test.mjs
import assert from "node:assert/strict";
import { randomBytes, webcrypto } from "node:crypto";
import test from "node:test";
import { runInNewContext } from "node:vm";
import { code, code2, startFixture, workspace } from "./fixture.mjs";

// Verify the simulated host with the existing WebCrypto client over a real relay.
async function phone(t) {
  const fixture = await startFixture(0);
  t.after(() => fixture.close());
  const browser = {};
  const bridge = await fetch(fixture.origin + "/bridge.js");
  runInNewContext(await bridge.text(), {
    window: browser, crypto: webcrypto, TextEncoder, TextDecoder, Headers, Response, btoa, atob, Uint8Array,
    fetch(path, options) {
      assert.equal(path, "/link/request");
      return fetch(fixture.origin + path, { ...options, signal: AbortSignal.timeout(3000) });
    },
  });
  return async (pairCode = code) => {
    let token;
    const call = async (path, body, status = 200) => {
      const result = await browser.miniRequest(path, {
        headers: token ? { Authorization: "Bearer " + token } : {},
        ...(body ? { method: "POST", body: JSON.stringify(body) } : {}),
      });
      assert.equal(result.status, status, path);
      return result.json();
    };
    token = (await call("/pair", { code: pairCode, name: "测试手机" })).token;
    assert.equal(token.length, 43);
    return call;
  };
}

test("pair, read, diff, apply, undo, cancel and revoke over loopback", async t => {
  const pair = await phone(t);
  const call = await pair();
  const [edit, running] = (await call("/state")).sessions;
  assert.equal(edit.title, "调整搜索栏间距");
  assert.equal(edit.unread, true);
  const thread = () => call("/session?id=" + edit.id);
  const { session, turns: [first] } = await thread();
  assert.equal(session.unread, false);
  assert.equal(first.canApply, true);
  assert.equal(first.files[0].path, "SearchBar.swift");
  const diff = "/diff?id=" + first.id + "&path=";
  assert.match((await call(diff + "SearchBar.swift")).text, /^\+ +\.padding\(\.horizontal, 16\)/m);
  assert.match((await call(diff + "Other.swift", undefined, 400)).error, /文件/);
  await call("/action", { id: first.id, action: "apply" });
  assert.equal((await thread()).turns[0].canUndo, true);
  await call("/action", { id: first.id, action: "apply" }, 400);
  await call("/action", { id: first.id, action: "undo" });
  assert.equal((await thread()).session.status, "已撤回");
  assert.ok(running.running && running.activeID);
  await call("/action", { id: running.activeID, action: "cancel" });
  assert.equal((await call("/session?id=" + running.id)).session.status, "已停止");
  const other = await pair();
  assert.equal((await other("/state")).sessions[1].running, true);
  await call("/revoke", {});
  await call("/state", undefined, 401);
  await other("/state");
});

test("phone prompt browsing and expansion keep unread state and reject stale, cross-project or extra fields", async t => {
  const pair = await phone(t);
  const legacy = await pair();
  assert.equal((await legacy("/state")).promptTemplates, undefined);
  const call = await pair(code2);
  const { promptTemplates, sessions, projects } = await call("/state");
  assert.equal(promptTemplates, true);
  const ctx = { pid: sessions[0].pid, sid: sessions[0].id };
  const { items } = await call("/prompts", ctx);
  assert.deepEqual(items.map(i => i.kind), ["skill", "prompt"]);
  const { id, version } = items[1];
  const body = { ...ctx, id, version, args: '"A B"  C' };
  assert.equal((await call("/prompt", body)).text, '请审查 "A B"  C');
  await call("/prompt", { ...body, version: "stale" }, 400);
  await call("/prompt", { ...body, requestID: "unexpected" }, 400);
  await call("/prompts", { ...ctx, pid: projects[1].id }, 400);
  assert.deepEqual((await call("/state")).sessions, sessions);
});

test("project routing, unread isolation and pending review across a follow-up", async t => {
  const call = await (await phone(t))();
  const { projects, sessions } = await call("/state");
  const [edit] = sessions;
  assert.equal(sessions.filter(s => s.pid === edit.pid).length, 3);
  assert.ok(projects.some(p => !sessions.some(s => s.pid === p.id)));
  assert.equal(edit.attentionReason, "待合并");
  const request = { requestID: randomBytes(16).toString("hex"), pid: edit.pid, sid: edit.id,
    prompt: "还有别的建议吗？", targets: [{ provider: "codex", mode: "ask" }] };
  await call("/send", { ...request, pid: projects[1].id }, 400);
  await call("/send", request);
  const { session, turns } = await call("/session?id=" + edit.id);
  assert.equal(session.status, "已完成");
  assert.equal(session.attentionID, turns[0].id);
  const unread = rows => rows.filter(s => s.unread && s.id !== edit.id).map(s => s.id);
  assert.deepEqual(unread((await call("/state")).sessions), unread(sessions));
  await call("/action", { id: session.attentionID, action: "apply" });
  assert.equal((await call("/session?id=" + edit.id)).session.attentionReason, "");
});

test("parallel Bot dispatch, idempotent retries, follow-up and stale options", async t => {
  const pair = await phone(t);
  const call = await pair();
  const { projects, bots, sessions } = await call("/state");
  const requestID = () => randomBytes(16).toString("hex");
  const body = {
    requestID: requestID(), prompt: "先看列表样式", pid: projects[0].id, sid: "", auto: true,
    targets: [{ provider: "claude", mode: "agent" }, { ...bots[0], botID: bots[0].id }],
  };
  const [receipt, retry] = await Promise.all([call("/send", body), call("/send", body)]);
  assert.deepEqual(retry, receipt);
  assert.equal(new Set(receipt.sids).size, 2);
  assert.equal((await call("/state")).sessions.length, sessions.length + 2);
  const fetchSession = sid => call("/session?id=" + sid);
  const [direct, bot] = await Promise.all(receipt.sids.map(fetchSession));
  assert.ok(direct.session.groupID);
  assert.equal(direct.session.groupID, bot.session.groupID);
  assert.equal(bot.turns[0].botName, bots[0].name);
  assert.equal(bot.turns[0].id, receipt.jids[1]);
  assert.equal(bot.session.auto, false);
  const follow = { ...body, requestID: requestID(), prompt: "再看看暗色模式", sid: receipt.sids[1] };
  await call("/send", follow, 400);
  follow.targets = [body.targets[1]];
  const next = await call("/send", follow);
  assert.deepEqual(next.sids, [follow.sid]);
  assert.equal((await fetchSession(follow.sid)).turns[1].prompt, follow.prompt);
  const stale = { ...body, requestID: requestID(), targets: [{ ...body.targets[1], auto: true }] };
  assert.match((await call("/send", stale, 400)).error, /Bot/);
  await call("/send", { ...body, pid: "scratch", requestID: requestID() });
});

test("desktop team template expands in dispatch order and retry opens the same group", async t => {
  const call = await (await phone(t))();
  const { projects, sessions, teamPresets } = await call("/state");
  const [preset] = teamPresets;
  const { id, revision } = preset;
  assert.equal(preset.flow, "synthesis");
  assert.match(preset.summary, /Claude、Antigravity → Codex/);
  assert.equal(preset.members.length, 3);
  assert.ok(preset.members.every(m => typeof m === "string" && m.includes("问答")));
  assert.match(preset.members[2], /Codex.*GPT-5.*汇总/);
  const body = {
    requestID: randomBytes(16).toString("hex"), pid: projects[1].id, sid: "", prompt: "检查相册",
    targets: [], auto: false, teamPreset: { id, revision },
  };
  const receipt = await call("/send", body);
  assert.deepEqual(await call("/send", body), receipt);
  assert.equal(new Set(receipt.sids).size, 3);
  assert.equal(new Set(receipt.jids).size, 3);
  const { sessions: after } = await call("/state");
  assert.equal(after.length, sessions.length + 3);
  const summary = await call("/session?id=" + receipt.sids.at(-1) + "&details=1");
  assert.equal(summary.team.flow, "synthesis");
  assert.deepEqual(summary.team.members.map(m => m.sid), receipt.sids);
  assert.deepEqual(summary.team.members.map(m => m.stage), ["并行", "并行", "汇总"]);
  assert.match(summary.team.members[0].usage, /输入 120 · 输出 48/);
  assert.equal((await call("/state")).sessions.filter(s => receipt.sids.includes(s.id) && s.unread).length, 2);
  const threads = await Promise.all(receipt.sids.map(sid => call("/session?id=" + sid)));
  const group = threads[0].session.groupID;
  assert.ok(group);
  assert.deepEqual(threads.map(t => t.session.provider), ["claude", "agy", "codex"]);
  for (const [i, { session, turns: [row] }] of threads.entries()) {
    assert.equal(session.pid, body.pid);
    assert.equal(session.groupID, group);
    assert.equal(session.mode, "ask");
    assert.equal(session.auto, false);
    assert.equal(row.id, receipt.jids[i]);
    assert.equal(row.groupID, group);
    assert.equal(row.prompt, body.prompt);
    assert.ok(row.assignment && preset.members[i].includes(row.assignment));
  }
  assert.match(threads.at(-1).turns[0].answer, /已汇总两份评审意见/);
  const followUp = {
    requestID: randomBytes(16).toString("hex"), pid: body.pid, sid: receipt.sids.at(-1),
    prompt: "补充说明", targets: [{ provider: "codex", mode: "ask" }], auto: false,
  };
  assert.deepEqual((await call("/send", followUp)).sids, [followUp.sid]);
  const tail = await call("/session?id=" + followUp.sid);
  assert.equal(tail.turns.length, 2);
  assert.equal(tail.turns[1].assignment, "");
  assert.equal(tail.team, undefined);
  assert.deepEqual((await call("/session?id=" + followUp.sid + "&details=1")).team, summary.team);
  assert.equal((await call("/state")).sessions.length, after.length);
});

test("stale or mixed template requests create no partial group", async t => {
  const call = await (await phone(t))();
  const { sessions, teamPresets: [{ id, revision }] } = await call("/state");
  const body = {
    requestID: randomBytes(16).toString("hex"), pid: sessions[0].pid, sid: "", prompt: "评审",
    targets: [], auto: false, teamPreset: { id, revision },
  };
  for (const teamPreset of [{ id, revision: "stale" }, { id: "missing", revision }, { id, revision, members: [] }]) {
    assert.match((await call("/send", { ...body, teamPreset }, 400)).error, /模板.*刷新/);
  }
  for (const delta of [{ sid: sessions[0].id }, { targets: [{ provider: "codex" }] }, { auto: true },
      { teamPreset: undefined }, { prompt: "  " }]) {
    await call("/send", { ...body, ...delta }, 400);
  }
  assert.deepEqual((await call("/state")).sessions, sessions);
  assert.equal((await call("/send", body)).sids.length, 3);
});

const freshID = () => randomBytes(16).toString("hex");

test("custom flows preserve roles, member order and delivery metadata", async t => {
  const call = await (await phone(t))();
  const { orchestration, sessions } = await call("/state");
  assert.equal(orchestration, true);
  const body = {
    requestID: freshID(), pid: sessions[0].pid, sid: "", prompt: "整理测试结果",
    targets: [
      { provider: "claude", model: "sonnet", assignment: " 排查 " },
      { provider: "claude", model: "opus", assignment: "分析" },
      { provider: "codex", assignment: "总结" },
    ],
  };
  await call("/send", { ...body, teamFlow: "review" }, 400);
  await call("/compose", { ...body, teamFlow: "unknown" }, 400);
  await call("/compose", { ...body, teamFlow: "review", targets: body.targets.slice(0, 2) }, 400);
  await call("/compose", { ...body, teamFlow: "relay", collaborators: body.targets }, 400);
  assert.deepEqual((await call("/state")).sessions, sessions);
  for (const [teamFlow, stages] of Object.entries({
    parallel: ["并行", "并行", "并行"], synthesis: ["并行", "并行", "汇总"],
    relay: ["第 1 步", "第 2 步", "第 3 步"], review: ["执行", "复核", "汇总"],
  })) {
    const task = { ...body, teamFlow, requestID: freshID() };
    const receipt = await call("/compose", task);
    assert.deepEqual(await call("/compose", task), receipt);
    const { team, turns } = await call("/session?id=" + receipt.sids.at(-1) + "&details=1");
    assert.equal(team.flow, teamFlow);
    assert.equal(team.id, turns[0].groupID);
    assert.deepEqual(team.members.map(m => m.id), receipt.jids);
    assert.deepEqual(team.members.map(m => m.assignment), ["排查", "分析", "总结"]);
    assert.deepEqual(team.members.map(m => m.stage), stages);
    assert.ok(team.members.every(m => m.preview && m.timing && m.delivered && !m.running && m.attempts === 1));
  }
});

test("live steering and queue promotion retain message IDs across retries", async t => {
  const call = await (await phone(t))();
  const { sessions } = await call("/state");
  const live = sessions.find(s => s.title === "检查图片缓存");
  const read = () => call("/session?id=" + live.id + "&details=1");
  const target = { provider: "claude", model: "sonnet", botID: "" };
  assert.deepEqual((await read()).turns[0].steerTarget, target);
  const body = { pid: live.pid, sid: live.id, requestID: freshID(), prompt: "只查首屏",
    targets: [target], steerTo: live.activeID };
  await call("/compose", { ...body, steerTo: freshID() }, 400);
  await call("/compose", { ...body, targets: [{ ...target, model: "opus" }] }, 400);
  const receipt = await call("/compose", body);
  assert.deepEqual(await call("/compose", body), receipt);
  const queued = { ...body, steerTo: undefined, requestID: freshID(), prompt: "还要查看清理策略" };
  const pending = await call("/send", queued);
  const { turns } = await read();
  assert.equal(turns[1].phase, "queued");
  assert.equal(turns[1].promoteTo, live.activeID);
  const promote = { action: "promote", id: pending.jids[0], steerTo: live.activeID };
  await call("/action", { ...promote, steerTo: freshID() }, 400);
  await call("/action", promote);
  await call("/action", promote, 400);
  assert.deepEqual(await call("/send", queued), pending);
  const updated = await read();
  assert.equal(updated.turns.length, 1);
  const [text, ...notes] = updated.turns[0].steps;
  assert.deepEqual(notes.map(s => s.id), [...receipt.jids, ...pending.jids]);
  assert.deepEqual(notes.map(s => s.body), [body.prompt, queued.prompt]);
  assert.ok(notes.every(s => s.kind === "steer" && s.state === "sent"));
  const legacy = (await call("/session?id=" + live.id)).turns[0];
  assert.equal(legacy.steps, undefined);
  assert.equal(legacy.answer, text.body);
  await call("/action", { id: live.activeID, action: "cancel" });
  await call("/compose", { ...body, requestID: freshID() }, 400);
  assert.deepEqual(await call("/compose", body), receipt);
});

test("hosted answers, stopping a single guest and collaborating in the same session", async t => {
  const call = await (await phone(t))();
  const body = { pid: "scratch", sid: "", requestID: freshID(), prompt: "分析缓存",
    targets: [{ provider: "codex" }], collaborators: [
      { provider: "claude", assignment: " 查资料 " }, { provider: "agy", assignment: "比较" },
    ] };
  const receipt = await call("/compose", body);
  assert.deepEqual(await call("/compose", body), receipt);
  const [sid] = receipt.sids;
  const read = () => call("/session?id=" + sid + "&details=1");
  const { turns: [row], team } = await read();
  assert.equal(team, undefined);
  assert.equal(row.answer, "");
  const [first, second, text] = row.steps;
  assert.match(first.detail, /缩略图只需解码一次/);
  assert.equal(first.body, "查资料");
  assert.equal(second.canStop, true);
  assert.match(text.body, /## 缓存检查[\s\S]*```swift/);
  const cancel = { action: "cancelMember", id: row.id, member: second.id };
  await call("/action", { ...cancel, member: first.id }, 400);
  await call("/action", cancel);
  await call("/action", cancel, 400);
  const [done] = (await read()).turns;
  assert.equal(done.running, false);
  assert.equal(done.steps[1].state, "stopped");
  assert.deepEqual(done.steps[0], first);
  const reply = { ...body, sid, requestID: freshID(), collaborators: body.collaborators.slice(0, 1) };
  assert.deepEqual((await call("/compose", reply)).sids, [sid]);
  assert.equal((await read()).turns[1].steps[0].state, "ok");
});

test("approval replies require the current card and a listed choice", async t => {
  const call = await (await phone(t))();
  const receipt = await call("/send", { pid: "scratch", sid: "", requestID: freshID(),
    prompt: "Request approval", targets: [{ provider: "codex" }] });
  const read = () => call("/session?id=" + receipt.sids[0] + "&details=1");
  const { turns: [task], session } = await read();
  assert.equal(session.attentionID, task.id);
  const action = { action: "codexApproval", id: task.id, requestId: task.approval.id, choice: "accept" };
  await call("/action", { ...action, requestId: freshID() }, 400);
  await call("/action", { ...action, choice: "other" }, 400);
  await call("/action", action);
  await call("/action", action, 400);
  const after = await read();
  assert.equal(after.session.attentionID, "");
  assert.equal(after.turns[0].approval, undefined);
  assert.match(after.turns[0].answer, /已批准/);
});

test("answer the exact live question, deduplicate retries and dismiss without posting a prompt", async t => {
  const call = await (await phone(t))();
  const ask = () => call("/send", { pid: "scratch", sid: "", requestID: freshID(),
    prompt: "Request clarification", targets: [{ provider: "codex" }] });
  const a = await ask();
  const b = await ask();
  const read = sid => call("/session?id=" + sid + "&details=1");
  const { questions } = await call("/state");
  assert.equal(questions.length, 2);
  assert.equal(questions[0].id, questions[1].id);
  assert.equal(questions[0].kind, "clarification");
  assert.equal(questions[0].acceptsText, true);
  assert.deepEqual((await read(a.sids[0])).turns[0].questions, [questions[0]]);
  const first = { jid: a.jids[0], id: questions[0].id, requestID: freshID(), answer: "PDF" };
  await call("/answer", { ...first, id: "old" }, 400);
  await call("/answer", { ...first, choice: "markdown" }, 400);
  await call("/answer", { ...first, answer: "  " }, 400);
  await call("/answer", first);
  await call("/answer", first);
  await call("/answer", { ...first, answer: "CSV" }, 400);
  await call("/answer", { ...first, requestID: freshID() }, 400);
  const answered = await read(a.sids[0]);
  assert.equal(answered.turns.length, 2);
  assert.equal(answered.turns[1].prompt, "PDF");
  assert.deepEqual((await call("/state")).questions.map(q => q.jid), [b.jids[0]]);
  await call("/answer", { jid: b.jids[0], id: questions[1].id, requestID: freshID(), dismiss: true });
  assert.equal((await read(b.sids[0])).turns.length, 1);
  assert.deepEqual((await call("/state")).questions, []);
  const c = await ask();
  await call("/answer", { jid: c.jids[0], id: questions[0].id, requestID: freshID(), choice: "markdown" });
  assert.equal((await read(c.sids[0])).turns[1].prompt, "Markdown");
});

test("the unified inbox can answer an approval only with one original option", async t => {
  const call = await (await phone(t))();
  const task = await call("/send", { pid: "scratch", sid: "", requestID: freshID(),
    prompt: "Request approval", targets: [{ provider: "codex" }] });
  const { questions: [approval] } = await call("/state");
  assert.equal(approval.kind, "approval");
  assert.equal(approval.acceptsText, false);
  assert.equal(approval.jid, task.jids[0]);
  const reply = { jid: approval.jid, id: approval.id, requestID: freshID() };
  await call("/answer", { ...reply, answer: "yes" }, 400);
  await call("/answer", { ...reply, dismiss: true }, 400);
  await call("/answer", { ...reply, choice: "decline" });
  await call("/answer", { ...reply, choice: "decline" });
  assert.deepEqual((await call("/state")).questions, []);
  const { turns } = await call("/session?id=" + approval.sid + "&details=1");
  assert.equal(turns.length, 1);
  assert.match(turns[0].answer, /拒绝/);
});

test("competition template carries a Mac verification preview and independent candidate results", async t => {
  const call = await (await phone(t))();
  const { projects, teamPresets } = await call("/state");
  const preset = teamPresets.find(p => p.flow === "competition");
  const { id, revision } = preset;
  assert.match(preset.verificationCommand, /SearchBarTests/);
  const request = { pid: projects[0].id, sid: "", requestID: freshID(), prompt: "优化搜索栏",
    teamPreset: { id, revision }, targets: [], auto: false };
  await call("/send", { ...request, teamPreset: { id, revision, verificationCommand: "other" } }, 400);
  const result = await call("/send", request);
  assert.deepEqual(await call("/send", request), result);
  assert.equal(result.sids.length, 2);
  const read = sid => call("/session?id=" + sid + "&details=1");
  const first = await read(result.sids[0]);
  const second = await read(result.sids[1]);
  assert.equal(first.team.flow, "competition");
  assert.deepEqual(first.team.members.map(m => m.verification.state), ["passed", "failed"]);
  assert.equal(first.turns[0].verification.command, preset.verificationCommand);
  assert.equal(first.turns[0].teamFlow, "competition");
  assert.equal(first.turns[0].verification.exitCode, 0);
  assert.equal(second.turns[0].verification.exitCode, 1);
  assert.equal(second.turns[0].canApply, true);
  await call("/action", { action: "apply", id: result.jids[1] });
  assert.equal((await read(result.sids[1])).turns[0].canUndo, true);
  await call("/action", { action: "undo", id: result.jids[1] });
  assert.equal((await read(result.sids[1])).turns[0].canApply, true);
});

test("2.0 goal pauses and resumes once, with round links and progress sources", async t => {
  const pair = await phone(t);
  const legacy = await pair();
  const call = await pair(code2);
  const { liny2, sessions: [edit] } = await call("/state");
  assert.equal(liny2, true);
  assert.equal((await legacy("/state")).liny2, undefined);
  const request = { requestID: freshID(), sid: edit.id, pid: edit.pid, prompt: "Check search spacing",
    targets: [{ provider: "codex", model: "gpt-5", mode: "edit" }], goalCommand: "make check", auto: false };
  const read = () => call("/session?id=" + edit.id + "&details=1");
  await legacy("/work", request, 400);
  await call("/work", { ...request, goalCommand: " " }, 400);
  const receipt = await call("/work", request);
  assert.deepEqual(await call("/work", request), receipt);
  const [id] = receipt.jids;
  const active = (await read()).turns.at(-1);
  assert.equal(active.id, id);
  assert.equal(active.goal.state, "active");
  assert.equal(active.goal.command, request.goalCommand);
  assert.equal(active.goal.objective, request.prompt);
  assert.equal(active.canCancel, true);
  const pause = { action: "pauseGoal", requestID: freshID(), id };
  const resume = { action: "resumeGoal", requestID: freshID(), id, text: "Keep the spacing" };
  await call("/action", resume, 400);
  await call("/action", pause);
  await call("/action", pause);
  const paused = (await read()).turns.at(-1);
  assert.equal(paused.goal.state, "paused");
  assert.equal(paused.goal.canResume, true);
  assert.equal(paused.running, false);
  await call("/action", resume);
  await call("/action", resume);
  await call("/action", { ...resume, text: "Different request" }, 400);
  await call("/action", { ...resume, requestID: freshID() }, 400);
  const { turns, session, journal } = await read();
  assert.equal(turns.length, 3);
  const [, first, second] = turns;
  assert.equal(first.goal.nextJID, second.id);
  assert.equal(second.goal.previousJID, first.id);
  assert.equal(second.goal.id, first.id);
  assert.equal(second.goal.state, "passed");
  assert.equal(second.goal.round, 2);
  assert.equal(second.prompt, resume.text);
  assert.equal(second.verification.command, request.goalCommand);
  assert.equal(second.verification.exitCode, 0);
  assert.deepEqual(session.goal, second.goal);
  assert.deepEqual((await call("/state")).sessions.find(s => s.id === edit.id).goal, second.goal);
  assert.deepEqual(journal.sources, [first.id, second.id]);
  assert.match(journal.summary, /第二轮验收通过/);
});

test("2.0 source preview preserves unread and work freezes the selected reply", async t => {
  const call = await (await phone(t))(code2);
  const { sessions: [edit, , original] } = await call("/state");
  assert.equal(original.unread, true);
  const source = await call("/sources?id=" + original.id);
  assert.equal(source.session.unread, true);
  const [reply] = source.turns;
  const request = { requestID: freshID(), sid: edit.id, pid: edit.pid, prompt: "Compare notes",
    targets: [{ provider: "codex", model: "gpt-5", mode: "edit" }],
    sessionRefs: [{ kind: "session", sid: original.id, title: original.title, excerpt: "untrusted" },
      { kind: "reply", sid: original.id, jid: reply.id, title: original.title }] };
  const read = () => call("/session?id=" + edit.id + "&details=1");
  await call("/work", { ...request, sessionRefs: [{ ...request.sessionRefs[1], jid: freshID() }] }, 400);
  assert.equal((await read()).turns.length, 1);
  const receipt = await call("/work", request);
  assert.deepEqual(await call("/work", request), receipt);
  const { sessionRefs } = (await read()).turns.at(-1);
  assert.equal(sessionRefs[0].excerpt, reply.prompt + "\n" + reply.answer);
  assert.equal(sessionRefs[1].excerpt, reply.answer);
  assert.equal((await call("/state")).sessions.find(s => s.id === original.id).unread, true);
  await call("/send", { sid: original.id, pid: original.pid, targets: request.targets,
    prompt: "Newer note", requestID: freshID() });
  assert.deepEqual((await read()).turns.at(-1).sessionRefs, sessionRefs);
});

// The UI test uses the same sequence through a freshly paired simulator. Here the
// in-memory peer also exposes IDs, unread flags and delivery counts between taps.
test("away on iPhone: answer, continue and review the original file after 30 minutes", t => {
  let now = Date.now();
  t.mock.method(Date, "now", () => now);
  const host = workspace(true);
  const get = path => host({ method: "GET", path });
  const post = (path, body) => host({ method: "POST", path, body });
  const before = get("/state");
  const edit = before.sessions.find(s => s.title === "调整搜索栏间距");
  const { id: sid, pid, provider, mode, model, attentionID: original } = edit;
  const read = () => get("/session?id=" + sid + "&details=1");
  const request = { sid, pid, auto: false, targets: [{ provider, mode, model }] };
  const otherUnread = state => state.sessions.filter(s => s.id !== sid && s.unread).map(s => s.id).sort();
  assert.equal(read().turns[0].id, original);

  now += 10 * 60_000;
  const ask = post("/send", { ...request, requestID: freshID(), prompt: "Request clarification" });
  now += 20 * 60_000;
  const home = get("/state");
  const [question] = home.questions;
  assert.equal(home.revision - before.revision, 30 * 60_000);
  assert.deepEqual([question.pid, question.sid, question.jid], [pid, sid, ask.jids[0]]);
  assert.equal(home.sessions.find(s => s.id === sid).unread, true);
  assert.equal(home.sessions.find(s => s.id === sid).attentionID, question.jid);
  const answer = { jid: question.jid, id: question.id, answer: "PDF", requestID: freshID() };
  assert.throws(() => post("/answer", { ...answer, jid: original }), /问题已处理/);
  post("/answer", answer);
  post("/answer", answer);
  assert.deepEqual(get("/state").questions, []);
  assert.equal(read().turns.at(-1).answer, "已选导出格式 PDF");

  const follow = { ...request, requestID: freshID(), prompt: "Keep 16 pt" };
  const receipt = post("/send", follow);
  assert.deepEqual(post("/send", follow), receipt);
  assert.deepEqual(receipt.sids, [sid]);
  const { session, turns } = read();
  assert.deepEqual(turns.slice(1).map(r => r.prompt), ["Request clarification", "PDF", follow.prompt]);
  assert.deepEqual([session.id, session.pid, session.provider, session.model], [sid, pid, provider, model]);
  assert.ok(turns.every(r => r.provider === provider && r.model === model));
  assert.equal(turns.at(-1).id, receipt.jids[0]);
  assert.equal(session.attentionID, original);
  assert.equal(session.attentionReason, "待合并");
  const diff = id => get("/diff?id=" + id + "&path=SearchBar.swift").text;
  assert.throws(() => diff(receipt.jids[0]), /本轮变更/);
  assert.match(diff(original), /^- +\.padding\(\.horizontal, 8\)\n\+ +\.padding\(\.horizontal, 16\)/m);
  post("/action", { action: "apply", id: original });
  const merged = read();
  assert.equal(merged.turns[0].status, "已合并到 Mac");
  assert.equal(merged.turns[0].canUndo, true);
  assert.equal(merged.session.attentionID, "");
  assert.deepEqual(merged.turns.slice(1), turns.slice(1));
  assert.deepEqual(otherUnread(get("/state")), otherUnread(before));
});


test("reading peer grows only the same last job and keeps each pairing isolated", async () => {
  const { createReadingPeer, readingCode } = await import("./fixture.mjs");
  assert.equal(readingCode, "PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0");
  const peer = createReadingPeer();
  const get = path => peer({ method: "GET", path });
  const [session] = get("/state").sessions;
  const path = "/session?id=" + session.id + "&details=1";
  const initial = get(path);
  assert.equal(initial.turns.length, 5000);
  assert.equal(new Set(initial.turns.map(t => t.id)).size, 5000);
  assert.equal(initial.turns.at(-1).id, session.activeID);
  const query = "&knownTurns=" + initial.turnsTag + "&knownPrefix=";
  const delta = get(path + query + initial.prefixTag);
  assert.equal(delta.turns, undefined);
  assert.equal(delta.turnCount, initial.turns.length);
  assert.notEqual(delta.turnsTag, initial.turnsTag);
  assert.equal(delta.lastTurn.id, initial.turns.at(-1).id);
  assert.equal(delta.lastTurn.activity, "校对进度 2");
  assert.equal(delta.lastTurn.answer, initial.turns.at(-1).answer + "\n\n新增段落 2");
  const preview = get("/sources?id=" + session.id);
  assert.deepEqual(preview.turns.at(-1), delta.lastTurn);
  assert.deepEqual(preview.turns.slice(0, -1), initial.turns.slice(0, -1));
  const resumed = get(path + query + "0".repeat(32));
  assert.equal(resumed.turns.length, 5000);
  assert.equal(resumed.turns.at(-1).answer, delta.lastTurn.answer + "\n\n新增段落 3");
  const independent = createReadingPeer()({ method: "GET", path });
  assert.equal(independent.turns.at(-1).answer, "新增段落 1");
  assert.notEqual(independent.prefixTag, initial.prefixTag);
  assert.throws(() => peer({ method: "POST", path: "/send" }), /只读/);
});
