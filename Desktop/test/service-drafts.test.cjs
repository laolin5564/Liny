'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const {ServiceDrafts,addModelIDs,modelOptions,canChooseFast,restoreDirectory} = require('../renderer/service-drafts.mjs');

test('missing, mixed or stale directory hints require a full state',()=>{
  const original={providersTag:'first',providers:[{id:'a'}],sources:[{id:'a'}]};
  const empty={providersTag:'first',providers:[],sources:[]};
  assert.equal(restoreDirectory(empty,original),empty);
  const partial={...empty,providersUnchanged:true};
  for (const missing of [null,{}, {...original,providersTag:'other'},
    {...original,sources:null}, {...original,providers:undefined}]) {
    assert.equal(restoreDirectory(partial,missing),null);
  }
  for (const fields of [{providersUnchanged:1},{providers:[{id:'b'}]},{sources:[{}]},
    {providers:null},{sources:null},{providersTag:undefined}]) {
    assert.equal(restoreDirectory({...partial,...fields},original),null);
  }
  assert.deepEqual(restoreDirectory(partial,original),original);
  assert.deepEqual(partial.sources,[]);
});

const url='https://cloud.invalid/v1', local='http://127.0.0.1:8910';
const blank={key:'',available:[],filter:'',clear:false};
const form={id:'custom',baseURL:url,protocol:'openai',apiKey:'fixture-only'};

test('a pasted list preserves exact model IDs and an existing default',()=>{
  const current=['org/A:latest','test'];
  assert.deepEqual(addModelIDs(current,'org/a:latest，org/A:latest\r\nnext[1m]；test、a+b,s@v2 ; '),
    [...current,'org/a:latest','next[1m]','a+b','s@v2']);
  assert.deepEqual(current,['org/A:latest','test']);
});

test('a malformed paste identifies its position and leaves the existing model selection intact',()=>{
  const initial=Object.freeze(['saved']);
  for (const value of ['path//name','name?query','../bad','name/./tag','name/','-model']) {
    assert.throws(()=>addModelIDs(initial,'saved,one，'+value+';other'),/第 3 个/);
  }
  assert.throws(()=>addModelIDs(initial,' ，、\n'),/模型 ID/);
  assert.deepEqual(addModelIDs(initial,'saved；one,Two,one'),['saved','one','Two']);
});

test('Fast appears for selected Codex only, including parallel and unknown models',()=>{
  const catalog={supportsCodexFast:true,defaultModel:'minimal',models:[
    {id:'minimal',supportsFast:false},{id:'fast',supportsFast:true},{id:'legacy'}
  ]};
  const other={provider:'custom',model:'fast'},pick=model=>({provider:'codex',model});
  assert.equal(canChooseFast(catalog,[other]),false);
  assert.equal(canChooseFast(catalog,[pick('')]),false);
  assert.equal(canChooseFast(catalog,[other,pick('minimal')]),false);
  assert.equal(canChooseFast(undefined,[pick('fast')]),false);
  for (const model of ['fast','legacy','manual'])
    assert.equal(canChooseFast(catalog,[other,pick(model)]),true);
});

test('model choices keep manual CLI IDs and rank literal IDs ahead of shared display names',()=>{
  const models=[{id:'Org/m-1',title:'A'},{id:'org/m-1',title:'A'}];
  const provider={kind:'cli',title:'Shared',id:'agent-17',models,defaultModel:'org/m-1'};
  assert.deepEqual(modelOptions(provider,'other').map(m=>m.id),['','other','Org/m-1','org/m-1']);
  assert.deepEqual(modelOptions(provider,'','org/m-1').map(m=>m.id),['org/m-1','','Org/m-1']);
  assert.equal(modelOptions(provider,'','agent-17').length,3);
  assert.deepEqual(modelOptions({...provider,kind:'api'},'other').map(m=>m.id),['','Org/m-1','org/m-1']);
});

test('switches keep typed keys and catalogue filters scoped to the exact service and preset', () => {
  const edits=new ServiceDrafts();
  const go=(address,state=blank,protocol='openai',slot='custom')=>edits.switchEndpoint(slot,protocol,address,state);
  const cloud={...blank,key:form.apiKey,available:[{id:'cloud-model'}],filter:'cloud'};
  const other={...blank,key:'other-fixture'};
  assert.deepEqual(go(url),{});
  assert.equal(go(' '+url+'/// ',cloud),null);
  assert.deepEqual(go(local,cloud),{});
  assert.equal(edits.endpoints.size,1);
  assert.deepEqual(go(url,blank,'anthropic'),{});
  assert.deepEqual(go(url,other,'openai','deepseek'),{});
  assert.deepEqual(go(url+'/proxy'),{});
  assert.deepEqual(go(url),cloud);
  assert.deepEqual(go(url,cloud,'anthropic'),other);
  assert.deepEqual(go(url,blank),cloud);
  go(local);
  assert.deepEqual(go(url),{});
});

test('a late create receipt applies only to the saved form, even if another preset reuses its ID', () => {
  const edits=new ServiceDrafts();
  edits.didSave('custom',form,form.id);
  assert.deepEqual(edits.profile('custom',' custom '),{id:form.id,baseURL:url,protocol:'openai',hasKey:true});
  assert.equal(edits.profile('deepseek',form.id),undefined);
  assert.equal(edits.profile('custom','another'),undefined);
  assert.ok(!JSON.stringify(edits.profile('custom',form.id)).includes(form.apiKey));
});

test('successive edits distinguish a reused, removed, replaced and local empty key',()=>{
  const edits=new ServiceDrafts({...form,apiKey:'',hasKey:true});
  const commit=change=>{
    edits.didSave('custom',{...form,apiKey:'',...change},form.id);
    return edits.profile('custom',form.id).hasKey;
  };
  assert.ok(commit({baseURL:url+'/'}));
  assert.equal(commit({clearKey:true}),false);
  assert.ok(commit({apiKey:form.apiKey}));
  assert.equal(commit({protocol:'gemini'}),false);
  assert.ok(commit({apiKey:form.apiKey}));
  assert.equal(commit({baseURL:local}),false);
});
