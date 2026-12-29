'use strict';
const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const {promptTemplates,renderTemplate} = require('../lib/prompt-templates.cjs');
const cases = require('../../Tests/prompt-cases.json');

async function fixture(t) {
  const root=await fs.mkdtemp(path.join(os.tmpdir(),'liny-prompts-'));
  t.after(()=>fs.rm(root,{recursive:true,force:true}));
  const project=path.join(root,'project'), home=path.join(root,'home');
  await Promise.all([project,home].map(folder=>fs.mkdir(folder)));
  const write=async (relative,body,folder=project)=>{
    const file=path.join(folder,relative);
    await fs.mkdir(path.dirname(file),{recursive:true});
    await fs.writeFile(file,body);
    return file;
  };
  const request=(options={})=>promptTemplates([{id:'p',folder:project}],{pid:'p',...options},home);
  return {root,home,project,write,request};
}

test('prompt arguments follow shared quotes, slices, defaults and single-pass examples',()=>{
  assert.ok(cases.length);
  for (const {template,args,expected} of cases) assert.equal(renderTemplate(template,args),expected,template);
});

test('only single-line slash prefixes activate completion, file paths are allowed in arguments',async()=>{
  const {promptQuery,promptMatches}=await import('../renderer/prompt-menu.mjs');
  for (const input of ['plain text',' //','//server','/usr/bin','/a\\b','/abc\n','/abc\narg','/ review',' /x'])
    assert.equal(promptQuery(input),null,input);
  assert.deepEqual(promptQuery('/'),{prefix:'/',args:''});
  assert.deepEqual(promptQuery('/Skill:审查   "A  B"  src/x.js'),{prefix:'/skill:审查',args:'"A  B"  src/x.js'});
  const data=['/ReviewAll','/skill:Review','/review'].map(command=>({command}));
  assert.deepEqual(promptMatches(data,'/review'),[data[2],data[0]]);
  assert.deepEqual(promptMatches(data,'/skill:re'),[data[1]]);
  assert.deepEqual(promptMatches(data,'/none'),[]);
});

test('project then personal scopes, metadata-only rows, case-insensitive precedence and explicit skills',async t=>{
  const {home,write,request}=await fixture(t);
  await write('.liny/prompts/review.md','\ufeff---\r\nname: other\r\ndescription: "检查项目"\r\nargument-hint: <文件>\r\n---\r\n\r\n    检查 $1  \r\n\r\n');
  await write('.pi/prompts/REVIEW.md','次选');
  await write('.pi/prompts/pi.md','Pi 模板');
  await write('.liny/skills/local/SKILL.md',"---\nname: 'review'\ndescription: 审查\n---\n保留 $1");
  await write('.pi/skills/review/SKILL.md','隐藏的副本');
  await write('.agents/skills/plan/SKILL.md','\n分步规划\n后续正文');
  await write('.liny/prompts/REVIEW.md','个人模板',home);
  await write('.pi/agent/prompts/else.md','附加参数',home);
  await write('.pi/agent/skills/user/SKILL.md','个人技能 $@',home);
  await write('.agents/skills/note/SKILL.md','个人备注',home);
  await write('.liny/prompts/子目录/file.md','不递归');
  await write('.liny/prompts/two words.md','不支持空白');
  await write('.liny/prompts/.hidden.md','隐藏');
  await write('.liny/skills/invalid/SKILL.md','---\nname: bad/name\n---\n无效');
  await write('.liny/prompts/binary.md',Buffer.from([0,1]));
  const list=await request();
  assert.deepEqual(list.map(row=>row.command),
    ['/review','/pi','/skill:review','/skill:plan','/else','/skill:user','/skill:note']);
  assert.equal(list[0].description,'检查项目');
  assert.equal(list[0].hint,'<文件>');
  assert.equal(list[3].description,'分步规划');
  assert.match(list[4].source,/个人/);
  assert.doesNotMatch(JSON.stringify(list),/保留 \$1|后续正文|    检查/);
  assert.equal(await request({id:list[0].id,args:'"文件 A"'}),'    检查 文件 A  ');
  assert.equal(await request({id:list[2].id,args:'"文件 A"'}),'技能：review（项目目录 .liny/skills/local）\n\n保留 $1\n\n"文件 A"');
  assert.equal(await request({id:list[4].id,args:'"文件 A"'}),'附加参数\n\n"文件 A"');
  assert.equal(await request({id:list[5].id}),'技能：user（个人）\n\n个人技能 $@');
  assert.deepEqual((await request({pid:'scratch'})).map(row=>row.command),
    ['/REVIEW','/else','/skill:user','/skill:note']);
});

test('expansion refreshes the original body and cannot silently switch scopes, projects or commands',async t=>{
  const {home,write,request}=await fixture(t);
  const file=await write('.liny/prompts/draft.md','旧内容');
  await write('.liny/prompts/draft.md','同名个人模板',home);
  const skill=await write('.liny/skills/example/SKILL.md','文本');
  const [row,item]=await request();
  await fs.writeFile(file,'新内容');
  assert.equal(await request({id:row.id}),'新内容');
  await fs.writeFile(skill,'---\nname: new\n---\n新名称');
  await assert.rejects(request({id:item.id}),/重新选择/);
  await fs.unlink(file);
  await assert.rejects(request({id:row.id}),/重新选择/);
  await assert.rejects(request({id:row.id,pid:'scratch'}),/重新选择/);
  await assert.rejects(request({pid:'unknown',folder:home}),/项目/);
  await assert.rejects(request({id:{origin:'../../file',command:'/draft'}}),/重新选择/);
});

test('metadata is bounded and incomplete frontmatter stays visible, expansion reads the entire body',async t=>{
  const {write,request}=await fixture(t);
  const body='---\rname: 保留\r\r正文\r'+'文'.repeat(6000)+'结束';
  await write('.liny/prompts/long.md',body);
  const [row]=await request();
  assert.doesNotMatch(JSON.stringify(row),/结束/);
  assert.equal(await request({id:row.id}),body.replaceAll('\r','\n'));
});

test('linked files, nested folders and replaced source folders do not cross the project boundary',async t=>{
  const {root,project,write,request}=await fixture(t);
  const outside=path.join(root,'outside');
  const target=await write('test.md','外部内容',outside);
  const file=await write('.liny/prompts/test.md','本地内容');
  const [row]=await request();
  const dir=path.dirname(file);
  await fs.rm(dir,{recursive:true});
  await fs.symlink(outside,dir,'junction');
  await fs.symlink(outside,path.join(project,'.pi'),'junction');
  assert.deepEqual(await request(),[]);
  await assert.rejects(request({id:row.id}),/重新选择/);
  if (process.platform==='win32') return; // File symlinks may require Developer Mode.
  await fs.unlink(dir);
  await fs.mkdir(dir);
  await fs.symlink(target,file);
  await fs.mkdir(path.join(project,'.liny/skills'));
  await fs.symlink(outside,path.join(project,'.liny/skills/linked'));
  await fs.writeFile(path.join(outside,'SKILL.md'),'外部技能');
  assert.deepEqual(await request(),[]);
});

test('empty results keep the original command, including a missing required argument',async t=>{
  const {write,request}=await fixture(t);
  await write('.liny/prompts/input.md','$1');
  await write('.liny/prompts/blank.md','---\ndescription: 空模板\n---\n   ');
  await write('.liny/skills/invalid/SKILL.md','---\nname: invalid:name\n---\n不显示');
  const list=await request();
  assert.equal(list.length,2);
  await assert.rejects(request({id:list[0].id}),/没有正文/);
  await assert.rejects(request({id:list[1].id}),/补充参数/);
});

test('delayed lists and selections stay with their original draft and never replace later input',async t=>{
  const {bindPromptMenu}=await import('../renderer/prompt-menu.mjs');
  const observer=global.ResizeObserver;
  global.ResizeObserver=class { observe() {} disconnect() {} };
  t.after(()=>{global.ResizeObserver=observer;});
  const element=()=>({
    style:{},isConnected:true,hidden:true,children:[],
    replaceChildren(...rows){ this.children=rows; },
    setAttribute(){},removeAttribute(){},scrollIntoView(){},addEventListener(){},
    closest(){ return this; },getRootNode(){ return {activeElement:this}; },
    getBoundingClientRect(){ return {top:0,bottom:200}; }
  });
  const nodes={prompt:element(),'prompt-menu':element(),'prompt-options':element()};
  const field=nodes.prompt, menu=nodes['prompt-menu'];
  menu.parentElement=element();
  const calls=[];
  let draft='first', filled=0;
  const binding=bindPromptMenu({$:name=>nodes[name], el:element, owner:()=>({pid:'p',draft}),
    notify:assert.fail, changed:()=>{++filled;},
    call:(_op,body)=>new Promise(resolve=>calls.push({body,resolve}))});
  field.value='ordinary input';
  await binding.update();
  assert.equal(calls.length,0);
  field.value='/x';
  const first=binding.update();
  draft='second';
  const second=binding.update();
  calls[0].resolve([{id:1,command:'/x',source:'旧记录'}]);
  await first;
  assert.equal(menu.hidden,true);
  calls[1].resolve([{id:2,command:'/x',source:'新记录'}]);
  await second;
  assert.equal(menu.hidden,false);
  assert.equal(binding.keydown({key:'Enter'}),false);
  assert.equal(binding.keydown({key:'Tab',preventDefault(){}}),true);
  assert.equal(calls[2].body.id,2);
  field.value='new text';
  await binding.update();
  field.value='/x'; // Identical text is still a new edit.
  calls[2].resolve('不应填入');
  await new Promise(resolve=>setImmediate(resolve));
  assert.equal(field.value,'/x');
  assert.equal(filled,0);
});
