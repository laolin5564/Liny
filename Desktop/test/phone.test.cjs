'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {EventEmitter}=require('node:events');
const net=require('node:net');
const QRCode=require('qrcode');
const {fixture}=require('./fixture.cjs');
const {channel,seal,open,endpoint,digest,key}=require('../lib/phone.cjs');
const {uid,read}=require('../lib/store.cjs');

function pairRequest(code) {
  const id=uid();
  return {id,channel:channel(code),packet:seal({path:'/pair',method:'POST',body:{code,name:'手机'}},code,id,'in')};
}

function observeRelay(phone) {
  const requests=[];
  phone.request=(url,opts)=>new Promise((_,reject)=>{
    requests.push({url,auth:opts.headers.Authorization});
    opts.signal.addEventListener('abort',()=>reject(opts.signal.reason),{once:true});
  });
  return requests;
}

function delaySecret(t,store) {
  const gate=Promise.withResolvers(), put=store.putSecret.bind(store);
  t.mock.method(store,'putSecret',async value=>{
    const credential=await put(value);
    await gate.promise;
    return credential;
  },{times:1});
  return gate.resolve;
}

test('a new relay address never receives the old host credential, after disabling and re-enabling the connection',async t=>{
  const f=await fixture();
  t.after(f.close);
  const {phone,ws}=f;
  const requests=observeRelay(phone);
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

test('disabling or switching to direct supersedes pending relay writes and keeps paired devices',async t=>{
  const {phone,ws,close}=await fixture();
  t.after(close);
  const requests=observeRelay(phone);
  const listener=new EventEmitter();
  listener.listen=(_,done)=>done();
  listener.close=()=>listener.emit('close');
  t.mock.method(net,'createServer',()=>listener);
  await phone.configure({enabled:true,mode:'relay',address:'live.invalid',token:key()});
  const original=phone.settings.credential;
  for (const choice of [{enabled:false},{enabled:true,mode:'direct',address:'desk.local:19028'}]) {
    const release=delaySecret(t,ws.store);
    const pending=phone.configure({enabled:true,mode:'relay',address:'late.invalid'});
    if (phone.settings.enabled) {
      const code=phone.code=key();
      const reply=await phone.process(pairRequest(code));
      assert.equal(open(reply.packet,code,reply.id,'out').status,200);
    }
    await phone.configure(choice);
    const saved=read(ws.store.library);
    release();
    assert.equal(await pending,null);
    assert.deepEqual(phone.settings,saved.phone);
    assert.deepEqual(read(ws.store.library),saved);
    assert.equal(phone.online,choice.enabled);
    assert.equal(phone.settings.credential,original);
    assert.equal(ws.data.devices.length,1);
    assert.equal(Object.keys(ws.store.secrets).length,3);
    assert.equal(requests.length,1);
  }
});

test('relay setup and enable share one ordering and commit the supplied key and address together',async t=>{
  const {phone,ws,close}=await fixture();
  t.after(close);
  const requests=observeRelay(phone);
  const save=t.mock.method(ws.store,'save');
  const first=delaySecret(t,ws.store), stale=phone.setupRelay(key(),'old.invalid');
  const second=delaySecret(t,ws.store), token=key();
  const latest=phone.configure({enabled:true,mode:'relay',address:'new.invalid',token:' '+token+' '});
  first();
  assert.equal(await stale,null);
  assert.equal(save.mock.callCount(),0);
  second();
  await latest;
  assert.equal(save.mock.callCount(),1);
  assert.deepEqual(requests,[{url:'https://new.invalid/link/poll',auth:'Bearer '+token}]);
  const saved=read(ws.store.library).phone;
  assert.equal(saved.digest,digest(token));
  assert.equal(saved.keyOrigin,saved.address);
  assert(!JSON.stringify(saved).includes(token));
  assert.equal(Object.keys(ws.store.secrets).length,2);
  const release=delaySecret(t,ws.store);
  const pending=phone.configure({enabled:true,mode:'relay',address:'later.invalid',token:key()});
  const prepared=key();
  assert.equal(await phone.setupRelay(prepared,'prepared.invalid'),digest(prepared));
  release();
  assert.equal(await pending,null);
  assert.equal(phone.settings.enabled,false);
  assert.equal(await ws.store.secret(phone.settings.credential),prepared);
  assert.equal(Object.keys(ws.store.secrets).length,2);
  assert.equal(requests.length,1);
});

test('failed relay commits leave the live connection, saved credential and pairing intact',async t=>{
  const {phone,ws,close}=await fixture();
  t.after(close);
  const requests=observeRelay(phone);
  const token=key();
  await phone.configure({enabled:true,mode:'relay',address:'live.invalid',token});
  const before=phone.settings, signal=phone.controller.signal, code=phone.code=key();
  const save=t.mock.method(ws.store,'save',()=>{throw Error('临时写入失败');});
  try {
    await assert.rejects(phone.configure({enabled:true,mode:'relay',address:'other.invalid',token:key()}),/失败/);
    await assert.rejects(phone.setupRelay(key(),'other.invalid'),/失败/);
    await assert.rejects(phone.configure({enabled:false}),/失败/);
  } finally { save.mock.restore(); }
  assert.equal(phone.settings,before);
  assert.equal(ws.data.phone,before);
  assert.deepEqual(read(ws.store.library).phone,before);
  assert.equal(await ws.store.secret(before.credential),token);
  assert.equal(Object.keys(ws.store.secrets).length,2);
  assert.equal(signal.aborted,false);
  assert.equal(phone.code,code);
  assert.equal(requests.length,1);
});

test('closing while a direct listener is starting settles the original request',async t=>{
  const {phone,close}=await fixture();
  t.after(close);
  const listener=new EventEmitter();
  listener.listen=()=>{};
  listener.close=()=>listener.emit('close');
  t.mock.method(net,'createServer',()=>listener);
  const opening=phone.configure({enabled:true,mode:'direct',address:'desk.local:19028'});
  await phone.configure({enabled:false});
  assert.equal(await Promise.race([opening,new Promise(r=>setImmediate(r,'pending'))]),null);
  assert.equal(phone.online,false);
});

test('obsolete QR results are discarded and a failed render clears only its own code',async t=>{
  const {phone,close}=await fixture();
  t.after(close);
  phone.online=phone.settings.enabled=true;
  const renders=[];
  t.mock.method(QRCode,'toDataURL',()=>{
    const render=Promise.withResolvers();
    renders.push(render);
    return render.promise;
  });
  const old=phone.pair(), latest=phone.pair();
  renders[1].resolve('new');
  assert.deepEqual(await latest,{url:'/#pair='+phone.code,qr:'new'});
  renders[0].resolve('old');
  assert.equal(await old,null);
  const canceled=phone.pair();
  phone.clearPair();
  renders[2].resolve('canceled');
  assert.equal(await canceled,null);
  const stale=phone.pair(), current=phone.pair();
  renders[3].reject(Error('旧请求'));
  assert.equal(await stale,null);
  assert.ok(phone.code);
  renders[4].reject(Error('生成失败'));
  await assert.rejects(current,/生成失败/);
  assert.equal(phone.code,'');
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
