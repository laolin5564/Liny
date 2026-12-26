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

