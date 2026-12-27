'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {TranscriptWindow}=require('../renderer/transcript.mjs');

const history=count=>Array.from({length:count},(_,i)=>({id:'turn-'+i,answer:'回复 '+i}));

test('large conversations open at the latest page and reveal distant hits directly',()=>{
  const turns=history(12000),page=new TranscriptWindow();
  page.sync('a',turns);
  assert.equal(page.visible.length,24);
  assert.equal(page.visible.at(-1),turns.at(-1));
  assert.equal(page.older,11976);
  assert.equal(page.newer,0);
  assert.equal(page.reveal('turn-500'),true);
  assert.equal(page.visible.length,24);
  assert.equal(page.visible[8],turns[500]);
  assert.equal(page.reveal('missing'),false);
  assert.equal(page.visible[8],turns[500]);
  turns[11999]={id:'turn-11999', answer:'更新后的回复'};
  assert.equal(page.includes(11999),false);
  page.latest();
  assert.equal(page.visible.at(-1).answer,'更新后的回复');
  assert.equal(page.reveal('turn-0'),true);
  assert.equal(page.older,0);
  assert.equal(page.visible[0],turns[0]);
});

test('paging in both directions preserves row identities and never skips or duplicates turns',()=>{
  const turns=history(303),page=new TranscriptWindow();
  page.sync('a',turns);
  page.reveal('turn-101');
  const anchor=page.visible[8];
  while (page.older) page.extend(true);
  while (page.newer) page.extend(false);
  assert.deepEqual(page.visible,turns);
  assert.equal(page.visible[101],anchor);
  page.sync('a',[...turns,{id:'next'}]);
  assert.equal(page.visible.at(-1).id,'next');
  assert.equal(page.visible[101],anchor);
  page.sync('a',turns,true);
  assert.equal(page.visible.length,24);
});

test('a historical page keeps both edges on refresh, and session changes reset the range',()=>{
  const turns=history(500),page=new TranscriptWindow();
  page.sync('old',turns);
  page.reveal('turn-100');
  const visible=page.visible;
  page.sync('old',[{id:'earlier'},...turns,{id:'newer'}]);
  assert.deepEqual(page.visible,visible);
  page.sync('next',turns);
  assert.equal(page.newer,0);
  assert.equal(page.older,476);
  page.sync('next',turns.slice(0,5));
  assert.deepEqual(page.visible,turns.slice(0,5));
  page.sync('',[]);
  assert.deepEqual(page.visible,[]);
  assert.equal(page.newer,0);
  assert.equal(page.older,0);
});

test('a refreshed historical page keeps its interior when both boundary turns disappear',()=>{
  const turns=history(500),page=new TranscriptWindow();
  page.sync('a',turns);
  page.reveal('turn-100');
  const before=page.visible;
  const refreshed=turns.filter(turn=>turn!==before[0] && turn!==before.at(-1));
  page.sync('a',refreshed);
  assert.deepEqual(page.visible,before.slice(1,-1));
  assert.ok(page.newer>0);
  page.extend(false);
  assert.deepEqual(page.visible,refreshed.slice(92,138));
  page.sync('a',turns.slice(300));
  assert.deepEqual(page.visible,turns.slice(-24));
});

test('stream expansion rejects missing or malformed prefixes and counts UTF-16 offsets',()=>{
  const page=new TranscriptWindow(),previous={id:'a',answer:'🌏',steps:[]};
  const update={id:'a',append:{offset:2,stepOffset:0,text:'好',steps:[],activity:'回复中'}};
  assert.equal(page.expand(previous,update).answer,'🌏好');
  assert.equal(page.expand({...previous,answer:null},update),null);
  assert.equal(page.expand({...previous,steps:null},update),null);
  assert.equal(page.expand({...previous,steps:''},update),null);
  assert.equal(page.expand(previous,{...update,append:{...update.append,offset:1}}),null);
});
