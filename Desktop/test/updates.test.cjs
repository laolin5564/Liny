'use strict';
const test=require('node:test');
const assert=require('node:assert').strict;
const {Updates,MANIFEST,newer}=require('../lib/updates.cjs');
const {fixture}=require('./workspace-helpers.cjs');

const offline=()=>Promise.reject(Error('没有网络'));
const release=(fields,status=200)=>async()=>new Response(JSON.stringify(fields),{status});
function updater(options={}) {
  const seen=[];
  const updates=new Updates({version:'2.2.2',automatic:()=>true,fetch:release({desktop:'2.3.0'}),
    changed:()=>seen.push(updates.phase),...options});
  return {updates,seen};
}

test('only a complete higher version number counts as a new release', () => {
  for (const [candidate,current] of [['2.2.3','2.2.2'],['2.3.0','2.2.9'],['2.2.10','2.2.9'],['10.0.0','9.9.9']]) {
    assert.equal(newer(candidate,current),true);
    assert.equal(newer(current,candidate),false);
  }
  for (const value of ['2.2.2','','2.3','v2.3.0','2.3.0-beta','2.3.0.1','2..0',undefined,null,{}])
    assert.equal(newer(value,'2.2.2'),false);
});

test('a manual check reports a release of this platform and explains failures', async () => {
  const calls=[];
  const {updates,seen}=updater({fetch:async(...args)=>{calls.push(args);return release({version:'2.4.0',desktop:'2.3.0'})();}});
  await Promise.all([updates.check(true),updates.check()]);
  assert.deepEqual(updates.info(),{phase:'available',latest:'2.3.0',automatic:true});
  assert.deepEqual(seen,['checking','available']);
  assert.equal(calls.length,1);
  assert.equal(calls[0][0],MANIFEST);
  assert.equal(calls[0][1].credentials,'omit');

  updates.fetch=offline;
  await updates.check();
  assert.deepEqual(updates.info(),{phase:'failed',latest:'2.3.0',automatic:true});
  for (const fetch of [release({desktop:'2.2.2'}),release({desktop:'2.2.1'})]) {
    updates.fetch=fetch;
    await updates.check();
    assert.deepEqual(updates.info(),{phase:'current',latest:'',automatic:true});
  }
  for (const fetch of [release({},404),release({version:'2.4.0'}),release({desktop:'<b>9.0.0</b>'}),async()=>new Response('<html>')]) {
    updates.fetch=fetch;
    await updates.check();
    assert.deepEqual(updates.info(),{phase:'failed',latest:'',automatic:true});
  }
});

test('a background check stays quiet offline and keeps a release it already found', async () => {
  const {updates,seen}=updater({fetch:offline});
  await updates.check(true);
  assert.deepEqual([updates.phase,seen],['idle',[]]);
  updates.fetch=release({desktop:'2.3.0'});
  await updates.check(true);
  updates.fetch=offline;
  await updates.check(true);
  assert.deepEqual([updates.info().latest,seen],['2.3.0',['available']]);
});

test('checks run after launch and every six hours, unless they are turned off', async t => {
  t.mock.timers.enable({apis:['setTimeout','setInterval','Date']});
  let automatic=true, calls=0;
  const {updates}=updater({automatic:()=>automatic,fetch:async()=>{calls++;return release({desktop:'2.2.2'})();}});
  const pass=async minutes=>{t.mock.timers.tick(minutes*60_000);await updates.running;};
  updates.start();
  assert.equal(calls,0);
  await pass(1);
  assert.equal(calls,1);
  for (let i=0;i<11;i++) await pass(30);
  assert.equal(calls,1);
  for (let i=0;i<2;i++) await pass(30);
  assert.equal(calls,2);
  automatic=false;
  for (let i=0;i<20;i++) await pass(30);
  assert.equal(calls,2);
  automatic=true;
  await pass(30);
  assert.equal(calls,3);
  updates.stop();
  for (let i=0;i<20;i++) await pass(30);
  assert.equal(calls,3);
});

test('the switch defaults to on for existing libraries and is remembered', async t => {
  const f=await fixture(t);
  delete f.ws.data.updateChecks;
  f.ws.setTheme('light');
  await f.reopen();
  assert.equal(f.ws.data.updateChecks,true);
  f.ws.setUpdateChecks(false);
  await f.reopen();
  assert.equal(f.ws.data.updateChecks,false);
});
