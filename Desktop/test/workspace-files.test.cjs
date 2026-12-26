'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');
const { Copies } = require('../lib/files.cjs');
const { fixture, body, target, finished, read } = require('./workspace-helpers.cjs');

const hasGit = spawnSync('git', ['--version'], { windowsHide: true }).status === 0;
const needsGit = { skip: !hasGit && '需要本机 Git' };
const missing = file => assert.rejects(fs.stat(file), { code: 'ENOENT' });

function git(folder, ...args) {
  execFileSync('git', ['-C', folder, '-c', 'core.autocrlf=false', ...args], {
    windowsHide: true, stdio: 'pipe',
    env: { ...process.env, GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: process.platform === 'win32' ? 'NUL' : '/dev/null' },
  });
}

async function write(folder, name, content) {
  const file = path.join(folder, name);
  await fs.mkdir(path.dirname(file), { recursive: true });
  await fs.writeFile(file, content);
  return file;
}

async function edit(f, action, fields = {}) {
  f.official.run = async opts => {
    await action(opts.cwd, opts);
    return { text: '已修改副本' };
  };
  const pid = await f.ws.addProject(f.folder);
  const receipt = f.ws.submit(body('处理', { pid, targets: [target('alpha', 'edit')], ...fields }));
  const [turn] = await finished(f.ws, receipt);
  assert.equal(turn.phase, 'done', turn.error);
  return turn;
}

test('projects resolve canonical paths, deduplicate aliases and exclude the library in both directions', async t => {
  const { ws, folder, root, temp } = await fixture(t);
  const id = await ws.addProject(folder);
  assert.equal(await ws.addProject(path.join(folder, '..', path.basename(folder))), id);
  assert.equal(ws.state(true).projects[0].folder, await fs.realpath(folder));
  assert.equal(ws.data.projects.length, 1);
  const file = await write(folder, '非目录', 'text');
  const sub = path.join(root, '子目录');
  await fs.mkdir(sub);
  for (const invalid of [file, root, sub, temp]) await assert.rejects(ws.addProject(invalid));
  if (process.platform !== 'win32') {
    const alias = path.join(temp, '别名');
    await fs.symlink(root, alias, 'dir');
    await assert.rejects(new Copies(alias).project(root));
  }
  assert.throws(() => ws.files.job('../bad'));
  assert.throws(() => ws.files.work('bad'));
});

test('ask copies omit private, build and nested project data and discard accidental writes', async t => {
  const f = await fixture(t);
  const { ws, folder } = f;
  const file = await write(folder, '说明.txt', '原文');
  await write(folder, '.env.example', 'SERVICE=example');
  for (const name of ['.env', '.env.local', 'key.pem', 'data/private.p12', '.ssh/config',
    'nested/.git/config', 'nested/a.txt', 'node_modules/package/main.js', 'dist/out.txt', 'Credentials.json']) {
    await write(folder, name, 'fixture');
  }
  let paths, work;
  const turn = await edit(f, async cwd => {
    work = cwd;
    paths = (await fs.readdir(cwd, { recursive: true })).sort();
    await write(cwd, '说明.txt', '误修改');
  }, { targets: [target('alpha', 'ask')] });
  assert.deepEqual(paths, ['.env.example', '说明.txt']);
  assert.deepEqual(turn.files, []);
  assert.equal(turn.canApply, false);
  assert.equal(await read(file), '原文');
  await missing(work);
  await missing(ws.files.job(turn.id));
});

test('preview, mobile diff, apply, restart and undo cover text, additions, deletions and binary data', async t => {
  const f = await fixture(t);
  const { ws, folder } = f;
  const file = await write(folder, '源文件.txt', '头\n旧行\n');
  const removed = await write(folder, 'old.txt', '删除我\n');
  const binary = await write(folder, 'image.bin', Buffer.from([0, 1, 2]));
  await write(folder, 'untouched.txt', '保留');
  const added = path.join(folder, '新目录', 'a b.txt');
  const turn = await edit(f, async cwd => {
    await write(cwd, '源文件.txt', '头\n新行\n下一行\n');
    await fs.rm(path.join(cwd, 'old.txt'));
    await write(cwd, '新目录/a b.txt', '新建\n');
    await write(cwd, 'image.bin', Buffer.from([0, 255]));
  });
  assert.ok(turn.canApply && !turn.canUndo);
  assert.equal(await read(file), '头\n旧行\n');
  await missing(added);
  const publicTurn = ws.conversation(turn.sid).turns[0];
  const files = Object.fromEntries(publicTurn.files.map(item => [item.path, item]));
  assert.equal(Object.keys(files).length, 4);
  assert.deepEqual(files['源文件.txt'], { path: '源文件.txt', plus: 2, minus: 1, binary: false, kind: 'modified' });
  assert.equal(files['old.txt'].kind, 'deleted');
  assert.equal(files['新目录/a b.txt'].kind, 'added');
  assert.equal(files['image.bin'].binary, true);
  assert.ok(!publicTurn.files.some(item => 'original' in item || 'result' in item));
  const diff = async name => (await ws.mobile('GET', '/diff?id=' + turn.id + '&path=' + encodeURIComponent(name))).text;
  assert.match(await diff('源文件.txt'), /-旧行[\s\S]*\+下一行/);
  assert.match(await diff('image.bin'), /二进制/);
  assert.match(await diff('新目录/a b.txt'), /\/dev\/null/);
  await assert.rejects(diff('../outside'));
  await missing(path.join(ws.files.job(turn.id), 'base', 'untouched.txt'));
  await ws.mobile('POST', '/action', { id: turn.id, action: 'apply' });
  assert.ok(!turn.canApply && turn.canUndo);
  assert.equal(await read(file), '头\n新行\n下一行\n');
  assert.equal(await read(added), '新建\n');
  assert.deepEqual(await fs.readFile(binary), Buffer.from([0, 255]));
  await missing(removed);
  const reopened = await f.reopen();
  assert.ok(reopened.findTurn(turn.id).turn.canUndo);
  await reopened.action(turn.id, 'undo');
  assert.equal(await read(file), '头\n旧行\n');
  assert.equal(await read(removed), '删除我\n');
  assert.deepEqual(await fs.readFile(binary), Buffer.from([0, 1, 2]));
  await missing(added);
  await reopened.action(turn.id, 'apply');
  assert.equal(await read(added), '新建\n');
});

test('automatic integration preserves unrelated user edits and excludes matching files from undo', async t => {
  const f = await fixture(t);
  const a = await write(f.folder, 'a.txt', 'a');
  const b = await write(f.folder, 'b.txt', 'b');
  const other = await write(f.folder, 'other', '原文');
  const turn = await edit(f, async cwd => {
    await write(cwd, 'a.txt', '建议 A');
    await write(cwd, 'b.txt', '建议 B');
    await fs.writeFile(a, '建议 A');
    await fs.writeFile(other, '用户另改');
  }, { auto: true });
  assert.equal(turn.status, '已合并');
  assert.deepEqual(turn.written, ['b.txt']);
  assert.equal(await read(b), '建议 B');
  await f.ws.action(turn.id, 'undo');
  assert.equal(await read(a), '建议 A');
  assert.equal(await read(b), 'b');
  assert.equal(await read(other), '用户另改');
});

test('an automatic conflict leaves every project file intact and can be resolved and retried', async t => {
  const f = await fixture(t);
  const a = await write(f.folder, 'a.txt', '待修改');
  const z = await write(f.folder, 'z.txt', '原文');
  const turn = await edit(f, async cwd => {
    await write(cwd, 'a.txt', '新内容');
    await write(cwd, 'z.txt', '建议');
    await fs.writeFile(z, '用户修改');
  }, { auto: true });
  assert.ok(turn.canApply && !turn.canUndo);
  assert.match(turn.error, /冲突/);
  assert.equal(await read(a), '待修改');
  assert.equal(await read(z), '用户修改');
  await fs.writeFile(z, '原文');
  await f.ws.action(turn.id, 'apply');
  assert.equal(await read(a), '新内容');
  assert.equal(await read(z), '建议');
  assert.equal(turn.error, '');
  await fs.writeFile(z, '用户后来修改');
  await assert.rejects(f.ws.action(turn.id, 'undo'), /冲突/);
  assert.equal(await read(z), '用户后来修改');
  assert.equal(await read(a), '新内容');
  assert.equal(turn.canUndo, true);
});

test('concurrent applies serialize by project, and failed operations release the merge queue', async t => {
  const f = await fixture(t);
  const file = await write(f.folder, 'same.txt', '原文');
  const a = await edit(f, cwd => write(cwd, 'same.txt', '版本一'));
  const b = await edit(f, cwd => write(cwd, 'same.txt', '版本二'));
  const apply = turn => f.ws.action(turn.id, 'apply');
  const result = await Promise.allSettled([apply(a), apply(b), apply(a)]);
  assert.deepEqual(result.map(r => r.status), ['fulfilled', 'rejected', 'rejected']);
  assert.match(result[1].reason.message, /冲突/);
  assert.equal(await read(file), '版本一');
  assert.equal(f.ws.merges.size, 0);
  await f.ws.action(a.id, 'undo');
  await apply(b);
  assert.equal(await read(file), '版本二');
});

test('tampered patch data is rejected for both display and application', async t => {
  const f = await fixture(t);
  const file = await write(f.folder, 'a.txt', '原文');
  const turn = await edit(f, cwd => write(cwd, 'a.txt', '建议'));
  const saved = path.join(f.ws.files.job(turn.id), 'result', 'a.txt');
  await fs.writeFile(saved, '磁盘损坏');
  await assert.rejects(f.ws.files.diff(turn, 'a.txt'), /不完整/);
  await assert.rejects(f.ws.action(turn.id, 'apply'), /不完整/);
  assert.equal(await read(file), '原文');
});

test('a write failure during a multi-file merge rolls back earlier writes and permits a retry', async t => {
  const f = await fixture(t);
  const files = ['a.txt', 'b.txt'];
  for (const name of files) await write(f.folder, name, '原文');
  const turn = await edit(f, async cwd => {
    for (const name of files) await write(cwd, name, '建议');
  });
  const root = await fs.realpath(f.folder), rename = fs.rename;
  let operations = 0;
  const mock = t.mock.method(fs, 'rename', async (from, to) => {
    if (path.dirname(to) === root && ++operations === 2) throw Error('模拟写入失败');
    return rename(from, to);
  });
  try { await assert.rejects(f.ws.action(turn.id, 'apply'), /模拟写入失败/); }
  finally { mock.mock.restore(); }
  assert.ok(operations >= 3);
  assert.ok(turn.canApply && !turn.canUndo);
  assert.deepEqual((await fs.readdir(f.folder)).sort(), files);
  for (const name of files) assert.equal(await read(path.join(f.folder, name)), '原文');
  await f.ws.action(turn.id, 'apply');
  for (const name of files) assert.equal(await read(path.join(f.folder, name)), '建议');
});

test('links are excluded from copies and swapping a destination directory for a link aborts apply', async t => {
  const f = await fixture(t);
  const external = path.join(f.temp, 'outside');
  const file = await write(external, 'a.txt', '原文');
  await write(f.folder, 'sub/a.txt', '原文');
  const type = process.platform === 'win32' ? 'junction' : 'dir';
  try { await fs.symlink(external, path.join(f.folder, 'alias'), type); }
  catch (error) {
    if (type === 'junction' && ['ENOTSUP', 'EPERM'].includes(error.code)) {
      return t.skip('当前文件系统不支持目录联接');
    }
    throw error;
  }
  const turn = await edit(f, async cwd => {
    await missing(path.join(cwd, 'alias'));
    await write(cwd, 'sub/a.txt', '建议');
  });
  await fs.rename(path.join(f.folder, 'sub'), path.join(f.folder, 'prior'));
  await fs.symlink(external, path.join(f.folder, 'sub'), type);
  await assert.rejects(f.ws.action(turn.id, 'apply'), /链接/);
  assert.equal(await read(file), '原文');
});

test('Git listing respects ignored files, tracks forced additions and detects a branch switch', needsGit, async t => {
  const f = await fixture(t);
  const { folder } = f;
  git(folder, 'init', '--quiet');
  git(folder, 'symbolic-ref', 'HEAD', 'refs/heads/original');
  await write(folder, '.gitignore', '*.log\n');
  await write(folder, 'ignored.log', '忽略');
  await write(folder, 'included.log', '跟踪');
  git(folder, 'add', '-f', 'included.log');
  const file = await write(folder, '未跟踪.txt', '原文');
  let seen;
  const turn = await edit(f, async cwd => {
    seen = (await fs.readdir(cwd)).sort();
    await write(cwd, '未跟踪.txt', '建议');
  });
  assert.deepEqual(seen, ['.gitignore', 'included.log', '未跟踪.txt']);
  assert.equal(turn.branch, 'original');
  git(folder, 'symbolic-ref', 'HEAD', 'refs/heads/another');
  await assert.rejects(f.ws.action(turn.id, 'apply'), /分支/);
  assert.equal(await read(file), '原文');
  git(folder, 'symbolic-ref', 'HEAD', 'refs/heads/original');
  await f.ws.action(turn.id, 'apply');
  assert.equal(await read(file), '建议');
});

test('three-way apply and undo preserve independent edits to the same file', needsGit, async t => {
  const f = await fixture(t);
  const before = '第一行\n中间 1\n中间 2\n中间 3\n中间 4\n最后一行\n';
  const file = await write(f.folder, 'note.txt', before);
  const turn = await edit(f, cwd => write(cwd, 'note.txt', before.replace('第一行', '建议')));
  const local = before.replace('最后一行', '用户修改');
  await fs.writeFile(file, local);
  await f.ws.action(turn.id, 'apply');
  assert.equal(await read(file), local.replace('第一行', '建议'));
  await f.ws.action(turn.id, 'undo');
  assert.equal(await read(file), local);
});
