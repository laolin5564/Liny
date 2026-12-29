'use strict';
const fs = require('node:fs');
const path = require('node:path');
const { randomBytes } = require('node:crypto');
const { MAX_STRING_LENGTH } = require('node:buffer').constants;

const uid = () => randomBytes(16).toString('hex');
const now = () => Date.now() / 1000;
const idPattern = /^[0-9a-f]{32}$/;

function writeJSON(file, chunks) {
  fs.mkdirSync(path.dirname(file), {recursive: true, mode: 0o700});
  const temp = file + '.' + uid() + '.tmp';
  const fd = fs.openSync(temp, 'wx', 0o600);
  try {
    try {
      for (const chunk of chunks) fs.writeFileSync(fd, chunk);
      fs.fsyncSync(fd);
    } finally { fs.closeSync(fd); }
    fs.renameSync(temp, file);
  } catch (error) {
    fs.rmSync(temp, {force: true});
    throw error;
  }
}

function write(file, value) { writeJSON(file, [JSON.stringify(value)]); }

// Reuse cached blocks directly. Coalesce small fragments so a checkpoint
// neither joins the whole library into a new string nor writes each comma.
function* encode(parts) {
  let pending = '', length = 0;
  for (const part of parts) {
    const text = typeof part === 'string' ? part :
      part.json ??= JSON.stringify(part.group).slice(1,-1);
    length += text.length;
    // readText + JSON.parse still require one JS string on reopen.
    if (length > MAX_STRING_LENGTH) throw new RangeError('资料库超过本机可读取的长度，原文件已保留。');
    pending += text;
    if (pending.length >= 256 * 1024) {
      yield pending;
      pending = '';
    }
  }
  if (pending) yield pending;
}

// Keep the v1 file intact. Split only sessions and turns, preserving field order
// and JSON.stringify's handling of undefined optional fields and escaped text.
function snapshot(data, previous) {
  const parts = [], blocks = new Map();
  function record(row, array, visit) {
    let text = '{', comma = '';
    for (const name of Object.keys(row)) {
      const value = row[name];
      if (name === array && Array.isArray(value)) {
        parts.push(text + comma + JSON.stringify(name) + ':[');
        visit(value);
        text = ']';
      } else {
        const json = JSON.stringify(value);
        if (json === undefined) continue;
        text += comma + JSON.stringify(name) + ':' + json;
      }
      comma = ',';
    }
    parts.push(text + '}');
  }

  function history(turns) {
    // Compare immutable strings directly. Snapshot all other fields, including
    // nested changes to tool steps, files, usage and undo state on older turns.
    const size = 32;
    for (let i = 0; i < turns.length; i += size) {
      if (i) parts.push(',');
      const group = turns.slice(i, i + size), text = [];
      const meta = JSON.stringify(group.map(turn => {
        if (typeof turn?.prompt !== 'string' || typeof turn.answer !== 'string') {
          text.push(null, null);
          return turn;
        }
        const {prompt, answer, ...fields} = turn;
        text.push(prompt, answer);
        return fields;
      }));
      const old = previous?.blocks.get(group[0]);
      const same = old && old.meta === meta && text.length === old.text.length &&
        text.every((value,j) => value === old.text[j]) && group.every((turn,j) => turn === old.group[j]);
      const block = same ? old : {group, text, meta};
      parts.push(block);
      blocks.set(group[0], block);
    }
  }
  record(data, 'sessions', sessions => sessions.forEach((session, i) => {
    if (i) parts.push(',');
    record(session, 'turns', history);
  }));
  return {parts, blocks};
}

// Some Node builds check UTF-8 byte length before decoding even when the
// resulting Chinese text fits in a JS string. Preserve multi-byte boundaries.
function readText(file) {
  try { return fs.readFileSync(file,'utf8'); }
  catch (error) { if (error.code !== 'ERR_STRING_TOO_LONG') throw error; }
  const decoder = new (require('node:string_decoder').StringDecoder)('utf8');
  const buffer = Buffer.allocUnsafe(1024 * 1024), chunks = [];
  const fd = fs.openSync(file,'r');
  try {
    let length;
    while ((length = fs.readSync(fd,buffer,0,buffer.length,null)) > 0)
      chunks.push(decoder.write(buffer.subarray(0,length)));
    chunks.push(decoder.end());
    return chunks.join('');
  } finally { fs.closeSync(fd); }
}

function stamp(file) {
  const s = fs.statSync(file,{throwIfNoEntry:false, bigint:true});
  return s && [s.dev,s.ino,s.size,s.mtimeNs,s.ctimeNs].join('/');
}

function read(file, defaults) {
  try {
    return JSON.parse(readText(file));
  } catch (e) {
    if (e.code === 'ENOENT') return defaults;
    throw new Error('本机记录无法读取，原文件已保留。请检查 ' + path.basename(file));
  }
}

function fillMissing(row, defaults) {
  for (const key of Object.keys(defaults)) if (!Object.hasOwn(row, key)) row[key] = defaults[key];
}

// Keep credentials separate from library snapshots, job options, diagnostics and phone replies.
class Store {
  constructor(root, safeStorage) {
    this.root = path.resolve(root);
    this.library = path.join(root, 'Library.json');
    this.vault = path.join(root, 'Credentials.json');
    this.safe = safeStorage;
    this.protected = false;
    fs.mkdirSync(root, {recursive: true, mode: 0o700});
    const initial = {
      version: 1, disabled: [], sources: [], projects: [], sessions: [], selected: '',
      receipts: {}, theme: 'system', updateChecks: true, devices: [], phone: {enabled: false, mode: 'direct', address: ''},
      defaults: {provider: '', model: '', mode: 'agent', auto: true},
      // Extra Codex accounts. Removed rows keep only the name for old turns.
      accounts: [], codexDefault: 'codex'
    };
    this.data = read(this.library, initial);
    this.secrets = read(this.vault, {});
    if (this.data.version !== 1 || !Array.isArray(this.data.sessions)) throw new Error('资料库版本不兼容。');
    // Older v1 files inherit missing settings in memory until the next real edit.
    if (this.data !== initial) {
      fillMissing(this.data, initial);
      fillMissing(this.data.phone, initial.phone);
      fillMissing(this.data.defaults, initial.defaults);
    }
    this.stamp = stamp(this.library);
    this.saved = this.stamp ? snapshot(this.data) : null;
    // Collect orphaned vault entries after a crash between the two atomic writes.
    const active = new Set([...this.data.sources, ...this.data.devices, this.data.phone].map(p=>p.credential));
    const orphaned = Object.keys(this.secrets).filter(key=>!active.has(key));
    if (orphaned.length) {
      try { this.forgetKeys(orphaned); } catch { /* retry on next open */ }
    }
    this.ready = this.openVault();
  }

  save() {
    const next = snapshot(this.data, this.saved);
    if (this.saved?.parts.length === next.parts.length &&
        next.parts.every((part,i) => part === this.saved.parts[i]) && this.stamp && stamp(this.library) === this.stamp) return;
    writeJSON(this.library, encode(next.parts));
    // A failed rename must leave the previous snapshot authoritative for retry.
    this.saved = next;
    // Stat errors after a successful rename must not roll back a committed edit.
    try { this.stamp = stamp(this.library); } catch { this.stamp = null; }
  }

  async openVault() {
    try {
      this.protected = Boolean(await this.safe?.isAsyncEncryptionAvailable()) &&
        (process.platform !== 'linux' || this.safe.getSelectedStorageBackend?.() !== 'basic_text');
      if (!this.protected) return;
      // A Linux desktop may gain a keyring on a later launch.
      for (const [id,entry] of Object.entries(this.secrets)) {
        if (typeof entry.local === 'string') await this.upgrade(id,entry,entry.local);
      }
    } catch {
      this.protected = false;
    }
  }

  async upgrade(id, entry, value) {
    const safe = (await this.safe.encryptStringAsync(value)).toString('base64');
    if (this.secrets[id] !== entry) return;
    const updated = {...this.secrets,[id]:{safe}};
    write(this.vault, updated);
    this.secrets = updated;
  }

  async putSecret(value) {
    if (!value) return '';
    await this.ready;
    const key = uid();
    const entry = this.protected ?
      {safe: (await this.safe.encryptStringAsync(value)).toString('base64')} : {local: value};
    const updated = {...this.secrets, [key]: entry};
    write(this.vault, updated);
    this.secrets = updated;
    return key;
  }

  async secret(key) {
    if (!key) return '';
    await this.ready;
    const entry = this.secrets[key];
    if (!entry) throw new Error('找不到本机凭据，请重新输入。');
    if (typeof entry.local === 'string') return entry.local;
    try {
      const {result,shouldReEncrypt} = await this.safe.decryptStringAsync(Buffer.from(entry.safe,'base64'));
      if (shouldReEncrypt) await this.upgrade(key,entry,result).catch(()=>{});
      return result;
    } catch {
      throw new Error('系统未能读取已保存的凭据。请解锁密钥库或重新设置。');
    }
  }

  forget(key) {
    if (!key || !Object.hasOwn(this.secrets, key)) return;
    this.forgetKeys([key]);
  }

  forgetKeys(keys) {
    const updated = {...this.secrets};
    for (const key of keys) delete updated[key];
    write(this.vault, updated);
    this.secrets = updated;
  }

  retire(key) {
    // Metadata is already committed. Cleanup failure must never roll back that commit.
    try { this.forget(key); } catch { /* retry on next open */ }
  }

}

module.exports = { Store, uid, now, idPattern, read, write };
