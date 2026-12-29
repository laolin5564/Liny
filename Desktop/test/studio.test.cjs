'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs/promises');
const path=require('node:path');
const {setTimeout:delay}=require('node:timers/promises');
const {uid}=require('../lib/store.cjs');
const {Studio}=require('../lib/studio.cjs');
const {payload}=require('../lib/api-protocols.cjs');
const {fixture,body,finished,target,profile}=require('./workspace-helpers.cjs');

test('four docking edges, grouping, swap, resize and back preserve unique tab identity',async()=>{
  const {edit,leaf,tabs,find,validate,edge,minimum}=await import('../renderer/layout.mjs');
  const base=leaf('home');
  assert.deepEqual([[0,.5],[1,.3],[.3,0],[.3,1],[.5,.5]].map(([x,y])=>edge(x,y)),['left','right','top','bottom','group']);
  const split=edit(edit(base,'b','home','right'),'c','b','bottom');
  split.ratio=.4;
  assert.ok(validate(split));
  assert.deepEqual(minimum(split),[585,495]);
  const swapped=edit(split,'b','home','swap');
  assert.deepEqual(tabs(swapped),['b','home','c']);
  assert.equal(swapped.ratio,.4);
  const grouped=edit(swapped,'c','b','group');
  assert.deepEqual(find(grouped,'b'),{tabs:['b','c'],active:'c'});
  assert.deepEqual(tabs(split),['home','b','c']);
  assert.equal(validate({tabs:['home','home'],active:'home'}),false);
  assert.deepEqual(edit(edit(grouped,'b','b','close'),'c','c','close'),base);
});

test('separate pane streams and image payloads keep the selected desktop conversation',async t=>{
  const calls=[];
  const {ws,folder}=await fixture(t,{api:{run:async opts=>{calls.push(opts);return {text:opts.images[0]};}}});
  const pid=await ws.addProject(folder);
  await ws.refresh();
  await ws.put({...profile,apiKey:'fixture-key'});
  const submissions=['AA==','AQ==','Ag=='].map((data,i)=>ws.submit(body('相同文字',{
    pid,detached:!!i,images:['data:image/png;base64,'+data],targets:[target('custom')]})));
  await Promise.all(submissions.map(batch=>finished(ws,batch)));
  assert.equal(calls.length,3);
  assert.equal(new Set(calls.map(c=>c.cwd)).size,3);
  for(const batch of submissions){
    const state=ws.desktopState({paneSession:batch.sids[0]});
    assert.equal(state.current.session.id,batch.sids[0]);
    assert.equal(state.current.turns[0].imageCount,1);
  }
  assert.equal(ws.desktopState().selected,submissions[0].sids[0]);
  assert.equal(ws.desktopState({paneSession:''}).current,null);
  assert.throws(()=>ws.submit(body('图',{images:['file:///bad']})),/图片/);
  const row={role:'user',content:'图片',images:['data:image/png;base64,AQ==']};
  const packet=protocol=>payload({protocol},'model',[row],[]).body;
  assert.equal(packet('openai').messages[0].content[1].image_url.url,row.images[0]);
  assert.equal(packet('anthropic').messages[0].content[1].source.media_type,'image/png');
  assert.deepEqual(packet('gemini').contents[0].parts[1].inlineData,{mimeType:'image/png',data:'AQ=='});
});

test('versioned project edits detect races, missing or binary files and isolate proposal edits',async t=>{
  const {ws,folder}=await fixture(t);
  const pid=await ws.addProject(folder),studio=new Studio(ws,()=>{});
  const rel='文件.ts',file=path.join(folder,rel);
  const run=(action,extra)=>studio.dispatch({action,pid,path:rel,...extra});
  await fs.writeFile(file,'一\r\n二\n三\r\n',{mode:0o755});
  assert.deepEqual(await run('list'),[rel]);
  const {text,version}=await run('read');
  assert.equal(text,'一\r\n二\n三\r\n');
  const [first,second]=await Promise.all(['A','B'].map(s=>run('save',{text:s+text,version})));
  assert.equal(first.text,'A'+text);
  assert.equal(second.conflict,true);
  assert.equal(await fs.readFile(file,'utf8'),'A'+text);
  if(process.platform!=='win32')assert.equal((await fs.stat(file)).mode&0o777,0o755);
  const turn={sid:uid(),id:uid()},job=turn.id;
  const work=await ws.files.start(turn,await fs.realpath(folder));
  await fs.writeFile(path.join(work,rel),'候选');
  turn.files=await ws.files.collect(turn);
  ws.findTurn=()=>({s:{pid},turn});
  const candidate=await run('read',{job});
  await run('save',{job,version:candidate.version,text:'候选副本'});
  assert.equal((await run('read',{job})).text,'候选副本');
  assert.equal((await ws.files.pair(turn,rel))[1].toString(),'候选');
  assert.equal(await fs.readFile(file,'utf8'),'A'+text);
  await fs.writeFile(file,Buffer.of(0,0xff));
  await assert.rejects(run('read'),/UTF-8/);
  await fs.unlink(file);
  await assert.rejects(run('read'),/移走/);
  await assert.rejects(run('read',{path:'../文件.ts'}));
});

test('PTY supports terminal I/O, resize, Ctrl-C, view reattach without replay and exit code',async t=>{
  const {ws,folder}=await fixture(t);
  const pid=await ws.addProject(folder);
  const events=[],studio=new Studio(ws,event=>events.push(event));
  t.after(()=>studio.close());
  const shell=process.env.SHELL;
  if(process.platform!=='win32')process.env.SHELL='/bin/sh';
  const {id}=await studio.dispatch({action:'spawn',pid});
  if(shell)process.env.SHELL=shell;else delete process.env.SHELL;
  const run=(action,extra)=>studio.dispatch({action,pid,id,...extra});
  const win=process.platform==='win32';
  const wait=async check=>{
    for(let n=0;n<200;n++){if(await check())return;await delay(40);}
    assert.fail('Timed out waiting for a PTY event');
  };
  await run('size',{cols:104,rows:32});
  await run('input',{text:win?'echo once>>once.txt\r':"printf 'once\\n' >>once.txt; stty size; printf '中文\\n'; sleep 30\r"});
  await wait(async()=>fs.stat(path.join(folder,'once.txt')).then(s=>s.size>0,()=>false));
  if(!win){
    await wait(async()=>{const {text}=await run('attach');return text.includes('32 104')&&text.includes('中文');});
    await run('input',{text:'\x03'});
    await delay(250);
  }
  assert.deepEqual(await run('terminals'),[id]);
  assert.ok((await run('attach')).seq>0);
  await run('input',{text:'exit 7\r'});
  await wait(()=>events.some(e=>e.exit));
  assert.equal(events.at(-1).exit.exitCode,7);
  assert.equal((await fs.readFile(path.join(folder,'once.txt'),'utf8')).trim(),'once');
  assert.deepEqual(await run('terminals'),[]);
  await assert.rejects(run('attach'),/已结束/);
});

test('SSH terminal destinations stay in one argv entry and reject options and commands',()=>{
  const {sshArguments}=require('../lib/studio.cjs');
  for(const host of ['build-node','dev@host.example','dev@2001:db8::2','user@fe80::1%en0']){
    assert.deepEqual(sshArguments(host),['-t','--',host]);
  }
  for(const invalid of ['','-oProxyCommand=cmd','user@-o','host;pwd','host command','host\nid','@server',null]){
    assert.throws(()=>sshArguments(invalid),/SSH/);
  }
});

test('network mount labels follow UNC, escaped Linux paths and nested mount boundaries',()=>{
  const {networkMount}=require('../lib/studio.cjs');
  const mounts=[
    '1 2 8:1 / / rw - ext4 /dev/sda1 rw',
    '2 1 0:1 / /mnt/build\\040node rw shared:3 - fuse.sshfs dev@box:/src rw',
    '3 2 8:2 / /mnt/build\\040node/local rw - ext4 /dev/sda2 rw',
    '4 1 0:4 / /nfs rw - nfs4 box:/shared rw'
  ].join('\n');
  assert.equal(networkMount('/mnt/build node/文件.ts',mounts),true);
  assert.equal(networkMount('/mnt/build node/local/f',mounts),false);
  assert.equal(networkMount('/nfs-other/f',mounts),false);
  assert.equal(networkMount('/nfs/f',mounts),true);
  assert.equal(networkMount('\\\\host\\share\\src.ts'),true);
  assert.equal(networkMount('\\\\?\\UNC\\server\\dir\\a.ts'),true);
  assert.equal(networkMount('\\\\?\\C:\\src\\a.ts'),false);
});
