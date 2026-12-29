'use strict';
const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const {uid} = require('../lib/store.cjs');
const {fixture,body,target,finished,read} = require('./workspace-helpers.cjs');

function isolatePrompts(t,temp) {
  const home=process.platform==='win32'?'USERPROFILE':'HOME',original=process.env[home];
  process.env[home]=temp;
  t.after(()=>{if (original===undefined) delete process.env[home];else process.env[home]=original;});
}

test('mobile skill starts a branch and reports project verification back on the correct node',async t=>{
  const f=await fixture(t), {ws,folder,official}=f, channel=uid();
  isolatePrompts(t,f.temp);
  const pid=await ws.addProject(folder);
  const root=path.join(folder,'.liny','skills','triage');
  await fs.mkdir(root,{recursive:true});
  await fs.writeFile(path.join(root,'SKILL.md'),'---\ndescription: 定位问题\n---\n请复现问题。');
  await fs.writeFile(path.join(folder,'note.txt'),'before');
  await fs.writeFile(path.join(folder,'verify.cjs'),
    'require("node:assert/strict").equal(require("node:fs").readFileSync("note.txt","utf8"),"after");console.log("verified");');
  const cmd='"'+process.execPath+'" verify.cjs';
  await ws.workflow({op:'create',pid,id:'verify',name:'检查结果',trigger:'afterChanges',command:cmd});
  await ws.workflow({op:'enable',pid,id:'verify',enabled:true,command:cmd});
  const [source]=await finished(ws,ws.submit(body('找到线索',{pid})));
  const sid=ws.branch({sid:source.sid,jid:source.id});
  const state=await ws.mobile('GET','/state',{},channel);
  assert.equal(state.promptTemplates,true);
  const cached=await ws.mobile('GET','/state?knownProviders='+encodeURIComponent(state.providersTag),{},channel);
  assert.equal(cached.promptTemplates,true);
  const old=structuredClone(ws.data);
  const {items}=await ws.mobile('POST','/prompts',{pid,sid},channel);
  const item=items.find(row=>row.command==='/skill:triage');
  assert.equal(item.description,'定位问题');
  assert.equal(JSON.stringify(items).includes('请复现问题。'),false);
  const {text}=await ws.mobile('POST','/prompt',{pid,sid,id:item.id,version:item.version,args:'note.txt'},channel);
  assert.equal(text,'技能：triage（项目目录 .liny/skills/triage）\n\n请复现问题。\n\nnote.txt');
  assert.deepEqual(ws.data,old);
  const calls=[];
  official.run=async opts=>{
    calls.push(opts);
    await fs.writeFile(path.join(opts.cwd,'note.txt'),'after');
    return {text:'已修复'};
  };
  const send=()=>ws.mobile('POST','/send',request,channel);
  const request=body(text,{pid,sid,targets:[target('alpha','edit')],auto:false,requestID:uid()});
  const receipt=await send();
  assert.deepEqual(await send(),receipt);
  const [turn]=await finished(ws,receipt);
  assert.equal(calls.length,1);
  assert.equal(calls[0].prompt,text);
  assert.equal(calls[0].history[0].content,'找到线索');
  assert.equal(turn.verifications[0].output.trim(),'verified');
  assert.equal(await read(path.join(folder,'note.txt')),'before');
  const restored=await f.reopen();
  const node=restored.tree(sid).nodes.find(n=>n.id===sid);
  assert.equal(node.branch.jid,source.id);
  assert.deepEqual(node.latest.files,['note.txt']);
  assert.deepEqual(node.latest.checks,[{name:'检查结果',state:'passed'}]);
});

test('bundled Star Notes exercise runs two branches over the loopback API and the real project shell',async t=>{
  const {createContestServer}=await import('../../examples/contest.mjs');
  const server=createContestServer();
  await new Promise((resolve,reject)=>server.once('error',reject).listen(0,'127.0.0.1',resolve));
  t.after(()=>{server.close();server.closeAllConnections();});
  const {ws,folder,temp}=await fixture(t,{api:require('../lib/api.cjs')});
  isolatePrompts(t,temp);
  await fs.cp(path.resolve(__dirname,'../../examples/star-notes'),folder,{recursive:true});
  const original=await read(path.join(folder,'navigation.js'));
  const models=['notes-a','notes-b'];
  const provider=await ws.put({id:'notes-demo',title:'星图笔记',protocol:'openai',baseURL:'http://127.0.0.1:'+server.address().port+'/v1',models,tools:true});
  const pid=await ws.addProject(folder),channel=uid();
  const [flow]=await ws.workflow({pid,op:'list'});
  await ws.workflow({pid,op:'enable',id:flow.id,enabled:true,command:flow.command});
  const [origin]=await finished(ws,ws.submit(body('先看返回列表的问题',{pid,targets:[{provider,model:models[0],mode:'ask'}]})));
  assert.equal(origin.phase,'done',origin.error);
  for (const [i,model] of models.entries()) {
    const sid=ws.branch({sid:origin.sid,jid:origin.id});
    const {items}=await ws.mobile('POST','/prompts',{pid,sid},channel);
    const {id,version}=items.find(item=>item.command==='/skill:restore');
    const {text}=await ws.mobile('POST','/prompt',{pid,sid,id,version,args:'删除笔记'},channel);
    const receipt=await ws.mobile('POST','/send',body(text,{pid,sid,requestID:uid(),auto:false,targets:[{provider,model,mode:'edit'}]}),channel);
    const [candidate]=await finished(ws,receipt);
    assert.equal(candidate.phase,'done',candidate.error);
    assert.deepEqual(candidate.files.map(f=>f.path),['navigation.js'],candidate.answer);
    const [row]=candidate.verifications;
    assert.equal(row.state,i===0?'failed':'passed',row.output);
    assert.ok(row.output.includes(i===0?'2/3 项通过':'3/3 项通过'),row.output);
    assert.equal(await read(path.join(folder,'navigation.js')),original);
  }
  const children=ws.tree(origin.sid).nodes.filter(n=>n.branch?.jid===origin.id);
  assert.deepEqual(children.map(n=>n.latest.checks[0].state).sort(),['failed','passed']);
});
