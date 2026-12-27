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

// Reuse the bridge's encrypted envelope for a native-style TCP request.
// The desktop must not send the relay's list of other devices to this peer.
async function directFrame(port, options) {
  const socket = require('node:net').connect({ host: '127.0.0.1', port, signal: options.signal });
  const bytes = Buffer.from(options.body), header = Buffer.alloc(4);
  header.writeUInt32BE(bytes.length);
  socket.write(Buffer.concat([header, bytes]));
  const chunks = [];
  for await (const chunk of socket) chunks.push(chunk);
  const frame = Buffer.concat(chunks);
  assert.ok(frame.length > 4, 'missing TCP reply');
  assert.equal(frame.readUInt32BE(), frame.length - 4);
  const reply = frame.subarray(4);
  assert.deepEqual(Object.keys(JSON.parse(reply)).sort(), ['channel', 'id', 'packet']);
  return new Response(reply);
}

async function browser(origin, directPort) {
  const script = await fetch(origin + '/bridge.js');
  assert.equal(script.status, 200);
  const window = {};
  runInNewContext(await script.text(), {
    window, atob, btoa, TextEncoder, TextDecoder, Headers, Response, crypto: webcrypto,
    async fetch(url, options) {
      assert.equal(url, '/link/request');
      assert.equal(new Headers(options.headers).has('authorization'), false);
      assert.deepEqual(Object.keys(JSON.parse(options.body)).sort(), ['channel', 'id', 'packet']);
      return directPort ? directFrame(directPort, options) : fetch(origin + url, options);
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
    const initial = await request(first, '/send', body);
    const { sids } = initial;
    assert.equal(sids.length, 1);
    assert.equal(initial.jids.length, 1);
    const session = '/session?id=' + sids[0] + '&details=1';
    await until(async () => (await request(first, session)).turns[0].answer.includes('跨端连接成功'), 'model reply');
    const stream = await interruptedTranscript(peer, path => request(first, path));

    // A fresh relay has no routing table. The host must republish existing
    // pairings automatically and recover unacknowledged sends by request ID.
    await disconnect();
    await until(() => !phone.online, 'offline status');
    stream.advanceOffline();
    await listen();
    await until(() => phone.online && channels.includes(route(first)), 'automatic reconnection');
    await stream.verifyReconnect();
    assert.deepEqual(await request(first, '/send', body), initial);
    assert.equal((await request(first, session)).turns.length, 1);
    assert.deepEqual(peer.requests.map(r => r.model), ['demo-code']);

    const second = await pair('网页二');
    assert.equal(phone.info().devices.length, 2);

    // Hand the relay's ephemeral loopback port to the direct listener. Neither
    // phone scans again. Older clients read without details or cache hints.
    const direct = await browser(address, port);
    await disconnect();
    await phone.configure({ mode: 'direct', address: '127.0.0.1:' + port, enabled: true });
    assert.ok(phone.online, phone.error);
    const legacy = '/session?id=' + sids[0];
    const before = await direct(second, legacy);
    assert.deepEqual(before.turns.map(turn => turn.id), initial.jids);
    assert.equal(before.turns[0].prompt, body.prompt);
    assert.ok(before.turnsTag);

    // Same logical ID, two devices. Every retry has a fresh envelope ID.
    // The second device continues in the original session with a different model.
    const followup = { ...body, sid: sids[0], prompt: '继续上一轮的内容。',
      targets: [{ provider: 'demo-api', model: 'demo-chat', mode: 'ask' }] };
    secrets.push(followup.prompt);
    const [retry, next, duplicate] = await Promise.all([
      direct(first, '/send', body), direct(second, '/send', followup), direct(second, '/send', followup),
    ]);
    assert.deepEqual(retry, initial);
    assert.deepEqual(duplicate, next);
    assert.deepEqual(next.sids, sids);
    assert.equal(next.jids.length, 1);
    assert.notDeepEqual(next.jids, initial.jids);
    await peer.ws.queues.get(sids[0]);

    const closed = once(phone.listener, 'close');
    phone.stop();
    await closed;
    await listen();
    await phone.configure({ mode: 'relay', address, enabled: true });
    await until(() => phone.online && [first, second].every(token => channels.includes(route(token))),
      'both device channels after switching back to relay');
    assert.deepEqual(await request(first, '/send', body), initial);
    assert.deepEqual(await request(second, '/send', followup), next);
    const restored = await request(second, legacy + '&knownTurns=' + before.turnsTag);
    assert.deepEqual(restored.turns.map(turn => turn.id), [...initial.jids, ...next.jids]);
    assert.deepEqual(restored.turns.map(turn => turn.prompt), [body.prompt, followup.prompt]);
    const basic = turns => turns.map(({ id, prompt, answer, model }) => ({ id, prompt, answer, model }));
    assert.deepEqual(basic((await request(first, session)).turns), basic(restored.turns));
    assert.deepEqual(peer.requests.map(r => r.model), ['demo-code', 'demo-chat']);
    assert.deepEqual(peer.requests[1].messages.map(m => m.content),
      [body.prompt, before.turns[0].answer, followup.prompt]);

    phone.revoke(route(first));
    await until(() => channels.includes(route(second)) && !channels.includes(route(first)), 'desktop revocation');
    await request(first, '/state', undefined, 401);
    await request(first, '/send', body, 401);
    assert.equal(Object.keys(peer.ws.data.receipts).length, 1);
    assert.deepEqual(await request(second, '/send', followup), next);
    assert.equal((await request(second, '/state')).sessions[0].id, sids[0]);
    assert.equal((await request(second, '/revoke', {})).ok, true);
    await request(second, '/state', undefined, 401);
    assert.deepEqual(phone.info().devices, []);
    assert.deepEqual(peer.ws.data.receipts, {});
    assert.equal(peer.requests.length, 2);
    for (const secret of secrets) {
      assert.ok(!wire.some(payload => payload.includes(secret)), 'relay body contained private content');
      assert.ok(!JSON.stringify(state).includes(secret), 'mobile catalog contained a private field');
    }
  } finally {
    await peer.close();
    await disconnect();
  }
}

// Use the same paired browser and real relay, with no extra provider tasks.
async function interruptedTranscript({ ws, pid }, read) {
  const sid = randomBytes(16).toString('hex');
  const turns = ['旧版首轮', '中间记录', '待定结论'].map((answer, i) => ({
    sid, id: randomBytes(16).toString('hex'), provider: 'demo-api', prompt: '问题 ' + i,
    answer: answer + '，中文🌲 mixed\n'.repeat(1024), steps: ['读取 ' + i], files: [],
    running: i === 2, phase: i === 2 ? 'run' : 'done',
  }));
  ws.data.sessions.push({ id: sid, pid, title: '回环重连', updated: 1, turns });
  ws.emit(false);
  const route = '/session?id=' + sid + '&details=1';
  const poll = cursor => read(route + '&knownTurns=' + cursor.turnsTag + '&knownPrefix=' + cursor.prefixTag);
  const text = rows => rows.map(({ id, prompt, answer }) => [id, prompt, answer]);
  const first = await read(route);
  assert.match(first.turnsTag, /^[a-f0-9]{32}$/);
  assert.match(first.prefixTag, /^[a-f0-9]{32}$/);
  assert.deepEqual(text(first.turns), text(turns));
  const live = turns.at(-1);
  ws.appendReply(live, '丢失的中间段');
  // Discard this reply before committing either its text or its cursor.
  const lost = await poll(first);
  assert.equal(lost.turns, undefined);
  assert.notEqual(lost.turnsTag, first.turnsTag);
  assert.equal(lost.lastTurn.answer, live.answer);
  ws.appendReply(live, '\n末段 A');
  const next = await poll(first);
  assert.notEqual(next.turnsTag, lost.turnsTag);
  assert.equal(next.prefixTag, first.prefixTag);
  assert.equal(next.turnCount, turns.length);
  assert.equal(next.turns, undefined);
  const restored = [...first.turns.slice(0, -1), next.lastTurn];
  assert.deepEqual(text(restored), text(turns));
  assert.deepEqual(restored, (await read(route)).turns);

  // Equal-length edits defeat length-only checks for both kinds of prefix.
  live.answer = live.answer.replace('待定结论', '更正结论');
  ws.emit(false, live);
  const rewritten = await poll(next);
  assert.equal(rewritten.prefixTag, first.prefixTag);
  assert.notEqual(rewritten.turnsTag, next.turnsTag);
  assert.equal(rewritten.lastTurn.answer, live.answer);
  turns[0].answer = turns[0].answer.replace('旧版首轮', '新版首轮');
  ws.emit(false, turns[0]);
  const fresh = await poll(rewritten);
  assert.notEqual(fresh.prefixTag, rewritten.prefixTag);
  assert.deepEqual(text(fresh.turns), text(turns));
  return {
    advanceOffline() {
      ws.appendReply(turns[1], '\n离线更正');
      ws.appendReply(live, '\n末段 B 🌲');
      live.running = false;
      live.phase = 'done';
      ws.emit(false);
    },
    async verifyReconnect() {
      const full = await read(route);
      assert.equal(full.session.id, sid);
      assert.equal(full.session.running, false);
      assert.deepEqual(text(full.turns), text(turns));
      // An old client retaining the pre-disconnect hints must recover too.
      const recovery = await poll(fresh);
      assert.deepEqual(recovery.turns, full.turns);
      assert.equal((await poll(recovery)).turnsUnchanged, true);
    },
  };
}

if (process.argv[2] === '--local-tls') {
  exercise(process.argv[3]).catch(error => { console.error(error); process.exitCode = 1; });
} else {
  test('HTTPS relay: QR pairing, stream recovery, TCP handoff, retries and revocation', async t => {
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
