'use strict';

const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const {execFile} = require('node:child_process');
const {promisify} = require('node:util');
const {
  RepoWorkspaces,
  normalizeRoot,
  repoIdentity,
  resolveOpen,
  LABELS,
} = require('../lib/repos.cjs');

const exec = promisify(execFile);
const {fixture} = require('./workspace-helpers.cjs');

async function git(cwd, ...args) {
  const {stdout} = await exec('git', ['-C', cwd, ...args], {maxBuffer: 8 * 1024 * 1024});
  return stdout.trim();
}

async function write(root, rel, content) {
  const file = path.join(root, ...rel.split('/'));
  await fs.mkdir(path.dirname(file), {recursive: true});
  await fs.writeFile(file, content);
  return file;
}

async function read(root, rel) {
  return fs.readFile(path.join(root, ...rel.split('/')), 'utf8');
}

async function commit(root, message) {
  await git(root, '-c', 'user.name=Liny', '-c', 'user.email=liny@example.com', '-c', 'commit.gpgsign=false', 'commit', '-qam', message);
}

// 新建一个带初始提交的临时 git 仓库。
async function makeRepo(base, name, files = {}) {
  const root = path.join(base, name);
  await fs.mkdir(root, {recursive: true});
  await git(root, 'init', '-q', '-b', 'main');
  await git(root, 'config', 'user.name', 'Liny');
  await git(root, 'config', 'user.email', 'liny@example.com');
  await git(root, 'config', 'commit.gpgsign', 'false');
  for (const [rel, content] of Object.entries(files)) await write(root, rel, content);
  await git(root, 'add', '-A');
  await commit(root, '初始提交');
  return {root, head: await git(root, 'rev-parse', 'HEAD')};
}

async function tempDir(t) {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'liny-repos-'));
  t.after(() => fs.rm(dir, {recursive: true, force: true}));
  return dir;
}

async function stack(t) {
  const dir = await tempDir(t);
  const data = {};
  const space = new RepoWorkspaces({data, root: path.join(dir, 'data')});
  const web = await makeRepo(dir, 'web', {
    'src/api/user.js': 'export const user = "web";\nexport const name = "web";\n',
    'src/view.js': 'export const view = "列表";\n',
  });
  const server = await makeRepo(dir, 'server', {
    'src/api/user.js': 'def user():\n    return "server"\n',
    'src/model/user.py': '# 用户模型\n',
  });
  const workspace = space.create({name: '前后端联合工作区'});
  const a = await space.addRepo(workspace.id, {folder: web.root, owner: '前端负责人'});
  const b = await space.addRepo(workspace.id, {folder: server.root, owner: '后端负责人'});
  return {dir, data, space, workspace: workspace.id, web, server, a: a.repo, b: b.repo};
}

test('仓库身份只用规范化根路径加 git 目录，不看分支名', async t => {
  const ctx = await stack(t);
  const {space, workspace, web, server, a, b} = ctx;

  // 两个仓库都在 main 分支上，但不能因为分支同名就并成一个仓库。
  assert.equal(a.branch, 'main');
  assert.equal(b.branch, 'main');
  assert.notEqual(a.key, b.key);
  assert.notEqual(a.identity, b.identity);
  assert.notEqual(a.baseline.commit, b.baseline.commit);

  // 切分支不会改变仓库身份。
  await git(web.root, 'checkout', '-q', '-b', 'feature/login');
  const again = await space.addRepo(workspace, {folder: web.root});
  assert.equal(again.added, false);
  assert.equal(again.repo.key, a.key);
  assert.equal(again.repo.identity, a.identity);
  assert.equal(again.repo.branch, 'feature/login');
  assert.equal(space.list()[0].repos.length, 2);

  // 同一路径的不同写法（.、结尾分隔符、符号链接）还是同一个仓库。
  const link = path.join(ctx.dir, 'web-link');
  await fs.symlink(web.root, link);
  for (const spelling of [web.root + '/', path.join(web.root, '.', 'src', '..'), link]) {
    const hit = await space.addRepo(workspace, {folder: spelling});
    assert.equal(hit.added, false, spelling);
    assert.equal(hit.repo.key, a.key, spelling);
  }

  // git 目录不同（例如另一份克隆）就是另一个仓库，即使根目录名相同。
  const clone = await makeRepo(path.join(ctx.dir, 'other'), 'web', {'src/api/user.js': 'export const user = "clone";\n'});
  const other = await space.addRepo(workspace, {folder: clone.root, owner: '克隆'});
  assert.equal(other.added, true);
  assert.notEqual(other.repo.identity, a.identity);
  assert.equal(space.list()[0].repos.length, 3);
  // 记录的是规范化后的根路径。macOS 的临时目录经过 /var → /private/var 链接。
  assert.equal(await fs.realpath(server.root), b.root);
});

test('Windows 盘符大小写、路径大小写和 UNC 路径归一到同一身份', () => {
  assert.equal(normalizeRoot('c:\\Work\\Liny\\', 'win32'), 'C:/work/liny');
  assert.equal(normalizeRoot('C:/work/liny', 'win32'), 'C:/work/liny');
  assert.equal(normalizeRoot('C:\\Work\\Sub\\..\\Liny\\.', 'win32'), 'C:/work/liny');
  assert.equal(normalizeRoot('C:\\', 'win32'), 'C:/');
  assert.notEqual(normalizeRoot('C:\\work\\liny', 'win32'), normalizeRoot('D:\\work\\liny', 'win32'));
  assert.equal(normalizeRoot('\\\\?\\C:\\Work\\Liny', 'win32'), 'C:/work/liny');
  assert.equal(normalizeRoot('\\\\Server\\Share\\Team\\Liny\\', 'win32'), '//server/share/team/liny');
  assert.equal(normalizeRoot('//SERVER/share/team/liny', 'win32'), '//server/share/team/liny');
  assert.equal(normalizeRoot('\\\\?\\UNC\\Server\\Share\\Team', 'win32'), '//server/share/team');
  assert.throws(() => normalizeRoot('work\\liny', 'win32'), /绝对路径/);
  assert.throws(() => normalizeRoot('C:relative', 'win32'), /绝对路径/);

  const root = 'C:\\Work\\Liny\\';
  const gitDir = 'C:\\Work\\Liny\\.git';
  const from = repoIdentity({root, gitDir, platform: 'win32'});
  assert.equal(from, repoIdentity({root: 'c:/work/liny', gitDir: 'c:/WORK/liny/.git/', platform: 'win32'}));
  assert.notEqual(from, repoIdentity({root, gitDir: 'D:\\Work\\Liny\\.git', platform: 'win32'}));
  assert.notEqual(from, repoIdentity({root: 'C:\\Work\\Other', gitDir, platform: 'win32'}));

  // Windows 路径大小写不敏感，POSIX 大小写敏感。
  assert.equal(normalizeRoot('/Work/Liny', 'linux'), '/Work/Liny');
  assert.notEqual(normalizeRoot('/Work/Liny', 'linux'), normalizeRoot('/work/liny', 'linux'));
  assert.equal(normalizeRoot('/Work//Liny/./app/../', 'darwin'), '/Work/Liny');
});

test('按仓记录分支、基线提交和负责人，旧资料仍按单仓打开', async t => {
  const ctx = await stack(t);
  const {space, workspace, web, a, data} = ctx;

  const listed = space.list()[0];
  assert.equal(listed.name, '前后端联合工作区');
  const front = listed.repos.find(repo => repo.key === a.key);
  assert.equal(front.owner, '前端负责人');
  assert.equal(front.branch, 'main');
  assert.equal(front.baseline.commit, web.head);
  assert.equal(front.baseline.short, web.head.slice(0, 7));
  assert.equal(front.baseline.subject, '初始提交');

  // 按仓选分支和基线，别的仓库不受影响。
  await git(web.root, 'checkout', '-q', '-b', 'feature/cart');
  await write(web.root, 'src/cart.js', 'export const cart = [];\n');
  await git(web.root, 'add', '-A');
  await commit(web.root, '购物车');
  const picked = await space.selectBranch(workspace, a.key, {branch: 'feature/cart'});
  assert.equal(picked.branch, 'feature/cart');
  assert.notEqual(picked.baseline.commit, web.head);
  const pinned = await space.selectBranch(workspace, a.key, {branch: 'feature/cart', baseline: web.head});
  assert.equal(pinned.baseline.commit, web.head);
  assert.equal(space.list()[0].repos.find(repo => repo.key === ctx.b.key).branch, 'main');
  await assert.rejects(space.selectBranch(workspace, a.key, {branch: '没有这个分支'}), /找不到分支/);

  const owned = space.setOwner(workspace, ctx.b.key, '后端二组');
  assert.equal(owned.owner, '后端二组');

  // 旧资料没有联合工作区时，按原来的单仓项目打开。
  const legacy = {projects: [{id: 'p1', folder: web.root}]};
  const old = new RepoWorkspaces({data: legacy, root: path.join(ctx.dir, 'legacy')});
  assert.deepEqual(old.list(), []);
  assert.deepEqual(old.open('p1'), {kind: 'single', id: 'p1', folder: web.root});
  assert.equal(old.open('不存在'), null);
  assert.equal(resolveOpen(data, workspace).kind, 'workspace');
  assert.equal(resolveOpen(data, workspace).repos.length, 2);
});

test('跨仓搜索区分前后端同名文件，单仓不可读时仍返回其余仓库', async t => {
  const ctx = await stack(t);
  const {space, workspace, server, b} = ctx;

  const result = await space.search(workspace, 'user');
  assert.ok(result.total >= 3, '三个同名或相关文件都要能找到');
  const same = result.matches.filter(match => match.path === 'src/api/user.js');
  assert.equal(same.length, 2, '两个仓库里的 src/api/user.js 是两条结果');
  assert.equal(new Set(same.map(match => match.repoKey)).size, 2);
  assert.equal(new Set(same.map(match => match.identity)).size, 2);
  assert.ok(same.some(match => match.repoName === 'web' && match.label === 'web · src/api/user.js'));
  assert.ok(same.some(match => match.repoName === 'server' && match.label === 'server · src/api/user.js'));
  assert.ok(result.matches.some(match => match.path === 'src/model/user.py' && match.repoKey === b.key));
  assert.ok(result.repos.every(row => row.ok));

  // 正文搜索：只有后端文件里出现 server 字样。
  const content = await space.search(workspace, 'server');
  assert.equal(content.matches.length, 1);
  assert.equal(content.matches[0].repoKey, b.key);
  assert.equal(content.matches[0].path, 'src/api/user.js');
  assert.equal(content.matches[0].kind, 'content');
  assert.equal(content.matches[0].lines[0].line, 2);

  // 一个仓库读不了（目录被移走）时，其余仓库的搜索结果照常返回。
  await fs.rename(server.root, server.root + '.moved');
  const partial = await space.search(workspace, 'user');
  const broken = partial.repos.find(row => row.key === b.key);
  assert.equal(broken.ok, false);
  assert.ok(broken.error);
  assert.ok(partial.matches.some(match => match.repoName === 'web'));
  await fs.rename(server.root + '.moved', server.root);
});

test('任务汇总逐仓显示测试、差异、写回和撤回，单仓失败为部分完成并可单仓重试', async t => {
  const ctx = await stack(t);
  const {space, workspace, web, server, a, b} = ctx;
  await write(server.root, 'dirty.txt', '我本地还没提交的改动\n');
  await write(server.root, 'notes.txt', '另一处未提交改动\n');

  const task = await space.createTask(workspace, {prompt: '把前后端的用户接口一起改掉'});
  assert.equal(task.status, 'running');
  assert.equal(task.repos.length, 2);

  await space.deliver(task.id, a.key, {
    tests: {status: 'passed', passed: 4, failed: 0, command: 'npm test'},
    changes: [{path: 'src/api/user.js', content: 'export const user = "web 2";\nexport const name = "web";\n'}],
  });
  const failed = await space.deliver(task.id, b.key, {
    status: 'failed',
    error: '后端测试未通过：test_user',
    tests: {status: 'failed', passed: 2, failed: 1, command: 'pytest'},
  });
  assert.equal(failed.status, 'partial');
  assert.equal(failed.statusLabel, '部分完成');
  assert.equal(failed.labels.retry, '单仓重试');
  assert.equal(failed.labels.undo, '单仓撤回');
  assert.equal(LABELS.workspace, '联合工作区');

  const front = failed.repos.find(repo => repo.key === a.key);
  const back = failed.repos.find(repo => repo.key === b.key);
  assert.equal(front.statusLabel, '已交付');
  assert.equal(front.tests.status, 'passed');
  assert.equal(front.tests.label, '通过');
  assert.equal(front.tests.passed, 4);
  assert.deepEqual(front.diff.files.map(file => file.path), ['src/api/user.js']);
  assert.equal(front.diff.additions, 1);
  assert.equal(front.diff.deletions, 1);
  assert.equal(front.writeback.label, '未写回');
  assert.equal(front.undoAvailable, false);
  assert.equal(back.statusLabel, '失败');
  assert.equal(back.tests.label, '失败');
  assert.equal(back.error, '后端测试未通过：test_user');
  assert.equal(back.retryAvailable, true);

  // 写回前端仓库：改动真的落到本地仓库里。
  const applied = await space.applyRepo(task.id, a.key);
  assert.equal(applied.statusLabel, '部分完成');
  const frontApplied = applied.repos.find(repo => repo.key === a.key);
  assert.equal(frontApplied.statusLabel, '已写回');
  assert.equal(frontApplied.writeback.label, '已写回');
  assert.equal(frontApplied.undoAvailable, true);
  assert.equal(await read(web.root, 'src/api/user.js'), 'export const user = "web 2";\nexport const name = "web";\n');

  // 单仓失败时，其余仓库的交付和各自未提交改动都保留。
  assert.equal(await read(server.root, 'dirty.txt'), '我本地还没提交的改动\n');
  assert.equal(await read(server.root, 'notes.txt'), '另一处未提交改动\n');
  assert.equal((await space.task(task.id)).repos.find(repo => repo.key === b.key).statusLabel, '失败');

  // 单仓重试：只重新执行失败的那个仓库，完成后整体变为完成。
  const retried = await space.retryRepo(task.id, b.key, {
    apply: true,
    runner: async ({repo}) => {
      assert.equal(repo.key, b.key);
      return {
        tests: {status: 'passed', passed: 3, failed: 0, command: 'pytest'},
        changes: [
          {path: 'src/api/user.js', content: 'def user():\n    return "server 2"\n'},
          {path: 'src/api/team.py', content: 'TEAM = "后端"\n'},
        ],
      };
    },
  });
  assert.equal(retried.statusLabel, '完成');
  const backDone = retried.repos.find(repo => repo.key === b.key);
  assert.equal(backDone.statusLabel, '已写回');
  assert.equal(backDone.tests.label, '通过');
  assert.equal(backDone.diff.additions, 2);
  assert.equal(backDone.diff.deletions, 1);
  assert.deepEqual(backDone.diff.files.map(file => file.kind).sort(), ['add', 'modify']);
  assert.equal(await read(server.root, 'src/api/user.js'), 'def user():\n    return "server 2"\n');
  assert.equal(await read(server.root, 'src/api/team.py'), 'TEAM = "后端"\n');
  // 重试后端没有动前端已经写回的内容，也没动后端自己的未提交改动。
  assert.equal(await read(web.root, 'src/api/user.js'), 'export const user = "web 2";\nexport const name = "web";\n');
  assert.equal(await read(server.root, 'dirty.txt'), '我本地还没提交的改动\n');

  // 已成功的仓库没有可重试的失败。
  await assert.rejects(space.retryRepo(task.id, a.key, {runner: async () => ({})}), /没有需要重试的失败/);
});

test('单仓撤回只恢复该仓库的写回，其余仓库和未提交改动保持原样', async t => {
  const ctx = await stack(t);
  const {space, workspace, web, server, a, b} = ctx;
  await write(web.root, 'local.txt', '前端未提交\n');
  await write(server.root, 'local.txt', '后端未提交\n');

  const task = await space.createTask(workspace, {prompt: '两个仓库一起改'});
  await space.deliver(task.id, a.key, {
    tests: {status: 'passed', passed: 1},
    changes: [
      {path: 'src/api/user.js', content: 'export const user = "新前端";\n'},
      {path: 'src/new.js', content: 'export const fresh = true;\n'},
    ],
  });
  await space.deliver(task.id, b.key, {
    tests: {status: 'passed', passed: 2},
    changes: [{path: 'src/api/user.js', content: 'USER = "新后端"\n'}],
  });
  const applied = await space.applyRepo(task.id, a.key);
  await space.applyRepo(task.id, b.key);
  assert.equal(applied.status, 'done');
  assert.equal(await read(web.root, 'src/new.js'), 'export const fresh = true;\n');
  assert.equal(await read(server.root, 'src/api/user.js'), 'USER = "新后端"\n');

  const undone = await space.undoRepo(task.id, a.key);
  assert.equal(undone.statusLabel, '完成');
  const front = undone.repos.find(repo => repo.key === a.key);
  assert.equal(front.statusLabel, '已撤回');
  assert.equal(front.writeback.label, '已撤回');
  assert.equal(front.undoAvailable, false);
  // 前端的写回被撤回：改动过的文件回到写回前，新增文件被删掉。
  assert.equal(await read(web.root, 'src/api/user.js'), 'export const user = "web";\nexport const name = "web";\n');
  await assert.rejects(fs.stat(path.join(web.root, 'src/new.js')), {code: 'ENOENT'});
  // 后端仓库仍然保留写回结果。
  assert.equal(undone.repos.find(repo => repo.key === b.key).statusLabel, '已写回');
  assert.equal(await read(server.root, 'src/api/user.js'), 'USER = "新后端"\n');
  // 两个仓库各自未提交的改动都还在。
  assert.equal(await read(web.root, 'local.txt'), '前端未提交\n');
  assert.equal(await read(server.root, 'local.txt'), '后端未提交\n');

  await assert.rejects(space.undoRepo(task.id, a.key), /没有已写回的改动/);
});

test('单仓写回遇冲突时不影响其余仓库，可用单仓重试重新写回', async t => {
  const ctx = await stack(t);
  const {space, workspace, web, server, a, b} = ctx;
  await write(server.root, 'dirty.txt', '后端未提交\n');

  const task = await space.createTask(workspace, {prompt: '两个仓库一起改'});
  await space.deliver(task.id, a.key, {
    tests: {status: 'passed', passed: 1},
    changes: [
      {path: 'src/api/user.js', content: 'export const user = "写回的前端";\n'},
      {path: 'src/view.js', content: 'export const view = "新的列表";\n'},
    ],
  });
  await space.deliver(task.id, b.key, {
    tests: {status: 'skipped', skipped: 1},
    changes: [{path: 'src/api/user.js', content: 'USER = "写回的后端"\n'}],
  });
  await space.applyRepo(task.id, b.key);

  // 前端仓库的 view.js 在交付之后被人改过：写回必须整仓失败，不改任何文件。
  await write(web.root, 'src/view.js', 'export const view = "人工改过";\n');
  const conflicted = await space.applyRepo(task.id, a.key);
  assert.equal(conflicted.statusLabel, '部分完成');
  const front = conflicted.repos.find(repo => repo.key === a.key);
  assert.equal(front.statusLabel, '失败');
  assert.equal(front.writeback.label, '写回失败');
  assert.match(front.error, /src\/view\.js/);
  assert.equal(front.retryAvailable, true);
  assert.equal(await read(web.root, 'src/api/user.js'), 'export const user = "web";\nexport const name = "web";\n');
  assert.equal(await read(web.root, 'src/view.js'), 'export const view = "人工改过";\n');
  // 后端已经写回的结果和它的未提交改动都保留。
  assert.equal(conflicted.repos.find(repo => repo.key === b.key).statusLabel, '已写回');
  assert.equal(await read(server.root, 'src/api/user.js'), 'USER = "写回的后端"\n');
  assert.equal(await read(server.root, 'dirty.txt'), '后端未提交\n');

  // 人工把 view.js 改回交付时的内容，单仓重试即可重新写回。
  await write(web.root, 'src/view.js', 'export const view = "列表";\n');
  const retried = await space.retryRepo(task.id, a.key);
  assert.equal(retried.statusLabel, '完成');
  const frontAgain = retried.repos.find(repo => repo.key === a.key);
  assert.equal(frontAgain.statusLabel, '已写回');
  assert.equal(await read(web.root, 'src/view.js'), 'export const view = "新的列表";\n');
  assert.equal(await read(web.root, 'src/api/user.js'), 'export const user = "写回的前端";\n');
  assert.equal(await read(server.root, 'src/api/user.js'), 'USER = "写回的后端"\n');
  assert.equal(await read(server.root, 'dirty.txt'), '后端未提交\n');
});

test('交付里越出仓库目录的路径只会让该仓库失败', async t => {
  const ctx = await stack(t);
  const {space, workspace, web, a, b} = ctx;
  const task = await space.createTask(workspace, {prompt: '越界路径'});
  const bad = await space.deliver(task.id, a.key, {
    status: 'done',
    changes: [{path: '../逃出去.txt', content: '不应该写入'}],
  });
  assert.equal(bad.status, 'running', '还有一个仓库没交付');
  assert.equal(bad.repos.find(repo => repo.key === a.key).statusLabel, '失败');
  assert.match(bad.repos.find(repo => repo.key === a.key).error, /越出仓库目录|相对路径/);
  await assert.rejects(fs.stat(path.join(web.root, '..', '逃出去.txt')), {code: 'ENOENT'});

  const ok = await space.deliver(task.id, b.key, {
    tests: {status: 'passed', passed: 1},
    changes: [{path: 'src/model/user.py', content: '# 新模型\n'}],
  });
  assert.equal(ok.statusLabel, '部分完成');
  assert.equal(ok.repos.find(repo => repo.key === b.key).statusLabel, '已交付');
  assert.equal(ok.repos.find(repo => repo.key === a.key).statusLabel, '失败');

  // 单仓重试（没有执行器时）只把失败的那个仓库放回待开始，其余仓库的交付不动。
  const reset = await space.retryRepo(task.id, a.key);
  assert.equal(reset.status, 'running');
  assert.equal(reset.repos.find(repo => repo.key === a.key).statusLabel, '待开始');
  assert.equal(reset.repos.find(repo => repo.key === b.key).statusLabel, '已交付');
});

test('workspace.cjs 的 state 与 repos 入口能带出联合工作区并持久化', async t => {
  const f = await fixture(t);
  const front = await makeRepo(f.temp, '前端 web', {
    'src/api/user.js': 'export const user = "web";\n',
  });
  const made = await f.ws.repos({method: 'create', name: '我的联合工作区'});
  assert.equal(made.name, '我的联合工作区');
  const added = await f.ws.repos({method: 'addRepo', id: made.id, folder: front.root, owner: '前端负责人'});
  assert.equal(added.added, true);
  assert.equal(added.repo.branch, 'main');

  const state = f.ws.state(true);
  assert.equal(state.repoWorkspaces.length, 1);
  assert.equal(state.repoWorkspaces[0].repos.length, 1);
  assert.equal(state.repoWorkspaces[0].repos[0].owner, '前端负责人');
  assert.equal(state.repoWorkspaces[0].repos[0].identity, added.repo.identity);

  const found = await f.ws.repos({method: 'search', id: made.id, query: 'user'});
  assert.equal(found.total, 1);
  assert.equal(found.matches[0].repoName, '前端 web');
  assert.equal(found.matches[0].path, 'src/api/user.js');

  const task = await f.ws.repos({method: 'createTask', id: made.id, prompt: '改用户接口'});
  await f.ws.repos({method: 'deliver', task: task.id, key: added.repo.key, result: {
    tests: {status: 'passed', passed: 1},
    changes: [{path: 'src/api/user.js', content: 'export const user = "web 2";\n'}],
  }});
  assert.equal((await f.ws.repos({method: 'open', id: made.id})).kind, 'workspace');

  // 旧会话仍按原来的单仓项目打开。
  const pid = await f.ws.addProject(f.folder);
  // 项目记录保存规范化后的目录，按同一份记录比较，再确认它指向原目录。
  const project = f.ws.data.projects.find(p => p.id === pid);
  assert.deepEqual(await f.ws.repos({method: 'open', id: pid}), {kind: 'single', id: pid, folder: project.folder});
  assert.equal(await fs.realpath(project.folder), await fs.realpath(f.folder));
  assert.equal(await f.ws.repos({method: 'open', id: 'scratch'}), null);

  // 重新打开资料后联合工作区、仓库和任务都还在。
  const reopened = await f.reopen();
  const list = await reopened.repos({method: 'list'});
  assert.equal(list.length, 1);
  assert.equal(list[0].name, '我的联合工作区');
  assert.equal(list[0].repos[0].identity, added.repo.identity);
  assert.equal(list[0].tasks.length, 1);
  assert.equal(list[0].tasks[0].statusLabel, '完成');
  assert.equal(list[0].tasks[0].repos[0].statusLabel, '已交付');
  assert.equal(list[0].tasks[0].repos[0].tests.label, '通过');

  // 重新打开资料后仍能写回并单仓撤回（撤回快照在资料库里）。
  const taskID = list[0].tasks[0].id, key = added.repo.key;
  const applied = await reopened.repos({method: 'apply', task: taskID, key});
  assert.equal(applied.repos[0].statusLabel, '已写回');
  assert.equal(await read(front.root, 'src/api/user.js'), 'export const user = "web 2";\n');
  const undone = await reopened.repos({method: 'undo', task: taskID, key});
  assert.equal(undone.repos[0].statusLabel, '已撤回');
  assert.equal(await read(front.root, 'src/api/user.js'), 'export const user = "web";\n');
});
