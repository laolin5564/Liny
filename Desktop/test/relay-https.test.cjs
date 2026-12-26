'use strict';
// A disposable TLS relay connects the production Desktop host and Mobile WebCrypto bridge.
// Trust the generated CA in one child process only, using regular fetch on both sides.
const assert = require('node:assert/strict');
const { execFile, execFileSync } = require('node:child_process');
const { createHash, randomBytes, webcrypto } = require('node:crypto');
const { once } = require('node:events');
const { mkdtempSync, readFileSync, rmSync, writeFileSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join } = require('node:path');
const { test } = require('node:test');
const { setTimeout: delay } = require('node:timers/promises');
const { promisify } = require('node:util');
const { runInNewContext } = require('node:vm');

const hash = value => createHash('sha256').update(value).digest('hex');
const route = value => hash(Buffer.from(value, 'base64url'));
const randomKey = () => randomBytes(32).toString('base64url');

async function until(check, label) {
  const deadline = Date.now() + 10000;
  do {
    if (await check()) return;
    await delay(20);
  } while (Date.now() < deadline);
  assert.fail('Timed out waiting for ' + label);
}

async function browser(origin) {
  const script = await fetch(origin + '/bridge.js');
  assert.equal(script.status, 200);
  const window = {};
  runInNewContext(await script.text(), {
    window, atob, btoa, TextEncoder, TextDecoder, Headers, Response, crypto: webcrypto,
    async fetch(url, options) {
      assert.equal(url, '/link/request');
      assert.equal(new Headers(options.headers).has('authorization'), false);
      assert.deepEqual(Object.keys(JSON.parse(options.body)).sort(), ['channel', 'id', 'packet']);
      return fetch(origin + url, options);
    },
  });
  return async (token, path, body, expected = 200) => {
    const response = await window.miniRequest(path, {
      signal: AbortSignal.timeout(6000),
      headers: token ? { Authorization: 'Bearer ' + token } : {},
      ...(body && { method: 'POST', body: JSON.stringify(body) }),
    });
    assert.equal(response.status, expected, path);
    return response.json();
  };
}

async function exercise(dir) {
  const { fixture } = require('./fixture.cjs');
  const { configure } = await import('../../Relay/setup.mjs');
  const { serve } = await import('../../Relay/server.mjs');
  const peer = await fixture();
  const { phone } = peer;
  const host = randomKey();
  const digest = join(dir, 'host.sha256');
  let server, port = 0, channels = [];
  const wire = [];

  async function listen() {
    channels = [];
    server = serve({
      PORT: String(port), BIND: '127.0.0.1', MINICODE_DIGEST: digest,
      LINY_TLS_CERT: join(dir, 'cert.pem'), LINY_TLS_KEY: join(dir, 'key.pem'),
    });
    // Synchronize with channel publication rather than assuming QR generation
    // and network round trips take a particular amount of time.
    server.on('request', req => {
      if (req.method !== 'POST') return;
      const chunks = [];
      req.on('data', chunk => chunks.push(chunk));
      req.once('end', () => {
        const payload = Buffer.concat(chunks).toString('utf8');
        wire.push(payload);
        if (req.headers.authorization === 'Bearer ' + host && req.url === '/link/poll')
          channels = JSON.parse(payload).channels;
      });
    });
    await once(server, 'listening');
    port = server.address().port;
  }

  async function disconnect() {
    if (!server?.listening) return;
    const done = once(server, 'close');
    server.close();
    server.closeAllConnections();
    await done;
  }

  try {
    const verifier = await phone.setupRelay(host);
    assert.equal(verifier, hash(host));
    configure(verifier, digest);
    assert.equal(readFileSync(digest, 'utf8').trim(), verifier);
    await listen();
    const address = 'https://127.0.0.1:' + port;
    await phone.setupRelay(randomKey());
    await phone.configure({ mode: 'relay', address, enabled: true });
    await until(() => phone.error.includes('主机密钥'), 'wrong host key rejection');
    assert.equal(phone.online, false);
    await assert.rejects(phone.pair(), /开启手机连接/);
    await phone.setupRelay(host);
    await until(() => phone.online, 'host registration');
    const request = await browser(address);
    const secrets = [host, peer.source.apiKey, peer.source.baseURL, '手机发来的示例消息'];
    async function pair(name) {
      const { url, qr } = await phone.pair();
      assert.match(qr, /^data:image\/png;base64,iVBORw0KGgo/);
      const code = new URLSearchParams(new URL(url).hash.slice(1)).get('pair');
      assert.match(code, /^[\w-]{43}$/);
      assert.equal(url, address + '/#pair=' + code);
      await until(() => channels.includes(route(code)), 'pairing channel');
      const { token } = await request(null, '/pair', { name, code });
      assert.match(token, /^[\w-]{43}$/);
      secrets.push(code, token);
      assert.equal(phone.info().paired, false);
      await request(null, '/pair', { name, code }, 401);
      return token;
    }
    const first = await pair('网页一');
    const state = await request(first, '/state');
    assert.equal(state.projects[0].name, '示例项目');
    assert.equal(state.providers[0].models[1].id, 'demo-code');
    const body = { requestID: randomBytes(16).toString('hex'), pid: peer.pid, sid: '', auto: false,
      prompt: '手机发来的示例消息', targets: [{ provider: 'demo-api', model: 'demo-code', mode: 'ask' }] };
    const { sids } = await request(first, '/send', body);
    assert.equal(sids.length, 1);
    const session = '/session?id=' + sids[0] + '&details=1';
    await until(async () => (await request(first, session)).turns[0].answer.includes('跨端连接成功'), 'model reply');

    // A fresh relay has no routing table. The host must republish existing
    // pairings automatically and recover unacknowledged sends by request ID.
    await disconnect();
    await until(() => !phone.online, 'offline status');
    await listen();
    await until(() => phone.online && channels.includes(route(first)), 'automatic reconnection');
    assert.deepEqual((await request(first, '/send', body)).sids, sids);
    assert.equal((await request(first, session)).turns.length, 1);
    assert.deepEqual(peer.requests.map(r => r.model), ['demo-code']);

    const second = await pair('网页二');
    assert.equal(phone.info().devices.length, 2);
    phone.revoke(route(first));
    await until(() => channels.includes(route(second)) && !channels.includes(route(first)), 'desktop revocation');
    await request(first, '/state', undefined, 401);
    assert.equal((await request(second, '/state')).sessions[0].id, sids[0]);
    assert.equal((await request(second, '/revoke', {})).ok, true);
    await request(second, '/state', undefined, 401);
    assert.deepEqual(phone.info().devices, []);
    for (const secret of secrets) {
      assert.ok(!wire.some(payload => payload.includes(secret)), 'relay body contained private content');
      assert.ok(!JSON.stringify(state).includes(secret), 'mobile catalog contained a private field');
    }
  } finally {
    await peer.close();
    await disconnect();
  }
}

if (process.argv[2] === '--local-tls') {
  exercise(process.argv[3]).catch(error => { console.error(error); process.exitCode = 1; });
} else {
  test('HTTPS relay: QR pairing, browser send, automatic reconnect, idempotence and two-device revocation', async t => {
    const dir = mkdtempSync(join(tmpdir(), 'liny-https-'));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const config = join(dir, 'cert.cnf');
    writeFileSync(config, '[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n' +
      '[dn]\nCN=localhost\n[ext]\nsubjectAltName=IP:127.0.0.1\n');
    const cert = join(dir, 'cert.pem');
    execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
      '-config', config, '-keyout', join(dir, 'key.pem'), '-out', cert], { stdio: 'pipe' });
    const env = { ...process.env, NODE_EXTRA_CA_CERTS: cert };
    delete env.NODE_TEST_CONTEXT;
    delete env.NODE_USE_ENV_PROXY;
    delete env.NODE_TLS_REJECT_UNAUTHORIZED;
    await promisify(execFile)(process.execPath, [__filename, '--local-tls', dir], { env, timeout: 35000 });
  });
}
