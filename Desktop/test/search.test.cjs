'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { search } = require('../lib/search.cjs');
const { RoundSearch } = require('../renderer/round-search.mjs');
const { matcher } = require('../renderer/literal.mjs');

test('round search tracks changing replies, folded steps and removals without a full scan',()=>{
  const turns=[
    {id:'a',prompt:'原问题',steps:[{body:'无关'},{body:'执行：ABC'}]},
    {id:'b',prompt:'说明',files:[{path:'abc.txt'}]},
    {id:'c',prompt:'第三轮',answer:'输出中'},
  ];
  const found=new RoundSearch('abc',turns);
  assert.deepEqual(found.rows.map(row=>[row.id,row.origin,row.step]),[['b','文件',undefined],['a','步骤',1]]);
  assert.equal(found.update(turns[2],2),false);
  for (const [index,change] of [[2,{answer:'开始 ABC'}],[1,{files:[]}],[0,{prompt:'Abc 最初的问题'}],
                                [1,{answer:'ABC 已补充'}],[2,{answer:'已更正'}]]) {
    turns[index]={...turns[index],...change};
    assert.equal(found.update(turns[index],index),true);
    assert.deepEqual(found.rows,new RoundSearch('abc',turns).rows);
  }
  const entries=new RoundSearch('',turns).rows;
  assert.deepEqual(entries.map(row=>row.id),['c','b','a']);
  assert.equal(entries.at(-1).origin,'提问');
  const long={id:'long',answer:'abc'+'文字'.repeat(500)};
  const live=new RoundSearch('abc',[long]);
  const updated={...long,answer:long.answer+'下一段'};
  assert.equal(live.update(updated,0),false);
  assert.equal(live.rows[0].value,updated.answer);
});

test('searches only visible text, taking the newest matching turn per unarchived session', async () => {
  const sessions = [
    {id:'a', turns:[{id:'a1', prompt:'海浪'}, {id:'a2', answer:'见海浪\n模型'}, {id:'a3', prompt:'风'}]},
    {id:'b', turns:[{id:'b1', prompt:'模拟海浪', answer:'海浪数据'}]},
    {id:'c', turns:[{id:'c1', files:[{path:'风'}, {path:'数据/海浪.txt'}]}]},
    {id:'d', archived:true, turns:[{id:'d1', answer:'海浪'}]},
    {id:'e', title:'海浪', turns:[{id:'e1', error:'海浪', steps:['海浪'], files:[{path:'风', diff:'海浪'}]}]},
    {id:'f', turns:[]},
  ];
  const original = structuredClone(sessions);
  assert.deepEqual(await search(sessions, ' 海浪 '), [
    {sid:'a', jid:'a2', label:'回答', snippet:'见海浪 模型', from:1, to:3},
    {sid:'b', jid:'b1', label:'提问', snippet:'模拟海浪', from:2, to:4},
    {sid:'c', jid:'c1', label:'文件', snippet:'数据/海浪.txt', from:3, to:5},
  ]);
  assert.deepEqual(await search(sessions, ' \t '), []);
  assert.deepEqual(sessions, original);
});

test('matches punctuation literally and folds case without shifting offsets', async () => {
  const answer = 'İ'.repeat(100) + 'C:\\[A+b].txt?$^{}()|*' + '尾'.repeat(100);
  const sessions = [{id:'a', turns:[{id:'a1', answer}]}];
  const [hit] = await search(sessions, 'c:\\[a+B].TXT?$^{}()|*');
  assert.ok(hit.snippet.includes('C:\\[A+b].txt?$^{}()|*'));
  assert.deepEqual(await search(sessions, '.*'), []);
});

test('results follow pinned and recently updated sessions without mutating their stored order', async () => {
  const row = (id, updated, pinned=false) => ({id, updated, pinned, turns:[{id:id+'1', prompt:'天气'}]});
  const sessions = [row('a',1), row('b',3), row('c',2,true), row('d',3), row('e',4,true)];
  assert.deepEqual((await search(sessions,'天气')).map(hit=>hit.sid), ['e','c','b','d','a']);
  assert.deepEqual(sessions.map(s=>s.id), ['a','b','c','d','e']);
});

test('a match archived while another large session is scanned is no longer returned', async () => {
  const first = {id:'s', turns:[{id:'j', prompt:'蓝色'}]};
  const other = {id:'t', turns:Array(100000).fill({id:'other', prompt:'红色'})};
  setImmediate(() => { first.archived = true; });
  assert.deepEqual(await search([first,other], '蓝色'), []);
});

test('a literal pasted with tabs remains highlightable in a single-line preview', async () => {
  const term = '表格\tABC';
  const [hit] = await search([{id:'s', turns:[{id:'j', answer:'📊\n表格\tabc\n结束'}]}], term);
  assert.equal(hit.snippet, '📊 表格\tabc 结束');
  assert.equal(matcher(term)(hit.snippet), '📊 '.length);
});

test('long literals respect Unicode simple case pairs and UTF-16 offsets', async () => {
  const prefix = '📁İß';
  const filler = '中'.repeat(2050);
  const query = filler + 'SΟΣ';
  const answer = prefix + filler + 'ſοσ';
  assert.equal(matcher(query)(answer), prefix.length);
  assert.equal(matcher(filler + 'i')(filler + 'İ'), -1);
  assert.equal(matcher(filler + 'I')(filler + 'ı'), -1);
  assert.equal(matcher(filler + 'SS')(filler + 'ß'), -1);
  const [hit] = await search([{id:'s', turns:[{id:'j', answer}]}], query);
  assert.equal(hit.jid, 'j');
});

test('matches across scan blocks and keeps emoji clusters intact at both preview edges', async () => {
  const family = '👨‍👩‍👧‍👦', diver = '🤿';
  const answer = '甲'.repeat(65535 - family.length - 26) + family + '乙'.repeat(26) +
    '海面' + '丙'.repeat(47) + diver + '丁'.repeat(500);
  const [hit] = await search([{id:'a', turns:[{id:'a1', answer}]}], '海面');
  assert.equal(hit.snippet, '…' + family + '乙'.repeat(26) + '海面' + '丙'.repeat(47) + diver + '…');
});

test('long pasted text still matches literally and returns a bounded preview', async () => {
  const query = 'Aa[0]'.repeat(10000);
  const answer = 'İ'.repeat(500) + query + '尾';
  const [hit] = await search([{id:'s', turns:[{id:'job', answer}]}], query.toLowerCase());
  assert.ok(hit.snippet.includes('Aa[0]'));
  assert.ok(hit.snippet.length < 240);
  assert.equal(hit.snippet.slice(hit.from,hit.to),query.slice(0,176));
  assert.equal(hit.snippet.slice(hit.to),'…');
});

test('honours pre-abort and yields for cancellation within one large session', async () => {
  await assert.rejects(search([], '海浪', AbortSignal.abort()), {name:'AbortError'});
  const controller = new AbortController();
  const turns = Array(100000).fill({id:'job', prompt:'风', answer:'雨'});
  setImmediate(() => controller.abort());
  await assert.rejects(search([{id:'s', turns}], '晴', controller.signal), {name:'AbortError'});
});
