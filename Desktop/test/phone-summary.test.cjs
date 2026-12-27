'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { Workspace } = require('../lib/workspace.cjs');

// GET /state reads these in-memory fields only. No files, models or transport.
function catalog(turns) {
  const ws = Object.create(Workspace.prototype);
  const session = { id: 's', pid: 'p', groupID: 'g', title: '合成会话', updated: 1, unread: true, turns };
  ws.data = { sessions: [session], projects: [] };
  ws.catalog = () => [];
  ws.revision = 1;
  ws.providersTag = 'test-directory';
  return { session, ws };
}

test('phone summary distinguishes consecutive results while an earlier review remains open', async () => {
  const review = { id: 'old', phase: 'done', status: '待合并', canApply: true };
  const result = { id: 'first', phase: 'done', status: '已完成', answer: '不应进入列表' };
  const { session, ws } = catalog([review, result]);
  const read = async () => (await ws.mobile('GET', '/state?knownProviders=test-directory')).sessions[0];
  const initial = await read();
  assert.equal(initial.attentionID, 'old');
  assert.equal(initial.lastTurnID, result.id);
  assert.equal(initial.lastPhase, 'done');
  assert.equal(JSON.stringify(initial).includes(result.answer), false);
  ws.revision++;
  assert.deepEqual(await read(), initial);
  session.turns.push({ ...result, id: 'second' });
  assert.deepEqual(await read(), { ...initial, lastTurnID: 'second' });
  session.turns.push({ id: 'third', phase: 'failed', status: '未完成' });
  const failed = await read();
  assert.equal(failed.lastTurnID, 'third');
  assert.equal(failed.lastPhase, 'failed');
  assert.equal(failed.attentionID, 'old');
  assert.equal(session.unread, true);
});

test('phone summary distinguishes empty, running and queued turns without guessing from the status', async () => {
  const { session, ws } = catalog([]);
  const read = async () => (await ws.mobile('GET', '/state')).sessions[0];
  const empty = await read();
  assert.equal(empty.lastTurnID, undefined);
  assert.equal(empty.lastPhase, undefined);
  session.turns.push({ id: 'active', phase: 'run', running: true, status: '正在处理' },
    { id: 'next', phase: 'queued', running: true, status: '等待' });
  const snapshot = await read();
  assert.equal(snapshot.activeID, 'active');
  assert.equal(snapshot.lastTurnID, 'next');
  assert.equal(snapshot.lastPhase, 'queued');
  assert.equal(snapshot.status, '正在处理');
  assert.equal(session.unread, true);
});

test('checking a receipt never starts work, crosses pairings or marks the session read', async () => {
  const {session, ws} = catalog([]);
  const rid='af'.repeat(16);
  ws.data.receipts = {['first:'+rid]:{sids:['s'],jids:['job']}};
  ws.submit = () => assert.fail('receipt query submitted a new task');
  assert.equal((await ws.mobile('GET','/state')).receiptLookup,true);
  const read = (id,device) => ws.mobile('GET','/receipt?id='+id,{},device);
  assert.deepEqual(await read(rid,'second'), {found:false,requestID:rid});
  assert.deepEqual(await read('f'.repeat(32),'first'), {found:false,requestID:'f'.repeat(32)});
  assert.deepEqual(await read(rid,'first'), {found:true,requestID:rid,sids:['s'],jids:['job'],hasImages:false});
  await assert.rejects(read('bad','first'));
  assert.equal(session.unread,true);
});
