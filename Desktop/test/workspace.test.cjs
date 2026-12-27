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

test('Codex speed follows the queued turn and conversation, never another provider or new session', async t => {
  const f = await fixture(t);
  const { ws, official } = f;
  const seen = [];
  official.providers.push({ id: 'codex', title: 'Codex' });
  official.probe = async () => ({ available: true, defaultModel: 'gpt-demo', models: [
    { id: 'gpt-demo', supportsFast: true }, { id: 'gpt-standard', supportsFast: false },
  ] });
  official.run = async opts => { seen.push(opts); return { text: '收到', native: 'sample' }; };
  await ws.refresh();
  const [other,, codex] = ws.state().providers;
  assert.equal(codex.supportsCodexFast, true);
  assert.deepEqual(codex.models.map(m => m.supportsFast), [true, false]);
  assert.ok(!('supportsCodexFast' in other) && !('supportsFast' in other.models[0]));
  const send = (fields, sid) => ws.submit(body('提问', { sid, targets: [{ ...target('codex'), ...fields }] }));
  assert.throws(() => send({ codexFast: 'false' }), /快速模式/);
  const { sids: [sid] } = send({ codexFast: true });
  const next = send({ codexFast: false }, sid);
  await finished(ws, next);
  assert.deepEqual(seen.map(o => o.codexFast), [true, false]);
  assert.equal(seen[1].native, 'sample');
  assert.deepEqual(ws.conversation(sid).turns.map(r => r.codexFast), [true, false]);
  assert.equal(ws.conversation(sid).session.codexFast, false);
  const phone = await ws.mobile('POST', '/send', body('手机续聊', {
    sid, requestID: uid(), targets: [{ ...target('codex'), codexFast: true }],
  }), uid());
  await finished(ws, phone);
  assert.equal(seen.at(-1).codexFast, true);
  assert.equal(ws.state(true).current.session.codexFast, true);
  assert.ok(!('codexFast' in ws.data.defaults));
  await finished(ws, send({}));
  await finished(ws, send({ model: 'gpt-standard', codexFast: true }));
  assert.deepEqual(seen.slice(-2).map(o => o.codexFast), [false, false]);
  const [otherTurn] = await finished(ws, send({ provider: 'alpha', codexFast: true }));
  assert.ok(!('codexFast' in otherTurn) && !('codexFast' in seen.at(-1)));
  const reopened = await f.reopen();
  assert.equal(reopened.conversation(sid).session.codexFast, true);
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

test('desktop stream sends one public turn and invalidates on selection, rename and completion', async t => {
  const {ws,official}=await fixture(t);
  const first=await finished(ws,ws.submit(body('不得重发的历史')));
  const sid=first[0].sid, release=gate(), ready=gate();
  let stream;
  official.run=async opts=>{
    stream=opts; ready.open();
    await release.wait(opts.signal);
    return {text:'新的回复'};
  };
  const receipt=ws.submit(body('流式问题',{sid}));
  try {
    await ready.wait();
    const initial=ws.desktopState();
    assert.equal(initial.current.turns.length,2);
    stream.onText('新的');stream.onStep('正在查看');stream.onText('回');
    const patch=ws.desktopState(initial);
    assert.equal(patch.partial,true);
    assert.equal(patch.turn.answer,'新的回');
    assert.equal(patch.turn.steps[0].body,'正在查看');
    assert.ok(!JSON.stringify(patch).includes(first[0].prompt));
    assert.deepEqual(patch.turn,ws.state(true).current.turns.at(-1));
    assert.ok(!('origin' in patch.turn));
    assert.ok(!ws.desktopState({...patch,revision:patch.revision+20}).partial);
    assert.ok(!ws.desktopState({...initial,selected:'scratch'}).partial);
    ws.updateSession(sid,{title:'改名'});
    assert.equal(ws.desktopState(initial).current.session.title,'改名');
    ws.select('');
    const empty=ws.desktopState(patch);
    stream.onText('复');
    const background=ws.desktopState(empty);
    assert.equal(background.partial,true);
    assert.equal(background.turn,null);
    ws.select(sid);
    const fresh=ws.desktopState(background);
    assert.equal(fresh.current.turns.at(-1).answer,'新的回复');
    release.open();
    await finished(ws,receipt);
    assert.equal(ws.desktopState(fresh).current.turns.at(-1).phase,'done');
  } finally { release.open(); }
});

test('stream patches coalesce chunks and steps, then recover on lost updates, edits and final replacement', async t => {
  const {ws,official}=await fixture(t);
  const release=gate(),ready=gate();
  const {TranscriptWindow}=await import('../renderer/transcript.mjs'),view=new TranscriptWindow();
  let stream;
  official.run=async opts=>{
    stream=opts;ready.open();await release.wait(opts.signal);
    return {text:'客户端替换的终稿'};
  };
  const receipt=ws.submit(body('原始长问题'.repeat(500)));
  try {
    await ready.wait();
    const read=last=>ws.desktopState({selected:last.selected,revision:last.revision,append:true});
    const initial=ws.desktopState(),prefix='长篇回答🌲'.repeat(24000);
    stream.onText(prefix);
    stream.onStep('第一步');
    const first=read(initial);
    assert.equal(first.turn.answer,prefix);
    stream.onText('新');stream.onText('增🌏');stream.onStep('第二步');stream.onStep('第三步');
    const next=read(first);
    assert.ok(JSON.stringify(next).length<600);
    assert.equal(next.turn.append.text,'新增🌏');
    assert.equal(next.turn.append.steps[0].id,next.turn.id+'-1');
    const updated=view.expand(first.turn,next.turn);
    assert.deepEqual(updated,ws.state(true).current.turns.at(-1));
    assert.equal(view.expand(updated,next.turn),null);
    assert.equal(view.expand({...first.turn,id:'other'},next.turn),null);
    assert.equal(view.expand({...first.turn,steps:[]},next.turn),null);
    assert.equal(read(next).turn,null);
    stream.onText('一');
    const lost=read(next);
    assert.equal(lost.turn.append.text,'一');
    stream.onText('二');
    const recovered=read(next);
    assert.deepEqual(recovered.turn,ws.state(true).current.turns.at(-1));
    const live=ws.findTurn(receipt.jids[0]).turn;
    live.answer='重写后';stream.onText('的内容');
    const revised=read(recovered);
    assert.equal(revised.turn.answer,'重写后的内容');
    live.steps[0]='改动的步骤';
    stream.onStep('第四步');
    const steps=read(revised);
    assert.deepEqual(steps.turn,ws.state(true).current.turns.at(-1));
    stream.onText('又一行');
    assert.equal(ws.desktopState(steps).turn.answer,live.answer);
    release.open();
    await finished(ws,receipt);
    const final=read(steps);
    assert.equal(final.current.turns.at(-1).answer,'客户端替换的终稿');
    assert.equal(ws.delivered,null);
  } finally { release.open(); }
});

test('split secrets never reach live desktop snapshots, even on an interrupted custom response', async t => {
  const {ws}=await fixture(t), key='fake-abcdef';
  await ws.put({...profile,apiKey:key});
  const seen=[];
  ws.api.run=async ({onText})=>{
    for (const part of ['开始fake-','ab','cdef结束fa']) {
      onText(part);seen.push(ws.state(true).current.turns.at(-1).answer);
    }
    throw Error('连接中断');
  };
  const [turn]=await finished(ws,ws.submit(body('前缀',{targets:[target(profile.id)]})));
  assert.deepEqual(seen,['开始','开始','开始〔密钥已隐藏〕结束']);
  assert.equal(turn.phase,'failed');
  assert.equal(turn.answer,'开始〔密钥已隐藏〕结束fa');
});

test('a failed final checkpoint does not strand the next accepted request or dispatch it twice', async t => {
  const {ws,official}=await fixture(t);
  const ready=gate(),release=gate(),seen=[];
  official.run=async opts=>{
    seen.push(opts.prompt);
    if (opts.prompt==='任务 A') {
      ready.open();
      await release.wait(opts.signal);
    }
    return {text:opts.prompt+' 完成'};
  };
  const a=ws.submit(body('任务 A')), sid=a.sids[0];
  await ready.wait();
  const first=ws.queues.get(sid), b=ws.submit(body('任务 B',{sid}));
  const save=ws.store.save.bind(ws.store);
  ws.store.save=()=>{
    ws.store.save=save;
    throw Object.assign(Error('模拟写入失败'),{code:'ENOSPC'});
  };
  release.open();
  await assert.rejects(first,{code:'ENOSPC'});
  const [second]=await finished(ws,b);
  assert.deepEqual(seen,['任务 A','任务 B']);
  assert.equal(second.phase,'done');
  assert.equal(ws.jobs.size,0);
  assert.deepEqual((await json(ws.store.library)).sessions[0].turns.map(t=>t.answer),['任务 A 完成','任务 B 完成']);
});

test('a failed library save after apply or undo restores both project and conversation across reopen', async t => {
  const fs=require('node:fs/promises');
  const f=await fixture(t), file=path.join(f.folder,'example.txt');
  await fs.writeFile(file,'原文');
  f.official.run=async ({cwd})=>{
    await fs.writeFile(path.join(cwd,'example.txt'),'修改');
    return {text:'完成'};
  };
  const pid=await f.ws.addProject(f.folder);
  const [turn]=await finished(f.ws,f.ws.submit(body('写入',{pid,targets:[target('alpha','edit')],auto:false})));
  for (const [op,before,after] of [['apply','原文','修改'],['undo','修改','原文']]) {
    const {ws}=f, save=ws.store.save.bind(ws.store);
    ws.store.save=()=>{ throw Object.assign(Error('模拟写入失败'),{code:'ENOSPC'}); };
    try { await assert.rejects(ws.action(turn.id,op),{code:'ENOSPC'}); }
    finally { ws.store.save=save; }
    assert.equal(await fs.readFile(file,'utf8'),before);
    const field=op==='apply'?'canApply':'canUndo';
    assert.ok(ws.findTurn(turn.id).turn[field]);
    assert.ok((await json(ws.store.library)).sessions[0].turns[0][field]);
    await f.reopen();
    assert.ok(f.ws.findTurn(turn.id).turn[field]);
    await f.ws.action(turn.id,op);
    assert.equal(await fs.readFile(file,'utf8'),after);
  }
});

test('parallel snapshots share a project, writes are exclusive, and later readers wait for rollback', async t => {
  const {ws,folder}=await fixture(t);
  const pid=await ws.addProject(folder);
  const [turn]=await finished(ws,ws.submit(body('并行任务',{pid})));
  const session=ws.getSession(turn.sid);
  turn.canApply=true;
  const release=gate(), rollback=gate(), firstPair=gate(), writing=gate();
  const entered=[];
  ws.files.start=async read=>{
    entered.push(read.id);
    if (entered.length===2) firstPair.open();
    await release.wait();
    return folder;
  };
  ws.files.merge=async()=>{
    entered.push('merge');
    writing.open();
    await rollback.wait();
    entered.push('rollback');
    throw Error('模拟合并失败');
  };
  const read=id=>ws.captureProject({id,sid:turn.sid},folder,new AbortController().signal);
  const left=read('a'),right=read('b');
  await firstPair.wait();
  const merge=ws.integrate(session,turn,false);
  const later=read('c');
  await new Promise(done=>setImmediate(done));
  assert.deepEqual(entered,['a','b']);
  release.open();
  await Promise.all([left,right]);
  await writing.wait();
  assert.deepEqual(entered,['a','b','merge']);
  rollback.open();
  await assert.rejects(merge,/模拟合并失败/);
  await later;
  assert.deepEqual(entered,['a','b','merge','rollback','c']);
  assert.equal(ws.captures.size,0);
  assert.equal(ws.merges.size,0);
});

test('desktop changes reuse both directory views while probes, edits and restarts return a fresh pair',async t=>{
  const {restoreDirectory}=require('../renderer/service-drafts.mjs');
  const f=await fixture(t), {ws}=f;
  const models=Array.from({length:6000},(_,i)=>'org/Entry-'+i);
  await ws.put({...profile,models,modelTitles:{[models[5999]]:'最后一项'},apiKey:'fake-key-for-test'});
  const first=ws.desktopState(), knownProviders=first.providersTag;
  const poll=()=>f.ws.desktopState({knownProviders});
  assert.equal(first.sources[0].models.length,6000);
  assert.ok(!JSON.stringify(first).includes('fake-key-for-test'));
  assert.equal(first.providers.at(-1).models[5999].title,'最后一项');
  const mobile=ws.state();
  assert.notEqual(knownProviders,mobile.providersTag);
  assert.deepEqual(ws.desktopState({knownProviders:mobile.providersTag}),first);
  assert.deepEqual(ws.state(false,knownProviders),mobile);

  const catalog=ws.catalog.bind(ws);
  let fullReads=0;
  ws.catalog=(include=true)=>{ if (include) fullReads++; return catalog(include); };
  const send=model=>ws.submit(body('单独一轮',{targets:[{...target(profile.id),model}]}));
  assert.throws(()=>send('org/entry-5999'),/模型目录已改变/);
  const [manual]=await finished(ws,send('org/Entry-5999'));
  const [auto]=await finished(ws,send(''));
  assert.equal(manual.model,models.at(-1));
  assert.equal(auto.model,models[0]);
  ws.setTheme('dark');
  ws.select(manual.sid);
  ws.updateSession(manual.sid,{title:'切换后的标题'});
  const partial=poll();
  assert.equal(partial.providersUnchanged,true);
  assert.deepEqual(partial.providers,[]);
  assert.deepEqual(partial.sources,[]);
  assert.equal(fullReads,0);
  const restored=restoreDirectory(partial,first);
  assert.equal(restored.providers,first.providers);
  assert.equal(restored.sources,first.sources);
  assert.equal(restored.current.session.title,'切换后的标题');
  assert.equal(restored.theme,'dark');
  assert.deepEqual(restored,ws.state(true));
  ws.toggle(profile.id,false);
  assert.equal(poll().providers.at(-1).enabled,false);
  assert.equal(poll().sources[0].hasKey,true);
  const checking=ws.probe('alpha');
  assert.equal(poll().providers[0].checking,true);
  await checking;
  assert.equal(poll().providers[0].available,true);
  await ws.put({...profile,models:['changed']},profile.id);
  assert.deepEqual(poll().sources[0].models,['changed']);
  const before=ws.state(true);
  await f.reopen();
  const reopened=f.ws.desktopState({knownProviders:before.providersTag});
  assert.notEqual(reopened.providersTag,before.providersTag);
  assert.deepEqual(reopened.sources[0].models,['changed']);
  f.ws.remove(profile.id);
  const removed=f.ws.desktopState({knownProviders:reopened.providersTag});
  assert.equal(removed.providersUnchanged,undefined);
  assert.deepEqual(removed.sources,[]);
  assert.ok(removed.providers.every(p=>p.id!==profile.id));
});

test('provider tags skip unchanged directories but track probes, edits, removal and restarts',async t=>{
  const f=await fixture(t);
  const poll=tag=>f.ws.mobile('GET','/state'+(tag?'?knownProviders='+tag:''),{});
  await f.ws.put({...profile,apiKey:'test-only-credential'});
  const first=await poll();
  assert.match(first.providersTag,/^[a-f0-9]{32}$/);
  assert.ok(first.providers.some(p=>p.id===profile.id));
  assert.ok(!JSON.stringify(first).includes('test-only-credential'));
  const [turn]=await finished(f.ws,f.ws.submit(body('会话有变动')));
  const same=await poll(first.providersTag);
  assert.equal(same.providersUnchanged,true);
  assert.deepEqual(same.providers,[]);
  assert.equal(same.sessions[0].id,turn.sid);
  assert.deepEqual((await poll()).providers,first.providers);
  assert.deepEqual((await poll('invalid')).providers,first.providers);
  await f.ws.put({...profile,models:['another']},profile.id);
  const edited=await poll(first.providersTag);
  assert.deepEqual(edited.providers.find(p=>p.id===profile.id).models.map(m=>m.id),['another']);
  f.ws.remove(profile.id);
  const removed=await poll(edited.providersTag);
  assert.ok(removed.providers.length && !removed.providers.some(p=>p.id===profile.id));
  const probe=f.ws.probe('alpha');
  const checking=await poll(removed.providersTag);
  assert.ok(checking.providers.some(p=>p.checking));
  await probe;
  const ready=await poll(checking.providersTag);
  assert.ok(ready.providers.some(p=>p.id==='alpha' && p.available));
  const save=f.ws.store.save;
  f.ws.store.save=()=>{throw Error('存储失败');};
  try { assert.throws(()=>f.ws.toggle('alpha',false),/存储失败/); }
  finally { f.ws.store.save=save; }
  assert.equal((await poll(ready.providersTag)).providersUnchanged,true);
  assert.deepEqual((await poll()).providers,ready.providers);
  f.ws.toggle('alpha',false);
  const disabled=await poll(ready.providersTag);
  assert.ok(disabled.providers.length && !disabled.providers.some(p=>p.id==='alpha'));
  await f.reopen();
  const fresh=await poll(disabled.providersTag);
  assert.notEqual(fresh.providersTag,disabled.providersTag);
  assert.ok(fresh.providers.length);
});

test('mobile streaming reuses only an exact historical prefix, preserving the full last public turn',async t=>{
  const f=await fixture(t), {ws}=f;
  const [first]=await finished(ws,ws.submit(body('历史'.repeat(3000))));
  const sid=first.sid;
  const [last]=await finished(ws,ws.submit(body('最新',{sid})));
  const poll=(cursor,detail='')=>f.ws.mobile('GET','/session?id='+sid+detail+
    (cursor?'&knownTurns='+cursor.turnsTag+'&knownPrefix='+(cursor.prefixTag||''):''),{});
  const base=await poll();
  assert.match(base.prefixTag,/^[a-f0-9]{32}$/);
  ws.appendReply(last,'增量');
  const update=await poll(base);
  assert.equal(update.turnCount,2);
  assert.equal(update.prefixTag,base.prefixTag);
  assert.notEqual(update.turnsTag,base.turnsTag);
  assert.equal(update.turns,undefined);
  assert.deepEqual(update.lastTurn,(await poll()).turns[1]);
  assert.ok(!JSON.stringify(update).includes(first.answer));
  assert.ok(JSON.stringify(update).length<JSON.stringify(base).length/10);
  assert.equal((await poll(update)).turnsUnchanged,true);
  ws.appendReply(last,'第二次');
  assert.match((await poll(base)).lastTurn.answer,/增量第二次/);
  assert.equal((await poll({...base,prefixTag:''})).turns.length,2);
  assert.equal((await poll({...base,prefixTag:uid()})).turns.length,2);
  const detailed=await poll(base,'&details=1');
  assert.equal(detailed.turns.length,2);
  assert.notEqual(detailed.prefixTag,base.prefixTag);
  ws.appendReply(first,'补正');
  const revised=await poll(detailed,'&details=1');
  assert.match(revised.turns[0].answer,/补正/);
  assert.notEqual(revised.prefixTag,detailed.prefixTag);
  await f.reopen();
  assert.equal((await poll(revised,'&details=1')).turns.length,2);
});

test('mobile polls can omit identical history, with no reuse across edits, sessions or restarts',async t=>{
  const f=await fixture(t);
  const [first]=await finished(f.ws,f.ws.submit(body('对话甲')));
  const [second]=await finished(f.ws,f.ws.submit(body('对话乙')));
  const poll=(turn,tag='')=>f.ws.mobile('GET','/session?id='+turn.sid+(tag?'&knownTurns='+tag:''),{});
  // Read both once so their unread flags do not affect subsequent polls.
  await poll(second);
  const full=await poll(first);
  assert.match(full.turnsTag,/^[a-f0-9]{32}$/);
  assert.equal(full.turns[0].answer,'回答 对话甲');
  const same=await poll(first,full.turnsTag);
  assert.equal(same.turnsUnchanged,true);
  assert.ok(!('turns' in same));
  assert.deepEqual(same.session,full.session);
  assert.equal((await poll(second,full.turnsTag)).turns[0].id,second.id);
  first.answer+=' · 更正';f.ws.emit(true,first);
  const edited=await poll(first,full.turnsTag);
  assert.equal(edited.turns[0].answer,first.answer);
  assert.notEqual(edited.turnsTag,full.turnsTag);
  await f.reopen();
  const fresh=await poll(first,edited.turnsTag);
  assert.equal(fresh.turns[0].answer,first.answer);
  assert.notEqual(fresh.turnsTag,edited.turnsTag);
});

test('parallel streams isolate equal-length rewrites while a phone queues the next model', async t => {
  const { TranscriptWindow } = await import('../renderer/transcript.mjs');
  const { RoundSearch } = await import('../renderer/round-search.mjs');
  const { ws, official } = await fixture(t);
  const view = new TranscriptWindow(), ready = gate(), release = gate(), active = new Map(), calls = [];
  official.run = async opts => {
    calls.push(opts);
    if (opts.prompt === '手机追问') return { text: '接续完成' };
    active.set(opts.provider, opts);
    if (active.size === 2) ready.open();
    await release.wait(opts.signal);
    return { text: opts.provider === 'alpha' ? '甲的终稿' : '乙的终稿', native: 'local-' + opts.provider };
  };
  const batch = ws.submit(body('共同问题', { targets: [target(), target('beta')] }));
  const [left, right] = batch.sids, device = uid();
  const read = ({ selected, revision }) => ws.desktopState({ selected, revision, append: true });
  const poll = cursor => ws.mobile('GET', '/session?id=' + left +
    (cursor ? '&knownTurns=' + cursor.turnsTag + '&knownPrefix=' + cursor.prefixTag : ''), {}, device);
  try {
    await ready.wait();
    const a = active.get('alpha'), b = active.get('beta');
    const next = await ws.mobile('POST', '/send', body('手机追问', {
      sid: left, requestID: uid(), targets: [{ ...target('beta'), model: 'beta-2' }],
    }), device);
    const initial = ws.desktopState(), phone = await poll();
    assert.equal(initial.current.turns[1].phase, 'queued');
    assert.equal(calls.length, 2);
    assert.ok(phone.prefixTag);
    a.onText('甲🌏旧答'); a.onStep('甲的动作');
    b.onText('乙🌏旧答'); b.onStep('乙的动作');
    const first = read(initial);
    const visible = view.expand(initial.current.turns[0], first.turn);
    assert.equal(visible.id, batch.jids[0]);
    assert.equal(visible.answer, '甲🌏旧答');
    const search = new RoundSearch('旧答', [visible, initial.current.turns[1]]);
    assert.equal(search.rows[0].id, visible.id);

    // A change to the penultimate row invalidates the phone's cached prefix.
    // Identical UTF-16 offsets and step counts cannot prove the old text still matches.
    const live = ws.findTurn(visible.id).turn;
    live.answer = '甲🌏新答';
    a.onText('！');
    b.onText('？');
    const rewritten = read(first);
    assert.deepEqual(rewritten.turn, ws.conversation(left).turns[0]);
    search.update(rewritten.turn, 0);
    assert.deepEqual(search.rows, []);
    live.steps[0] = '甲的更正';
    a.onText('后续');
    const corrected = read(rewritten);
    assert.deepEqual(corrected.turn, ws.conversation(left).turns[0]);
    a.onText('🌿');
    const resumed = read(corrected);
    assert.equal(resumed.turn.append.offset, '甲🌏新答！后续'.length);
    assert.deepEqual(view.expand(corrected.turn, resumed.turn), ws.conversation(left).turns[0]);
    const refreshed = await poll(phone);
    assert.ok(Array.isArray(refreshed.turns), 'editing an earlier row requires a full phone refresh');
    assert.deepEqual(refreshed.turns.map(row => row.id), [batch.jids[0], next.jids[0]]);
    assert.equal(refreshed.turns[0].answer, '甲🌏新答！后续🌿');
    assert.deepEqual(refreshed.turns[0].steps.map(step => step.body), ['甲的更正', '甲🌏新答！后续🌿']);
    ws.select(right);
    const other = read(resumed);
    assert.deepEqual(other.current.turns.map(row => row.answer), ['乙🌏旧答？']);
    b.onText('结');
    const tail = read(other);
    assert.deepEqual(view.expand(other.current.turns[0], tail.turn), ws.conversation(right).turns[0]);
    release.open();
    await finished(ws, batch);
    await finished(ws, next);
    assert.equal(calls.length, 3);
    assert.equal(calls[2].provider, 'beta');
    assert.equal(calls[2].model, 'beta-2');
    assert.equal(calls[2].native, '');
    assert.deepEqual(calls[2].history, [
      { role: 'user', content: '共同问题' }, { role: 'assistant', content: '甲的终稿' },
    ]);
    assert.equal(ws.state().selected, right);
    assert.deepEqual((await poll(refreshed)).turns.map(row => row.answer), ['甲的终稿', '接续完成']);
  } finally { release.open(); }
});

test('reopening restores per-session drafts alongside a retried phone continuation and model change', async t => {
  const { Drafts } = await import('../renderer/drafts.mjs');
  const f = await fixture(t), calls = [], storage = new Map();
  const openDrafts = () => new Drafts(() => ({
    getItem: key => storage.get(key), setItem: (key, value) => storage.set(key, value),
    removeItem: key => storage.delete(key),
  }));
  f.official.run = async opts => {
    calls.push(opts);
    return { text: opts.provider + ' 答复', native: 'local-' + opts.provider };
  };
  const batch = f.ws.submit(body('起点', { targets: [target(), target('beta')] }));
  await finished(f.ws, batch);
  const [left, right] = batch.sids, [a, b] = batch.sids.map(sid => 'draft.' + sid);
  const drafts = openDrafts(), original = '待确认🌿\n第二行', other = '另一个窗口的草稿';
  drafts.write(a, original);
  drafts.write(b, other);
  f.ws.select(right);
  const device = uid(), payload = body('手机续聊', {
    sid: left, requestID: uid(), targets: [{ ...target(), model: 'alpha-2' }],
  });
  const send = () => f.ws.mobile('POST', '/send', payload, device);
  const accepted = await send();
  await finished(f.ws, accepted);
  const before = await f.ws.mobile('GET', '/session?id=' + left, {}, device);
  const reopened = await f.reopen(), restored = openDrafts();
  assert.equal(reopened.desktopState().selected, right);
  assert.equal(restored.restore(b), other);
  assert.deepEqual(await send(), accepted);
  await finished(reopened, accepted);
  assert.equal(calls.length, 3);
  assert.equal(calls[2].provider, 'alpha');
  assert.equal(calls[2].native, 'local-alpha');
  assert.equal(calls[2].model, 'alpha-2');
  const after = await reopened.mobile('GET', '/session?id=' + left +
    '&knownTurns=' + before.turnsTag + '&knownPrefix=' + before.prefixTag, {}, device);
  assert.ok(Array.isArray(after.turns), 'old phone tags must expire on restart');
  assert.deepEqual(after.turns.map(row => row.id), [batch.jids[0], accepted.jids[0]]);
  assert.equal(after.session.model, 'alpha-2');
  assert.equal(reopened.desktopState().selected, right);
  reopened.select(left);
  assert.equal(reopened.desktopState().current.session.model, 'alpha-2');
  assert.equal(restored.restore(a), original);
  assert.equal(restored.restore(b), other);
  assert.deepEqual(calls.map(opts => opts.prompt), ['起点', '起点', '手机续聊']);
});

async function offlinePhone(ws, token) {
  const { Phone, channel, key, seal, open } = require('../lib/phone.cjs');
  if (!token) {
    token = key();
    ws.data.phone.enabled = true;
    ws.data.devices.push({ id: channel(token), credential: await ws.store.putSecret(token) });
    ws.store.save();
  }
  const phone = new Phone(ws);
  const call = async (path, body) => {
    const id = uid(), method = body ? 'POST' : 'GET';
    const packet = seal({ method, path, body: body || {} }, token, id, 'in');
    const reply = await phone.process({ id, channel: channel(token), packet });
    return reply && open(reply.packet, token, id, 'out');
  };
  return { phone, call, token, device: channel(token) };
}

// Fail the actual atomic replacement once, without touching other files.
function failMobileSave(t, ws) {
  const fs = require('node:fs'), rename = fs.renameSync;
  const mock = t.mock.method(fs, 'renameSync', (from, to) => {
    if (to !== ws.store.library) return rename(from, to);
    mock.mock.restore();
    throw Object.assign(Error('不能泄露 /private/Library.json'), { code: 'ENOSPC' });
  });
}

function temporaryMobileReply(reply) {
  assert.equal(reply.status, 503);
  assert.equal(reply.body.retryable, true);
  assert.equal(typeof reply.body.message, 'string');
  assert.doesNotMatch(reply.body.message, /private|Library/);
  assert.ok(!Object.hasOwn(reply.body, 'error'), 'old iPhones drop pending requests with an error field');
}

test('mobile receipt: temporary library failure keeps the original send retryable, validation stays definitive', async t => {
  const f = await fixture(t), { ws } = f, { call, device, token } = await offlinePhone(ws);
  const payload = body('等待写入', { requestID: uid() }), key = device + ':' + payload.requestID;
  let runs = 0;
  f.official.run = async () => { runs++; return { text: '完成' }; };
  const invalid = await call('/send', { ...payload, prompt: '' });
  assert.equal(invalid.status, 400);
  assert.ok(invalid.body.error);
  failMobileSave(t, ws);
  const reply = await call('/send', payload);
  assert.equal(runs, 0);
  assert.equal(ws.data.receipts[key], undefined);
  assert.equal((await json(ws.store.library)).receipts[key], undefined);
  temporaryMobileReply(reply);
  const [retry, concurrent] = await Promise.all([call('/send', payload), call('/send', payload)]);
  assert.equal(retry.status, 200);
  assert.deepEqual(concurrent, retry);
  await finished(ws, retry.body);
  const reopened = await offlinePhone(await f.reopen(), token);
  assert.deepEqual(await reopened.call('/send', payload), retry);
  assert.equal(runs, 1);
});

test('mobile receipt: malformed request IDs must not alias an accepted send', async t => {
  const { ws } = await fixture(t), { call } = await offlinePhone(ws);
  const payload = body('已受理', { requestID: uid() });
  const accepted = await call('/send', payload);
  await finished(ws, accepted.body);
  const invalid = await call('/send', body('另一条', { requestID: [payload.requestID] }));
  assert.equal(invalid.status, 400);
  assert.deepEqual(await call('/send', payload), accepted);
});

test('mobile receipt: a failed read-marker save cannot make an existing conversation look deleted', async t => {
  const { ws } = await fixture(t), { call } = await offlinePhone(ws);
  const { body: receipt } = await call('/send', body('未读会话', { requestID: uid() }));
  await finished(ws, receipt);
  const route = '/session?id=' + receipt.sids[0];
  failMobileSave(t, ws);
  const reply = await call(route);
  assert.equal(ws.getSession(receipt.sids[0]).unread, true);
  temporaryMobileReply(reply);
  const recovered = await call(route);
  assert.equal(recovered.status, 200);
  assert.equal(recovered.body.session.unread, false);
  assert.deepEqual(recovered.body.turns.map(turn => turn.id), receipt.jids);
  assert.equal((await call('/session?id=' + uid())).status, 400);
});

test('mobile receipt: lost acknowledgment and failed final checkpoint preserve the committed IDs', async t => {
  const f = await fixture(t), { ws } = f, { phone, call, token, device } = await offlinePhone(ws);
  const payload = body('已受理', { requestID: uid() }), key = device + ':' + payload.requestID;
  const entered = gate(), release = gate();
  let runs = 0;
  f.official.run = async ({ signal }) => {
    runs++;
    entered.open();
    await release.wait(signal);
    return { text: '仅调用一次' };
  };
  ws.changed = () => {
    if (ws.data.receipts[key]) { ws.changed = () => {}; phone.stop(); }
  };
  try {
    assert.equal(await call('/send', payload), null);
    await entered.wait();
    const accepted = (await json(ws.store.library)).receipts[key];
    const reconnected = await offlinePhone(ws, token);
    const expected = { status: 200, body: accepted };
    assert.deepEqual(await reconnected.call('/send', payload), expected);
    const active = ws.queues.get(accepted.sids[0]);
    failMobileSave(t, ws);
    release.open();
    await assert.rejects(active, { code: 'ENOSPC' });
    assert.equal(ws.unsaved, true);
    assert.deepEqual((await json(ws.store.library)).receipts[key], accepted);
    assert.deepEqual(await reconnected.call('/send', payload), expected);
    assert.equal(runs, 1);
  } finally { release.open(); }
});


test('mobile history counts full replies after equal-length edits, reorder and removal', async t => {
  const {ws}=await fixture(t);
  const sid=uid(), row=answer=>({id:uid(),sid,prompt:'合成问题',answer,files:[],steps:[],running:false});
  const first=row('甲稿'), middle=row('中间'), last=row('旧稿');
  const session={id:sid,pid:'scratch',title:'合成会话',turns:[first,middle,last]};
  ws.data.sessions.push(session);
  const poll=prior=>ws.mobile('GET','/session?id='+sid+(prior?
    '&knownTurns='+prior.turnsTag+'&knownPrefix='+prior.prefixTag:''),{});
  const base=await poll();
  assert.equal(base.turnCount,3);
  last.answer='新稿';
  ws.emit(false,last);
  const tail=await poll(base);
  assert.equal(tail.turnCount,3);
  assert.equal(tail.prefixTag,base.prefixTag);
  assert.deepEqual([...base.turns.slice(0,-1),tail.lastTurn],(await poll()).turns);
  first.answer='乙稿';
  ws.emit(false,first);
  const edited=await poll(tail);
  assert.notEqual(edited.prefixTag,tail.prefixTag);
  assert.deepEqual(edited.turns.map(r=>r.answer),['乙稿','中间','新稿']);
  let current=edited;
  for (const turns of [[middle,first,last], [middle,last], []]) {
    session.turns=turns;
    ws.emit(false);
    const next=await poll(current);
    assert.notEqual(next.prefixTag,current.prefixTag);
    assert.equal(next.turnCount,turns.length);
    assert.deepEqual(next.turns.map(r=>r.id),turns.map(r=>r.id));
    current=next;
  }
});


test('mobile text route refuses partial attachments and mismatched project replies before dispatch', async t => {
  const { ws, folder, official } = await fixture(t);
  const pid = await ws.addProject(folder);
  const channel = uid();
  const sent = [];
  official.run = async ({ prompt }) => { sent.push(prompt); return { text: '收到' }; };
  const start = ws.submit(body('原对话', { pid }));
  await finished(ws, start);
  const sid = start.sids[0];
  const send = fields => ws.mobile('POST', '/send', body('请看圈内', { pid, sid, requestID: uid(), ...fields }), channel);
  const image = { mime: 'image/png', data: 'test' };
  await assert.rejects(send({ images: [image] }), /图片/);
  await assert.rejects(send({ attachments: [image] }), /附件/);
  await assert.rejects(send({ images: image }), /图片/);
  await assert.rejects(send({ pid: 'scratch' }), /项目/);
  assert.deepEqual(sent, ['原对话']);
  assert.equal(ws.getSession(sid).turns.length, 1);
  assert.equal(Object.keys(ws.data.receipts).length, 0);
  // A legacy phone omitting pid, or serializing an empty list, can still reply.
  const requestID = uid();
  const receipt = await send({ requestID, pid: undefined, images: [] });
  await finished(ws, receipt);
  assert.deepEqual(receipt.sids, [sid]);
  assert.deepEqual(await send({ requestID, pid: 'scratch' }), receipt);
  assert.deepEqual(sent, ['原对话', '请看圈内']);
});


test('receipt integrity: a stale phone stop cannot claim a completed or merging job was stopped', async () => {
  const { Workspace } = require('../lib/workspace.cjs');
  const ws = Object.create(Workspace.prototype);
  const turn = { id: uid(), phase: 'done', running: false };
  ws.data = { sessions: [{ id: uid(), turns: [turn] }] };
  ws.jobs = new Map();
  const stop = () => ws.mobile('POST', '/action', { id: turn.id, action: 'cancel' }, 'test-device');
  await assert.rejects(stop(), /状态已更新/);
  Object.assign(turn, { running: true, phase: 'run' });
  await assert.rejects(stop(), /状态已更新/);
  const controller = new AbortController();
  ws.jobs.set(turn.id, controller);
  turn.phase = 'merging';
  await assert.rejects(stop(), /状态已更新/);
  assert.equal(controller.signal.aborted, false);
  turn.phase = 'run';
  assert.deepEqual(await stop(), { ok: true });
  assert.equal(controller.signal.aborted, true);
});
