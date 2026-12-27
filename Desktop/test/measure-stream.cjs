'use strict';

// 在 Desktop 下运行 node test/measure-stream.cjs。只计构造状态和序列化
// （桌面用 V8，手机用 UTF-8 JSON），不包括落盘、传输、渲染和下方的正确性检查。
const assert = require('node:assert/strict');
const { performance } = require('node:perf_hooks');
const { isDeepStrictEqual } = require('node:util');
const { serialize } = require('node:v8');
const { Workspace } = require('../lib/workspace.cjs');
const { restoreDirectory } = require('../renderer/service-drafts.mjs');

const turnCount = 1200, warmup = 6, samples = 60;
const history = '模拟的历史回答。'.repeat(440);
const chunk = '正常输出';

function syntheticWorkspace() {
  const sid = 'synthetic';
  const turns = Array.from({ length: turnCount }, (_, index) => {
    const running = index === turnCount - 1;
    return {
      sid, id: 'turn-' + index, prompt: '问题 ' + index, running,
      phase: running ? 'run' : 'done', status: running ? '执行中' : '已完成',
      answer: running ? '' : history, steps: ['读取文件', '检查内容', '汇总结果'], files: [],
    };
  });
  // 跳过会读写本机数据的构造器，保留真实的 emit 和状态生成逻辑。
  const ws = Object.assign(Object.create(Workspace.prototype), {
    data: { selected: sid, sessions: [{ id: sid, turns }], projects: [], sources: [] },
    official: { providers: [] }, store: { protected: false }, changed() {},
    revision: 1, fullRevision: 1, streaming: null, phoneTags: new Map(), providersTag: '0'.repeat(32),
  });
  return { ws, active: turns.at(-1) };
}

function measure(read) {
  const start = performance.now();
  const state = read();
  const bytes = serialize(state).byteLength;
  return { state, bytes, ms: performance.now() - start };
}

function summarize(rows) {
  const values = key => rows.map(row => row[key]).sort((a, b) => a - b);
  const bytes = values('bytes'), ms = values('ms');
  const percentile = (sorted, p) => sorted[Math.ceil(sorted.length * p) - 1];
  return {
    'P50 字节': percentile(bytes, 0.5), 'P95 字节': percentile(bytes, 0.95),
    'P50 毫秒': percentile(ms, 0.5).toFixed(4), 'P95 毫秒': percentile(ms, 0.95).toFixed(4),
  };
}

const { ws, active } = syntheticWorkspace();
const client = ws.desktopState();
assert.equal(client.current.turns.length, turnCount);
const full = [], delta = [];
const snapshot = () => measure(() => ws.state(true));

for (let i = 0; i < warmup + samples; i++) {
  ws.appendReply(active,chunk);
  const cursor = { selected: client.selected, revision: client.revision };
  const update = () => measure(() => ws.desktopState(cursor));
  // 每对读取同一版内容，交替先后顺序。仅保留数值样本，避免累积历史快照。
  let base, patch;
  if (i % 2) {
    patch = update();
    base = snapshot();
  } else {
    base = snapshot();
    patch = update();
  }
  const current = base.state.current.turns.at(-1);
  assert.equal(current.answer, chunk.repeat(i + 1));
  assert.equal(patch.state.partial, true);
  assert.ok(!JSON.stringify(patch.state).includes('模拟的历史回答。'));
  assert.deepEqual(patch.state, {
    partial: true, revision: base.state.revision, selected: base.state.selected, turn: current,
  });
  client.current.turns[turnCount - 1] = patch.state.turn;
  client.revision = patch.state.revision;
  if (i >= warmup) {
    full.push({ bytes: base.bytes, ms: base.ms });
    delta.push({ bytes: patch.bytes, ms: patch.ms });
  }
}

assert.ok(isDeepStrictEqual(client, ws.state(true)), '合并增量后的完整会话应与全量状态相同');
console.log(`Node ${process.version}，${turnCount} 轮，预热 ${warmup} 对，采样 ${samples} 对`);
console.table({ 全量: summarize(full), 增量: summarize(delta) });

// 另一组只比较同一轮中的完整内容与新增文字。加入中文、代理对和长步骤。
const { TranscriptWindow } = require('../renderer/transcript.mjs');
const view = new TranscriptWindow();
const wholeTurn = [], suffix = [];
active.prompt = '合成长问题'.repeat(1500);
active.answer = '长回复🌲'.repeat(48000);
active.steps = Array.from({length:100},(_,i)=>'正在处理步骤 '+i);
ws.emit(false,active);
let previous = ws.desktopState({selected:client.selected,revision:client.revision,append:true});
for (let i = 0; i < warmup + samples; i++) {
  if (i % 8 === 0) active.steps.push('新的步骤 '+i);
  ws.appendReply(active,chunk);
  const cursor={selected:client.selected,revision:previous.revision};
  const whole=()=>measure(()=>ws.desktopState(cursor));
  const tail=()=>measure(()=>ws.desktopState({...cursor,append:true}));
  const first=i%2 ? whole() : tail(), second=i%2 ? tail() : whole();
  const [complete,patch]=i%2 ? [first,second] : [second,first];
  assert.equal(patch.state.turn.append.text,chunk);
  const turn=view.expand(previous.turn,patch.state.turn);
  assert.deepEqual(turn,complete.state.turn);
  previous={revision:patch.state.revision,turn};
  if (i>=warmup) {
    wholeTurn.push({bytes:complete.bytes,ms:complete.ms});
    suffix.push({bytes:patch.bytes,ms:patch.ms});
  }
}
console.table({ 整轮: summarize(wholeTurn), 新增: summarize(suffix) });

// Measure switching the appearance without a conversation, isolating the cost
// of transmitting a large but unchanged catalog from all transcript work.
function measureDirectory() {
  const models = Array.from({ length: 6000 }, (_, i) => 'org/contact-' + String(i).padStart(5, '0'));
  const host = Object.assign(Object.create(Workspace.prototype), {
    data: { selected: '', sessions: [], projects: [], disabled: [], theme: 'dark',
      sources: [{ id: 'sample', title: '示例', models, tools: true }] },
    official: { providers: [] }, revision: 1, providersTag: '1'.repeat(32), store: { protected: true },
  });
  const first = host.desktopState();
  const cursor = { knownProviders: first.providersTag };
  const all = [], reused = [];
  for (let i = 0; i < warmup + samples; i++) {
    host.data.theme = i % 2 ? 'dark' : 'light';
    host.revision++;
    const a = measure(() => host.desktopState(i % 2 ? cursor : {}));
    const b = measure(() => host.desktopState(i % 2 ? {} : cursor));
    const [complete, lean] = i % 2 ? [b, a] : [a, b];
    assert.equal(lean.state.providersUnchanged, true);
    assert.deepEqual(restoreDirectory(lean.state, first), complete.state);
    if (i >= warmup) {
      all.push({ bytes: complete.bytes, ms: complete.ms });
      reused.push({ bytes: lean.bytes, ms: lean.ms });
    }
  }
  console.log('桌面切换主题，' + models.length + ' 个模型，无对话');
  console.table({ 完整目录: summarize(all), 复用目录: summarize(reused) });
}

measureDirectory();

// 用手机实际读取的 /session 路由对照完整历史，同时检查能否用上次收到的
// 公开记录和本次新内容重组出完全相同的会话。
async function measurePhone() {
  const count = 500, preheat = 3, pairs = 20, id = 'test';
  const turns = Array.from({ length: count }, (_, i) => ({
    id: String(i), sid: id, prompt: '第 ' + i + ' 轮', running: i === count - 1,
    answer: i === count - 1 ? '待更新' : '历史答复'.repeat(400), steps: [], files: [], activity: '',
  }));
  const host = Object.assign(Object.create(Workspace.prototype), {
    data: { selected: id, sessions: [{ id, turns }] }, phoneTags: new Map(), revision: 1, changed() {},
  });
  const poll = async known => {
    const route = '/session?id=' + id + (known
      ? '&knownTurns=' + known.turnsTag + '&knownPrefix=' + known.prefixTag : '');
    const start = performance.now();
    const state = await host.mobile('GET', route);
    const bytes = Buffer.byteLength(JSON.stringify(state));
    return { state, stats: { bytes, ms: performance.now() - start } };
  };
  let { state: known } = await poll();
  const received = known.turns, unchanged = await poll(known);
  assert.equal(unchanged.state.turnsUnchanged, true);
  assert.equal(unchanged.state.turns, undefined);
  const all = [], tail = [];
  for (let i = 0; i < preheat + pairs; i++) {
    host.appendReply(turns.at(-1), '更新' + i);
    const first = await poll(i % 2 ? known : null);
    const second = await poll(i % 2 ? null : known);
    const [snapshot, patch] = i % 2 ? [second, first] : [first, second];
    assert.equal(patch.state.turns, undefined);
    assert.equal(patch.state.turnCount, received.length);
    assert.equal(patch.state.prefixTag, known.prefixTag);
    assert.notEqual(patch.state.turnsTag, known.turnsTag);
    assert.equal(patch.state.turnsTag, snapshot.state.turnsTag);
    assert.equal(patch.state.lastTurn.id, received.at(-1).id);
    received[received.length - 1] = patch.state.lastTurn;
    assert.deepEqual(received, snapshot.state.turns);
    known = patch.state;
    if (i >= preheat) {
      all.push(snapshot.stats);
      tail.push(patch.stats);
    }
  }
  console.log('手机 JSON，' + count + ' 轮，预热 ' + preheat + ' 对，采样 ' + pairs +
    ' 对，历史未变化时 ' + unchanged.stats.bytes + ' 字节');
  console.table({ 全量: summarize(all), 末轮: summarize(tail) });
}

measurePhone().catch(error => { console.error(error); process.exitCode = 1; });
