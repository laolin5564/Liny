'use strict';

// 只运行临时目录中的模拟 codex，不接触本机已安装的客户端和真实登录。
const { test, before, after, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const official = require('../lib/official.cjs');
const { environment } = require('../lib/official-process.cjs');
const { codexQuota, loginCommand, sameHome } = require('../lib/accounts.cjs');
const { uid } = require('../lib/store.cjs');
const { profile, fixture, gate, body, target, finished, read } = require('./workspace-helpers.cjs');

const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'liny-accounts ')));
const log = path.join(root, 'events.jsonl');
const saved = { cli: process.env.LINY_CODEX_CLI, home: process.env.CODEX_HOME, log: process.env.FIXTURE_LOG };
const folder = name => {
  const dir = path.join(root, name);
  fs.mkdirSync(dir, { recursive: true });
  return dir;
};
const events = () => fs.existsSync(log) ? fs.readFileSync(log, 'utf8').trim().split('\n').map(x => JSON.parse(x)) : [];

function cli() {
  const fs = require('node:fs'), path = require('node:path');
  const home = process.env.CODEX_HOME || '', name = path.basename(home), args = process.argv.slice(2).join(' ');
  const log = row => fs.appendFileSync(process.env.FIXTURE_LOG, JSON.stringify({ home, ...row }) + '\n');
  log({ args });
  if (args === '--version') return console.log('codex 1.2.3');
  if (args === 'login status') return console.log(name === 'signed-out' ? 'Not logged in' : 'Logged in using ChatGPT');
  if (args !== 'app-server') return;
  const thread = name === 'work' ? '11111111-1111-4111-8111-111111111111' : '22222222-2222-4222-8222-222222222222';
  const send = row => console.log(JSON.stringify(row));
  require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
    const { id, method, params } = JSON.parse(line);
    log({ method, threadId: params?.threadId });
    const reply = result => send({ id, result });
    if (method === 'initialize') return reply({});
    if (method === 'account/read') return reply({ account: { type: 'chatgpt', planType: name === 'work' ? 'pro' : 'plus' } });
    if (method === 'model/list') return reply({ data: [{ model: 'gpt-' + name, isDefault: true }] });
    if (method === 'account/rateLimits/read') {
      if (name !== 'work') return send({ id, error: { code: -32601, message: 'unauthorized or unknown method' } });
      return reply({ rateLimits: { primary: { usedPercent: 25, windowDurationMins: 300, resetsAt: 1900000000 } } });
    }
    if (method === 'thread/start' || method === 'thread/resume')
      return reply({ thread: { id: thread }, sandbox: { type: 'readOnly' } });
    if (method === 'turn/start') {
      reply({ turn: { id: 't' } });
      const notify = (method, params) => send({ method, params: { threadId: thread, turnId: 't', ...params } });
      notify('item/agentMessage/delta', { itemId: 'm', delta: '来自 ' + name });
      notify('turn/completed', { turn: { id: 't', status: 'completed' } });
    }
  });
}

before(() => {
  const script = path.join(root, 'cli.cjs'), windows = process.platform === 'win32';
  const launcher = path.join(root, windows ? 'codex.cmd' : 'codex');
  fs.writeFileSync(script, '(' + cli + ')()');
  fs.writeFileSync(launcher, windows ? '@echo off\r\n"' + process.execPath + '" "%~dp0cli.cjs" %*\r\n' :
    '#!/bin/sh\nexec "' + process.execPath + '" "' + script + '" "$@"\n', { mode: 0o700 });
  process.env.LINY_CODEX_CLI = launcher;
  process.env.CODEX_HOME = folder('default');
  process.env.FIXTURE_LOG = log;
});
after(() => {
  for (const [name, value] of [['LINY_CODEX_CLI', saved.cli], ['CODEX_HOME', saved.home], ['FIXTURE_LOG', saved.log]]) {
    if (value === undefined) delete process.env[name]; else process.env[name] = value;
  }
  fs.rmSync(root, { recursive: true, force: true, maxRetries: 4 });
});
beforeEach(() => fs.rmSync(log, { force: true }));

const codexOnly = extra => ({ official: { providers: [{ id: 'claude', title: 'Claude Code' },
  { id: 'codex', title: 'Codex · ChatGPT' }], ...extra } });

test('every probe and turn process receives the exact CODEX_HOME, also in parallel', async () => {
  const work = folder('work'), personal = folder('personal');
  const cwd = folder('project');
  const run = home => official.run({ provider: 'codex', prompt: '你好', cwd, home });
  const [a, b, info] = await Promise.all([run(work), run(personal), official.probe('codex', { home: work, quota: true })]);
  assert.equal(a.text, '来自 work');
  assert.equal(b.text, '来自 personal');
  assert.equal(info.plan, 'Pro');
  assert.deepEqual(info.models.map(m => m.id), ['gpt-work']);
  assert.deepEqual(info.quota, { windows: [{ label: '5 小时', remaining: 75, resetsAt: 1900000000 }] });
  assert.deepEqual([...new Set(events().map(e => e.home))].sort(), [personal, work].sort());

  fs.rmSync(log, { force: true });
  const missing = await official.probe('codex', { home: personal, quota: true });
  assert.equal(missing.quota, null);
  assert.equal(missing.authState, 'official');
  assert.equal((await official.run({ provider: 'codex', prompt: '你好', cwd })).text, '来自 default');
});

test('a missing or invalid directory fails before any process can use the default login', async () => {
  const cwd = folder('project');
  for (const home of [path.join(root, 'gone'), '', 'relative', null]) {
    await assert.rejects(official.run({ provider: 'codex', prompt: '你好', cwd, home }), /配置目录/);
    const info = await official.probe('codex', { home });
    assert.equal(info.available, false);
    assert.match(info.message, /配置目录/);
  }
  await assert.rejects(official.run({ provider: 'claude', prompt: '你好', cwd, home: cwd }), /只有 Codex/);
  assert.deepEqual(events(), []);
  assert.throws(() => environment(cwd, process.execPath, ''), /配置目录/);
  assert.equal(environment(cwd, process.execPath, cwd).CODEX_HOME, cwd);
  assert.equal(process.env.CODEX_HOME, path.join(root, 'default'));

  const signedOut = await official.probe('codex', { home: folder('signed-out') });
  assert.equal(signedOut.authState, 'signedOut');
  assert.match(signedOut.message, /该账号的登录命令/);
  assert.ok(!signedOut.message.includes(root));
});

test('quota parsing and login commands never invent values or break quoting', () => {
  for (const value of [undefined, {}, { rateLimits: null }, { rateLimits: { primary: { usedPercent: '20' } } },
    { rateLimits: { primary: { usedPercent: 120 } } }]) assert.equal(codexQuota(value), null);
  assert.deepEqual(codexQuota({ rateLimits: { limitId: 'codex', primary: { usedPercent: 10 } }, rateLimitsByLimitId: {
    codex: { limitId: 'codex', secondary: { usedPercent: 100, windowDurationMins: 10080 } },
    other: { limitName: 'GPT Mini', primary: { usedPercent: 0, windowDurationMins: 60 } },
  } }).windows, [{ label: '每周', remaining: 0 }, { label: 'GPT Mini · 1 小时', remaining: 100 }]);
  assert.equal(loginCommand("/home/a'b", 'linux'), "CODEX_HOME='/home/a'\\''b' codex login");
  assert.equal(loginCommand("C:\\a'b", 'win32'), "$env:CODEX_HOME='C:\\a''b'; codex login");
  assert.ok(sameHome('C:\\Codex', 'c:\\codex', 'win32') && !sameHome('/A', '/a', 'linux'));
});

test('accounts work end to end from the workspace and phone, then resume their own thread after restart', async t => {
  const f = await fixture(t, { official });
  const work = await f.ws.addAccount({ title: '工作', home: folder('work') });
  const personal = await f.ws.addAccount({ title: '个人', home: folder('personal') });
  await Promise.all([f.ws.probe(work), f.ws.probe(personal)]);
  const rows = f.ws.state(true).accounts;
  assert.deepEqual(rows.map(a => a.id), ['codex', work, personal]);
  assert.equal(rows[0].home, path.join(root, 'default'));
  assert.equal(rows[1].quota.windows[0].remaining, 75);
  assert.equal(rows[2].quota, null);

  const batch = f.ws.submit(body('比较', { targets: [target(work), target(personal)] }));
  assert.deepEqual((await finished(f.ws, batch)).map(x => x.answer), ['来自 work', '来自 personal']);
  const mobile = await f.ws.mobile('GET', '/state', {}, uid());
  assert.deepEqual(mobile.providers.filter(p => p.supportsCodexFast).map(p => p.title),
    ['Codex · ChatGPT', 'Codex · 工作', 'Codex · 个人']);
  assert.ok(!JSON.stringify(mobile).includes(root) && !('accounts' in mobile));

  const ws = await f.reopen();
  fs.rmSync(log, { force: true });
  const sent = await ws.mobile('POST', '/send', body('手机续聊', {
    sid: batch.sids[0], requestID: uid(), targets: [target(work)],
  }), uid());
  const [turn] = await finished(ws, sent);
  assert.equal(turn.answer, '来自 work');
  assert.equal(turn.provider, work);
  assert.deepEqual([...new Set(events().map(e => e.home))], [path.join(root, 'work')]);
  assert.equal(events().find(e => e.method === 'thread/resume').threadId, '11111111-1111-4111-8111-111111111111');
});

test('switching accounts starts a new native thread and removal never reroutes queued work', async t => {
  const calls = [], started = gate(), release = gate();
  const f = await fixture(t, codexOnly({
    run: async opts => {
      calls.push(opts);
      if (opts.prompt === '等待') { started.open(); await release.wait(opts.signal); }
      return { text: '完成', native: 'thread-of-' + (opts.home || 'default') };
    },
  }));
  const { ws } = f, home = folder('work');
  const id = await ws.addAccount({ title: '工作', home });
  const send = (prompt, provider, sid) => ws.submit(body(prompt, { sid, targets: [target(provider)] }));
  const first = send('开始', id), [sid] = first.sids;
  await finished(ws, first);
  await finished(ws, send('同账号', id, sid));
  await finished(ws, send('换账号', 'codex', sid));
  await finished(ws, send('换回', id, sid));
  assert.deepEqual(calls.map(c => c.home), [home, home, undefined, home]);
  assert.ok(calls.every(c => c.provider === 'codex'));
  assert.deepEqual(calls.map(c => c.native), ['', 'thread-of-' + home, '', '']);

  send('等待', id, sid);
  await started.wait();
  const queued = send('排队', id, sid);
  ws.removeAccount(id);
  release.open();
  const [turn] = await finished(ws, queued);
  assert.equal(turn.phase, 'failed');
  assert.match(turn.error, /移除/);
  assert.equal(calls.length, 5);
  assert.throws(() => send('继续', id, sid), /已移除/);
  await assert.rejects(ws.mobile('POST', '/send', body('手机', { sid, requestID: uid(), targets: [target(id)] }), uid()), /已移除/);
  assert.ok(fs.existsSync(home));

  // 同一目录重新添加后是新账号，旧记录仍属于原账号。
  const again = await ws.addAccount({ title: '工作', home });
  assert.notEqual(again, id);
  await assert.rejects(ws.put({ ...profile, id }), /ID/);
  const reopened = await f.reopen();
  const row = reopened.state(true).accounts.find(a => a.id === id);
  assert.deepEqual(row, { id, title: '工作', removed: true });
  assert.ok(reopened.conversation(sid).turns.filter(x => x.prompt !== '换账号').every(x => x.provider === id));
});

test('names, directories and the default survive restart, and failed saves change nothing', async t => {
  const f = await fixture(t, codexOnly());
  let { ws } = f;
  const work = await ws.addAccount({ title: ' 工作 ', home: folder('work') });
  const fresh = await ws.addAccount({ title: '新目录' });
  const created = ws.account(fresh).home;
  assert.ok(created.startsWith(fs.realpathSync(ws.store.root)) && fs.readdirSync(created).length === 0);
  await assert.rejects(ws.addAccount({ title: '工作', home: folder('personal') }), /名称已使用/);
  await assert.rejects(ws.addAccount({ title: '' }), /名称/);
  for (const home of [folder('work'), folder('default')])
    await assert.rejects(ws.addAccount({ title: '重复', home }), /另一个账号/);
  await assert.rejects(ws.addAccount({ title: '不存在', home: path.join(root, 'gone') }), /配置目录/);

  const before = structuredClone(ws.data), save = ws.store.save;
  ws.store.save = () => { throw Error('模拟写盘失败'); };
  try {
    await assert.rejects(ws.addAccount({ title: '失败' }), /写盘/);
    assert.throws(() => ws.setDefaultAccount(work), /写盘/);
    assert.throws(() => ws.removeAccount(work), /写盘/);
    assert.throws(() => ws.renameAccount(work, '改名'), /写盘/);
  } finally { ws.store.save = save; }
  assert.deepEqual(ws.data, before);
  assert.deepEqual(fs.readdirSync(path.join(ws.store.root, 'codex-accounts')), [fresh]);

  ws.renameAccount(work, '公司');
  ws.setDefaultAccount(work);
  ws = await f.reopen();
  assert.equal(ws.state(true).defaults.provider, work);
  assert.deepEqual(ws.state().providers.map(p => p.id), ['claude', work, 'codex', fresh]);
  assert.equal(ws.state().providers[1].title, 'Codex · 公司');
  await finished(ws, ws.submit(body('临时换用', { targets: [target('codex')] })));
  assert.equal(ws.data.defaults.provider, 'codex');
  assert.equal(ws.state(true).defaults.provider, work);
  await finished(ws, ws.submit(body('Claude', { targets: [target('claude')] })));
  assert.equal(ws.state(true).defaults.provider, 'claude');

  ws.setDefaultAccount(work);
  ws.toggle(work, false);
  assert.throws(() => ws.setDefaultAccount(work), /启用/);
  assert.throws(() => ws.submit(body('停用', { targets: [target(work)] })), /停用/);
  ws.removeAccount(work);
  assert.equal(ws.data.codexDefault, 'codex');
  assert.equal(ws.data.defaults.provider, '');
  assert.deepEqual(ws.data.disabled, []);
  assert.throws(() => ws.removeAccount('codex'), /不存在/);
  assert.ok(!(await read(ws.store.library)).includes(JSON.stringify(path.join(root, 'work'))));
});
