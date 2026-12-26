'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { uid } = require('../lib/store.cjs');
const { profile, fixture, gate, body, target, finished, json } = require('./workspace-helpers.cjs');

test('parallel model comparison gets separate workspaces and one group, with atomic validation', async t => {
  const { ws, official, folder } = await fixture(t);
  const pid = await ws.addProject(folder);
  await ws.refresh();
  assert.throws(() => ws.submit(body('无效批次', { pid, targets: [target(), target('absent')] })));
  assert.equal(ws.data.sessions.length, 0);
  const started = gate(), release = gate(), active = [];
  official.run = async opts => {
    active.push(opts);
    if (active.length === 2) started.open();
    await release.wait(opts.signal);
    return { text: '来自' + opts.provider };
  };
  const batch = ws.submit(body('比较', { pid, targets: [target(), target('beta')] }));
  await started.wait();
  assert.equal(new Set(active.map(c => c.cwd)).size, 2);
  assert.deepEqual(active.map(c => c.model).sort(), ['alpha-1', 'beta-1']);
  const [left, right] = batch.sids.map(id => ws.conversation(id).session);
  assert.ok(left.groupID && left.running && right.running);
  assert.equal(left.groupID, right.groupID);
  assert.equal(ws.state().selected, left.id);
  assert.throws(() => ws.submit(body('续聊', { sid: left.id, targets: [target(), target('beta')] })));
  release.open();
  const turns = await finished(ws, batch);
  assert.deepEqual(turns.map(v => v.answer), ['来自alpha', '来自beta']);
  assert.equal(ws.conversation(left.id).session.unread, false);
  assert.equal(ws.conversation(right.id).session.unread, true);
  assert.equal(ws.conversation(right.id, true).session.unread, false);
  assert.equal(ws.jobs.size, 0);
});

test('same-session requests run in order, continue only successful history and honor cancellation', async t => {
  const { ws, official } = await fixture(t);
  const seen = [], started = gate(), release = gate(), busy = gate(), hold = gate();
  official.run = async opts => {
    seen.push(opts);
    if (opts.prompt === '第一轮') {
      started.open();
      await release.wait(opts.signal);
    }
    if (opts.prompt === '取消本轮') {
      opts.onText('已经输出');
      busy.open();
      await hold.wait(opts.signal);
    }
    if (opts.prompt === '失败') throw Error('模拟失败');
    return { text: opts.prompt + '完成', native: 'local-' + opts.prompt };
  };
  const initial = ws.submit(body('第一轮'));
  const sid = initial.sids[0];
  await started.wait();
  const queued = ws.submit(body('等待中取消', { sid }));
  const next = ws.submit(body('取消本轮', { sid }));
  const fail = ws.submit(body('失败', { sid }));
  const last = ws.submit(body('继续', { sid }));
  assert.equal(seen.length, 1);
  assert.equal(ws.findTurn(next.jids[0]).turn.phase, 'queued');
  await ws.action(queued.jids[0], 'cancel');
  release.open();
  await busy.wait();
  await ws.action(next.jids[0], 'cancel');
  await finished(ws, last);
  assert.deepEqual(seen.map(o => o.prompt), ['第一轮', '取消本轮', '失败', '继续']);
  assert.equal(new Set(seen.map(o => o.cwd)).size, 1);
  assert.equal(seen.at(-1).native, 'local-第一轮');
  assert.deepEqual(seen.at(-1).history, [
    { role: 'user', content: '第一轮' }, { role: 'assistant', content: '第一轮完成' },
  ]);
  const turns = ws.conversation(sid).turns;
  assert.deepEqual(turns.map(v => v.phase), ['done', 'cancelled', 'cancelled', 'failed', 'done']);
  assert.equal(turns[2].answer, '已经输出');
  assert.equal(turns[3].id, fail.jids[0]);
  assert.ok(turns.every(v => !v.running && !v.canCancel));
  assert.ok(!JSON.stringify(turns).includes('local-第一轮'));
  const switched = ws.submit(body('切换客户端', { sid, targets: [target('beta')] }));
  await finished(ws, switched);
  assert.equal(seen.at(-1).native, '');
  assert.equal(seen.at(-1).history.length, 4);
});

test('mobile send retries are idempotent per device before and after restart', async t => {
  const f = await fixture(t);
  const { ws, official } = f;
  const calls = [];
  official.run = async ({ prompt, onText, onStep }) => {
    calls.push(prompt); onStep('读取项目'); onText('收到');
    return { text: '收到', native: 'private-session' };
  };
  const local = ws.submit(body('桌面会话'));
  await finished(ws, local);
  const device = uid(), payload = body('移动端请求', { requestID: uid() });
  await assert.rejects(ws.mobile('POST', '/send', body('缺少编号'), device), /请求编号/);
  const send = (client, channel = device) => client.mobile('POST', '/send', payload, channel);
  const [a, duplicate] = await Promise.all([send(ws), send(ws)]);
  assert.deepEqual(a, duplicate);
  const b = await send(ws, uid());
  assert.notDeepEqual(a, b);
  await Promise.all([finished(ws, a), finished(ws, b)]);
  assert.equal(ws.state().selected, local.sids[0]);
  const reopened = await f.reopen();
  assert.deepEqual(await send(reopened), a);
  assert.equal(calls.length, 3);
  assert.equal(reopened.state().sessions.length, 3);
  const fetch = () => reopened.mobile('GET', '/session?id=' + a.sids[0], {}, device);
  const row = await fetch();
  assert.equal(row.session.unread, false);
  assert.deepEqual(row.turns[0].steps.map(v => v.kind), ['tool', 'text']);
  assert.deepEqual((await fetch()).turns[0].steps, row.turns[0].steps);
  assert.ok(!JSON.stringify(row).includes('private-session'));
});

test('a failed library write leaves no phantom sessions or receipts and permits a real retry', async t => {
  const { ws, official } = await fixture(t);
  let calls = 0;
  official.run = async () => { calls++; return { text: '处理成功' }; };
  const first = ws.submit(body('已有会话'));
  await finished(ws, first);
  const snapshot = structuredClone(ws.data);
  const save = ws.store.save.bind(ws.store);
  const message = body('重试', { requestID: uid() }), channel = uid();
  ws.store.save = () => { throw Error('模拟写盘失败'); };
  try {
    assert.throws(() => ws.submit(message, channel), /模拟写盘失败/);
    assert.throws(() => ws.submit(body('新会话', { targets: [target('beta')] })), /模拟写盘失败/);
    assert.throws(() => ws.submit(body('续聊', { sid: first.sids[0] })), /模拟写盘失败/);
  } finally { ws.store.save = save; }
  assert.deepEqual(ws.data, snapshot);
  const retry = ws.submit(message, channel);
  assert.equal((await finished(ws, retry))[0].answer, '处理成功');
  assert.equal(calls, 2);
  assert.deepEqual(await json(ws.store.library), JSON.parse(JSON.stringify(ws.data)));
});

test('sessions can be renamed, pinned and archived without exposing project folders to phones', async t => {
  const { ws, folder } = await fixture(t);
  const pid = await ws.addProject(folder);
  const turn = ws.submit(body('项目问题', { pid }));
  const sid = turn.sids[0];
  await finished(ws, turn);
  ws.updateSession(sid, { title: '  名称\n  一  ', pinned: true });
  const mobile = await ws.mobile('GET', '/state');
  assert.deepEqual(mobile.projects, [{ id: pid, name: path.basename(folder) }]);
  assert.ok(!JSON.stringify(mobile).includes(folder));
  assert.equal(mobile.sessions[0].title, '名称 一');
  assert.equal(mobile.sessions[0].pinned, true);
  ws.updateSession(sid, { archived: true });
  assert.equal(ws.state().selected, '');
  assert.equal(ws.state().sessions.length, 0);
  assert.equal(ws.state(true).archived[0].id, sid);
  assert.throws(() => ws.select(sid));
  assert.throws(() => ws.submit(body('不能继续', { sid })));
  await assert.rejects(ws.mobile('GET', '/session?id=' + sid));
  await assert.rejects(ws.mobile('POST', '/action', { id: turn.jids[0], action: 'cancel' }));
  const open = ws.submit(body('另一个会话'));
  await finished(ws, open);
  await assert.rejects(ws.mobile('POST', '/action?id=' + open.jids[0],
    { id: turn.jids[0], action: 'cancel' }), /归档/);
  ws.updateSession(sid, { archived: false });
  ws.select(sid);
  assert.equal(ws.state(true).current.session.id, sid);
});

test('probe replacement and disabling a provider suppress stale login results', async t => {
  const { ws, official } = await fixture(t);
  const pending = [];
  official.probe = async (id, { signal }) => {
    const result = gate();
    pending.push({ result, signal });
    return result.wait(); // A CLI may ignore cancellation and finish late.
  };
  const first = ws.probe('alpha'), second = ws.probe('alpha');
  assert.ok(pending[0].signal.aborted);
  assert.equal(ws.catalog()[0].checking, true);
  pending[1].result.open({ available: true, plan: 'current' });
  await second;
  pending[0].result.open({ available: true, plan: 'stale' });
  await first;
  assert.equal(ws.catalog()[0].plan, 'current');
  const late = ws.probe('alpha');
  ws.toggle('alpha', false);
  assert.ok(pending[2].signal.aborted);
  pending[2].result.open({ available: true, plan: 'stale' });
  await late;
  assert.equal(ws.catalog()[0].plan, '');
  assert.ok(!ws.state().providers.some(row => row.id === 'alpha'));
  assert.throws(() => ws.submit(body('停用')));
});

test('queued work is not rerouted after endpoint changes, disabling or removal', async t => {
  const { ws, api, official } = await fixture(t);
  const start = gate(), release = gate();
  official.run = async ({ signal }) => {
    start.open(); await release.wait(signal); return { text: '完成' };
  };
  const sent = [];
  api.run = async opts => { sent.push(opts); return { text: '意外执行' }; };
  const first = ws.submit(body('等待'));
  await start.wait();
  const ids = ['changed', 'disabled', 'removed'];
  for (const id of ids) {
    await ws.put({ ...profile, id });
    ws.submit(body(id, { sid: first.sids[0], targets: [target(id)] }));
  }
  await ws.put({ ...profile, id: 'changed', baseURL: 'https://changed.invalid' }, 'changed');
  ws.toggle('disabled', false);
  ws.remove('removed');
  release.open();
  await finished(ws, first);
  const turns = ws.conversation(first.sids[0]).turns;
  assert.deepEqual(turns.map(v => v.phase), ['done', 'failed', 'failed', 'failed']);
  assert.match(turns[1].error, /地址/);
  assert.equal(sent.length, 0);
});

test('reopening interrupted work preserves partial output without launching another model', async t => {
  const f = await fixture(t);
  const job = f.ws.submit(body('退出前'));
  const [turn] = await finished(f.ws, job);
  Object.assign(turn, { phase: 'run', running: true, activity: '进行中', answer: '未完成片段' });
  const reopened = await f.reopen();
  const updated = reopened.conversation(job.sids[0]).turns[0];
  assert.equal(updated.phase, 'interrupted');
  assert.equal(updated.running, false);
  assert.equal(updated.answer, '未完成片段');
  assert.equal(updated.activity, '');
  assert.equal(reopened.jobs.size, 0);
  const disk = await json(reopened.store.library);
  assert.equal(disk.sessions[0].turns[0].phase, 'interrupted');
});

test('shutdown cancels both active and queued tasks without dispatching the queued prompt', async t => {
  const f = await fixture(t);
  const start = gate(), hold = gate(), calls = [];
  f.official.run = async ({ signal, prompt, onText }) => {
    calls.push(prompt);
    onText('已经输出');
    start.open();
    await hold.wait(signal);
    return { text: '意外继续' };
  };
  const first = f.ws.submit(body('执行中'));
  const sid = first.sids[0];
  await start.wait();
  f.ws.submit(body('排队中', { sid }));
  const ws = await f.reopen();
  assert.deepEqual(calls, ['执行中']);
  const turns = ws.conversation(sid).turns;
  assert.deepEqual(turns.map(turn => turn.phase), ['cancelled', 'cancelled']);
  assert.equal(turns[0].answer, '已经输出');
  assert.ok(!turns.some(turn => turn.running || turn.canCancel));
});
