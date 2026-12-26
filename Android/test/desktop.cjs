// Exercise the shipping Windows / Linux desktop host with the Android protocol library.
'use strict';
const { fixture } = require('../../Desktop/test/fixture.cjs');
const { createServer } = require('node:net');
const { once } = require('node:events');
const { spawn } = require('node:child_process');
const assert = require('node:assert/strict');

async function run() {
  const peer = await fixture();
  try {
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
    assert.equal(peer.phone.info().devices.length, 0);
    console.log('Android ↔ Desktop interop passed: catalog, project, new task, follow-up, model selection and revoke');
  } finally {
    await peer.close();
  }
}
run().catch(error => { console.error(error); process.exitCode = 1; });
