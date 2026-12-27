'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const { Store, uid } = require('../lib/store.cjs');
const { profile, fixture, body, target, finished, read, json } = require('./workspace-helpers.cjs');

// A reversible test double exercises Electron's Buffer interface without touching a system vault.
function fakeVault() {
  return {
    locked: false,
    isAsyncEncryptionAvailable: () => true,
    getSelectedStorageBackend: () => 'mock',
    encryptStringAsync: async value => Buffer.from('fixture:' + value),
    async decryptStringAsync(buf) {
      if (this.locked) throw Error('模拟锁定');
      assert.equal(buf.subarray(0, 8).toString(), 'fixture:');
      return {result:buf.subarray(8).toString()};
    },
  };
}

test('startup saves once for creation or interrupted turns and skips clean restarts', async t => {
  const save = t.mock.method(Store.prototype, 'save');
  const f = await fixture(t);
  // reopen() also closes the previous workspace. Count only the new store.
  const startupSaves = () => save.mock.calls.filter(call => call.this === f.ws.store).length;
  assert.equal(startupSaves(), 1);
  const file = f.ws.store.library;
  assert.deepEqual(await json(file), f.ws.data);
  const turns = Array.from({length: 67}, (_, i) => ({
    id: uid(), prompt: '问题 ' + i, answer: '保留片段 ' + i, running: false, phase: 'done',
    files: [], steps: ['记录'], usage: {inputTokens: i}
  }));
  f.ws.data.sessions.push({id: uid(), turns, archived: true});
  const clean = JSON.stringify(f.ws.data);
  await f.reopen();
  assert.equal(startupSaves(), 0);
  assert.equal(await read(file), clean);
  const history = f.ws.data.sessions[0].turns;
  for (const i of [0, 66]) Object.assign(history[i], {running: true, phase: 'run', activity: '写入中'});
  await f.reopen();
  assert.equal(startupSaves(), 1);
  const recovered = await json(file);
  assert.deepEqual(recovered, f.ws.data);
  for (const i of [0, 66]) Object.assign(turns[i], {running: false, phase: 'interrupted', status: '已中断',
    activity: '', error: '上次退出时任务还在执行，保留已收到的内容。'});
  assert.deepEqual(recovered.sessions[0].turns, turns);
  await f.reopen();
  assert.equal(startupSaves(), 0);
  assert.deepEqual(f.ws.data, recovered);
});

test('older v1 settings are filled without rewriting history or dropping referenced credentials', async t => {
  const f = await fixture(t);
  const key = uid(), relay = uid();
  await f.ws.put({...profile, apiKey: key});
  const {store, data} = f.ws;
  const orphan = await store.putSecret(uid());
  data.phone = {credential: await store.putSecret(relay), mode: 'relay'};
  data.defaults = {provider: 'alpha', auto: false};
  delete data.devices;
  delete data.receipts;
  delete data.theme;
  const legacy = JSON.stringify(data);
  const ws = await f.reopen();
  assert.equal(await read(store.library), legacy);
  assert.deepEqual(ws.data.defaults, {provider:'alpha', model:'', mode:'agent', auto:false});
  assert.deepEqual(ws.data.phone, {...data.phone, enabled:false, address:''});
  assert.deepEqual(ws.data.devices, []);
  assert.deepEqual(ws.data.receipts, {});
  assert.equal(ws.data.theme, 'system');
  assert.equal(await ws.store.secret(ws.source(profile.id).credential), key);
  assert.equal(await ws.store.secret(ws.data.phone.credential), relay);
  await assert.rejects(() => ws.store.secret(orphan), /找不到/);
  ws.toggle(profile.id, false);
  assert.deepEqual(await json(store.library), ws.data);
});

test('model directory and edits reuse credentials only for the original protocol and endpoint', async t => {
  const { ws, api } = await fixture(t);
  const first = uid(), next = uid(), calls = [];
  api.directory = async (row, { signal }) => { calls.push({ row, signal }); return []; };
  await ws.put({ ...profile, apiKey: first });
  const original = ws.source(profile.id).credential;
  await assert.rejects(() => ws.put(profile), /ID/);
  await assert.rejects(() => ws.put({ ...profile, id: 'alpha' }), /ID/);
  await assert.rejects(() => ws.put({ ...profile, id: 'changed' }, profile.id), /重新/);
  const draft = { ...profile, title: '已改名', baseURL: profile.baseURL + '/', models: [] };
  const ctrl = new AbortController();
  await ws.directory(draft, profile.id, ctrl.signal);
  await ws.directory({ ...draft, protocol: 'gemini' }, profile.id);
  await ws.directory({ ...draft, baseURL: profile.baseURL + '/other' }, profile.id);
  await ws.directory({ ...draft, clearKey: true }, profile.id);
  await ws.directory({ ...draft, apiKey: next }, profile.id);
  assert.equal(calls[0].signal, ctrl.signal);
  assert.deepEqual(calls.map(c => c.row.apiKey), [first, '', '', '', next]);
  assert.ok(calls.every(c => c.row.models.length === 0));
  await ws.put({ ...profile, title: draft.title }, profile.id);
  assert.equal(ws.source(profile.id).credential, original);
  await ws.put({ ...profile, baseURL: 'https://second.invalid/v1' }, profile.id);
  assert.equal(ws.source(profile.id).credential, '');
  await assert.rejects(() => ws.store.secret(original), /找不到/);
  await ws.put({ ...profile, apiKey: next }, profile.id);
  await ws.put({ ...profile, clearKey: true }, profile.id);
  assert.deepEqual(await json(ws.store.vault), {});
});

test('saved model titles survive restart on desktop and phone while requests keep the ID', async t => {
  const f = await fixture(t);
  const [id, other] = profile.models, models = [id, other, 'toString'];
  await f.ws.put({...profile, models, modelTitles:{[id]:' 推理模型 ', [other]:other, removed:'已移除'}});
  const ws = await f.reopen();
  assert.deepEqual(ws.state(true).sources[0].modelTitles, {[id]:'推理模型'});
  for (const state of [ws.state(true), ws.state()]) {
    const provider = state.providers.find(p => p.id === profile.id);
    assert.equal(provider.defaultModel, id);
    assert.deepEqual(provider.models.map(m => [m.id, m.title]), [[id,'推理模型'], [other,other], ['toString','toString']]);
  }
  let sent;
  f.api.run = async opts => { sent = opts; return {text:'完成'}; };
  const [turn] = await finished(ws, ws.submit(body('模拟消息', {targets:[target(profile.id)]})));
  assert.equal(turn.model, id);
  assert.equal(sent.model, id);
  assert.ok(!Object.hasOwn(sent.profile, 'modelTitles'));
  await ws.put({...ws.state(true).sources[0], models:[other]}, profile.id);
  assert.ok(!Object.hasOwn(ws.source(profile.id), 'modelTitles'));
  assert.equal(ws.catalog().find(p => p.id === profile.id).models[0].title, other);
});

test('synthetic vault survives reopen, reports locked storage and never exposes the key to snapshots', async t => {
  const safeStorage = fakeVault(), key = 'fake-' + uid();
  const f = await fixture(t, { safeStorage });
  await f.ws.put({ ...profile, apiKey: key, tools: false });
  const ws = await f.reopen();
  const request = body('模拟请求', { targets: [target(profile.id, 'agent')] });
  assert.equal(ws.state(true).protected, true);
  assert.equal(ws.state(true).sources[0].hasKey, true);
  assert.deepEqual(ws.catalog().find(p => p.id === profile.id).modes, ['ask']);
  assert.throws(() => ws.submit(body('过期选择', { targets: [{ provider: profile.id, model: 'gone' }] })));
  let count = 0;
  f.api.run = async opts => {
    count++;
    assert.equal(opts.mode, 'ask');
    assert.equal(opts.cwd, '');
    assert.equal(opts.profile.apiKey, key);
    assert.equal(opts.model, profile.models[0]);
    opts.onStep('工具 ' + key);
    opts.onText('内容 ' + key);
    if (count === 2) throw Error('服务错误 ' + key);
    return { text: '回复 ' + key, usage: { inputTokens: 3 } };
  };
  safeStorage.locked = true;
  const [locked] = await finished(ws, ws.submit(request));
  assert.equal(locked.phase, 'failed');
  assert.match(locked.error, /凭据|密钥库/);
  assert.equal(count, 0);
  safeStorage.locked = false;
  const [done] = await finished(ws, ws.submit(request));
  assert.equal(done.phase, 'done');
  assert.equal(done.usage.inputTokens, 3);
  const [failed] = await finished(ws, ws.submit(request));
  assert.equal(failed.phase, 'failed');
  assert.equal(count, 2);
  const desktop = ws.state(true), mobile = ws.state();
  assert.ok(!('credential' in desktop.sources[0]));
  assert.ok(!('sources' in mobile));
  assert.ok(!JSON.stringify(mobile).includes(profile.baseURL));
  for (const value of [JSON.stringify(desktop), JSON.stringify(mobile), await read(ws.store.library),
    await read(ws.store.vault), JSON.stringify(ws.conversation(done.sid))]) {
    assert.ok(!value.includes(key));
  }
  assert.ok(!JSON.stringify(desktop).includes(ws.source(profile.id).credential));
  ws.toggle(profile.id, false);
  ws.remove(profile.id);
  assert.deepEqual(await json(ws.store.vault), {});
  assert.deepEqual(ws.data.disabled, []);
  assert.equal(ws.data.sources.length, 0);
});

test('fallback storage is separate and readable after restart, including Linux basic_text', async t => {
  const safeStorage = fakeVault();
  if (process.platform === 'linux') safeStorage.getSelectedStorageBackend = () => 'basic_text';
  else safeStorage.isAsyncEncryptionAvailable = () => false;
  const f = await fixture(t, { safeStorage });
  const key = uid();
  await f.ws.put({ ...profile, apiKey: key });
  const ws = await f.reopen();
  assert.equal(ws.state(true).protected, false);
  const ref = ws.source(profile.id).credential;
  assert.equal(await ws.store.secret(ref), key);
  assert.ok(!(await read(ws.store.library)).includes(key));
  assert.equal((await json(ws.store.vault))[ref].local, key);
  if (process.platform !== 'win32') {
    for (const filename of [ws.store.library, ws.store.vault]) {
      assert.equal((await fs.stat(filename)).mode & 0o077, 0);
    }
  }
});

test('metadata write failures preserve the old profile, key and disabled state across restart', async t => {
  const f = await fixture(t);
  const { ws } = f;
  await ws.put({ ...profile, apiKey: uid() });
  ws.toggle(profile.id, false);
  const metadata = await read(ws.store.library), secrets = await read(ws.store.vault);
  const before = structuredClone(ws.data), original = ws.store.save;
  ws.store.save = () => { throw Error('模拟写盘失败'); };
  try {
    await assert.rejects(() => ws.put({ ...profile, title: '改名', apiKey: uid() }, profile.id), /写盘/);
    assert.throws(() => ws.remove(profile.id), /写盘/);
  } finally { ws.store.save = original; }
  assert.deepEqual(ws.data, before);
  assert.equal(await read(ws.store.library), metadata);
  assert.equal(await read(ws.store.vault), secrets);
  assert.deepEqual((await f.reopen()).data, before);
});

test('failed workspace edits keep the selected conversation, unread marker and all metadata intact', async t => {
  const f=await fixture(t), { ws,folder }=f;
  const receipt=ws.submit(body('原对话',{targets:[target(),target('beta')]}));
  await finished(ws,receipt);
  const [current,other]=receipt.sids.map(id=>ws.getSession(id));
  const turn=current.turns[0];
  assert.equal(other.unread,true);
  const before=structuredClone(ws.data), revision=ws.revision, original=ws.store.save;
  ws.store.save=()=>{ throw Error('模拟写盘失败'); };
  try {
    assert.throws(()=>ws.updateSession(current.id,{title:'错误名称',archived:true,pinned:true}),/写盘/);
    assert.throws(()=>ws.select(other.id),/写盘/);
    assert.throws(()=>ws.select(''),/写盘/);
    assert.throws(()=>ws.conversation(other.id,true),/写盘/);
    await assert.rejects(ws.mobile('GET','/session?id='+other.id),/写盘/);
    await assert.rejects(ws.addProject(folder),/写盘/);
    assert.throws(()=>ws.setTheme('dark'),/写盘/);
    assert.deepEqual(ws.data,before);
    assert.equal(ws.revision,revision);
    assert.equal(ws.getSession(current.id),current);
    assert.equal(ws.findTurn(turn.id).turn,turn);
  } finally { ws.store.save=original; }
  ws.setTheme('light');
  const next=await f.reopen();
  assert.equal(next.data.theme,'light');
  assert.equal(next.data.projects.length,0);
  assert.equal(next.data.selected,current.id);
  assert.equal(next.getSession(current.id).title,'原对话');
  assert.equal(next.getSession(other.id).unread,true);
  assert.equal(next.state(true).archived.length,0);
});

test('failed cleanup never reverts published metadata, and restart removes only unreferenced keys', async t => {
  const f = await fixture(t);
  const { ws } = f;
  const old = uid(), next = uid(), device = uid(), relay = uid();
  await ws.put({ ...profile, apiKey: old });
  const priorKey = ws.source(profile.id).credential;
  ws.data.devices.push({ id: uid(), credential: await ws.store.putSecret(device) });
  ws.data.phone.credential = await ws.store.putSecret(relay);
  const forget = ws.store.forget;
  ws.store.forget = () => { throw Error('模拟凭据清理失败'); };
  try { await ws.put({ ...profile, title: '已切换', apiKey: next }, profile.id); }
  finally { ws.store.forget = forget; }
  assert.deepEqual((await json(ws.store.library)).sources, ws.data.sources);
  assert.equal(await ws.store.secret(ws.source(profile.id).credential), next);
  const reopened = await f.reopen();
  assert.equal(reopened.source(profile.id).title, '已切换');
  assert.equal(await reopened.store.secret(reopened.source(profile.id).credential), next);
  assert.equal(await reopened.store.secret(reopened.data.devices[0].credential), device);
  assert.equal(await reopened.store.secret(reopened.data.phone.credential), relay);
  await assert.rejects(() => reopened.store.secret(priorKey), /找不到/);
  assert.equal(Object.keys(await json(reopened.store.vault)).length, 3);
});

test('unreadable or incompatible library data is not silently overwritten', async t => {
  const { temp } = await fixture(t);
  const dir = path.join(temp, '损坏样本');
  await fs.mkdir(dir);
  for (const [file, value] of [['Library.json', '{"version":99,"sessions":[]}'],
    ['Library.json', '{bad'], ['Credentials.json', '{bad']]) {
    const name = path.join(dir, file);
    await fs.writeFile(name, value);
    assert.throws(() => new Store(dir), /无法读取|版本不兼容/);
    assert.equal(await read(name), value);
    await fs.rm(name);
  }
});


test('enabling the desktop keyring upgrades existing local secrets and rotates saved entries', async t => {
  const safe = fakeVault(), first = uid();
  safe.isAsyncEncryptionAvailable = async () => false;
  const f = await fixture(t,{safeStorage:safe});
  await f.ws.put({...profile,apiKey:first});
  const key = f.ws.source(profile.id).credential;
  assert.equal((await json(f.ws.store.vault))[key].local,first);
  safe.isAsyncEncryptionAvailable = async () => true;
  const ws = await f.reopen();
  const sealed = (await json(ws.store.vault))[key];
  assert.ok(sealed.safe && !sealed.local);
  assert.equal(await ws.store.secret(key),first);
  const next = uid();
  safe.decryptStringAsync = async () => ({result:first, shouldReEncrypt:true});
  safe.encryptStringAsync = async () => Buffer.from(next);
  assert.equal(await ws.store.secret(key),first);
  assert.equal((await json(ws.store.vault))[key].safe,Buffer.from(next).toString('base64'));
});

test('if an edit races removal, delayed keyring completion cannot recreate a deleted provider',async t=>{
  const safe=fakeVault(), f=await fixture(t,{safeStorage:safe});
  const ws=f.ws;
  await ws.put({...profile,apiKey:uid()});
  let resume;
  safe.encryptStringAsync=()=>new Promise(resolve=>{resume=resolve;});
  const changing=ws.put({...profile,apiKey:uid()},profile.id);
  await new Promise(resolve=>setImmediate(resolve));
  ws.remove(profile.id);
  resume(Buffer.from(uid()));
  await assert.rejects(changing,/更改/);
  assert.equal(ws.data.sources.length,0);
  assert.deepEqual(await json(ws.store.vault),{});
});


test('long v1 libraries skip unchanged writes and preserve edits, reordering and deletions', async t => {
  const { temp } = await fixture(t);
  const dir = path.join(temp, '历史资料');
  await fs.mkdir(dir);
  const data = new Store(dir).data;
  const turns = Array.from({length: 97}, (_,i) => ({
    id: uid(), prompt: '问题 ' + i, answer: '文本 "引号" 🐬\n'.repeat(180) + i,
    steps: ['开始'], files: [{path:'a.txt', plus:1}], usage: {inputTokens: i},
  }));
  data.sessions.push({id:uid(), turns, title:'历史'}, {id:uid(), turns:[], archived:true});
  const file = path.join(dir, 'Library.json');
  const legacy = JSON.stringify(data, null, 2);
  await fs.writeFile(file, legacy);
  const db = new Store(dir);
  db.save();
  assert.equal(await read(file), legacy);
  const check = async () => {
    db.save();
    assert.equal(await read(file), JSON.stringify(db.data));
    assert.deepEqual(new Store(dir).data, JSON.parse(JSON.stringify(db.data)));
  };
  const history = db.data.sessions[0].turns;
  history.at(-1).answer += '继续输出';
  await check();
  history[0].usage.inputTokens++;
  history[32].files[0].plus++;
  history[64].steps.push('完成');
  await check();
  history[1].prompt = '更正问题';
  history[1].answer = '更正答案';
  history.splice(31, 3);
  db.data.sessions.reverse();
  await check();
  db.data.sessions.pop();
  await check();
  await fs.unlink(file);
  await check();
});

test('a failed atomic replacement keeps the committed snapshot and allows the same edit to retry', async t => {
  const { ws } = await fixture(t);
  const [turn] = await finished(ws, ws.submit(body('初始问题')));
  const file = ws.store.library, before = await read(file);
  turn.answer = '尚未提交的片段';
  const rename = t.mock.method(require('node:fs'), 'renameSync', () => { throw Error('模拟替换失败'); });
  try { assert.throws(() => ws.store.save(), /模拟替换失败/); }
  finally { rename.mock.restore(); }
  assert.equal(await read(file), before);
  assert.ok(!(await fs.readdir(ws.store.root)).some(f => f.endsWith('.tmp')));
  ws.store.save();
  assert.equal(await read(file), JSON.stringify(ws.data));
  assert.equal(new Store(ws.store.root).data.sessions[0].turns[0].answer, turn.answer);
});

test('an unchanged save restores a missing or truncated v1 file', async t => {
  const {temp}=await fixture(t);
  const db=new Store(path.join(temp,'library'));
  db.save();
  const expected=JSON.stringify(db.data);
  await fs.truncate(db.library,0);
  db.save();
  assert.equal(await read(db.library),expected);
  await fs.unlink(db.library);
  db.save();
  assert.equal(await read(db.library),expected);
});

test('byte limit fallback decodes UTF-8 across MiB read boundaries', async t => {
  const {temp}=await fixture(t);
  const db=new Store(path.join(temp,'multibyte'));
  db.data.sessions.push({id:uid(),title:'星图🌿'.repeat(120000),turns:[]});
  db.save();
  const native=require('node:fs'), readFile=native.readFileSync;
  const mock=t.mock.method(native,'readFileSync',(file,...args)=>{
    if (file===db.library) throw Object.assign(new RangeError('fixture'),{code:'ERR_STRING_TOO_LONG'});
    return readFile(file,...args);
  });
  try { assert.deepEqual(new Store(db.root).data,db.data); }
  finally { mock.mock.restore(); }
});
