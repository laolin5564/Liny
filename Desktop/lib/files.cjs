'use strict';
const fs = require('node:fs/promises');
const { isUtf8 } = require('node:buffer');
const path = require('node:path');
const { createHash } = require('node:crypto');
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const { compareLines } = require('./line-diff.cjs');
const { uid, idPattern } = require('./store.cjs');
const exec = promisify(execFile);
const posix = process.platform !== 'win32';

const generated = new Set(['dist', '.build', '.dist', 'build', 'target']);
const omit = new Set(['.git', '.hg', '.svn', 'node_modules',
  '.gradle', '.cache', '.next', '__pycache__', '.venv', 'venv', '.DS_Store', '.npmrc',
  '.netrc', '.pypirc', '.ssh', '.aws', '.gnupg', '.env', 'id_ed25519', 'id_rsa', 'Credentials.json']);
const skip = (name, isDirectory) => (isDirectory && generated.has(name)) || omit.has(name) ||
  /^\.env\.(?!example$|sample$)/.test(name) || /\.(pem|p12|key|jks|pfx)$/i.test(name);
const text = b => !b || (!b.includes(0) && isUtf8(b));
const str = b => b ? b.toString('utf8') : '';
const same = (a,b) => a === b || (a != null && b != null && a.equals(b));
const inside = (parent, child) => {
  const rel = path.relative(parent, child);
  return rel === '' || !(rel === '..' || rel.startsWith('..' + path.sep) || path.isAbsolute(rel));
};
function fileConflict(rel, message = '文件有冲突，保留当前项目。请检查 ') {
  return Object.assign(Error(message + rel), {conflictPath:rel});
}
async function stat(file, options) {
  try { return await fs.lstat(file,options); } catch (e) { if (e.code === 'ENOENT') return null; throw e; }
}
async function checked(root, relative, options) {
  const pieces = relative.split('/');
  if (pieces.some((p,i) => !p || p === '.' || p === '..' || skip(p,i < pieces.length-1) ||
    (process.platform === 'win32' && /[\\:]/.test(p)))) throw Error('项目文件路径已失效。');
  let file = root, info;
  for (const name of pieces) {
    file = path.join(file, name);
    if (!inside(root, file)) throw Error('项目文件路径已失效。');
    info = await stat(file,options);
    if (info?.isSymbolicLink()) throw Error('文件路径包含符号链接，请在项目中处理。');
  }
  return {file,info};
}
// A case-only rename on a folding volume resolves both spellings to one
// inode. Check directory spelling only for ambiguous paths.
async function isAlias({file,info}) {
  return info?.isFile() && !(await fs.readdir(path.dirname(file))).includes(path.basename(file));
}
async function readState({file,info}, exact = false) {
  if (!info || (exact && await isAlias({file,info}))) return {bytes:null};
  if (!info.isFile()) throw Error('目标位置已有同名目录或链接。');
  return {bytes:await fs.readFile(file), mode:posix ? info.mode & 0o777 : undefined};
}
async function matches(target, bytes, mode, exact) {
  // A creation must find the path entirely free, even under another spelling.
  const current = await readState(target,exact && bytes !== null);
  return current.mode === mode && same(current.bytes,bytes);
}

const fold = name => name.normalize('NFC').toLowerCase();
function missingNames(included, items) {
  const actual = new Set(items.map(item => item.name));
  const missing = new Map();
  for (const [key,children] of included) {
    const name = children ? key.slice(0,-1) : key;
    if (actual.has(name) || skip(name,!!children)) continue;
    const folded = fold(key);
    if (!missing.has(folded)) missing.set(folded,[]);
    missing.get(folded).push({name,children});
  }
  return missing;
}
function mergeListing(entries, other) {
  for (const [key,children] of other) {
    if (!entries.has(key)) entries.set(key,children);
    else if (children) mergeListing(entries.get(key),children);
  }
}
async function walk(root, visit, signal, included, dirs, relative = '') {
  const items = await fs.readdir(path.join(root, relative), {withFileTypes:true});
  let missing;
  for (const item of items) {
    signal?.throwIfAborted();
    if (skip(item.name,item.isDirectory()) || item.isSymbolicLink()) continue;
    const rel = relative ? relative + '/' + item.name : item.name;
    let children;
    if (included) {
      const key = item.isDirectory() ? item.name + '/' : item.name;
      children = included.get(key);
      if (children !== null) {
        // Git's index can retain the old spelling. A folded match alone must
        // never admit a distinct ignored file on a case-sensitive volume.
        missing ??= missingNames(included,items);
        const aliases = missing.size && missing.get(fold(key));
        if (aliases) {
          const disk = await stat(path.join(root,rel),{bigint:true});
          for (const alias of aliases) {
            const listed = await stat(path.join(root,relative,alias.name),{bigint:true});
            if (!listed || !disk || listed.dev !== disk.dev || listed.ino !== disk.ino) continue;
            // Untracked files may already use the directory's new spelling.
            if (children) mergeListing(children,alias.children);
            else children = alias.children;
          }
        }
      }
      if (children === undefined) continue;
    }
    if (item.isDirectory()) {
      if (await stat(path.join(root, rel, '.git'))) continue;
      dirs?.add(rel);
      await walk(root, visit, signal, children, dirs, rel);
    } else if (item.isFile()) visit(rel);
  }
}

// A case-only directory move must keep the original directory, including
// ignored files, new local files, symlinks and permissions. Never fold two
// independent directories together on a case-sensitive volume.
async function directoryAlias(root, from, to) {
  const a = await checked(root,from,{bigint:true}), b = await checked(root,to,{bigint:true});
  if (!a.info?.isDirectory() || !b.info?.isDirectory() ||
      a.info.dev !== b.info.dev || a.info.ino !== b.info.ino) return null;
  return {from,to,source:a.file,target:b.file,id:a.info.dev + '/' + a.info.ino};
}
async function directoryChanges(base, work, oldDirs, newDirs, paths, signal) {
  const missing = new Map(), aliases = new Map(), rows = [];
  for (const dir of oldDirs) if (!newDirs.has(dir)) missing.set(fold(dir),dir);
  if (!missing.size) return {paths,rows};
  for (const to of newDirs) {
    signal?.throwIfAborted();
    if (oldDirs.has(to)) continue;
    const from = missing.get(fold(to));
    if (!from || !await directoryAlias(base,from,to) || !await directoryAlias(work,from,to)) continue;
    aliases.set(from,to);
    // An unchanged child name follows the parent without a second rename.
    if (path.posix.basename(from) === path.posix.basename(to)) continue;
    // A trailing slash distinguishes a directory in the existing change
    // list. Include it in written only when this merge actually moved it.
    rows.push({path:to+'/',directoryFrom:from,kind:'modified',binary:false,plus:0,minus:0,
      original:fingerprint(Buffer.from(from)),result:fingerprint(Buffer.from(to))});
  }
  if (!aliases.size) return {paths,rows};
  // Compare each child once, using the new spelling on both sides. Both
  // snapshots have already proved the two directory paths are aliases.
  const mapped = new Map();
  for (const [rel,side] of paths) {
    const parent = side === 'base' && aliases.get(path.posix.dirname(rel));
    const key = parent ? parent + '/' + path.posix.basename(rel) : rel;
    mapped.set(key,mapped.has(key) ? 'both' : side);
  }
  return {paths:mapped,rows};
}
async function pendingDirectory(root, from, to, id) {
  const move = await directoryAlias(root,from,to);
  if (!move || (id && id !== move.id)) throw Error('目录已发生变化，请检查 ' + from);
  const names = await fs.readdir(path.dirname(move.source));
  const old = names.includes(path.basename(move.source)), next = names.includes(path.basename(move.target));
  if (old === next) throw Error('目录名称有冲突，请检查 ' + from);
  return old ? move : null;
}
async function renameDirectory(root, entry, written) {
  const {from,to,id} = entry.directory;
  const [a,b] = written ? [from,to] : [to,from];
  const move = await pendingDirectory(root,a,b,id);
  if (!move) {
    if (written) throw Error('合并时目录名称发生变化。' + from);
    return;
  }
  await fs.rename(move.source,move.target);
  written?.push(entry);
  if (await pendingDirectory(root,a,b,id)) throw Error('目录未能改名，请检查 ' + a);
}

// Keep I/O in flight without allocating a promise per path. After a failure,
// drain active copies before discard() is allowed to remove their directories.
async function forFiles(paths, signal, visit) {
  const next = paths[Symbol.iterator]();
  let failure, index = 0;
  async function worker() {
    try {
      while (!failure) {
        signal?.throwIfAborted();
        const item = next.next();
        if (item.done) break;
        await visit(item.value, index++);
      }
    } catch (error) { failure ??= {error}; }
  }
  await Promise.all(Array.from({length:8}, worker));
  if (failure) throw failure.error;
}

async function listing(root, signal) {
  try {
    const { stdout } = await exec('git', ['-C', root, 'ls-files','--cached','--others','--exclude-standard','-z'],
      {encoding:'utf8', maxBuffer:128*1024*1024, windowsHide:true, signal});
    // Index only ancestors of eligible files. An ignored tree can still have
    // a tracked file deep inside it. A 'dir/' entry holds a child map, a
    // file maps to null, and an absent entry is undefined.
    const included = new Map();
    for (let start = 0, end; (end = stdout.indexOf('\0',start)) >= 0; start = end+1) {
      const rel = stdout.slice(start,end);
      if (!rel || rel.endsWith('/')) continue;
      const parts = rel.split('/');
      let entries = included;
      for (let i = 0; i < parts.length-1; i++) {
        const key = parts[i] + '/';
        if (!entries.has(key)) entries.set(key,new Map());
        entries = entries.get(key);
      }
      entries.set(parts.at(-1),null);
    }
    return included;
  } catch (e) {
    if (e.code !== 'ENOENT' && e.code !== 128) throw e;
    return null;
  }
}
async function branch(root, required = false) {
  try {
    // --short also disambiguates tags, so adding a tag can change its result.
    const {stdout} = await exec('git', ['-C',root,'symbolic-ref','--quiet','HEAD'], {windowsHide:true});
    return stdout.trim().replace(/^refs\/heads\//,'');
  } catch (e) {
    if (e.code === 1) {
      const {stdout} = await exec('git', ['-C',root,'rev-parse','--verify','HEAD'], {windowsHide:true});
      return 'detached:' + stdout.trim();
    }
    if (required && e.code === 'ENOENT') throw Error('找不到 Git，无法核对项目分支。请先恢复 Git。');
    if (e.code === 128 || e.code === 'ENOENT') return '';
    throw e;
  }
}
async function copy(source, dest, directories) {
  const parent = path.dirname(dest);
  if (!directories.has(parent)) directories.set(parent,fs.mkdir(parent,{recursive:true}));
  await directories.get(parent);
  await fs.copyFile(source, dest, fs.constants.COPYFILE_FICLONE);
}
function fingerprint(buffer) {
  return createHash('sha256').update(buffer).digest('hex');
}
async function writeFile(file, value, mode, beforeReplace) {
  if (value == null) { await fs.rm(file, {force:true}); return; }
  const created = await fs.mkdir(path.dirname(file), {recursive:true});
  const tmp = path.join(path.dirname(file), '.liny-' + uid());
  try {
    await fs.writeFile(tmp, value, {flag:'wx',mode:mode ?? 0o644});
    if (mode != null && posix) await fs.chmod(tmp, mode & 0o777);
    // Preparing a large temporary file leaves time for another editor to save.
    // Recheck the actual destination after preparation, just before replacing it.
    if (beforeReplace) await beforeReplace();
    await fs.rename(tmp, file);
  } finally { await fs.rm(tmp, {force:true}); }
  return created;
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

  async editorPaths(folder) {
    const paths=[];
    await walk(folder, rel=>paths.push(rel), null, await listing(folder));
    return paths.sort();
  }
  async editorDocument(folder, rel, update) {
    const target=await checked(folder,rel);
    const {bytes,mode}=await readState(target);
    if (!bytes) throw Error('文件已移走或删除：'+rel);
    if (!text(bytes)) throw Error('此文件不是 UTF-8 文本。');
    const current={version:fingerprint(bytes),text:str(bytes)};
    if (!update) return current;
    if (current.version!==update.version) return {...current,conflict:true};
    const value=Buffer.from(update.text,'utf8');
    await writeFile(target.file,value,mode,async()=>{
      if (!await matches(await checked(folder,rel),bytes,mode))
        throw Error('写入期间文件再次变化，请重新比较。');
    });
    return {text:update.text,version:fingerprint(value)};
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
    const paths = [], directories = new Map();
    await walk(folder, rel => paths.push(rel), signal, included);
    await forFiles(paths, signal, async rel => {
      const saved = path.join(base, rel);
      await copy((await checked(folder,rel)).file, saved, directories);
      signal?.throwIfAborted();
      await copy(saved, path.join(work, rel), directories);
    });
    return work;
  }

  async collect(turn, signal) {
    const work = this.work(turn.sid), stage = this.job(turn.id), base = path.join(stage,'base');
    const paths = new Map(), changes = [], large = [], directories = new Map();
    const oldDirs = new Set(), newDirs = new Set();
    await walk(base, rel => paths.set(rel,'base'), signal, null, oldDirs);
    await walk(work, rel => paths.set(rel,paths.has(rel) ? 'both' : 'work'), signal, null, newDirs);
    const mapped = await directoryChanges(base,work,oldDirs,newDirs,paths,signal);
    async function compare(item, index, deferLarge = true) {
      signal?.throwIfAborted();
      const [rel,side] = item, oldPath = path.join(base,rel);
      const old = {file:oldPath,info:await stat(oldPath)}, next = await checked(work,rel);
      // One large pair at a time, even if a project contains many media files.
      if (deferLarge && (old.info?.size || 0) + (next.info?.size || 0) > 2*1024*1024) {
        large.push({item,index});
        return;
      }
      const {bytes:before,mode:oldMode} = await readState(old,side === 'work');
      const {bytes:after,mode:newMode} = await readState(next,side === 'base');
      signal?.throwIfAborted();
      const unchanged = same(before,after);
      if (unchanged && oldMode === newMode) {
        if (before) await fs.unlink(oldPath);
        return;
      }
      const binary = !text(before) || !text(after);
      const {plus,minus} = unchanged || binary ? {plus:0,minus:0}
        : await compareLines(str(before),str(after),null,signal);
      signal?.throwIfAborted();
      if (after) await copy(next.file, path.join(stage,'result',rel), directories);
      changes[index] = {path:rel, plus, minus, binary, kind:!before?'added':!after?'deleted':'modified',
        original:before && fingerprint(before), result:after && fingerprint(after)};
      if ((!before && old.info) || (!after && next.info)) changes[index].caseAlias = true;
    }
    await forFiles(mapped.paths, signal, compare);
    for (const {item,index} of large) await compare(item, index, false);
    signal?.throwIfAborted();
    const files = changes.filter(Boolean);
    return mapped.rows.length ? mapped.rows.concat(files) : files;
  }

  async pair(turn, rel, undo = false, index) {
    const row = index === undefined ? turn.files.find(file => file.path === rel) : turn.files[index];
    if (!row || row.path !== rel) throw Error('找不到此项变更。');
    if (row.directoryFrom != null) {
      const from = row.directoryFrom, to = rel.slice(0,-1);
      if (typeof from !== 'string' || !rel.endsWith('/') || fold(from) !== fold(to) ||
          skip(path.posix.basename(from),true) || skip(path.posix.basename(to),true) ||
          fingerprint(Buffer.from(from)) !== row.original || fingerprint(Buffer.from(to)) !== row.result)
        throw Error('保存的目录变更不完整，请检查本机记录。');
      return [Buffer.from(from),Buffer.from(to),undefined,undefined];
    }
    const stage = this.job(turn.id);
    const applied = undo && row.applied;
    const expected = applied || row, prefix = applied ? 'undo/' : '';
    // Read both halves concurrently and drain both before releasing a failed
    // merge, so the next apply can safely replace an earlier undo snapshot.
    const [before,after] = await Promise.allSettled(['base/','result/'].map(async side =>
      readState(await checked(stage,prefix+side+rel),row.caseAlias)));
    if (before.status === 'rejected') throw before.reason;
    if (after.status === 'rejected') throw after.reason;
    const {bytes:a,mode:oldMode} = before.value, {bytes:b,mode:newMode} = after.value;
    if ((a && fingerprint(a)) !== expected.original || (b && fingerprint(b)) !== expected.result)
      throw Error('保存的补丁不完整，请检查本机记录。');
    return [a,b,oldMode,newMode];
  }
  async diff(turn, rel, signal) {
    signal?.throwIfAborted();
    const [a,b,oldMode,newMode] = await this.pair(turn,rel);
    signal?.throwIfAborted();
    if (rel.endsWith('/')) return '目录改名 ' + str(a) + '/ → ' + str(b) + '/\n';
    const octal = mode => mode.toString(8).padStart(4,'0');
    const permissions = a && b && oldMode !== newMode ? '文件权限 ' + octal(oldMode) + ' → ' + octal(newMode) + '\n' : '';
    if (permissions && same(a,b)) return permissions;
    if (!text(a) || !text(b)) return permissions + '二进制文件有变化。';
    const labels = [a ? 'a/' + rel : '/dev/null', b ? 'b/' + rel : '/dev/null'];
    return permissions + await compareLines(str(a),str(b),labels,signal);
  }

  async merge(turn, folder, undo = false, commit) {
    if (await this.project(folder) !== folder || (turn.branch && await branch(folder,true) !== turn.branch))
      throw Error('项目位置或 Git 分支已改变，请切回原来的项目与分支。');
    const plan = [], afterDeletes = [], matched = [], stage = this.job(turn.id);
    const requireState = async (entry, bytes, mode, final = false) => {
      const target = await checked(folder,entry.rel);
      const actual = await readState(target, entry.row.caseAlias && (bytes !== null || final));
      if (actual.mode !== mode || !same(actual.bytes, bytes))
        throw fileConflict(entry.rel,'合并时文件发生变化。');
    };
    const undoPaths = undo ? new Set(turn.written) : null;
    for (const [index,row] of turn.files.entries()) {
      if (undo && !undoPaths.has(row.path)) continue;
      const [a,b,oldMode,newMode] = await this.pair(turn,row.path,undo,index);
      if (row.directoryFrom != null) {
        const directory = await pendingDirectory(folder,str(undo ? b : a),str(undo ? a : b));
        if (directory) plan.push({row,rel:row.path,directory});
        continue;
      }
      const target = await checked(folder,row.path), file = target.file;
      const {bytes:current,mode:priorMode} = await readState(target,row.caseAlias);
      const [base,desired,baseMode,desiredMode] = undo ? [b,a,newMode,oldMode] : [a,b,oldMode,newMode];
      const editing = current != null && base != null && desired != null;
      const alreadyMatches = same(current,desired);
      if (alreadyMatches && !editing) {
        matched.push({rel:row.path,hash:current && fingerprint(current),mode:priorMode});
        continue;
      }
      // Treat each permission bit independently, preserving local chmod changes
      // outside the patch. Windows has no POSIX modes to merge.
      let mode = desiredMode, next = desired;
      if (editing && posix) {
        const mask = baseMode ^ desiredMode;
        mode = (priorMode & ~mask) | (desiredMode & mask);
      }
      const localEdits = !same(current,base);
      const preserveContent = editing && localEdits && same(base,desired);
      if (preserveContent) next = current;
      else if (localEdits && !alreadyMatches) {
        if (editing && text(current) && !row.binary) {
          const tmp = await fs.mkdtemp(path.join(stage,'merge-'));
          try {
            await Promise.all([current,base,desired].map((value,i)=>fs.writeFile(path.join(tmp,String(i)),value)));
            const res = await exec('git',['merge-file','-p','0','1','2'],{
              cwd:tmp, encoding:'buffer', maxBuffer:Math.max(current.length+desired.length+8192,1048576), windowsHide:true});
            next = res.stdout;
          } catch (e) {
            if (e.code === 'ENOENT') throw Error('找不到 Git，无法合并同一文件的两处修改。请先恢复 Git。');
            throw fileConflict(row.path);
          }
          finally { await fs.rm(tmp,{recursive:true,force:true}); }
        } else throw fileConflict(row.path);
      }
      const modeOnly = same(current,next);
      if (modeOnly && priorMode === mode) {
        matched.push({rel:row.path,hash:fingerprint(current),mode:priorMode});
        continue;
      }
      // A mode-only patch doesn't need two more copies of unrelated local content.
      const diverged = (localEdits && !preserveContent) || (priorMode !== baseMode && baseMode !== desiredMode);
      // Undo encounters the old name first. Free its alias before recreating
      // it, so the ordinary write precondition and reverse rollback still hold.
      const queue = undo && !current && target.info ? afterDeletes : plan;
      const alias = posix && row.caseAlias && target.info
        ? target.info.dev + '/' + target.info.ino + '/' + fold(row.path) : undefined;
      queue.push({row,rel:row.path,file,current,next,priorMode,mode,diverged,modeOnly,alias,baseMode});
    }
    for (const entry of afterDeletes) plan.push(entry);
    // On a case-folding volume both names currently identify the same file.
    // Apply only the permission bits the logical rename actually changes.
    if (posix) {
      const removed = new Map();
      for (const entry of plan) {
        if (!entry.alias) continue;
        if (!entry.next) { removed.set(entry.alias,entry); continue; }
        const source = removed.get(entry.alias);
        if (!source || entry.current) continue;
        const mask = source.baseMode ^ entry.mode;
        entry.mode = (source.priorMode & ~mask) | (entry.mode & mask);
        // Store both real halves together. An alias's null side would
        // otherwise remove the other half of the same undo pair.
        if (source.diverged) {
          entry.diverged = true;
          source.rename = entry.rename = true;
        }
      }
    }
    const written = [], snapshots = [];
    // A repeated three-way apply can replace a previous undo pair. Keep that
    // pair intact until the library has committed the new fingerprints.
    async function saveSnapshot(rel, value, mode) {
      const {file,info} = await checked(stage,'undo/'+rel);
      if (info && !info.isFile()) throw Error('目标位置已有同名目录或链接。');
      const backup = info && path.join(stage,'.liny-'+uid());
      if (backup) await fs.rename(file,backup);
      snapshots.push({file,backup});
      await writeFile(file,value,mode);
    }
    let paths;
    try {
      if (!undo) for (const entry of plan) {
        if (!entry.diverged) continue;
        if (!entry.rename || entry.current) await saveSnapshot('base/'+entry.rel,entry.current,entry.priorMode);
        if (!entry.rename || entry.next) await saveSnapshot('result/'+entry.rel,entry.next,entry.mode);
        entry.applied = {original:entry.current && fingerprint(entry.current), result:entry.next && fingerprint(entry.next)};
      }
      // Planning and saving undo data can take long enough for a checkout.
      if (plan.length && turn.branch && await branch(folder,true) !== turn.branch)
        throw Error('合并时 Git 分支已改变，请切回原来的分支。');
      for (const entry of plan) {
        if (entry.directory) {
          await renameDirectory(folder,entry,written);
          continue;
        }
        const verify = () => requireState(entry,entry.current,entry.priorMode);
        await verify();
        if (Object.hasOwn(entry.row,'applied')) entry.previous = entry.row.applied;
        if (entry.modeOnly) await fs.chmod(entry.file,entry.mode);
        else entry.created = await writeFile(entry.file,entry.next,entry.mode,verify);
        written.push(entry);
      }
      // Check the entire batch before committing a successful phone result.
      // A path skipped as already matching can change while a peer is written.
      for (const entry of written) if (!entry.directory) await requireState(entry,entry.next,entry.mode,true);
      for (const entry of matched) {
        const {bytes,mode} = await readState(await checked(folder,entry.rel));
        if (mode !== entry.mode || (bytes && fingerprint(bytes)) !== entry.hash)
          throw fileConflict(entry.rel,'合并时文件发生变化。');
      }
      paths = written.map(entry => entry.rel);
      if (!undo) for (const {row,applied} of written) {
        if (applied) row.applied = applied;
        else delete row.applied;
      }
      // Synchronous, including an already matching project. No other save
      // should observe tentative row metadata while rollback awaits I/O.
      commit?.(paths);
    } catch(e) {
      if (!undo) for (const entry of written) {
        if (Object.hasOwn(entry,'previous')) entry.row.applied = entry.previous;
        else delete entry.row.applied;
      }
      // One unavailable project path must not prevent restoring the other
      // files or leave the prior undo pair stranded under temporary names.
      const failures = [];
      for (const item of written.reverse()) {
        try {
          if (item.directory) {
            await renameDirectory(folder,item);
            continue;
          }
          const target = await checked(folder,item.rel);
          if (!await matches(target,item.next,item.mode,item.row.caseAlias)) continue;
          if (item.modeOnly) await fs.chmod(item.file,item.priorMode);
          else await writeFile(item.file,item.current,item.priorMode,
            () => requireState(item,item.next,item.mode));
          for (let dir = path.dirname(item.file); item.created && inside(item.created,dir); dir = path.dirname(dir)) {
            try { await fs.rmdir(dir); } catch { break; }
          }
        } catch (error) { failures.push(error); }
      }
      for (const {file,backup} of snapshots.reverse()) {
        try {
          if (backup) await fs.rename(backup,file);
          else await fs.rm(file,{force:true});
        } catch (error) { failures.push(error); }
      }
      if (failures.length) throw new AggregateError(failures,(undo?'撤回':'合并')+'失败，部分文件未能恢复，请检查项目和本机记录。',{cause:e});
      throw e;
    }
    for (const {backup} of snapshots) if (backup) await fs.rm(backup,{force:true}).catch(()=>{});
    return paths;
  }

  async discard(turn, keepChanges = false) {
    await fs.rm(this.work(turn.sid), {recursive:true,force:true});
    if (!keepChanges) await fs.rm(this.job(turn.id), {recursive:true,force:true});
  }
}
module.exports = {Copies, inside};
