'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {fixture,body,target,finished,profile}=require('./workspace-helpers.cjs');
const {uid}=require('../lib/store.cjs');

async function submit(ws,prompt,opts) {
  const [turn]=await finished(ws,ws.submit(body(prompt,opts)));
  assert.equal(turn.phase,'done',turn.error);
  return turn;
}

test('a branch freezes the selected cutoff and starts its own native thread, retaining current project and choices',async t=>{
  const f=await fixture(t), {ws,official}=f, calls=[];
  official.providers.push({id:'codex',title:'Codex'});
  official.run=async opts=>{
    calls.push(opts);
    return {text:'答 '+opts.prompt,native:opts.native || 'thread-'+calls.length};
  };
  const pid=await ws.addProject(f.folder);
  await ws.refresh();
  const first=await submit(ws,'前文',{pid,targets:[target(),target('beta')]});
  const sid=first.sid;
  const anchor=await submit(ws,'选定的轮次',{sid});
  const targets=[{provider:'codex',model:'codex-1',mode:'edit',codexFast:true}];
  const later=await submit(ws,'后续内容',{sid,targets,auto:true});
  const before=structuredClone(ws.getSession(sid));
  const child=ws.branch({sid,jid:anchor.id,pid:'scratch',history:[{role:'user',content:'伪造'}]});
  assert.notEqual(child,sid);
  assert.deepEqual(ws.getSession(sid),before);
  const {session,turns}=ws.conversation(child);
  assert.deepEqual([session.pid,session.provider,session.model,session.mode,session.auto,session.codexFast],
    [pid,'codex','codex-1','edit',true,true]);
  assert.deepEqual([session.branch.sid,session.branch.jid,session.branch.round],[sid,anchor.id,2]);
  assert.equal(session.groupID,'');
  assert.deepEqual(turns,[]);
  assert.equal('history' in session.branch,false);
  ws.select(child);
  const own=await submit(ws,'新问题',{sid:child,targets});
  assert.equal(calls.at(-1).prompt,'新问题');
  assert.equal(own.prompt,'新问题');
  assert.equal(calls.at(-1).native,'');
  assert.notEqual(own.native,later.native);
  assert.deepEqual(calls.at(-1).history,[
    {role:'user',content:'前文'},{role:'assistant',content:'答 前文'},
    {role:'user',content:'选定的轮次'},{role:'assistant',content:'答 选定的轮次'}]);
  await submit(ws,'继续',{sid:child,targets});
  assert.equal(calls.at(-1).native,own.native);
  assert.throws(()=>ws.detachBranch(child),/保留/);
  ws.updateSession(sid,{archived:true});
  const reopened=await f.reopen();
  assert.equal(reopened.state(true).current.session.branch.jid,anchor.id);
  assert.equal(reopened.tree(child).nodes[0].archived,true);
  const mobile=await reopened.mobile('GET','/session?id='+child);
  assert.equal(mobile.session.branch,undefined);
  assert.doesNotMatch(JSON.stringify(mobile),/答 选定的轮次|前文|后续内容/);
});

test('tree follows the project and branch family, with sibling results, checks and nested sources kept separate',async t=>{
  const {ws,folder}=await fixture(t);
  const pid=await ws.addProject(folder);
  const root=await submit(ws,'项目主线',{pid});
  const fork=()=>ws.branch({sid:root.sid,jid:root.id});
  const left=fork(),right=fork();
  const a=await submit(ws,'左边',{sid:left});
  await submit(ws,'右边',{sid:right});
  const leaf=ws.branch({sid:left,jid:a.id});
  const other=await submit(ws,'其他项目');
  ws.getSession(other.sid).branch={sid:root.sid,jid:root.id};
  a.files=[{path:'a.txt',before:'未公开的原文'}];
  a.verifications=[{state:'passed',workflowName:'单元测试',output:'未公开的日志'}];
  const {nodes,history}=ws.tree(leaf);
  assert.equal(nodes.length,4);
  assert.equal(nodes[0].id,root.sid);
  assert.notEqual(ws.getSession(left).title,ws.getSession(right).title);
  assert.equal(nodes.find(r=>r.id===leaf).branch.sid,left);
  assert.deepEqual(nodes.find(r=>r.id===left).latest.files,['a.txt']);
  assert.deepEqual(nodes.find(r=>r.id===left).latest.checks,[{name:'单元测试',state:'passed'}]);
  assert.doesNotMatch(JSON.stringify(nodes),/其他项目|未公开/);
  assert.deepEqual(history.map(x=>x.content),['左边','回答 左边']);
  ws.data.sessions=ws.data.sessions.filter(s=>s.id!==left);
  assert.deepEqual(ws.tree(leaf).history,history);
  assert.deepEqual(ws.tree(leaf).nodes.map(r=>r.id),[leaf]);
});

test('rejected anchors and failed saves leave no orphan; a detached draft sends without a source',async t=>{
  const {ws,official}=await fixture(t);
  const first=await submit(ws,'主线'),{sid,id:jid}=first;
  const second=await submit(ws,'另一条主线');
  assert.throws(()=>ws.branch({sid,jid:second.id}),/来源对话/);
  assert.throws(()=>ws.branch({sid:uid(),jid}),/找不到/);
  const save=ws.store.save;
  ws.store.save=()=>{throw Error('写盘失败');};
  assert.throws(()=>ws.branch({sid,jid}),/写盘/);
  assert.equal(ws.data.sessions.length,2);
  ws.store.save=save;
  const child=ws.branch({sid,jid});
  ws.detachBranch(child);
  assert.equal(ws.tree(sid).nodes.length,1);
  assert.equal(ws.conversation(child).session.branch,undefined);
  const calls=[];
  official.run=async opts=>{calls.push(opts);return {text:'OK'};};
  await submit(ws,'全新问题',{sid:child});
  assert.deepEqual(calls[0].history,[]);
});

test('long inputs preserve the chosen conclusion; mobile continuation on an API branch reuses the frozen excerpt',async t=>{
  const f=await fixture(t);
  const {ws,official,api}=f, calls=[];
  official.run=async()=>({text:'开始'+'长回答'.repeat(9000)+'最终结论'});
  const source=await submit(ws,'历史问题');
  const child=ws.branch({sid:source.sid,jid:source.id});
  source.answer='原文后续变化';
  const excerpt=ws.tree(child).history;
  assert.ok(excerpt.reduce((n,x)=>n+x.content.length,0)<=16000);
  assert.match(excerpt.at(-1).content,/开始.*最终结论$/);
  const provider=await ws.put({...profile,apiKey:'fixture'});
  api.run=async opts=>{calls.push(opts);return {text:'已办'};};
  const reopened=await f.reopen();
  const targets=[{provider,model:profile.models[0],mode:'ask'}];
  const receipt=await reopened.mobile('POST','/send',body('手机接续',{sid:child,targets,requestID:uid()}),uid());
  await finished(reopened,receipt);
  assert.deepEqual(calls[0].history,excerpt);
  assert.equal(calls[0].prompt,'手机接续');
  await submit(reopened,'然后呢',{sid:child,targets});
  assert.deepEqual(calls[1].history,[...excerpt,{role:'user',content:'手机接续'},{role:'assistant',content:'已办'}]);
});
