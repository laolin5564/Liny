'use strict';
const fs = require('node:fs');
const path = require('node:path');
const { randomBytes } = require('node:crypto');

const uid = () => randomBytes(16).toString('hex');
const now = () => Date.now() / 1000;
const idPattern = /^[0-9a-f]{32}$/;

function write(file, value) {
  fs.mkdirSync(path.dirname(file), {recursive: true, mode: 0o700});
  const temp = file + '.' + uid() + '.tmp';
  try {
    fs.writeFileSync(temp, JSON.stringify(value), {flag: 'wx', mode: 0o600, flush: true});
    fs.renameSync(temp, file);
  } finally {
    fs.rmSync(temp, {force: true});
  }
}

function read(file, defaults) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch (e) {
    if (e.code === 'ENOENT') return defaults;
    throw new Error('本机记录无法读取，原文件已保留。请检查 ' + path.basename(file));
  }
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
    this.data = read(this.library, {
      version: 1, disabled: [], sources: [], projects: [], sessions: [], selected: '',
      receipts: {}, theme: 'system', devices: [], phone: {enabled: false, mode: 'direct', address: ''},
      defaults: {provider: '', model: '', mode: 'agent', auto: true}
    });
    this.secrets = read(this.vault, {});
    if (this.data.version !== 1 || !Array.isArray(this.data.sessions)) throw new Error('资料库版本不兼容。');
    // Collect orphaned vault entries after a crash between the two atomic writes.
    const active = new Set([...this.data.sources, ...this.data.devices, this.data.phone].map(p=>p.credential));
    for (const key of Object.keys(this.secrets)) if (!active.has(key)) this.retire(key);
    this.ready = this.openVault();
  }

  save() { write(this.library, this.data); }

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
    const updated = {...this.secrets};
    delete updated[key];
    write(this.vault, updated);
    this.secrets = updated;
  }

  retire(key) {
    // Metadata is already committed. Cleanup failure must never roll back that commit.
    try { this.forget(key); } catch { /* retry on next open */ }
  }

}

module.exports = { Store, uid, now, idPattern, read, write };
