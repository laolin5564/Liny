'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const { uid } = require('../lib/store.cjs');
const { fixture, body, target, finished, gate } = require('./workspace-helpers.cjs');

async function proposal(t) {
  const f = await fixture(t);
  const device = uid();
  const pid = await f.ws.addProject(f.folder);
  const write = (base, name, value) => fs.writeFile(path.join(base, name), Buffer.from([0, value]));
  await write(f.folder, 'a.bin', 1);
  await write(f.folder, 'b.bin', 1);
  f.official.run = async ({ cwd }) => {
    await write(cwd, 'a.bin', 2);
    await write(cwd, 'b.bin', 2);
    return { text: '两个候选文件' };
  };
  const send = await f.ws.mobile('POST', '/send', body('修改两个文件', {
    pid, targets: [target('alpha', 'edit')], requestID: uid(),
  }), device);
  const [turn] = await finished(f.ws, send);
  assert.equal(turn.phase, 'done', turn.error);
  const session = '/session?id=' + turn.sid + '&details=1';
  return {
    action: action => f.ws.mobile('POST', '/action', { id: turn.id, action }, device),
    poll: tag => f.ws.mobile('GET', session + (tag ? '&knownTurns=' + tag : ''), {}, device),
    edit: (file, value) => write(f.folder, file, value),
    disk: async () => Promise.all(['a.bin', 'b.bin'].map(async file =>
      (await fs.readFile(path.join(f.folder, file)))[1])),
    reopen: () => f.reopen(),
    ws: f.ws,
  };
}

test('phone merge keeps the original undo conflict visible after a lost reply and restart', async t => {
  const p = await proposal(t);
  await p.edit('a.bin', 2); // Already matched before apply, outside the undo set.
  assert.deepEqual(await p.action('apply'), { ok: true });
  assert.deepEqual(await p.disk(), [2, 2]);
  const applied = await p.poll();
  await p.edit('b.bin', 3);
  await assert.rejects(p.action('undo'), /冲突/);
  assert.deepEqual(await p.disk(), [2, 3]);
  const changed = await p.poll(applied.turnsTag);
  assert.ok(changed.turns, 'failed undo must invalidate the prior successful snapshot');
  assert.equal(changed.turns[0].merge, 'undoConflict');
  assert.equal(changed.session.attentionID, changed.turns[0].id);
  assert.match(changed.session.attentionReason, /撤回.*冲突/);
  await p.reopen();
  const [blocked] = (await p.poll()).turns;
  assert.match(blocked.mergeError, /冲突/);
  assert.deepEqual(blocked.conflicts, ['b.bin']);
  assert.deepEqual(blocked.written, ['b.bin']);
  assert.ok(blocked.canUndo && !blocked.canApply);
  await p.edit('b.bin', 2);
  const attempts = await Promise.allSettled([p.action('undo'), p.action('undo')]);
  assert.deepEqual(attempts.map(r => r.status), ['fulfilled', 'rejected']);
  assert.deepEqual(await p.disk(), [2, 1]);
  const [done] = (await p.poll()).turns;
  assert.equal(done.merge, 'reverted');
  assert.equal(done.mergeError, '');
  assert.deepEqual(done.written, []);
  assert.deepEqual(done.conflicts, []);
  assert.ok(done.canApply && !done.canUndo);
  assert.equal((await p.poll()).session.attentionReason, '');
});

test('phone merge distinguishes candidate, blocked batch, written subset and already matching content', async t => {
  const p = await proposal(t);
  const [candidate] = (await p.poll()).turns;
  assert.equal(candidate.merge, 'preview');
  assert.deepEqual(candidate.pendingPaths.slice().sort(), ['a.bin', 'b.bin']);
  await p.edit('b.bin', 3);
  await assert.rejects(p.action('apply'), /冲突/);
  const [blocked] = (await p.poll()).turns;
  assert.equal(blocked.merge, 'conflict');
  assert.deepEqual(blocked.written, []);
  assert.deepEqual(blocked.conflicts, ['b.bin']);
  assert.deepEqual(blocked.pendingPaths.slice().sort(), ['a.bin', 'b.bin']);
  assert.deepEqual(await p.disk(), [1, 3]);
  await p.edit('b.bin', 2);
  await p.action('apply');
  const [applied] = (await p.poll()).turns;
  assert.equal(applied.merge, 'applied');
  assert.deepEqual(applied.pendingPaths, []);
  assert.deepEqual(applied.written, ['a.bin']);
  assert.deepEqual(applied.conflicts, []);
  assert.deepEqual(await p.disk(), [2, 2]);
  await p.action('undo');
  assert.deepEqual(await p.disk(), [1, 2]);
  await p.edit('a.bin', 2);
  await p.action('apply');
  const [matched] = (await p.poll()).turns;
  assert.equal(matched.merge, 'unchanged');
  assert.deepEqual(matched.written, []);
  assert.ok(!matched.canApply && !matched.canUndo);
});

test('phone merge suppresses stale active results and validates both sides of an in-flight write', async t => {
  const p = await proposal(t);
  const started = gate(), finish = gate();
  const merge = p.ws.files.merge.bind(p.ws.files);
  t.mock.method(p.ws.files, 'merge', async (...args) => {
    started.open();
    await finish.wait();
    return merge(...args);
  });
  const prior = await p.poll();
  const write = p.action('apply');
  await started.wait();
  let active;
  try {
    active = await p.poll(prior.turnsTag);
    const [row] = active.turns;
    assert.equal(row.localOp, 'apply');
    assert.equal(row.written, undefined);
    assert.equal(row.merge, undefined);
    assert.equal(active.session.activeID, row.id);
    assert.ok(active.session.running && !row.canApply && !row.canUndo);
    await assert.rejects(p.action('apply'));
    await assert.rejects(p.action('undo'));
    assert.deepEqual(await p.disk(), [1, 1]);
  } finally {
    finish.open();
    await write;
  }
  const [settled] = (await p.poll(active.turnsTag)).turns;
  assert.equal(settled.merge, 'applied');
  assert.deepEqual(settled.written.slice().sort(), ['a.bin', 'b.bin']);
  assert.deepEqual(await p.disk(), [2, 2]);
});

test('phone merge reports failed metadata commit after rollback without advertising a write', async t => {
  const p = await proposal(t);
  const before = await p.poll();
  const save = t.mock.method(p.ws.store, 'save', () => {
    throw Object.assign(Error('模拟错误 /private/local/path'), { code:'ENOSPC' });
  });
  try { await assert.rejects(p.action('apply'), { code:'ENOSPC' }); }
  finally { save.mock.restore(); }
  const [row] = (await p.poll(before.turnsTag)).turns;
  assert.deepEqual(await p.disk(), [1, 1]);
  assert.deepEqual(row.written, []);
  assert.equal(row.merge, 'preview');
  assert.ok(row.canApply && !row.canUndo && row.mergeError);
  assert.ok(!JSON.stringify(row).includes('/private/local/path'));
  await p.action('apply');
  const [done] = (await p.poll()).turns;
  assert.equal(done.merge, 'applied');
  assert.equal(done.mergeError, '');
  assert.deepEqual(await p.disk(), [2, 2]);
});
