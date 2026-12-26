'use strict';
const fs = require('node:fs/promises');
const path = require('node:path');
const { createHash } = require('node:crypto');
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const { createTwoFilesPatch, diffLines } = require('diff');
const { uid, idPattern } = require('./store.cjs');
const exec = promisify(execFile);

const omit = new Set(['.git', '.hg', '.svn', 'node_modules', 'dist', '.build', '.dist', 'build',
  '.gradle', '.cache', '.next', '__pycache__', '.venv', 'venv', 'target', '.DS_Store', '.npmrc',
  '.netrc', '.pypirc', '.ssh', '.aws', '.gnupg', '.env', 'id_ed25519', 'id_rsa', 'Credentials.json']);
const skip = name => omit.has(name) || /^\.env\.(?!example$|sample$)/.test(name) || /\.(pem|p12|key|jks|pfx)$/i.test(name);
const text = b => !b || (!b.includes(0) && Buffer.from(b.toString('utf8')).equals(b));
const str = b => b ? b.toString('utf8') : '';
const same = (a,b) => a === b || (a != null && b != null && a.equals(b));
const inside = (parent, child) => {
  const rel = path.relative(parent, child);
  return rel === '' || !(rel === '..' || rel.startsWith('..' + path.sep) || path.isAbsolute(rel));
};
async function stat(file) {
  try { return await fs.lstat(file); } catch (e) { if (e.code === 'ENOENT') return null; throw e; }
}
async function checked(root, relative) {
  const pieces = relative.split('/');
  if (pieces.some(p => !p || p === '.' || p === '..' || skip(p) ||
    (process.platform === 'win32' && /[\\:]/.test(p)))) throw Error('项目文件路径已失效。');
  let file = root;
  for (const name of pieces) {
    file = path.join(file, name);
    if (!inside(root, file) || (await stat(file))?.isSymbolicLink()) throw Error('文件路径包含符号链接，请在项目中处理。');
  }
  return file;
}
async function data(file) {
  const info = await stat(file);
  if (!info) return null;
  if (!info.isFile()) throw Error('目标位置已有同名目录或链接。');
  return fs.readFile(file);
}

async function walk(root, visit, signal, relative = '') {
  for (const item of await fs.readdir(path.join(root, relative), {withFileTypes:true})) {
    signal?.throwIfAborted();
    if (skip(item.name) || item.isSymbolicLink()) continue;
    const rel = relative ? relative + '/' + item.name : item.name;
    if (item.isDirectory()) {
      if (await stat(path.join(root, rel, '.git'))) continue;
      await walk(root, visit, signal, rel);
    } else if (item.isFile()) await visit(rel);
  }
}

async function listing(root, signal) {
  try {
    const { stdout } = await exec('git', ['-C', root, 'ls-files','--cached','--others','--exclude-standard','-z'],
      {encoding:'utf8', maxBuffer:128*1024*1024, windowsHide:true, signal});
    return new Set(stdout.split('\0').filter(Boolean));
  } catch (e) {
    if (e.code !== 'ENOENT' && e.code !== 128) throw e;
    return null;
  }
}
async function branch(root) {
  try {
    const {stdout} = await exec('git', ['-C',root,'symbolic-ref','--short','HEAD'], {windowsHide:true});
    return stdout.trim();
  } catch { return ''; }
}
async function copy(source, dest) {
  await fs.mkdir(path.dirname(dest), {recursive:true});
  await fs.copyFile(source, dest, fs.constants.COPYFILE_FICLONE);
}
function fingerprint(buffer) {
  return createHash('sha256').update(buffer).digest('hex');
}
async function writeFile(file, value, mode) {
  if (value == null) { await fs.rm(file, {force:true}); return; }
  await fs.mkdir(path.dirname(file), {recursive:true});
  const tmp = path.join(path.dirname(file), '.liny-' + uid());
  try {
    await fs.writeFile(tmp, value, {flag:'wx',mode:mode ?? 0o644});
    if (mode && process.platform !== 'win32') await fs.chmod(tmp, mode & 0o777);
    await fs.rename(tmp, file);
  } finally { await fs.rm(tmp, {force:true}); }
}

class Copies {
  constructor(root) { this.root = path.resolve(root); }
  job(id) {
    if (!idPattern.test(id)) throw Error('任务编号无效。');
    return path.join(this.root, 'jobs', id);
  }
  work(id) {
    if (!idPattern.test(id)) throw Error('会话编号无效。');
    return path.join(this.root, 'workspaces', id);
  }

  async project(folder) {
    const real = await fs.realpath(folder);
    const library = await fs.realpath(this.root);
    if (!(await fs.stat(real)).isDirectory() || inside(real,library) || inside(library,real))
      throw Error('请选择一个独立于 Liny 资料库的项目文件夹。');
    return real;
  }

  // The session path is stable for native CLI resume, but its files start from the latest project.
  async start(turn, folder, signal) {
    const work = this.work(turn.sid), stage = this.job(turn.id);
    await fs.rm(work, {recursive:true,force:true});
    await fs.mkdir(work, {recursive:true});
    if (!folder) return work;
    if (await this.project(folder) !== folder) throw Error('项目位置发生变化，请重新打开文件夹。');
    turn.branch = await branch(folder);
    const included = await listing(folder, signal);
    const base = path.join(stage, 'base');
    await fs.mkdir(base, {recursive:true});
    await walk(folder, async rel => {
      if (included && !included.has(rel)) return;
      const saved = path.join(base, rel);
      await copy(path.join(folder, rel), saved);
      await copy(saved, path.join(work, rel));
    }, signal);
    return work;
  }

  async collect(turn, signal) {
    const work = this.work(turn.sid), stage = this.job(turn.id), base = path.join(stage,'base');
    const paths = new Set(), changes = [];
    await walk(base, rel => paths.add(rel), signal);
    await walk(work, rel => paths.add(rel), signal);
    for (const rel of paths) {
      signal?.throwIfAborted();
      const oldPath = path.join(base,rel), nextPath = await checked(work,rel);
      const before = await data(oldPath), after = await data(nextPath);
      if (same(before,after)) {
        if (before) await fs.unlink(oldPath);
        continue;
      }
      const binary = !text(before) || !text(after);
      let plus = 0, minus = 0;
      if (!binary) for (const item of diffLines(str(before), str(after))) {
        if (item.added) plus += item.count;
        if (item.removed) minus += item.count;
      }
      if (after) await copy(nextPath, path.join(stage,'result',rel));
      changes.push({path:rel, plus, minus, binary, kind:!before?'added':!after?'deleted':'modified',
        original:before && fingerprint(before), result:after && fingerprint(after)});
    }
    return changes;
  }

  async pair(turn, rel) {
    const row = turn.files.find(file => file.path === rel);
    if (!row) throw Error('找不到此项变更。');
    const stage = this.job(turn.id);
    const a = await data(await checked(path.join(stage,'base'),rel));
    const b = await data(await checked(path.join(stage,'result'),rel));
    if ((a && fingerprint(a)) !== row.original || (b && fingerprint(b)) !== row.result)
      throw Error('保存的补丁不完整，请检查本机记录。');
    return [a,b];
  }
  async diff(turn, rel) {
    const [a,b] = await this.pair(turn,rel);
    if (!text(a) || !text(b)) return '二进制文件有变化。';
    return createTwoFilesPatch(a ? 'a/' + rel : '/dev/null', b ? 'b/' + rel : '/dev/null',str(a),str(b),'','',{context:4});
  }

  async merge(turn, folder, undo = false) {
    if (await this.project(folder) !== folder || (turn.branch && await branch(folder) !== turn.branch))
      throw Error('项目位置或 Git 分支已改变，请切回原来的项目与分支。');
    const plan = [];
    for (const row of turn.files) {
      if (undo && !turn.written?.includes(row.path)) continue;
      const [a,b] = await this.pair(turn,row.path);
      const file = await checked(folder,row.path);
      const current = await data(file);
      const [base,desired] = undo ? [b,a] : [a,b];
      if (same(current,desired)) continue;
      let next = desired;
      if (!same(current,base)) {
        if (current && base && desired && text(current) && !row.binary) {
          const tmp = await fs.mkdtemp(path.join(this.job(turn.id),'merge-'));
          try {
            await Promise.all([current,base,desired].map((value,i)=>fs.writeFile(path.join(tmp,String(i)),value)));
            const res = await exec('git',['merge-file','-p','0','1','2'],{
              cwd:tmp, encoding:'buffer', maxBuffer:Math.max(current.length+desired.length+8192,1048576), windowsHide:true});
            next = res.stdout;
          } catch { throw Error('文件有冲突，保留当前项目。请检查 ' + row.path); }
          finally { await fs.rm(tmp,{recursive:true,force:true}); }
        } else throw Error('文件有冲突，保留当前项目。请检查 ' + row.path);
      }
      const priorMode = (await stat(file))?.mode;
      const mode = (await stat(path.join(this.job(turn.id),undo?'base':'result',row.path)))?.mode ?? priorMode;
      plan.push({rel:row.path,file,current,next,priorMode,mode});
    }
    const written = [];
    try {
      for (const entry of plan) {
        await checked(folder,entry.rel);
        if (!same(await data(entry.file), entry.current)) throw Error('合并时文件发生变化。' + entry.rel);
        await writeFile(entry.file,entry.next,entry.mode);
        written.push(entry);
      }
    } catch(e) {
      for (const item of written.reverse()) {
        if (same(await data(item.file),item.next)) await writeFile(item.file,item.current,item.priorMode);
      }
      throw e;
    }
    return written.map(entry => entry.rel);
  }

  async discard(turn, keepChanges = false) {
    await fs.rm(this.work(turn.sid), {recursive:true,force:true});
    if (!keepChanges) await fs.rm(this.job(turn.id), {recursive:true,force:true});
  }
}
module.exports = {Copies, inside};
