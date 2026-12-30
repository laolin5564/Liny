#!/bin/bash
# Real iOS networking on macOS. Only the loopback fixture can supply pairing links.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d "${TMPDIR:-/tmp}/liny-ios-peer.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 5 -warnings-as-errors -target "$(uname -m)-apple-macosx14.0" -parse-as-library \
  iOS/Liny/{LinkClient,Models,TurnTimeline,ProjectIndex,TeamOverview,DeviceVault,PhoneDrafts,PhoneImageDraft,TaskDelivery,InboxDigest,PhoneStore}.swift \
  Client/PhoneWire.swift Desktop/test/ios-peer.swift -o "$tmp/peer"

node - "$tmp/peer" <<'NODE'
'use strict';
const assert = require('node:assert/strict');
const net = require('node:net');
const {spawn} = require('node:child_process');
const {once} = require('node:events');
const {createInterface} = require('node:readline');
const {fixture} = require('./Desktop/test/fixture.cjs');

async function port() {
  const server = net.createServer();
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const chosen = server.address().port;
  server.close();
  await once(server, 'close');
  return chosen;
}

async function main() {
  const {phone, ws, requests, close} = await fixture();
  let peer, timer;
  try {
    const address = '127.0.0.1:' + await port();
    await phone.configure({enabled: true, mode: 'direct', address});
    assert.ok(phone.online, phone.error);
    const pairing = async () => {
      const {url, qr} = await phone.pair();
      assert.ok(qr.startsWith('data:image/png;base64,') && url.startsWith('liny://' + address + '/#pair='));
      peer.stdin.write(url + '\n');
    };
    peer = spawn(process.argv[2], [], {stdio: ['pipe','pipe','inherit']});
    const exited = once(peer, 'close');
    timer = setTimeout(() => peer.kill('SIGKILL'), 60000);
    peer.stdin.on('error', () => {}); // the exit status is checked below
    const lines = createInterface({input: peer.stdout});
    await pairing();
    let stage = 'first';
    for await (const line of lines) {
      assert.ok(line === stage, 'Unexpected iOS peer stage');
      if (stage === 'first') {
        assert.equal(phone.code, '');
        assert.equal(ws.data.devices.length, 1);
        assert.equal(requests.length, 1);
        assert.equal(requests[0].model, 'demo-code');
        assert.equal(requests[0].messages.length, 1);
        assert.ok(Buffer.byteLength(requests[0].messages[0].content) > 65536);
        console.log('✓ iOS 配对、项目目录、非默认模型、长消息和重复发送回执');
        const closed = once(phone.listener, 'close');
        phone.stop();
        await closed;
        assert.ok(!phone.online);
        await phone.start();
        assert.ok(phone.online, phone.error);
        stage = 'revoked';
        peer.stdin.write('restarted\n');
      } else if (stage === 'revoked') {
        assert.equal(ws.data.devices.length, 0);
        assert.deepEqual(ws.data.receipts, {});
        assert.equal(ws.data.sessions.length, 1);
        assert.equal(requests.length, 2);
        const second = requests[1];
        assert.equal(second.model, 'demo-chat');
        assert.deepEqual(second.messages.map(m => m.role), ['user', 'assistant', 'user']);
        assert.ok(second.messages[0].content === requests[0].messages[0].content);
        assert.equal(second.messages[1].content, '收到第 1 条消息。Liny 跨端连接成功。');
        assert.equal(second.messages[2].content, '接着上一轮回答。');
        console.log('✓ 重启 TCP 监听、恢复配对、切换模型续聊、上下文和撤销设备');
        stage = 'done';
        await pairing();
      } else if (stage === 'done') {
        assert.equal(ws.data.devices.length, 0);
        assert.equal(requests.length, 2);
        stage = 'exit';
      } else throw Error('Unexpected iOS peer output');
    }
    const [code, signal] = await exited;
    assert.ok(code === 0 && stage === 'exit', 'iOS CLI peer did not finish (' + (signal || code) + ')');
    console.log('✓ 新码重新配对、两轮回答可见、断开和清理');
  } finally {
    clearTimeout(timer);
    if (peer?.exitCode === null && peer?.signalCode === null) peer.kill();
    await close();
  }
}
main().catch(error => { console.error(error.message); process.exitCode = 1; });
NODE
