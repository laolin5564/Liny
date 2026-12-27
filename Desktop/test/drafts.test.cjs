'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');

test('draft acknowledgements cannot clear another conversation or a newer identical prompt',async()=>{
  const {Drafts}=await import('../renderer/drafts.mjs');
  const values=new Map([['draft.first','已有草稿']]);
  const drafts=new Drafts(()=>({
    getItem:id=>values.get(id),setItem:(id,value)=>values.set(id,value),removeItem:id=>values.delete(id)
  }));
  assert.equal(drafts.read('draft.first'),'已有草稿');
  const sent=drafts.capture('draft.first');
  drafts.write('draft.second','已有草稿');
  assert.equal(sent(),true);
  assert.equal(drafts.read('draft.first'),'');
  assert.equal(drafts.read('draft.second'),'已有草稿');
  const same=drafts.capture('draft.second');
  drafts.write('draft.second','');
  drafts.write('draft.second','已有草稿');
  assert.equal(same(),false);
  assert.equal(drafts.read('draft.second'),'已有草稿');
});

test('blocked storage keeps drafts in memory and an accepted send stays successful',async()=>{
  const {Drafts}=await import('../renderer/drafts.mjs');
  const drafts=new Drafts(()=>{throw Error('quota');});
  assert.equal(drafts.read('draft.one'),'');
  drafts.write('draft.one','离线文本');
  drafts.write('draft.two','其他内容');
  assert.equal(drafts.read('draft.one'),'离线文本');
  assert.equal(drafts.capture('draft.one')(),true);
  assert.equal(drafts.read('draft.one'),'');
  assert.equal(drafts.read('draft.two'),'其他内容');
});

test('typing during initial load cannot overwrite or silently send an existing draft',async()=>{
  const {Drafts}=await import('../renderer/drafts.mjs');
  const values=new Map([['draft.a','原来的\n草稿'],['draft.b','其他内容']]);
  const store=()=>({
    getItem:id=>values.get(id),setItem:(id,value)=>values.set(id,value),removeItem:id=>values.delete(id)
  });
  const opened=new Drafts(store);
  assert.equal(opened.restore('draft.a','刚输入'),'刚输入');
  assert.deepEqual(opened.alternates('draft.a'),['原来的\n草稿']);
  const restarted=new Drafts(store);
  assert.equal(restarted.restore('draft.a'),'刚输入');
  assert.equal(restarted.restore('draft.b'),'其他内容');
  assert.deepEqual(restarted.alternates('draft.b'),[]);
  const clear=restarted.capture('draft.a');
  assert.equal(restarted.swap('draft.a','刚输入'),'原来的\n草稿');
  assert.equal(clear(),false);
  assert.equal(restarted.read('draft.a'),'原来的\n草稿');
  assert.deepEqual(restarted.alternates('draft.a'),['刚输入']);
  assert.equal(restarted.capture('draft.a')(),true);
  assert.equal(restarted.swap('draft.a',''),'刚输入');
  assert.deepEqual(restarted.alternates('draft.a'),[]);
  assert.equal(restarted.restore('draft.a','刚输入'),'刚输入');
  assert.deepEqual(restarted.alternates('draft.a'),[]);
});
