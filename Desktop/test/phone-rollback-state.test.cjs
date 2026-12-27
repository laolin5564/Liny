'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const { createHash } = require('node:crypto');
const path = require('node:path');
const { fixture } = require('./workspace-helpers.cjs');

async function sample(t) {
  const f = await fixture(t);
  const folder = await fs.realpath(f.folder);
  const sid = 'a'.repeat(32), id = 'b'.repeat(32), pid = await f.ws.addProject(folder);
  const turn = {id,sid,phase:'done',status:'待合并',running:false,files:[],steps:[],
    prompt:'合成',answer:'两处改动',canApply:true,canUndo:false,error:''};
  f.ws.data.sessions.push({id:sid,pid,title:'合成项目',turns:[turn]});
  const job = f.ws.files.job(id);
  const digest = data => createHash('sha256').update(data).digest('hex');
  const paths = ['甲/同名.bin','乙/同名.bin'];
  for (const rel of paths) {
    for (const [root,content] of [[folder,'原'],[path.join(job,'base'),'原'],[path.join(job,'result'),'新']]) {
      const file = path.join(root,rel);
      await fs.mkdir(path.dirname(file),{recursive:true});
      await fs.writeFile(file,content);
    }
    turn.files.push({path:rel,original:digest('原'),result:digest('新'),kind:'modified',binary:true,plus:0,minus:0});
  }
  f.ws.emit();
  const action = action => f.ws.mobile('POST','/action',{id,action},'isolated');
  const poll = async () => (await f.ws.mobile('GET','/session?id='+sid)).turns[0];
  const files = paths.map(rel=>path.join(folder,rel));
  const disk = () => Promise.all(files.map(file=>fs.readFile(file,'utf8')));
  return {f,files,paths,action,poll,disk};
}

for (const op of ['apply','undo']) {
  test('M087 phone omits unverified counts after failed '+op+' and failed rollback', async t => {
    const {f,files,action,poll,disk} = await sample(t);
    if (op==='undo') await action('apply');
    const rename=fs.rename;
    let count=0;
    const hook=t.mock.method(fs,'rename',async (from,to)=>{
      if (files.includes(to) && ++count>1) throw Error('模拟第二次替换与回滚均失败');
      return rename(from,to);
    });
    try { await assert.rejects(action(op),AggregateError); }
    finally { hook.mock.restore(); }
    assert.equal(count,3);
    assert.deepEqual(await disk(),op==='undo'?['原','新']:['新','原']);
    await f.reopen();
    const row=await poll();
    assert.match(row.mergeError,op==='undo'?/撤回失败.*未能恢复/:/合并失败.*未能恢复/);
    assert.equal(row.written,undefined);
    assert.equal(row.pendingPaths,undefined);
    assert.equal(row.revertedPaths,undefined);
    assert.equal(op==='undo'?row.canUndo:row.canApply,true);
    if (op==='undo') {
      await action('undo');
      assert.deepEqual(await disk(),['原','原']);
      assert.deepEqual((await poll()).revertedPaths,['乙/同名.bin']);
    }
  });
}

test('M087 phone records only the path actually restored and clears the marker on reapply', async t => {
  const {f,files,paths,action,poll,disk}=await sample(t);
  await action('apply');
  await fs.writeFile(files[0],'原');
  const before=await fs.stat(files[0]);
  await action('undo');
  assert.deepEqual(await disk(),['原','原']);
  assert.equal((await fs.stat(files[0])).ino,before.ino);
  await f.reopen();
  const row=await poll();
  assert.equal(row.merge,'reverted');
  assert.deepEqual(row.written,[]);
  assert.deepEqual(row.revertedPaths,[paths[1]]);
  await action('apply');
  const reapplied=await poll();
  assert.equal(reapplied.revertedPaths,undefined);
  assert.deepEqual(reapplied.written,paths);
});
