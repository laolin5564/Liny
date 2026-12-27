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
const needsPosix = { skip: process.platform === 'win32' && '需要 POSIX 权限' };
const permissions = async file => (await fs.stat(file)).mode & 0o777;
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

test('scripts named after build directories survive editing, application and undo', async t => {
  const f = await fixture(t);
  const names = ['bin/build', 'bin/dist', 'bin/target'];
  for (const name of names) {
    await write(f.folder, name, 'before');
    await write(f.folder, name.slice(4) + '/output', 'generated');
  }
  const turn = await edit(f, async cwd => {
    for (const name of names) {
      assert.equal(await read(path.join(cwd,name)), 'before');
      await missing(path.join(cwd,name.slice(4)));
      await write(cwd,name,'after');
    }
  });
  assert.deepEqual(turn.files.map(row => row.path).sort(), names);
  await f.ws.action(turn.id,'apply');
  for (const name of names) assert.equal(await read(path.join(f.folder,name)), 'after');
  await f.ws.action(turn.id,'undo');
  for (const name of names) assert.equal(await read(path.join(f.folder,name)), 'before');
});

test('parallel copies drain before cancellation or errors release the project', async t => {
  const {ws,folder} = await fixture(t);
  const project = await fs.realpath(folder), copy = fs.copyFile;
  for (let i = 0; i < 32; ++i) await write(folder,'file-' + i,'original');
  for (const abort of [true,false]) {
    const controller = new AbortController(), failure = Error('interrupted');
    const turn = {id:'1'.repeat(32),sid:'2'.repeat(32)};
    const gate = Promise.withResolvers();
    let active = 0, calls = 0;
    const mock = t.mock.method(fs,'copyFile',async (...args) => {
      active++;
      try {
        if (++calls === 1) await gate.promise;
        else if (calls === 2) {
          gate.resolve();
          if (abort) controller.abort(failure);
          else throw failure;
        }
        await copy(...args);
      } finally { active--; }
    });
    try {
      await assert.rejects(ws.files.start(turn,project,controller.signal), e => e === failure);
      assert.equal(active,0);
      assert.ok(calls >= 2 && calls < 32);
      await ws.files.discard(turn);
      await missing(ws.files.work(turn.sid));
      await missing(ws.files.job(turn.id));
    } finally { gate.resolve(); mock.mock.restore(); }
  }
});

test('deferred large pairs keep their original place alongside small changes', async t => {
  const f = await fixture(t);
  const large = Buffer.alloc(1024 * 1024 + 9);
  for (const name of ['a','b','c','d']) await write(f.folder,name,name === 'b' ? 'one' : large);
  let order;
  const turn = await edit(f, async cwd => {
    order = (await fs.readdir(cwd,{withFileTypes:true})).map(x => x.name).filter(name => name !== 'd');
    const changed = Buffer.from(large);
    changed[changed.length-1] = 1;
    for (const name of order) await write(cwd,name,name === 'b' ? 'two' : changed);
  });
  assert.deepEqual(turn.files.map(row => row.path),order);
  assert.equal(turn.files.filter(row => row.binary).length,2);
  await missing(path.join(f.ws.files.job(turn.id),'base','d'));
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
  const phone = await ws.mobile('GET', '/session?id=' + turn.sid);
  assert.deepEqual(phone.turns[0].reviewTarget, {
    provider: turn.provider, model: turn.model, mode: turn.mode, effort: '', botID: ''
  });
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

test('chmod-only changes preview, roll back, apply and undo without replacing local data', needsPosix, async t => {
  const f = await fixture(t);
  const folder = await fs.realpath(f.folder);
  const file = await write(folder, 'run', '原文');
  await fs.chmod(file, 0o644);
  const turn = await edit(f, cwd => fs.chmod(path.join(cwd, 'run'), 0o755));
  assert.ok(turn.canApply);
  assert.deepEqual(f.ws.conversation(turn.sid).turns[0].files, [
    { path: 'run', kind: 'modified', plus: 0, minus: 0, binary: false },
  ]);
  const diff = await f.ws.mobile('GET', '/diff?id=' + turn.id + '&path=run');
  assert.match(diff.text, /文件权限 0644 → 0755/);
  const prior = await fs.stat(file);
  await assert.rejects(f.ws.files.merge(turn, folder, false, paths => {
    assert.deepEqual(paths, ['run']);
    throw Error('资料库写入失败');
  }), /资料库写入失败/);
  assert.equal(await permissions(file), 0o644);
  const local = Buffer.from([0, 17, 32]);
  await fs.writeFile(file, local);
  await f.ws.action(turn.id, 'apply');
  assert.equal(await permissions(file), 0o755);
  assert.deepEqual(await fs.readFile(file), local);
  assert.equal(turn.files[0].applied, undefined);
  const reopened = await f.reopen();
  await fs.writeFile(file, '用户后来修改');
  await reopened.action(turn.id, 'undo');
  assert.equal(await permissions(file), 0o644);
  assert.equal(await read(file), '用户后来修改');
  assert.equal((await fs.stat(file)).ino, prior.ino);
  await fs.chmod(file, 0o755);
  await reopened.action(turn.id, 'apply');
  assert.deepEqual(reopened.findTurn(turn.id).turn.written, []);
});

test('content edits preserve permissions changed in the project before apply or undo', needsPosix, async t => {
  const f = await fixture(t);
  const file = await write(f.folder, 'run', '原文');
  const removed = await write(f.folder, 'old', '旧文件');
  await fs.chmod(file, 0o644);
  await fs.chmod(removed, 0o644);
  const turn = await edit(f, async cwd => {
    await write(cwd, 'run', '建议');
    await fs.rm(path.join(cwd, 'old'));
  });
  await fs.chmod(file, 0o755);
  await fs.chmod(removed, 0o755);
  await f.ws.action(turn.id, 'apply');
  assert.equal(await permissions(file), 0o755);
  assert.equal(await read(file), '建议');
  await missing(removed);
  await fs.chmod(file, 0o750);
  await f.ws.action(turn.id, 'undo');
  assert.equal(await permissions(file), 0o750);
  assert.equal(await read(file), '原文');
  assert.equal(await permissions(removed), 0o755);
  assert.equal(await read(removed), '旧文件');
});

test('undo removes only the applied parts of combined permission and content changes', needsPosix, async t => {
  const f = await fixture(t);
  const file = await write(f.folder, 'run', '原文');
  await fs.chmod(file, 0o644);
  const turn = await edit(f, async cwd => {
    await fs.chmod(await write(cwd, 'run', '建议'), 0o755);
  });
  assert.match(await f.ws.files.diff(turn, 'run'), /0644 → 0755[\s\S]*\+建议/);
  await fs.chmod(file, 0o740);
  await f.ws.action(turn.id, 'apply');
  assert.equal(await permissions(file), 0o751);
  assert.equal(await read(file), '建议');
  await f.ws.action(turn.id, 'undo');
  assert.equal(await permissions(file), 0o740);
  assert.equal(await read(file), '原文');
  await fs.writeFile(file, '建议');
  await f.ws.action(turn.id, 'apply');
  assert.equal(await permissions(file), 0o751);
  await f.ws.action(turn.id, 'undo');
  assert.equal(await permissions(file), 0o740);
  assert.equal(await read(file), '建议');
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

test('a rejected merge commit restores additions, deletions, edits and modes, then permits retry', async t => {
  const f = await fixture(t);
  const folder = await fs.realpath(f.folder);
  const modified = await write(folder, 'edit', '原文');
  const removed = await write(folder, 'old', Buffer.from([0, 1, 2]));
  if (process.platform !== 'win32') await fs.chmod(removed, 0o750);
  const priorMode = (await fs.stat(removed)).mode;
  const turn = await edit(f, async cwd => {
    await write(cwd, 'edit', '建议');
    await fs.rm(path.join(cwd, 'old'));
    await write(cwd, 'new/sub/note', '新建');
  });
  const expected = turn.files.map(row => row.path);
  const failure = Error('资料库写入失败');
  await assert.rejects(f.ws.files.merge(turn, folder, false, paths => {
    assert.deepEqual(paths, expected);
    throw failure;
  }), error => error === failure);
  assert.equal(await read(modified), '原文');
  assert.deepEqual(await fs.readFile(removed), Buffer.from([0, 1, 2]));
  assert.equal((await fs.stat(removed)).mode, priorMode);
  await missing(path.join(folder, 'new'));
  assert.ok(turn.files.every(row => !Object.hasOwn(row, 'applied')));
  let committed;
  assert.deepEqual(await f.ws.files.merge(turn, folder, false, paths => { committed = paths; }), expected);
  assert.deepEqual(committed, expected);
  assert.equal(await read(modified), '建议');
  await missing(removed);
  assert.equal(await read(path.join(folder, 'new/sub/note')), '新建');
});

test('an already matching project still commits an empty path list without touching the file', async t => {
  const f = await fixture(t);
  const folder = await fs.realpath(f.folder);
  const file = await write(folder, 'note', '原文');
  const turn = await edit(f, cwd => write(cwd, 'note', '建议'));
  await fs.writeFile(file, '建议');
  const prior = await fs.stat(file);
  await assert.rejects(f.ws.files.merge(turn, folder, false, paths => {
    assert.deepEqual(paths, []);
    throw Error('资料库写入失败');
  }), /资料库写入失败/);
  assert.equal((await fs.stat(file)).ino, prior.ino);
  assert.deepEqual(await f.ws.files.merge(turn, folder), []);
});

test('one unavailable path during rollback does not block restoration of other files', async t => {
  const f = await fixture(t);
  const folder = await fs.realpath(f.folder);
  for (const name of ['a', 'b']) await write(folder, name, '原文');
  const turn = await edit(f, async cwd => {
    for (const name of ['a', 'b']) await write(cwd, name, '建议');
  });
  const failure = Error('资料库写入失败'), rename = fs.rename;
  await assert.rejects(f.ws.files.merge(turn, folder, false, () => {
    t.mock.method(fs, 'rename', async (from, to) => {
      if (to === path.join(folder, turn.files[1].path)) throw Error('路径不可用');
      return rename(from, to);
    });
    throw failure;
  }), error => error instanceof AggregateError && error.cause === failure && error.errors.length === 1);
  assert.equal(await read(path.join(folder, turn.files[0].path)), '原文');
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

const lines = (a, b, c) => [a, '中间 1', '中间 2', '中间 3', b, '中间 4', '中间 5', '中间 6', c, ''].join('\n');

test('failed three-way commits restore the exact undo pair through apply, undo and reapply', needsGit, async t => {
  const f = await fixture(t);
  const folder = await fs.realpath(f.folder), files = f.ws.files;
  const original = lines('A', 'B', 'C'), local = lines('A', 'B', '用户 C');
  const file = await write(folder, 'note', original);
  const turn = await edit(f, cwd => write(cwd, 'note', lines('A', '建议 B', 'C')));
  const [row] = turn.files;
  const reject = (undo, check) => assert.rejects(files.merge(turn, folder, undo, paths => {
    assert.deepEqual(paths, ['note']);
    check(row.applied);
    throw Error('资料库写入失败');
  }), /资料库写入失败/);
  await fs.writeFile(file, local);
  await reject(false, applied => assert.ok(applied));
  assert.equal(await read(file), local);
  assert.ok(!Object.hasOwn(row, 'applied'));
  await f.ws.action(turn.id, 'apply');
  const prior = row.applied;
  const pair = await files.pair(turn, 'note', true);
  await reject(true, applied => assert.equal(applied, prior));
  assert.equal(await read(file), lines('A', '建议 B', '用户 C'));
  assert.deepEqual(await files.pair(turn, 'note', true), pair);
  await f.ws.action(turn.id, 'undo');
  assert.equal(await read(file), local);
  for (const before of [lines('A', 'B', '后来 C'), original]) {
    await fs.writeFile(file, before);
    await reject(false, applied => {
      if (before === original) assert.equal(applied, undefined);
      else assert.ok(applied && applied !== prior);
    });
    assert.equal(await read(file), before);
    assert.equal(row.applied, prior);
    assert.deepEqual(await files.pair(turn, 'note', true), pair);
  }
});

test('undo after restart removes only the part actually merged, preserving shared and later edits', needsGit, async t => {
  const f = await fixture(t);
  const file = await write(f.folder, 'note.txt', lines('A', 'B', 'C'));
  const turn = await edit(f, cwd => write(cwd, 'note.txt', lines('共同 A', '建议 B', 'C')));
  await fs.writeFile(file, lines('共同 A', 'B', '用户 C'));
  await f.ws.action(turn.id, 'apply');
  assert.equal(await read(file), lines('共同 A', '建议 B', '用户 C'));
  const ws = await f.reopen();
  assert.doesNotMatch(await ws.files.diff(ws.findTurn(turn.id).turn, 'note.txt'), /用户 C/);
  await fs.writeFile(file, lines('共同 A', '建议 B', '后来 C'));
  await ws.action(turn.id, 'undo');
  assert.equal(await read(file), lines('共同 A', 'B', '后来 C'));
  await fs.writeFile(file, lines('A', 'B', 'C'));
  await ws.action(turn.id, 'apply');
  await ws.action(turn.id, 'undo');
  assert.equal(await read(file), lines('A', 'B', 'C'));
});

test('a three-way merge with no effective change skips the write and offers no undo', needsGit, async t => {
  const f = await fixture(t);
  const file = await write(f.folder, 'note.txt', lines('A', 'B', 'C'));
  const turn = await edit(f, cwd => write(cwd, 'note.txt', lines('共同 A', 'B', 'C')));
  await fs.writeFile(file, lines('共同 A', 'B', '用户 C'));
  const prior = await fs.stat(file);
  await f.ws.action(turn.id, 'apply');
  assert.deepEqual(turn.written, []);
  assert.equal(turn.canUndo, false);
  assert.equal((await fs.stat(file)).ino, prior.ino);
  assert.equal(await read(file), lines('共同 A', 'B', '用户 C'));
});

test('damaged three-way undo snapshots are rejected before overwriting the project', needsGit, async t => {
  const f = await fixture(t);
  const file = await write(f.folder, 'note.txt', lines('A', 'B', 'C'));
  const turn = await edit(f, cwd => write(cwd, 'note.txt', lines('共同 A', '建议 B', 'C')));
  await fs.writeFile(file, lines('共同 A', 'B', '用户 C'));
  await f.ws.action(turn.id, 'apply');
  const undo = path.join(f.ws.files.job(turn.id), 'undo');
  for (const name of ['base', 'result']) {
    const saved = path.join(undo, name, 'note.txt');
    const original = await fs.readFile(saved);
    await fs.writeFile(saved, '磁盘损坏');
    await assert.rejects(f.ws.action(turn.id, 'undo'), /不完整/);
    assert.equal(await read(file), lines('共同 A', '建议 B', '用户 C'));
    await fs.writeFile(saved, original);
  }
  await f.ws.action(turn.id, 'undo');
  assert.equal(await read(file), lines('共同 A', 'B', '用户 C'));
});

async function committedProject(t) {
  const f = await fixture(t);
  const run = (...args) => execFileSync('git', ['-c', 'user.name=Fixture', '-c', 'user.email=test@example.invalid',
    '-c', 'commit.gpgSign=false', '-c', 'tag.gpgSign=false', '-c', 'core.autocrlf=false',
    '-c', 'core.hooksPath=' + path.join(f.temp, 'no-hooks'), ...args], {
    cwd: f.folder, windowsHide: true, stdio: 'pipe',
    env: { PATH: process.env.PATH, SystemRoot: process.env.SystemRoot, HOME: f.temp, GIT_CONFIG_NOSYSTEM: '1' },
  });
  run('init', '--quiet', '--template=', '-b', 'original');
  const file = await write(f.folder, 'note.txt', lines('A', 'B', 'C'));
  run('add', 'note.txt');
  run('commit', '-qm', 'base');
  return { f, run, file };
}

test('detached HEAD rejects another commit and a named branch at the same commit on apply and undo', needsGit, async t => {
  const { f, run, file } = await committedProject(t);
  run('commit', '--allow-empty', '-qm', 'same tree');
  run('checkout', '-q', '--detach', 'original');
  const turn = await edit(f, cwd => write(cwd, 'note.txt', '建议'));
  for (const [action, expected] of [['apply', lines('A', 'B', 'C')], ['undo', '建议']]) {
    for (const ref of ['original^', 'original']) {
      run('checkout', '-q', ref);
      await assert.rejects(f.ws.action(turn.id, action), /分支/);
      assert.equal(await read(file), expected);
    }
    run('checkout', '-q', '--detach', 'original');
    await f.ws.action(turn.id, action);
  }
  assert.equal(await read(file), lines('A', 'B', 'C'));
});

test('adding a tag with the same name as the branch still permits apply and undo', needsGit, async t => {
  const { f, run, file } = await committedProject(t);
  const turn = await edit(f, cwd => write(cwd, 'note.txt', '建议'));
  run('tag', 'original');
  await f.ws.action(turn.id, 'apply');
  assert.equal(await read(file), '建议');
  await f.ws.action(turn.id, 'undo');
  assert.equal(await read(file), lines('A', 'B', 'C'));
});

test('a branch switch during three-way planning leaves the project and undo data intact', needsGit, async t => {
  const { f, run, file } = await committedProject(t);
  const turn = await edit(f, cwd => write(cwd, 'note.txt', lines('建议', 'B', 'C')));
  const local = lines('A', 'B', '用户修改');
  await fs.writeFile(file, local);
  const files = f.ws.files, pair = files.pair.bind(files);
  t.mock.method(files, 'pair', (...args) => {
    run('checkout', '-qb', 'other');
    return pair(...args);
  }, { times: 1 });
  await assert.rejects(f.ws.action(turn.id, 'apply'), /分支/);
  assert.equal(await read(file), local);
  assert.ok(turn.canApply && !turn.canUndo);
  for (const side of ['base', 'result']) await missing(path.join(files.job(turn.id), 'undo', side, 'note.txt'));
  run('checkout', '-q', 'original');
  await f.ws.action(turn.id, 'apply');
  assert.equal(await read(file), lines('建议', 'B', '用户修改'));
});

for (const repo of [false, true]) {
  const kind = repo ? 'Git' : 'plain folder';
  test(`${kind}: rename preserves literal mixed-case paths, spaces, Chinese and line endings`,
    repo ? needsGit : {}, async t => {
      const f = await fixture(t);
      // Win32 disallows LF in a name. POSIX paths must survive Git's NUL-separated listing.
      const separator = process.platform === 'win32' ? ' ' : '\n';
      const oldName = '资 料/旧 ReadMe' + separator + '甲.txt';
      const newName = '资 料/新 ReadME' + separator + '乙.txt';
      const before = '甲\r\n乙\r\n末行', after = '改写\n第二行\r\n';
      const file = await write(f.folder, oldName, '已暂存\n');
      const dest = path.join(f.folder, newName);
      const ignored = '资 料/临时.tmp';
      await write(f.folder, '.gitignore', '*.tmp\n');
      await write(f.folder, ignored, '保留');
      const index = path.join(f.folder, '.git', 'index');
      let staged;
      if (repo) {
        git(f.folder, 'init', '--quiet', '--template=');
        git(f.folder, 'add', '--', oldName);
        staged = await fs.readFile(index);
      }
      await fs.writeFile(file, before);
      const turn = await edit(f, async cwd => {
        if (repo) await missing(path.join(cwd, ignored));
        else assert.equal(await read(path.join(cwd, ignored)), '保留');
        assert.equal(await read(path.join(cwd, oldName)), before);
        await fs.rename(path.join(cwd, oldName), path.join(cwd, newName));
        await write(cwd, newName, after);
      });
      assert.deepEqual(f.ws.conversation(turn.sid).turns[0].files, [
        { path: oldName, kind: 'deleted', binary: false, plus: 0, minus: 3 },
        { path: newName, kind: 'added', binary: false, plus: 2, minus: 0 },
      ]);
      assert.equal(await read(file), before);
      await missing(dest);
      await f.ws.action(turn.id, 'apply');
      await missing(file);
      assert.equal(await read(dest), after);
      if (repo) assert.deepEqual(await fs.readFile(index), staged);
      const reopened = await f.reopen();
      await reopened.action(turn.id, 'undo');
      await missing(dest);
      assert.equal(await read(file), before);
      assert.equal(await read(path.join(f.folder, ignored)), '保留');
      if (repo) assert.deepEqual(await fs.readFile(index), staged);
    });
}

test('case variants edit one existing file or create a distinct sibling according to the volume', async t => {
  const f = await fixture(t);
  const name = '样本 ReadMe.bin', variant = '样本 README.bin';
  const oldBytes = Buffer.from([0, 1]), newBytes = Buffer.from([0, 2]);
  const file = await write(f.folder, name, oldBytes);
  const other = path.join(f.folder, variant);
  // The fixture's library and project share a volume. Probe it rather than guessing by OS.
  const alias = !!await fs.stat(other).catch(error => {
    if (error.code !== 'ENOENT') throw error;
  });
  const turn = await edit(f, cwd => write(cwd, variant, newBytes));
  assert.deepEqual(turn.files.map(row => [row.path, row.kind]),
    alias ? [[name, 'modified']] : [[variant, 'added']]);
  await f.ws.action(turn.id, 'apply');
  assert.deepEqual(await fs.readFile(file), alias ? newBytes : oldBytes);
  assert.deepEqual(await fs.readFile(other), newBytes);
  assert.deepEqual((await fs.readdir(f.folder)).sort(), alias ? [name] : [name, variant].sort());
  await f.ws.action(turn.id, 'undo');
  assert.deepEqual(await fs.readdir(f.folder), [name]);
  assert.deepEqual(await fs.readFile(file), oldBytes);
});

test('case-only rename merges permission bits and preserves later chmod after restart', needsPosix, async t => {
  const f = await fixture(t);
  const file = await write(f.folder, 'script', '原文');
  const alias = path.join(f.folder, 'Script');
  try { await fs.stat(alias); } catch (e) {
    if (e.code === 'ENOENT') return t.skip('需要不区分大小写的卷');
    throw e;
  }
  await fs.chmod(file, 0o644);
  const turn = await edit(f, async cwd => {
    await fs.rename(path.join(cwd, 'script'), path.join(cwd, 'Script'));
    await fs.chmod(await write(cwd, 'Script', '建议'), 0o744);
  });
  await fs.chmod(file, 0o655);
  await f.ws.action(turn.id, 'apply');
  assert.deepEqual(await fs.readdir(f.folder), ['Script']);
  assert.equal(await permissions(alias), 0o755);
  assert.equal(await read(alias), '建议');
  const reopened = await f.reopen();
  await fs.chmod(alias, 0o750);
  await reopened.action(turn.id, 'undo');
  assert.deepEqual(await fs.readdir(f.folder), ['script']);
  assert.equal(await permissions(file), 0o650);
  assert.equal(await read(file), '原文');
  await reopened.action(turn.id, 'apply');
  assert.deepEqual(await fs.readdir(f.folder), ['Script']);
  assert.equal(await permissions(alias), 0o750);
  assert.equal(await read(alias), '建议');
});

test('case-only parent renames keep directories, user files and permissions through failure and restart', async t => {
  const f = await fixture(t), folder = await fs.realpath(f.folder);
  const file = await write(folder,'ABC/Def/note','原文');
  if (!await fs.stat(path.join(folder,'abc')).catch(e => { if (e.code !== 'ENOENT') throw e; }))
    return t.skip('需要不区分大小写的卷');
  await write(folder,'ABC/.env','模拟忽略文件');
  const original = await fs.stat(path.join(folder,'ABC'));
  const turn = await edit(f, async cwd => {
    await fs.rename(path.join(cwd,'ABC'),path.join(cwd,'abc'));
    await fs.rename(path.join(cwd,'abc/Def'),path.join(cwd,'abc/def'));
  });
  assert.deepEqual(turn.files.map(row => row.path),['abc/','abc/def/']);
  const diff = await f.ws.mobile('GET','/diff?id=' + turn.id + '&path=abc%2F');
  assert.match(diff.text,/ABC\/ → abc\//);
  await fs.writeFile(file,'用户另改');
  const note = await fs.stat(file);
  await write(folder,'ABC/新文件','保留');
  if (process.platform !== 'win32') await fs.chmod(path.join(folder,'ABC'),0o750);
  const check = async (parent, child) => {
    assert.deepEqual(await fs.readdir(folder),[parent]);
    const root = path.join(folder,parent);
    assert.deepEqual((await fs.readdir(root)).sort(),['.env',child,'新文件'].sort());
    assert.equal((await fs.stat(root)).ino,original.ino);
    if (process.platform !== 'win32') assert.equal(await permissions(root),0o750);
    assert.equal(await read(path.join(root,'.env')),'模拟忽略文件');
    assert.equal(await read(path.join(root,'新文件')),'保留');
    assert.equal(await read(file),'用户另改');
    assert.equal((await fs.stat(file)).ino,note.ino);
  };
  const rename = fs.rename;
  const fault = t.mock.method(fs,'rename',async (from,to) => {
    if (path.basename(to) === 'def') throw Error('第二个目录改名失败');
    return rename(from,to);
  });
  try { await assert.rejects(f.ws.action(turn.id,'apply'),/第二个目录/); }
  finally { fault.mock.restore(); }
  await check('ABC','Def');
  const fail = () => { throw Error('资料库提交失败'); };
  await assert.rejects(f.ws.files.merge(turn,folder,false,fail),/资料库提交失败/);
  await check('ABC','Def');
  await f.ws.action(turn.id,'apply');
  await check('abc','def');
  const ws = await f.reopen(), restored = ws.findTurn(turn.id).turn;
  await write(folder,'abc/def/后来','用户文件');
  await assert.rejects(ws.files.merge(restored,folder,true,fail),/资料库提交失败/);
  await check('abc','def');
  await ws.action(turn.id,'undo');
  await check('ABC','Def');
  assert.equal(await read(path.join(folder,'ABC/Def/后来')),'用户文件');
  await ws.action(turn.id,'apply');
  await check('abc','def');
});

test('case-only parent and leaf changes apply content once and preserve local chmod on undo', needsPosix, async t => {
  const f = await fixture(t), folder = await fs.realpath(f.folder);
  const file = await write(folder,'ABC/script','原文');
  if (!await fs.stat(path.join(folder,'abc')).catch(e => { if (e.code !== 'ENOENT') throw e; }))
    return t.skip('需要不区分大小写的卷');
  await fs.chmod(file,0o644);
  await write(folder,'ABC/note','旧行\n');
  const turn = await edit(f,async cwd => {
    await fs.rename(path.join(cwd,'ABC'),path.join(cwd,'abc'));
    await fs.rename(path.join(cwd,'abc/script'),path.join(cwd,'abc/Script'));
    await fs.chmod(await write(cwd,'abc/Script','建议'),0o744);
    await write(cwd,'abc/note','新行\n');
  });
  assert.deepEqual(turn.files.filter(row => row.path.endsWith('/note')).map(row => row.path),['abc/note']);
  assert.match(await f.ws.files.diff(turn,'abc/note'),/-旧行[\s\S]*\+新行/);
  await fs.chmod(file,0o655);
  const renamed = path.join(folder,'abc/Script');
  const check = async (dir,name,mode,body,line) => {
    assert.deepEqual(await fs.readdir(folder),[dir]);
    assert.deepEqual((await fs.readdir(path.join(folder,dir))).sort(),['note',name].sort());
    assert.equal(await permissions(renamed),mode);
    assert.equal(await read(renamed),body);
    assert.equal(await read(path.join(folder,dir,'note')),line);
  };
  const fail = () => { throw Error('资料库提交失败'); };
  await assert.rejects(f.ws.files.merge(turn,folder,false,fail),/资料库提交失败/);
  await check('ABC','script',0o655,'原文','旧行\n');
  await f.ws.action(turn.id,'apply');
  await check('abc','Script',0o755,'建议','新行\n');
  const ws = await f.reopen(), restored = ws.findTurn(turn.id).turn;
  await fs.chmod(renamed,0o750);
  await assert.rejects(ws.files.merge(restored,folder,true,fail),/资料库提交失败/);
  await check('abc','Script',0o750,'建议','新行\n');
  await ws.action(turn.id,'undo');
  await check('ABC','script',0o650,'原文','旧行\n');
  await ws.action(turn.id,'apply');
  await check('abc','Script',0o750,'建议','新行\n');
});

test('case-only parent rename detects local spelling conflicts and leaves preexisting moves out of undo', async t => {
  const f = await fixture(t), folder = await fs.realpath(f.folder);
  const file = await write(folder,'ABC/note','原文');
  if (!await fs.stat(path.join(folder,'abc')).catch(e => { if (e.code !== 'ENOENT') throw e; }))
    return t.skip('需要不区分大小写的卷');
  const turn = await edit(f,async cwd => {
    await fs.rename(path.join(cwd,'ABC'),path.join(cwd,'abc'));
    await write(cwd,'abc/note','建议');
  });
  const directory = turn.files.find(row => row.path === 'abc/');
  const saved = directory.directoryFrom;
  directory.directoryFrom = 'Abc';
  await assert.rejects(f.ws.files.diff(turn,'abc/'),/不完整/);
  await assert.rejects(f.ws.files.merge(turn,folder),/不完整/);
  directory.directoryFrom = saved;
  await fs.rename(path.join(folder,'ABC'),path.join(folder,'Abc'));
  await assert.rejects(f.ws.action(turn.id,'apply'),/目录名称有冲突/);
  assert.deepEqual(await fs.readdir(folder),['Abc']);
  assert.equal(await read(file),'原文');
  await fs.rename(path.join(folder,'Abc'),path.join(folder,'abc'));
  await f.ws.action(turn.id,'apply');
  assert.deepEqual(turn.written,['abc/note']);
  assert.equal(await read(file),'建议');
  await f.ws.action(turn.id,'undo');
  assert.deepEqual(await fs.readdir(folder),['abc']);
  assert.equal(await read(file),'原文');
});


test('mobile diff binds the original file, turn and exact patch revision across phone encodings', async () => {
  const { Workspace } = require('../lib/workspace.cjs');
  const ws = Object.create(Workspace.prototype);
  const file = '甲/A+B #&%2F.swift', space = file.replace('+', ' '), peer = '乙/A+B #&%2F.swift';
  const text = '@@ -8,2 +9,2 @@\r\n 一\r\n-旧\r\n+新👩🏽‍💻\r\n';
  const revisions = new Map([[file, text], [space, 'space'], [peer, 'peer']]);
  ws.data = {
    selected: 'other',
    sessions: [
      { id: 'other', pid: 'two', turns: [{ id: 'j2' }] },
      { id: 'source', pid: 'one', turns: [{ id: 'j1' }] },
    ],
  };
  ws.files = { async diff(turn, path) {
    if (!revisions.has(path)) throw Error('missing');
    return turn.id === 'j1' ? revisions.get(path) : 'another project';
  } };
  const read = (path, job = 'j1') => ws.mobile('GET', '/diff?id=' + job + '&path=' + path);
  const reply = await read(encodeURIComponent(file));
  assert.deepEqual(reply, {
    text, pid: 'one', sid: 'source', jid: 'j1', path: file,
    revision: 'bcd688496e3faccf71bf1d25e522acfc59607a8df127eb734c7457a121ac62a2',
  });
  const version = () => ws.mobile('GET', '/diff?meta=1&id=j1&path=' + encodeURIComponent(file));
  const {text: _, ...metadata} = reply;
  assert.deepEqual(await version(), metadata);
  assert.deepEqual(await read(encodeURIComponent(file).replace('%2B', '+')), reply);
  assert.equal((await read(encodeURIComponent(space))).text, 'space');
  assert.equal((await read(encodeURIComponent(peer))).text, 'peer');
  const other = await read(encodeURIComponent(file), 'j2');
  assert.equal(other.pid, 'two');
  assert.equal(other.sid, 'other');
  assert.equal(other.jid, 'j2');
  assert.equal(other.text, 'another project');
  revisions.set(file, text.replace('新', '另'));
  const next = await read(encodeURIComponent(file));
  assert.notEqual(next.revision, reply.revision);
  const changed = await version();
  assert.equal(changed.revision, next.revision);
  assert.equal('text' in changed, false);
  assert.equal(reply.text, text);
  await assert.rejects(read('missing'));
});
