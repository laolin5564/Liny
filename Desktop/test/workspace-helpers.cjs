'use strict';

const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { Workspace } = require('../lib/workspace.cjs');
const { validate } = require('../lib/api.cjs');

const profile = {
  id: 'custom', title: '本机模拟服务', protocol: 'openai',
  baseURL: 'https://service.invalid/v1', models: ['vendor/model:a', 'model-b'], tools: true,
};
const target = (provider = 'alpha', mode = 'ask') => ({ provider, mode });
const body = (prompt, fields = {}) => ({ prompt, targets: [target()], ...fields });
const read = file => fs.readFile(file, 'utf8');
const json = async file => JSON.parse(await read(file));

async function fixture(t, options = {}) {
  const temp = await fs.mkdtemp(path.join(os.tmpdir(), 'Liny 测试项目 '));
  const root = path.join(temp, 'library'), folder = path.join(temp, '项目');
  await fs.mkdir(folder);
  const invoke = async ({ prompt }) => ({ text: '回答 ' + prompt });
  const api = {
    validate, run: invoke,
    directory: async () => [{ id: profile.models[0], title: '模拟模型' }],
    ...options.api,
  };
  const official = {
    providers: [{ id: 'alpha', title: '模拟客户端甲' }, { id: 'beta', title: '模拟客户端乙' }],
    run: invoke,
    probe: async id => ({ available: true, authState: 'subscription',
      defaultModel: id + '-1', models: [{ id: id + '-1' }] }),
    ...options.official,
  };
  const open = () => new Workspace({ root, official, api, safeStorage: options.safeStorage });
  let ws = open();
  await ws.store.ready;
  t.after(async () => {
    try { await ws.close(); } finally { await fs.rm(temp, { recursive: true, force: true }); }
  });
  return {
    get ws() { return ws; }, root, temp, folder, official, api,
    async reopen() { await ws.close(); ws = open(); await ws.store.ready; return ws; },
  };
}

// Coordinate overlapping jobs explicitly instead of depending on sleep intervals.
function gate() {
  let open;
  const ready = new Promise(done => { open = done; });
  return {
    open,
    async wait(signal) {
      if (!signal) return ready;
      signal.throwIfAborted();
      let stopped;
      const aborted = new Promise((_, reject) => {
        stopped = () => reject(signal.reason);
        signal.addEventListener('abort', stopped, { once: true });
      });
      try { return await Promise.race([ready, aborted]); }
      finally { signal.removeEventListener('abort', stopped); }
    },
  };
}

async function finished(ws, receipt) {
  await Promise.all(receipt.sids.map(id => ws.queues.get(id)));
  return receipt.jids.map(id => ws.findTurn(id).turn);
}

module.exports = { profile, fixture, gate, body, target, finished, read, json };
