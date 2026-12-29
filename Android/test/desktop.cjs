// Exercise the shipping Windows / Linux desktop host with the Android protocol library.
'use strict';
const { fixture } = require('../../Desktop/test/fixture.cjs');
const { createServer } = require('node:net');
const { once } = require('node:events');
const { spawn } = require('node:child_process');
const { mkdirSync, writeFileSync } = require('node:fs');
const { join } = require('node:path');
const assert = require('node:assert/strict');

async function run() {
  const peer = await fixture();
  try {
    // Keep template discovery away from the machine's personal skill directories.
    process.env.HOME = process.env.USERPROFILE = peer.temp;
    const prompts = join(peer.project, '.liny', 'prompts');
    const skill = join(peer.project, '.liny', 'skills', 'triage');
    mkdirSync(prompts, { recursive: true });
    mkdirSync(skill, { recursive: true });
    writeFileSync(join(prompts, 'check.md'), '---\ndescription: 检查文件\n---\n核对 $1');
    writeFileSync(join(skill, 'SKILL.md'), '---\ndescription: 定位问题\n---\n先复现再排查');
    const portPicker = createServer().listen(0, '127.0.0.1');
    await once(portPicker, 'listening');
    const address = '127.0.0.1:' + portPicker.address().port;
    await new Promise(resolve => portPicker.close(resolve));
    await peer.phone.configure({ enabled: true, mode: 'direct', address });
    assert.equal(peer.phone.online, true, peer.phone.error);
    const { url } = await peer.phone.pair();
    const app = spawn('java', ['-cp', process.argv[2], 'org.liny.phone.DesktopInterop'],
      { stdio: ['pipe', 'inherit', 'inherit'], timeout: 45000 });
    app.stdin.end(url + '\n');
    const [code] = await once(app, 'close');
    assert.equal(code, 0);
    assert.deepEqual(peer.requests.map(r => r.model), ['demo-code', 'demo-code']);
    assert.equal(peer.ws.data.sessions.length, 1);
    const [first, followUp] = peer.ws.data.sessions[0].turns;
    assert.equal(first.prompt, '核对 示例 文件.txt');
    assert.match(followUp.prompt, /先复现再排查\n\n中文参数$/);
    assert.equal(peer.phone.info().devices.length, 0);
    console.log('Android ↔ Desktop interop passed: catalog, project template, skill follow-up, model selection and revoke');
  } finally {
    await peer.close();
  }
}
run().catch(error => { console.error(error); process.exitCode = 1; });
