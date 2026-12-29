'use strict';

// 多仓库联合工作区（W6 第一步：本地多仓）。
//
// 设计要点：
// - 仓库身份只由「规范化根路径 + git 目录」决定，与分支名无关；同名分支上的两个仓库仍然是两个仓库。
// - 每个仓库单独记录分支、基线提交和负责人，任务里逐仓记录测试、差异、写回与撤回。
// - 任一仓库失败不影响其余仓库已经交付的内容和它们各自未提交的改动；
//   整体状态变为「部分完成」，可以只重试或只撤回失败/完成的那个仓库。
// - 旧资料里没有 repoWorkspaces 时，按原来的单仓项目打开。

const fs = require('node:fs/promises');
const path = require('node:path');
const { createHash } = require('node:crypto');
const { isUtf8 } = require('node:buffer');
const { execFile } = require('node:child_process');
const { diffLines } = require('diff');
const { uid, now } = require('./store.cjs');
const { inside } = require('./files.cjs');

const LABELS = {
  workspace: '联合工作区',
  partial: '部分完成',
  retry: '单仓重试',
  undo: '单仓撤回',
  apply: '写回',
};

const REPO_STATES = {
  pending: '待开始',
  delivered: '已交付',
  applied: '已写回',
  undone: '已撤回',
  failed: '失败',
};

const WRITEBACK_STATES = {
  none: '未写回',
  applied: '已写回',
  failed: '写回失败',
  undone: '已撤回',
};

const TEST_STATES = {passed: '通过', failed: '失败', skipped: '跳过', unknown: '未运行'};

// ---------------------------------------------------------------------------
// 路径规范化与仓库身份
// ---------------------------------------------------------------------------

// 把任意输入路径拆成不含空段、不含 . 与已消解 .. 的段。
function fold(segments) {
  const out = [];
  for (const segment of segments) {
    if (!segment || segment === '.') continue;
    if (segment === '..') {
      if (out.length) out.pop();
      continue;
    }
    out.push(segment);
  }
  return out;
}

function posixRoot(raw) {
  if (!raw.startsWith('/')) throw Error('仓库路径需要绝对路径：' + raw);
  const segments = fold(raw.split('/'));
  return '/' + segments.join('/');
}

function win32Root(raw) {
  let text = raw.replace(/\//g, '\\');
  // 去掉 Win32 扩展长度前缀（\\?\C:\... 与 \\?\UNC\server\share\...）。
  if (/^\\\\\?\\UNC\\/i.test(text)) text = '\\\\' + text.slice(8);
  else if (text.startsWith('\\\\?\\')) text = text.slice(4);
  if (text.startsWith('\\\\')) {
    const parts = text.slice(2).split('\\').filter(Boolean).map(part => part.toLowerCase());
    if (parts.length < 2) throw Error('仓库路径无效：' + raw);
    const [server, share, ...rest] = parts;
    const tail = fold(rest).map(part => part.toLowerCase());
    return '//' + server + '/' + share + (tail.length ? '/' + tail.join('/') : '');
  }
  const drive = /^([A-Za-z]):(.*)$/.exec(text);
  if (!drive) throw Error('仓库路径需要绝对路径：' + raw);
  const rest = drive[2];
  if (rest && !rest.startsWith('\\')) throw Error('仓库路径需要绝对路径：' + raw);
  const tail = fold(rest.split('\\')).map(part => part.toLowerCase());
  return drive[1].toUpperCase() + ':/' + tail.join('/');
}

// Windows 盘符大小写、路径大小写、正反斜杠、UNC 与结尾分隔符都归一到同一个字符串；
// POSIX 只做语法归一（保留大小写，大小写敏感的卷上不能把两个目录并成一个）。
function normalizeRoot(input, platform = process.platform) {
  if (typeof input !== 'string') throw Error('仓库路径无效。');
  const raw = input.trim();
  if (!raw) throw Error('仓库路径无效。');
  return platform === 'win32' ? win32Root(raw) : posixRoot(raw);
}

const normalizeGitDir = normalizeRoot;

// 仓库身份 = 规范化根路径 + git 目录。分支名、远程地址、负责人都不参与。
function repoIdentity({ root, gitDir, platform = process.platform }) {
  const payload = 'liny-repo-v1\n' + normalizeRoot(root, platform) + '\n' + normalizeGitDir(gitDir, platform);
  return createHash('sha256').update(payload).digest('hex');
}

// 旧资料没有联合工作区时，按原来的单仓项目打开。
function resolveOpen(data, id) {
  const workspaces = Array.isArray(data?.repoWorkspaces) ? data.repoWorkspaces : [];
  const workspace = workspaces.find(item => item.id === id);
  if (workspace) return {kind: 'workspace', id: workspace.id, name: workspace.name, repos: workspace.repos.map(repoView)};
  const project = (data?.projects || []).find(item => item.id === id);
  if (project) return {kind: 'single', id: project.id, folder: project.folder};
  return null;
}

// ---------------------------------------------------------------------------
// 小工具
// ---------------------------------------------------------------------------

function hashOf(buffer) {
  return buffer === null ? '∅' : createHash('sha256').update(buffer).digest('hex');
}

function lineCount(value) {
  if (!value) return 0;
  const parts = value.split('\n');
  return value.endsWith('\n') ? parts.length - 1 : parts.length;
}

function textOf(buffer) {
  if (buffer === null) return '';
  return isUtf8(buffer) ? buffer.toString('utf8') : null;
}

function patchStat(before, after, rel) {
  const kind = before === null ? 'add' : after === null ? 'delete' : 'modify';
  const left = textOf(before), right = textOf(after);
  if (left === null || right === null) return {path: rel, kind, additions: 0, deletions: 0, binary: true};
  let additions = 0, deletions = 0;
  for (const part of diffLines(left, right)) {
    const count = lineCount(part.value);
    if (part.added) additions += count;
    else if (part.removed) deletions += count;
  }
  return {path: rel, kind, additions, deletions, binary: false};
}

function emptyDiff() {
  return {files: [], additions: 0, deletions: 0};
}

function relativePath(input) {
  const raw = String(input ?? '').replace(/\\/g, '/').trim();
  if (!raw) throw Error('文件路径为空。');
  if (raw.startsWith('/') || /^[A-Za-z]:/.test(raw)) throw Error('文件路径必须是仓库内的相对路径：' + raw);
  const segments = raw.split('/').filter(segment => segment && segment !== '.');
  if (segments.includes('..')) throw Error('文件路径不能越出仓库目录：' + raw);
  if (!segments.length) throw Error('文件路径为空。');
  return segments.join('/');
}

function insidePath(root, rel) {
  const full = path.resolve(root, ...rel.split('/'));
  if (!inside(path.resolve(root), full)) throw Error('文件路径不能越出仓库目录：' + rel);
  return full;
}

async function readBuffer(file) {
  try {
    const info = await fs.stat(file);
    if (!info.isFile()) return null;
    return await fs.readFile(file);
  } catch (error) {
    if (error.code === 'ENOENT' || error.code === 'ENOTDIR') return null;
    throw error;
  }
}

async function realPath(target) {
  try {
    return await fs.realpath(target);
  } catch {
    return path.resolve(target);
  }
}

function normalizeTests(tests) {
  const row = tests && typeof tests === 'object' ? tests : {};
  const status = ['passed', 'failed', 'skipped'].includes(row.status) ? row.status
    : row.ok === true ? 'passed' : row.ok === false ? 'failed' : 'unknown';
  const number = value => Number.isFinite(value) ? value : 0;
  return {
    status,
    label: TEST_STATES[status],
    passed: number(row.passed),
    failed: number(row.failed),
    skipped: number(row.skipped),
    command: String(row.command || ''),
    summary: String(row.summary || ''),
  };
}

function repoView(repo) {
  return {
    key: repo.key,
    name: repo.name,
    owner: repo.owner,
    root: repo.root,
    gitDir: repo.gitDir,
    identity: repo.identity,
    branch: repo.branch,
    baseline: repo.baseline,
    addedAt: repo.addedAt,
    updated: repo.updated,
  };
}

function gitFailure(error) {
  const message = String(error?.stderr || error?.message || '').trim().split('\n').find(Boolean);
  return Error(message || 'git 命令失败。');
}

function git(args, {input} = {}) {
  return new Promise((resolve, reject) => {
    const child = execFile('git', args, {
      encoding: 'utf8',
      maxBuffer: 32 * 1024 * 1024,
      windowsHide: true,
    }, (error, stdout, stderr) => {
      if (error) {
        reject(gitFailure({stderr, message: error.message}));
        return;
      }
      resolve(stdout);
    });
    if (input !== undefined) child.stdin.end(input);
  });
}

// ---------------------------------------------------------------------------
// 联合工作区
// ---------------------------------------------------------------------------

class RepoWorkspaces {
  constructor({data = {}, root = null, git: run = git, platform = process.platform, time = now} = {}) {
    this.data = data;
    this.root = root ? path.resolve(root) : null;
    this.run = run;
    this.platform = platform;
    this.time = time;
    this.memory = new Map();
  }

  get workspaces() {
    return Array.isArray(this.data.repoWorkspaces) ? this.data.repoWorkspaces : [];
  }

  ensure() {
    if (!Array.isArray(this.data.repoWorkspaces)) this.data.repoWorkspaces = [];
    return this.data.repoWorkspaces;
  }

  get(id) {
    const workspace = this.workspaces.find(item => item.id === id);
    if (!workspace) throw Error('找不到联合工作区。');
    return workspace;
  }

  view(workspace) {
    return {
      id: workspace.id,
      name: workspace.name,
      created: workspace.created,
      updated: workspace.updated,
      repos: workspace.repos.map(repoView),
    };
  }

  list() {
    return this.workspaces.map(workspace => ({
      ...this.view(workspace),
      tasks: (workspace.tasks || []).map(task => this.taskView(workspace, task)),
    }));
  }

  open(id) {
    return resolveOpen(this.data, id);
  }

  create({name} = {}) {
    const title = String(name ?? '').trim();
    if (!title) throw Error('请填写联合工作区名称。');
    const stamp = this.time();
    const workspace = {id: uid(), name: title, created: stamp, updated: stamp, repos: [], tasks: []};
    this.ensure().push(workspace);
    return this.view(workspace);
  }

  rename(id, name) {
    const workspace = this.get(id);
    const title = String(name ?? '').trim();
    if (!title) throw Error('请填写联合工作区名称。');
    workspace.name = title;
    workspace.updated = this.time();
    return this.view(workspace);
  }

  async remove(id) {
    const list = this.ensure();
    const index = list.findIndex(item => item.id === id);
    if (index === -1) throw Error('找不到联合工作区。');
    for (const task of list[index].tasks || []) {
      if (this.root) await fs.rm(path.join(this.root, 'repo-undo', task.id), {recursive: true, force: true}).catch(() => {});
      else this.memory.clear();
    }
    list.splice(index, 1);
    return {ok: true};
  }

  // 读取一个本地文件夹对应的 git 仓库信息。根路径与 git 目录都取真实路径。
  async inspect(folder) {
    if (!folder || typeof folder !== 'string') throw Error('请选择要加入的仓库文件夹。');
    const cwd = await realPath(folder);
    let top;
    try {
      top = (await this.run(['-C', cwd, 'rev-parse', '--show-toplevel'])).trim();
    } catch (error) {
      throw Error('这不是一个本地 git 仓库：' + error.message);
    }
    if (!top) throw Error('这不是一个本地 git 仓库。');
    const root = await realPath(top);
    const gitDir = await realPath((await this.run(['-C', root, 'rev-parse', '--absolute-git-dir'])).trim());
    const branch = await this.branchOf(root);
    const baseline = await this.baselineOf(root);
    return {
      root,
      gitDir,
      identity: repoIdentity({root, gitDir, platform: this.platform}),
      name: path.basename(root) || root,
      branch,
      baseline,
    };
  }

  async branchOf(root) {
    const current = (await this.run(['-C', root, 'symbolic-ref', '--short', '-q', 'HEAD']).catch(() => '')).trim();
    if (current) return current;
    const sha = (await this.run(['-C', root, 'rev-parse', '--short', 'HEAD'])).trim();
    return 'detached@' + sha;
  }

  async baselineOf(root, commit) {
    const ref = commit || 'HEAD';
    let sha;
    try {
      sha = (await this.run(['-C', root, 'rev-parse', '--verify', ref + '^{commit}'])).trim();
    } catch (error) {
      throw Error('找不到基线提交 ' + ref + '。');
    }
    const subject = (await this.run(['-C', root, 'log', '-1', '--format=%s', sha]).catch(() => '')).trim();
    return {commit: sha, short: sha.slice(0, 7), subject};
  }

  async addRepo(id, {folder, owner = '', name} = {}) {
    const workspace = this.get(id);
    const info = await this.inspect(folder);
    const existing = workspace.repos.find(repo => repo.identity === info.identity);
    const stamp = this.time();
    if (existing) {
      Object.assign(existing, {
        branch: info.branch,
        baseline: info.baseline,
        updated: stamp,
        ...(owner ? {owner: String(owner).trim()} : {}),
        ...(name ? {name: String(name).trim()} : {}),
      });
      workspace.updated = stamp;
      return {repo: repoView(existing), added: false};
    }
    const repo = {
      key: uid().slice(0, 8),
      name: String(name || info.name).trim() || info.name,
      owner: String(owner || '').trim(),
      root: info.root,
      gitDir: info.gitDir,
      identity: info.identity,
      branch: info.branch,
      baseline: info.baseline,
      addedAt: stamp,
      updated: stamp,
    };
    workspace.repos.push(repo);
    workspace.updated = stamp;
    return {repo: repoView(repo), added: true};
  }

  findRepo(id, key) {
    const workspace = this.get(id);
    const repo = workspace.repos.find(item => item.key === key);
    if (!repo) throw Error('联合工作区里没有这个仓库。');
    return {workspace, repo};
  }

  setOwner(id, key, owner) {
    const {workspace, repo} = this.findRepo(id, key);
    repo.owner = String(owner ?? '').trim();
    repo.updated = workspace.updated = this.time();
    return repoView(repo);
  }

  // 按仓选分支和基线：分支必须存在；基线默认取该分支的最新提交，也可以指定历史提交。
  async selectBranch(id, key, {branch, baseline} = {}) {
    const {workspace, repo} = this.findRepo(id, key);
    let nextBranch = repo.branch;
    let ref = branch ? String(branch).trim() : '';
    if (ref) {
      try {
        await this.run(['-C', repo.root, 'rev-parse', '--verify', 'refs/heads/' + ref + '^{commit}']);
      } catch {
        throw Error('仓库 ' + repo.name + ' 里找不到分支 ' + ref + '。');
      }
      nextBranch = ref;
    }
    const target = baseline ? String(baseline).trim() : ref ? 'refs/heads/' + ref : 'HEAD';
    const next = await this.baselineOf(repo.root, target);
    repo.branch = nextBranch;
    repo.baseline = next;
    repo.updated = workspace.updated = this.time();
    return repoView(repo);
  }

  removeRepo(id, key) {
    const workspace = this.get(id);
    const index = workspace.repos.findIndex(item => item.key === key);
    if (index === -1) throw Error('联合工作区里没有这个仓库。');
    workspace.repos.splice(index, 1);
    workspace.updated = this.time();
    return {ok: true};
  }

  // -------------------------------------------------------------------------
  // 跨仓搜索：同名文件按仓库区分（结果带 repoKey、仓库名和完整相对路径）。
  // -------------------------------------------------------------------------

  async repoFiles(root) {
    const output = await this.run(['-C', root, 'ls-files', '-z', '--cached', '--others', '--exclude-standard']);
    return output.split('\0').filter(Boolean).sort();
  }

  async grepFile(root, rel, tokens, perFile) {
    const file = path.join(root, ...rel.split('/'));
    const info = await fs.stat(file).catch(() => null);
    if (!info || !info.isFile() || info.size > 512 * 1024) return [];
    const buffer = await fs.readFile(file).catch(() => null);
    if (!buffer || !isUtf8(buffer) || buffer.includes(0)) return [];
    const hits = [];
    const lines = buffer.toString('utf8').split('\n');
    for (let index = 0; index < lines.length && hits.length < perFile; index++) {
      const lower = lines[index].toLowerCase();
      if (tokens.every(token => lower.includes(token)))
        hits.push({line: index + 1, text: lines[index].trim().slice(0, 200)});
    }
    return hits;
  }

  async search(id, query, {content = true, limit = 200, perFile = 3} = {}) {
    const workspace = this.get(id);
    const text = String(query ?? '').trim();
    const tokens = text.toLowerCase().split(/\s+/).filter(Boolean);
    const result = {id: workspace.id, name: workspace.name, query: text, repos: [], matches: [], total: 0};
    if (!tokens.length) return result;
    for (const repo of workspace.repos) {
      const row = {
        key: repo.key,
        name: repo.name,
        owner: repo.owner,
        identity: repo.identity,
        root: repo.root,
        ok: true,
        error: '',
        matches: [],
      };
      try {
        const files = await this.repoFiles(repo.root);
        for (const rel of files) {
          if (row.matches.length >= limit) break;
          const base = {
            repoKey: repo.key,
            repoName: repo.name,
            identity: repo.identity,
            path: rel,
            label: repo.name + ' · ' + rel,
          };
          if (tokens.every(token => rel.toLowerCase().includes(token))) {
            row.matches.push({...base, kind: 'path'});
            continue;
          }
          if (!content) continue;
          const lines = await this.grepFile(repo.root, rel, tokens, perFile);
          if (lines.length) row.matches.push({...base, kind: 'content', lines});
        }
      } catch (error) {
        row.ok = false;
        row.error = error.message;
      }
      result.repos.push(row);
      result.matches.push(...row.matches.map(match => ({...match, repoOK: row.ok})));
    }
    result.total = result.matches.length;
    return result;
  }

  // -------------------------------------------------------------------------
  // 任务：逐仓记录测试、差异、写回与撤回
  // -------------------------------------------------------------------------

  findTask(taskId) {
    for (const workspace of this.workspaces) {
      const task = (workspace.tasks || []).find(item => item.id === taskId);
      if (task) return {workspace, task};
    }
    throw Error('找不到任务。');
  }

  async createTask(id, {prompt = ''} = {}) {
    const workspace = this.get(id);
    if (!workspace.repos.length) throw Error('联合工作区里还没有仓库。');
    const stamp = this.time();
    const task = {
      id: uid(),
      workspace: workspace.id,
      prompt: String(prompt || '').trim(),
      created: stamp,
      updated: stamp,
      repos: {},
    };
    for (const repo of workspace.repos) {
      let live = null;
      try {
        live = await this.inspect(repo.root);
      } catch {
        live = null;
      }
      if (live) Object.assign(repo, {root: live.root, gitDir: live.gitDir, identity: live.identity, updated: stamp});
      task.repos[repo.key] = {
        key: repo.key,
        name: repo.name,
        owner: repo.owner,
        root: repo.root,
        identity: repo.identity,
        branch: repo.branch,
        baseline: repo.baseline,
        delivery: {
          status: 'pending',
          error: '',
          tests: normalizeTests(null),
          changes: [],
          diff: emptyDiff(),
          at: 0,
        },
        writeback: {status: 'none', error: '', at: 0, paths: []},
        attempts: 0,
        updated: stamp,
      };
    }
    workspace.tasks = workspace.tasks || [];
    workspace.tasks.unshift(task);
    workspace.updated = stamp;
    return this.taskView(workspace, task);
  }

  // 记录某仓库的交付：要么失败（保留其余仓库），要么带上变更与测试结果。
  // 变更形如 [{path, content}] 或 [{path, delete: true}]，路径相对于仓库根目录。
  async deliver(taskId, repoKey, result = {}) {
    const {workspace, task} = this.findTask(taskId);
    const row = task.repos[repoKey];
    if (!row) throw Error('任务不包含该仓库。');
    const stamp = this.time();
    row.attempts += 1;
    row.updated = task.updated = workspace.updated = stamp;
    if (result.status === 'failed') {
      row.delivery = {
        status: 'failed',
        error: String(result.error || '该仓库执行失败。'),
        tests: normalizeTests(result.tests),
        changes: [],
        diff: emptyDiff(),
        at: stamp,
      };
      return this.taskView(workspace, task);
    }
    let changes, diff;
    try {
      changes = await this.prepare(row.root, result.changes || []);
      diff = summarize(changes);
    } catch (error) {
      row.delivery = {
        status: 'failed',
        error: error.message,
        tests: normalizeTests(result.tests),
        changes: [],
        diff: emptyDiff(),
        at: stamp,
      };
      return this.taskView(workspace, task);
    }
    row.delivery = {status: 'done', error: '', tests: normalizeTests(result.tests), changes, diff, at: stamp};
    if (row.writeback.status === 'failed') row.writeback = {status: 'none', error: '', at: 0, paths: []};
    return this.taskView(workspace, task);
  }

  async prepare(root, changes) {
    const rows = new Map();
    for (const change of changes) {
      const rel = relativePath(change?.path);
      const file = insidePath(root, rel);
      const before = await readBuffer(file);
      const after = change.delete ? null : Buffer.from(String(change.content ?? ''), 'utf8');
      const stat = patchStat(before, after, rel);
      rows.set(rel, {
        path: rel,
        delete: !!change.delete,
        content: after === null ? null : after.toString('utf8'),
        beforeHash: hashOf(before),
        beforeExists: before !== null,
        ...stat,
      });
    }
    return [...rows.values()];
  }

  // 写回一个仓库：只动这个仓库和它交付的路径；冲突时不动任何文件，记录失败。
  async applyRepo(taskId, repoKey) {
    const {workspace, task} = this.findTask(taskId);
    const row = task.repos[repoKey];
    if (!row) throw Error('任务不包含该仓库。');
    return this.writeback(workspace, task, row);
  }

  async writeback(workspace, task, row) {
    const stamp = this.time();
    if (row.delivery.status !== 'done') {
      row.writeback = {status: 'failed', error: '该仓库还没有可写回的交付。', at: stamp, paths: []};
      row.updated = task.updated = workspace.updated = stamp;
      return this.taskView(workspace, task);
    }
    const changes = row.delivery.changes;
    const staged = [];
    try {
      for (const change of changes) {
        const file = insidePath(row.root, change.path);
        const current = await readBuffer(file);
        if (hashOf(current) !== change.beforeHash)
          throw Error('仓库 ' + row.name + ' 里的 ' + change.path + ' 已有其他未提交改动，未写回。');
        const info = await fs.stat(file).catch(() => null);
        staged.push({file, change, current, mode: info?.mode ? info.mode & 0o777 : 0, wrote: false});
      }
      for (const item of staged) {
        if (item.change.delete) {
          await fs.rm(item.file, {force: true});
          item.wrote = true;
        } else {
          await fs.mkdir(path.dirname(item.file), {recursive: true});
          await fs.writeFile(item.file, item.change.content);
          item.wrote = true;
        }
      }
      await this.saveSnapshot(task.id, row.key, staged);
      row.writeback = {status: 'applied', error: '', at: stamp, paths: changes.map(change => change.path)};
    } catch (error) {
      // 只回退本仓库本次已经写下的路径，另一仓库和本仓库其它未提交改动保持原样。
      for (const item of staged) {
        if (!item.wrote) continue;
        await this.restoreFile(item.file, item.current);
      }
      row.writeback = {status: 'failed', error: error.message, at: stamp, paths: []};
    }
    row.updated = task.updated = workspace.updated = stamp;
    return this.taskView(workspace, task);
  }

  // 单仓撤回：只恢复这个仓库、这次写回碰过的文件。
  async undoRepo(taskId, repoKey) {
    const {workspace, task} = this.findTask(taskId);
    const row = task.repos[repoKey];
    if (!row) throw Error('任务不包含该仓库。');
    const stamp = this.time();
    if (row.writeback.status !== 'applied') throw Error('该仓库没有已写回的改动可以撤回。');
    const snapshot = await this.loadSnapshot(task.id, row.key);
    try {
      for (const change of row.delivery.changes) {
        const saved = snapshot?.files?.[change.path];
        if (!saved) throw Error('找不到 ' + change.path + ' 的撤回记录。');
        const file = insidePath(row.root, change.path);
        if (!saved.exists) {
          await fs.rm(file, {force: true});
          continue;
        }
        await fs.mkdir(path.dirname(file), {recursive: true});
        await fs.writeFile(file, Buffer.from(saved.content, 'base64'));
        if (saved.mode) await fs.chmod(file, saved.mode).catch(() => {});
      }
      row.writeback = {status: 'undone', error: '', at: stamp, paths: row.writeback.paths};
    } catch (error) {
      row.writeback = {...row.writeback, status: 'failed', error: '撤回失败：' + error.message, at: stamp};
    }
    row.updated = task.updated = workspace.updated = stamp;
    return this.taskView(workspace, task);
  }

  // 单仓重试：只针对失败的仓库。交付失败时重新执行该仓库的执行器；写回失败时重新写回。
  async retryRepo(taskId, repoKey, {runner, apply = false} = {}) {
    const {workspace, task} = this.findTask(taskId);
    const row = task.repos[repoKey];
    if (!row) throw Error('任务不包含该仓库。');
    const deliveryFailed = row.delivery.status === 'failed';
    const writebackFailed = row.writeback.status === 'failed';
    if (!deliveryFailed && !writebackFailed) throw Error('该仓库没有需要重试的失败。');
    if (deliveryFailed) {
      const stamp = this.time();
      if (typeof runner !== 'function') {
        // 没有执行器时只把这一个仓库放回待开始，交给多仓执行接入后重跑；其余仓库不动。
        row.delivery = {...row.delivery, status: 'pending', error: ''};
        row.updated = task.updated = workspace.updated = stamp;
        return this.taskView(workspace, task);
      }
      row.delivery = {...row.delivery, status: 'pending', error: ''};
      row.updated = task.updated = workspace.updated = stamp;
      const repo = workspace.repos.find(item => item.key === repoKey) || row;
      let result;
      try {
        result = await runner({repo: repoView(repo), task: this.taskView(workspace, task), attempt: row.attempts + 1});
      } catch (error) {
        result = {status: 'failed', error: error.message};
      }
      const view = await this.deliver(taskId, repoKey, result || {});
      if (apply && row.delivery.status === 'done') return this.writeback(workspace, task, row);
      return view;
    }
    return this.writeback(workspace, task, row);
  }

  async saveSnapshot(taskId, repoKey, staged) {
    const files = {};
    for (const item of staged) {
      files[item.change.path] = {
        exists: item.current !== null,
        mode: item.mode || 0,
        content: item.current === null ? '' : item.current.toString('base64'),
      };
    }
    const snapshot = {task: taskId, repo: repoKey, files, at: this.time()};
    if (!this.root) {
      this.memory.set(taskId + ':' + repoKey, snapshot);
      return;
    }
    const file = path.join(this.root, 'repo-undo', taskId, repoKey + '.json');
    await fs.mkdir(path.dirname(file), {recursive: true});
    await fs.writeFile(file, JSON.stringify(snapshot));
  }

  async loadSnapshot(taskId, repoKey) {
    if (!this.root) return this.memory.get(taskId + ':' + repoKey) || null;
    const file = path.join(this.root, 'repo-undo', taskId, repoKey + '.json');
    try {
      return JSON.parse(await fs.readFile(file, 'utf8'));
    } catch {
      return null;
    }
  }

  async restoreFile(file, buffer) {
    if (buffer === null) await fs.rm(file, {force: true});
    else await fs.writeFile(file, buffer);
  }

  task(taskId) {
    const {workspace, task} = this.findTask(taskId);
    return this.taskView(workspace, task);
  }

  repoSummary(row) {
    const delivery = row.delivery;
    const writeback = row.writeback;
    let status = 'pending';
    if (delivery.status === 'failed' || writeback.status === 'failed') status = 'failed';
    else if (writeback.status === 'applied') status = 'applied';
    else if (writeback.status === 'undone') status = 'undone';
    else if (delivery.status === 'done') status = 'delivered';
    return {
      key: row.key,
      name: row.name,
      owner: row.owner,
      identity: row.identity,
      branch: row.branch,
      baseline: row.baseline,
      status,
      statusLabel: REPO_STATES[status],
      failed: status === 'failed',
      tests: delivery.tests,
      diff: delivery.diff,
      writeback: {
        status: writeback.status,
        label: WRITEBACK_STATES[writeback.status],
        error: writeback.error,
        at: writeback.at,
        paths: writeback.paths,
      },
      undoAvailable: writeback.status === 'applied',
      retryAvailable: status === 'failed',
      error: delivery.status === 'failed' ? delivery.error : writeback.error || '',
      attempts: row.attempts,
      updated: row.updated,
    };
  }

  taskView(workspace, task) {
    const repos = Object.values(task.repos).map(row => this.repoSummary(row));
    const failed = repos.filter(repo => repo.failed).length;
    const pending = repos.filter(repo => repo.status === 'pending').length;
    let status = 'done';
    if (pending) status = 'running';
    else if (failed && failed === repos.length) status = 'failed';
    else if (failed) status = 'partial';
    const label = status === 'partial' ? LABELS.partial : status === 'done' ? '完成' : status === 'failed' ? '失败' : '进行中';
    return {
      id: task.id,
      workspace: workspace.id,
      workspaceName: workspace.name,
      prompt: task.prompt,
      created: task.created,
      updated: task.updated,
      status,
      statusLabel: label,
      repos,
      labels: {workspace: LABELS.workspace, partial: LABELS.partial, retry: LABELS.retry, undo: LABELS.undo, apply: LABELS.apply},
    };
  }

  async call(body = {}) {
    const method = String(body.method || 'list');
    switch (method) {
      case 'list': return this.list();
      case 'open': return this.open(body.id);
      case 'create': return this.create(body);
      case 'rename': return this.rename(body.id, body.name);
      case 'remove': return this.remove(body.id);
      case 'addRepo': return this.addRepo(body.id, body);
      case 'removeRepo': return this.removeRepo(body.id, body.key);
      case 'setOwner': return this.setOwner(body.id, body.key, body.owner);
      case 'selectBranch': return this.selectBranch(body.id, body.key, body);
      case 'search': return this.search(body.id, body.query, body);
      case 'createTask': return this.createTask(body.id, body);
      case 'deliver': return this.deliver(body.task, body.key, body.result);
      case 'apply': return this.applyRepo(body.task, body.key);
      case 'undo': return this.undoRepo(body.task, body.key);
      case 'retry': return this.retryRepo(body.task, body.key, body);
      case 'task': return this.task(body.task);
      default: throw Error('不支持的联合工作区操作：' + method);
    }
  }
}

function summarize(changes) {
  const files = changes.map(({path: rel, kind, additions, deletions, binary}) => ({
    path: rel,
    kind,
    additions,
    deletions,
    ...(binary ? {binary: true} : {}),
  }));
  return {
    files,
    additions: files.reduce((sum, file) => sum + file.additions, 0),
    deletions: files.reduce((sum, file) => sum + file.deletions, 0),
  };
}

module.exports = {
  RepoWorkspaces,
  normalizeRoot,
  normalizeGitDir,
  repoIdentity,
  resolveOpen,
  LABELS,
  REPO_STATES,
};
