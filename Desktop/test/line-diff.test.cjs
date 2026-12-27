'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createTwoFilesPatch, diffLines } = require('diff');
const { compareLines } = require('../lib/line-diff.cjs');

test('added and deleted files count lines like diffLines, including the final unterminated line', async () => {
  for (const text of ['', '\n', '\r\n', '甲\n\n乙\n', '甲\r\n\r\n乙', '🌊\r海\u2028岸', '尾\n\r']) {
    const count = diffLines('', text)[0]?.count ?? 0;
    assert.deepEqual(await compareLines('', text, null), { plus: count, minus: 0 });
    assert.deepEqual(await compareLines(text, '', null), { plus: 0, minus: count });
  }
});

const labels = ['a/说明.txt', 'b/说明.txt'];
const rows = Array.from({ length: 1200 }, (_, i) => `行${i}\r\n`).join('');

test('worker counts and four-line previews match the full diff across separate hunks', async () => {
  const before = rows + '尾';
  const after = rows.replace('行200\r\n', '甲\r\n乙\r\n').replace('行900\r\n', '') + '尾\n';
  const [counts, preview] = await Promise.all([
    compareLines(before, after, null),
    compareLines(before, after, labels),
  ]);
  assert.deepEqual(counts, { plus: 3, minus: 3 });
  assert.equal(preview, createTwoFilesPatch(...labels, before, after, '', '', { context: 4 }));
});

test('queued and running jobs can be cancelled without losing other results', async () => {
  await assert.rejects(compareLines('旧', '新', null, AbortSignal.abort()), { name: 'AbortError' });
  const active = new AbortController(), queued = new AbortController();
  // Occupy both workers before yielding. The expensive comparison must leave the event loop free.
  const reversed = rows.trimEnd().split('\r\n').reverse().join('\r\n');
  const running = compareLines(rows, reversed, null, active.signal);
  const kept = compareLines(rows, rows + '新增', null);
  const waiting = compareLines('长'.repeat(270000), '', labels, queued.signal);
  const next = compareLines(rows + '删除\n两行', rows, null);
  queued.abort(new Error('排队取消'));
  setImmediate(() => active.abort(new Error('执行中取消')));
  await Promise.all([
    assert.rejects(waiting, error => error === queued.signal.reason),
    assert.rejects(running, error => error === active.signal.reason),
  ]);
  assert.deepEqual(await kept, { plus: 1, minus: 0 });
  assert.deepEqual(await next, { plus: 0, minus: 2 });
  assert.equal(await compareLines(rows, rows, labels),
    createTwoFilesPatch(...labels, rows, rows, '', '', { context: 4 }));
});
