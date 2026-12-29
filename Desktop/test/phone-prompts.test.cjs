'use strict';
const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const {phonePrompts} = require('../lib/phone-prompts.cjs');

async function fixture(t) {
  const root=await fs.mkdtemp(path.join(os.tmpdir(),'liny-phone-prompts-'));
  t.after(()=>fs.rm(root,{recursive:true,force:true}));
  const project=path.join(root,'project'), other=path.join(root,'other');
  const home=path.join(root,'home'), bundled=path.join(root,'bundled');
  await Promise.all([project,other,home,bundled].map(folder=>fs.mkdir(folder)));
  const write=async (relative,body,folder=project)=>{
    const file=path.join(folder,relative);
    await fs.mkdir(path.dirname(file),{recursive:true});
    await fs.writeFile(file,body);
    return file;
  };
  const data={
    projects:[{id:'p',folder:project},{id:'q',folder:other}],
    sessions:[{id:'s',pid:'p'},{id:'free',pid:'scratch'},{id:'old',pid:'p',archived:true}]
  };
  const list=async (pid='p',sid='')=>(await phonePrompts(data,'/prompts',{pid,sid},bundled,home)).items;
  const expand=(row,options={})=>phonePrompts(data,'/prompt',
    {pid:'p',sid:'',id:row.id,version:row.version,args:'',...options},bundled,home);
  return {root,project,other,home,bundled,data,write,list,expand};
}

test('new and continued tasks list the same project resources and expand the selected one',async t=>{
  const {home,bundled,write,list,expand}=await fixture(t);
  await write('.liny/prompts/review.md','---\ndescription: 检查项目\nargument-hint: <文件>\n---\n检查 $1');
  await write('.liny/skills/triage/SKILL.md','---\ndescription: 定位问题\n---\n先复现');
  await write('.liny/prompts/note.md','---\ndescription: 备注\n---\n个人 $@',home);
  await write('prompts/handoff.md','---\ndescription: 交接\n---\n内置 $@',bundled);
  await write('prompts/review.md','被项目模板覆盖',bundled);
  const items=await list();
  assert.deepEqual(items.map(row=>[row.command,row.kind]),
    [['/review','prompt'],['/skill:triage','skill'],['/note','prompt'],['/handoff','prompt']]);
  assert.deepEqual(items.map(row=>row.source),
    ['项目 · .liny/prompts/review.md','项目 · .liny/skills/triage','个人 · .liny/prompts/note.md','Liny 内置']);
  assert.equal(items[0].description,'检查项目');
  assert.equal(items[0].hint,'<文件>');
  assert.deepEqual(await list('p','s'),items); // Identifiers can be recomputed.
  for (const sid of ['','s']) {
    assert.deepEqual(await expand(items[0],{sid,args:'"文件 A"'}),{text:'检查 文件 A'});
    assert.deepEqual(await expand(items[1],{sid,args:'日志'}),
      {text:'技能：triage（项目目录 .liny/skills/triage）\n\n先复现\n\n日志'});
    assert.deepEqual(await expand(items[3],{sid,args:'甲 乙'}),{text:'内置 甲 乙'});
  }
  for (const sid of ['','free']) {
    const free=await list('scratch',sid);
    assert.deepEqual(free.map(row=>row.command),['/note','/handoff','/review']);
    assert.deepEqual(await expand(free[0],{pid:'scratch',sid,args:'x'}),{text:'个人 x'});
  }
});

test('the directory exposes only string fields, without absolute paths or template bodies',async t=>{
  const {root,home,bundled,write,list}=await fixture(t);
  await write('.liny/prompts/a.md','---\ndescription: 甲\n---\n秘密正文甲');
  await write('.liny/skills/b/SKILL.md','---\ndescription: 乙\n---\n秘密正文乙');
  await write('.liny/prompts/c.md','---\ndescription: 丙\n---\n秘密正文丙',home);
  await write('prompts/d.md','---\ndescription: 丁\n---\n秘密正文丁',bundled);
  await write('.liny/prompts/long.md','😀'.repeat(300)+'结尾');
  const items=await list();
  assert.equal(items.length,5);
  for (const row of items) {
    assert.deepEqual(Object.keys(row).sort(),['command','description','hint','id','kind','source','version']);
    assert.ok(Object.values(row).every(value=>typeof value==='string'));
    assert.match(row.id,/^[0-9a-f]{64}$/);
    assert.match(row.version,/^[0-9a-f]{64}$/);
  }
  const text=JSON.stringify(items);
  assert.ok(!text.includes(JSON.stringify(root).slice(1,-1)));
  assert.doesNotMatch(text,/秘密正文|结尾/);
  assert.equal(items.find(row=>row.command==='/long').description,'');
});

test('size, modification time, rename and removal each invalidate an old choice',async t=>{
  const {write,list,expand}=await fixture(t);
  const at=new Date('2026-01-02T03:04:05Z'), later=new Date('2026-01-02T03:04:06Z');
  const header='---\ndescription: 固定\n---\n';
  const file=await write('.liny/prompts/draft.md',header+'旧');
  await fs.utimes(file,at,at);
  const [first]=await list();
  await fs.writeFile(file,header+'新内容');
  await fs.utimes(file,at,at); // Only the size differs.
  await assert.rejects(expand(first),/已变化/);
  const [second]=await list();
  assert.equal(second.id,first.id);
  assert.deepEqual(await expand(second),{text:'新内容'});
  await fs.utimes(file,later,later); // Only the time differs.
  await assert.rejects(expand(second),/已变化/);
  const [third]=await list();
  await fs.rename(file,path.join(path.dirname(file),'renamed.md'));
  await assert.rejects(expand(third),/重新选择/);
  const [fourth]=await list();
  await fs.unlink(path.join(path.dirname(file),'renamed.md'));
  await assert.rejects(expand(fourth),/重新选择/);
});

test('a new higher-priority resource invalidates the hidden one instead of replacing it',async t=>{
  const {home,write,list,expand}=await fixture(t);
  await write('.liny/prompts/review.md','个人',home);
  const [personal]=await list();
  const file=await write('.liny/prompts/REVIEW.md','项目');
  await assert.rejects(expand(personal),/重新选择/);
  const [own]=await list();
  assert.notEqual(own.id,personal.id);
  assert.deepEqual(await expand(own),{text:'项目'});
  await fs.unlink(file);
  await assert.rejects(expand(own),/重新选择/);
});

test('choices cannot cross projects, sessions or a re-registered folder',async t=>{
  const {other,home,data,write,list,expand}=await fixture(t);
  await write('.liny/prompts/same.md','甲');
  await write('.liny/prompts/same.md','乙',other);
  await write('.liny/prompts/shared.md','个人',home);
  const [mine,shared]=await list();
  const [theirs]=await list('q');
  assert.notEqual(mine.id,theirs.id);
  await assert.rejects(expand(mine,{pid:'q'}),/重新选择/);
  await assert.rejects(expand(shared,{pid:'q'}),/重新选择/);
  await assert.rejects(expand(shared,{pid:'scratch'}),/重新选择/);
  await assert.rejects(expand(mine,{version:theirs.version}),/已变化/);
  await assert.rejects(expand(theirs,{pid:'q',sid:'s'}),/不在这个项目/);
  await assert.rejects(list('scratch','s'),/不在这个项目/);
  data.projects[0].folder=other;
  await assert.rejects(expand(mine),/重新选择/);
  data.projects.shift();
  await assert.rejects(list(),/项目已变更/);
  await assert.rejects(expand(mine),/项目已变更/);
});

test('archived or missing sessions are rejected, including changes during a request',async t=>{
  const {data,write,list,expand}=await fixture(t);
  await write('.liny/prompts/a.md','正文');
  const [row]=await list('p','s');
  await assert.rejects(list('p','old'),/已归档/);
  await assert.rejects(expand(row,{sid:'old'}),/已归档/);
  await assert.rejects(expand(row,{sid:'missing'}),/找不到对话/);
  const pending=[list('p','s'),expand(row,{sid:'s'})].map(request=>assert.rejects(request,/已归档/));
  data.sessions[0].archived=true; // Both requests are waiting for file access.
  await Promise.all(pending);
  assert.deepEqual(await expand(row),{text:'正文'});
});

test('invalid requests, supplied paths and empty expansions return readable errors',async t=>{
  const {home,bundled,data,write,list,expand}=await fixture(t);
  const file=await write('.liny/prompts/input.md','$1');
  const [row]=await list();
  const before=structuredClone(data);
  const request=(route,body)=>phonePrompts(data,route,body,bundled,home);
  for (const body of [null,undefined,{},{pid:1,sid:''},{pid:'p',sid:{}}])
    await assert.rejects(request('/prompts',body),/请确认项目/);
  await assert.rejects(request('/other',{pid:'p',sid:''}),/暂不支持/);
  for (const change of [{id:undefined},{id:{origin:file}},{version:''},{args:['x']}])
    await assert.rejects(expand(row,change),/请重新选择/);
  for (const id of [file,'../../input.md']) await assert.rejects(expand(row,{id}),/重新选择/);
  await assert.rejects(expand(row),/补充参数/);
  assert.deepEqual(await expand(row,{args:'$1'}),{text:'$1'});
  assert.deepEqual(data,before);
});
