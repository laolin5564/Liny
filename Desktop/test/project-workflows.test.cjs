'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs/promises');
const { uid } = require('../lib/store.cjs');
const { shell } = require('../lib/project-workflows.cjs');
const { fixture, body, target, finished, gate, read, json } = require('./workspace-helpers.cjs');

const node = '"' + process.execPath + '" ';
const command = node+'check.cjs';
const template = {id:'verify',name:'项目验收',trigger:'afterChanges',command};
const missing = file => assert.rejects(fs.stat(file),{code:'ENOENT'});
async function setup(t,script) {
  const f=await fixture(t);
  const {folder,official}=f;
  const pid=await f.ws.addProject(folder);
  const dir=path.join(folder,'.liny','workflows');
  const write=async (name,value)=>fs.writeFile(path.join(dir,name+'.json'),JSON.stringify(value));
  if (script) await fs.writeFile(path.join(folder,'check.cjs'),script);
  await fs.writeFile(path.join(folder,'sample.txt'),'initial');
  official.run=async ({cwd,prompt})=>{
    await fs.writeFile(path.join(cwd,'sample.txt'),prompt);
    return {text:'完成'};
  };
  const call=(op,fields={})=>f.ws.workflow({pid,op,...fields});
  const submit=(prompt,fields={})=>f.ws.submit(body(prompt,{pid,targets:[target('alpha','edit')],...fields}));
  const enable=async options=>{
    const entry={...template,...options};
    await call('create',entry);
    await call('enable',{id:entry.id,enabled:true,command:entry.command});
  };
  return {f,dir,pid,write,call,submit,enable};
}

test('project definitions validate versions, names, capabilities and plain files, pin only the approved command', async t=>{
  const {f,dir,write,call}=await setup(t);
  assert.deepEqual(await call('list'),[]);
  await assert.rejects(call('create',{...template,id:'../escape'}),/文件名/);
  await assert.rejects(call('create',{...template,id:'bad\\name'}),/文件名/);
  await assert.rejects(call('create',{...template,command:'  '}),/命令/);
  const [created]=await call('create',template);
  assert.equal(created.enabled,false);
  assert.deepEqual(await json(path.join(dir,'verify.json')),{version:1,description:'',name:template.name,
    command,trigger:template.trigger,requires:['shell']});
  await assert.rejects(call('create',template),/已存在/);
  await write('manual',{version:1,trigger:'manual',command});
  await write('future',{version:2,trigger:'manual',command});
  await write('unknown',{version:1,trigger:'manual',command,requires:['shell','browser']});
  await write('.ignored',{version:1,trigger:'manual',command});
  await fs.writeFile(path.join(dir,'bad.json'),'{');
  await fs.mkdir(path.join(dir,'folder.json'));
  const items=Object.fromEntries((await call('list')).map(item=>[item.id,item]));
  assert.equal(items['.ignored'],undefined);
  assert.equal(items.manual.name,'manual');
  assert.match(items.future.error,/版本/);
  assert.match(items.unknown.error,/shell/);
  assert.match(items.bad.error,/JSON/);
  assert.match(items.folder.error,/普通/);
  await assert.rejects(call('enable',{id:'manual',enabled:true,command}),/手动/);
  await call('enable',{id:'verify',enabled:true,command});
  await f.reopen();
  assert.equal((await call('list')).find(e=>e.id==='verify').enabled,true);
  assert.deepEqual(Object.keys(f.ws.state().projects[0]).sort(),['id','name']);
  await write('verify',{version:1,...template,command:'echo changed'});
  const changed=(await call('list')).find(e=>e.id==='verify');
  assert.ok(!changed.enabled && changed.changed);
  await assert.rejects(call('enable',{id:'verify',enabled:true,command}),/改变/);
});

test('afterChanges runs before merge on a disposable candidate, failures preserve merge and undo', async t=>{
  const {f,enable,submit}=await setup(t);
  const {ws,folder}=f;
  await fs.writeFile(path.join(folder,'check.cjs'),[
    "const fs=require('node:fs');",
    "console.log(fs.readFileSync('sample.txt','utf8'), fs.readFileSync("+JSON.stringify(path.join(folder,'sample.txt'))+",'utf8'));",
    "fs.writeFileSync('sample.txt','should not merge'); fs.writeFileSync('artifact','temporary');",
    "console.error('stderr'); process.exitCode=9;"
  ].join('\n'));
  await enable();
  await enable({id:'z-second',command:node+'-e "console.log(require(\'node:fs\').readFileSync(\'sample.txt\',\'utf8\'))"'});
  const [turn]=await finished(ws,submit('candidate',{auto:true}));
  const [a,b]=turn.verifications;
  assert.equal(a.state,'failed');
  assert.equal(a.exitCode,9);
  assert.match(a.output,/candidate initial/);
  assert.match(a.output,/stderr/);
  assert.equal(b.state,'passed');
  assert.equal(b.output.trim(),'candidate');
  assert.ok(a.started<=a.ended && b.started>=a.ended);
  assert.equal(turn.status,'已合并');
  assert.equal(await read(path.join(folder,'sample.txt')),'candidate');
  await missing(path.join(folder,'artifact'));
  await missing(path.join(ws.files.job(turn.id),'checks',a.id,'temp'));
  const publicTurn=ws.conversation(turn.sid).turns[0];
  assert.equal(publicTurn.projectWorkflows,undefined);
  assert.equal(publicTurn.verifications.length,2);
  await ws.workflows.afterChanges(ws.data.projects[0],turn,new AbortController().signal);
  assert.equal(turn.verifications.length,2);
  await ws.action(turn.id,'undo');
  assert.equal(await read(path.join(folder,'sample.txt')),'initial');
});

test('accepted queue keeps its own configuration, changes and deletions affect future submissions only', async t=>{
  const {f,dir,write,enable,call,submit}=await setup(t,"console.log('snapshot')");
  const {ws,official}=f, start=gate(),release=gate(),seen=[];
  const original=official.run;
  official.run=async opts=>{
    seen.push(opts);
    if (seen.length===1) { start.open(); await release.wait(opts.signal); }
    return original(opts);
  };
  await enable();
  const first=submit('first');
  await start.wait();
  const queued=submit('second',{sid:first.sids[0]});
  await write('verify',{...template,version:1,command:'echo changed'});
  const changed=submit('third',{sid:first.sids[0],projectWorkflows:[template]});
  await call('enable',{id:'verify',enabled:false});
  await fs.unlink(path.join(dir,'verify.json'));
  const deleted=submit('fourth',{sid:first.sids[0]});
  release.open();
  await finished(ws,deleted);
  const turns=[first,queued,changed,deleted].map(v=>ws.findTurn(v.jids[0]).turn);
  assert.deepEqual(turns.map(v=>v.verifications?.[0].output.trim()),['snapshot','snapshot',undefined,undefined]);
  for (const opts of seen) {
    assert.equal(opts.projectWorkflows,undefined);
    assert.ok(!JSON.stringify(opts.history).includes('check.cjs'));
  }
});

test('manual checks, replays, reruns, full log and interrupted recovery use one selected turn and project', async t=>{
  const {f,call,submit}=await setup(t,"console.log('begin'+'x'.repeat(22000)+require('node:fs').readFileSync('sample.txt','utf8'))");
  await call('create',{...template,trigger:'manual'});
  const [turn]=await finished(f.ws,submit('candidate'));
  assert.equal(turn.verifications,undefined);
  assert.equal(await read(path.join(f.folder,'sample.txt')),'initial');
  const jid=turn.id, run={jid,id:'verify',command,requestID:uid()};
  await assert.rejects(call('run',{...run,pid:await f.ws.addProject(await fs.mkdtemp(path.join(f.temp,'other')))}),/匹配/);
  const checkID=await call('run',run);
  assert.equal(await call('run',run),checkID);
  await f.ws.workflows.active.get(jid).done;
  const [row]=turn.verifications;
  assert.ok(row.truncated && row.output.trim().endsWith('candidate'));
  const log=await call('output',{jid,checkID});
  assert.ok(log.startsWith('begin') && log.trim().endsWith('candidate'));
  assert.equal(turn.status,'待合并');
  assert.equal(await read(path.join(f.folder,'sample.txt')),'initial');
  await f.reopen();
  assert.equal(await call('run',run),checkID);
  await f.ws.action(jid,'apply');
  await call('rerun',{jid,checkID,requestID:uid()});
  await f.ws.workflows.active.get(jid).done;
  const checks=f.ws.findTurn(jid).turn.verifications;
  assert.deepEqual(checks.map(v=>v.state),['passed','passed']);
  checks[1].state='running';
  await f.reopen();
  assert.deepEqual(f.ws.findTurn(jid).turn.verifications.map(v=>v.state),['passed','interrupted']);
});

test('stopping a running automatic check leaves the turn and subsequent checks usable', {timeout:15000},async t=>{
  const {f,enable,submit,call}=await setup(t,"console.log('ready'); setInterval(()=>{},1000)");
  await enable();
  const receipt=submit('candidate',{auto:true}), jid=receipt.jids[0], started=gate();
  f.ws.changed=()=>{
    if (f.ws.workflows.active.get(jid)?.row.output?.includes('ready')) started.open();
  };
  await started.wait();
  const job=f.ws.workflows.active.get(jid);
  assert.equal(f.ws.conversation(receipt.sids[0]).turns[0].canApply,false);
  await call('cancel',{jid,checkID:job.row.id});
  const [turn]=await finished(f.ws,receipt);
  assert.equal(job.row.state,'cancelled');
  assert.equal(turn.status,'已合并');
  await call('rerun',{jid,checkID:job.row.id,requestID:uid()});
  const replay=f.ws.workflows.active.get(jid);
  await call('cancel',{jid,checkID:job.row.id});
  assert.ok(!replay.controller.signal.aborted);
  await f.reopen();
  assert.equal(f.ws.findTurn(jid).turn.verifications.at(-1).state,'interrupted');
});

test('ask, no file changes and a scratch conversation never run project workflows', async t=>{
  const {f,enable,submit}=await setup(t);
  await enable();
  const [ask]=await finished(f.ws,submit('ask',{targets:[target()]}));
  f.official.run=async()=>({text:'完成'});
  const [none]=await finished(f.ws,submit('no edits'));
  const [scratch]=await finished(f.ws,submit('scratch',{pid:'scratch'}));
  for (const turn of [ask,none,scratch]) assert.equal(turn.verifications,undefined);
});

test('shell preserves multiline text and separates Windows scripts from user paths',()=>{
  const script='echo first\necho second';
  const windows=shell('C:\\测试 路径\\jobs\\123',script,'win32');
  assert.equal(windows.script,'C:\\测试 路径\\jobs\\workflow.cmd');
  assert.equal(windows.args.at(-1),'..\\workflow.cmd');
  assert.match(windows.body,/echo first\r\necho second/);
  assert.deepEqual(shell('/tmp/job',script,'linux'),{file:'/bin/sh',args:['-c',script]});
});

test('deletion-only candidates and invalid patch journals never write the project', async t=>{
  const {f,call,submit,enable}=await setup(t,"console.log(require('node:fs').existsSync('sample.txt')?'present':'deleted')");
  const {ws,official,folder}=f;
  const edit=official.run;
  official.run=async ({cwd})=>{await fs.unlink(path.join(cwd,'sample.txt'));return {text:'删除'};};
  await enable();
  const [removed]=await finished(ws,submit('remove'));
  assert.equal(removed.verifications[0].output.trim(),'deleted');
  assert.equal(await read(path.join(folder,'sample.txt')),'initial');
  official.run=edit;
  await call('enable',{id:'verify',enabled:false});
  const [corrupt]=await finished(ws,submit('change'));
  assert.equal(corrupt.verifications,undefined);
  await fs.writeFile(path.join(ws.files.job(corrupt.id),'result','sample.txt'),'different');
  await call('run',{jid:corrupt.id,id:'verify',command,requestID:uid()});
  await ws.workflows.active.get(corrupt.id).done;
  assert.equal(corrupt.verifications[0].state,'error');
  assert.match(corrupt.verifications[0].output,/补丁/);
  assert.equal(await read(path.join(folder,'sample.txt')),'initial');
});

test('phone submissions use the desktop selection only and do not receive pending definitions', async t=>{
  const {f,pid,enable}=await setup(t,"console.log('chosen')");
  await enable();
  const send=body('mobile',{pid,targets:[target('alpha','edit')],requestID:uid(),
    projectWorkflows:[{...template,command:'echo replaced'}]});
  const device=uid(), receipt=await f.ws.mobile('POST','/send',send,device);
  const [turn]=await finished(f.ws,receipt);
  assert.deepEqual(await f.ws.mobile('POST','/send',send,device),receipt);
  const {turns}=await f.ws.mobile('GET','/session?id='+turn.sid,{},device);
  assert.equal(turns.length,1);
  assert.equal(turns[0].projectWorkflows,undefined);
  assert.equal(turns[0].verifications.length,1);
  assert.equal(turns[0].verifications[0].requestID,undefined);
  assert.equal(turns[0].verifications[0].output.trim(),'chosen');
});

test('plain workflow folders and files cannot be silently replaced by links', {skip:process.platform==='win32'},async t=>{
  const {f,call,dir}=await setup(t);
  assert.equal(await call('folder'),await fs.realpath(dir));
  const external=path.join(f.temp,'other');
  await fs.mkdir(external);
  const other=path.join(external,'verify.json');
  await fs.writeFile(other,JSON.stringify({version:1,...template}));
  await fs.symlink(other,path.join(dir,'verify.json'));
  assert.match((await call('list'))[0].error,/普通/);
  await fs.rm(dir,{recursive:true});
  await fs.symlink(external,dir,'dir');
  await assert.rejects(call('create',{...template,id:'another'}),/普通/);
  await missing(path.join(external,'another.json'));
});

test('the turn badge remembers failed workflows until that specific workflow is rerun',async()=>{
  const {workflowState}=await import('../renderer/project-workflows.mjs');
  const t={verifications:[{workflowID:'a',state:'failed'},{workflowID:'b',state:'passed'}]};
  assert.equal(workflowState(t),'failed');
  t.verifications.push({workflowID:'a',state:'running'});
  assert.equal(workflowState(t),'running');
  t.verifications.at(-1).state='passed';
  assert.equal(workflowState(t),'passed');
});
