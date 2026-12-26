'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {fixture}=require('./fixture.cjs');
const {channel,seal,open,endpoint,digest,key}=require('../lib/phone.cjs');
const {uid}=require('../lib/store.cjs');

function pairRequest(code) {
  const id=uid();
  return {id,channel:channel(code),packet:seal({path:'/pair',method:'POST',body:{code,name:'手机'}},code,id,'in')};
}

test('a new relay address never receives the old host credential, after disabling and re-enabling the connection',async t=>{
  const f=await fixture();
  t.after(f.close);
  const {phone,ws}=f;
  const requests=[];
  phone.request=(url,opts)=>new Promise((_,reject)=>{
    requests.push({url,auth:opts.headers.Authorization});
    opts.signal.addEventListener('abort',()=>reject(opts.signal.reason),{once:true});
  });
  const token=key();
  await phone.setupRelay(token,'https://one.invalid');
  await phone.configure({mode:'relay',address:'one.invalid',enabled:true});
  await new Promise(r=>setImmediate(r));
  assert.equal(requests[0].auth,'Bearer '+token);
  await phone.configure({enabled:false});
  await phone.configure({mode:'relay',address:'two.invalid',enabled:true});
  await new Promise(r=>setImmediate(r));
  assert.equal(requests.length,2);
  assert.equal(requests[1].url,'https://two.invalid/link/poll');
  assert.notEqual(requests[1].auth,'Bearer '+token);
  assert.notEqual(phone.info().digest,digest(token));
  assert(!JSON.stringify(ws.data).includes(token));
  assert.equal(Object.keys(ws.store.secrets).length,2);
});

test('concurrent scans consume exactly one pairing code, replay is ignored, and revocation survives a write failure',async t=>{
  const f=await fixture();
  t.after(f.close);
  const {phone,ws}=f;
  phone.online=phone.settings.enabled=true;
  const {url}=await phone.pair();
  const code=url.split('#pair=')[1], first=pairRequest(code), second=pairRequest(code);
  const replies=await Promise.all([first,second].map(m=>phone.process(m)));
  const decrypted=replies.map(r=>open(r.packet,code,r.id,'out'));
  assert.deepEqual(decrypted.map(d=>d.status).sort(),[200,400]);
  assert.equal(await phone.process(first),null);
  assert.equal(ws.data.devices.length,1);
  const id=ws.data.devices[0].id;
  const sendID=id+':'+uid();
  ws.data.receipts[sendID]={sids:[],jids:[]};
  const save=ws.store.save;
  ws.store.save=()=>{throw Error('临时写入失败');};
  try { assert.throws(()=>phone.revoke(id),/失败/); }
  finally {ws.store.save=save;}
  assert.equal(ws.data.devices.length,1);
  assert.ok(ws.data.receipts[sendID]);
  phone.revoke(id);
  assert.equal(ws.data.devices.length,0);
  assert.equal(ws.data.receipts[sendID],undefined);
  assert.equal(Object.keys(ws.store.secrets).length,1);
});

test('address normalization preserves explicit ports and accepts only the selected transport',()=>{
  assert.equal(endpoint('[::1]:29371','direct'),'liny://[::1]:29371');
  assert.equal(endpoint('desk.local:19028','direct'),'liny://desk.local:19028');
  assert.equal(endpoint('https://example.invalid:443/','relay'),'https://example.invalid');
  for(const value of ['http://example.invalid','https://u:p@example.invalid','https://example.invalid/path','https://example.invalid#secret']) {
    assert.throws(()=>endpoint(value,'relay'));
  }
  for(const value of ['desk','liny://host:0','liny://host:65536','host:1/path','https://host:100']) {
    assert.throws(()=>endpoint(value,'direct'));
  }
});
