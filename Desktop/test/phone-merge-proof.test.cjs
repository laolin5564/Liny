'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createHash } = require('node:crypto');
const path = require('node:path');
const fs = require('node:fs/promises');
const { spawnSync } = require('node:child_process');
const { fixture, read } = require('./workspace-helpers.cjs');

const hasGit = spawnSync('git', ['--version'], { windowsHide:true }).status === 0;
const fingerprint = text => createHash('sha256').update(text).digest('hex');
const oldText = '原文\n一\n二\n三\n四\n末尾\n';
const proposed = oldText.replace('原文', '建议');
const newEdit = oldText.replace('原文', '用户另存的版本');
const names = ['a/说明.txt', 'b/说明.txt'];

// Seed one earlier turn and a later completed turn. Only the earlier one owns this patch.
async function sample(t) {
  const f = await fixture(t);
  const folder = await fs.realpath(f.folder);
  const sid = 'a'.repeat(32), id = 'b'.repeat(32), pid = 'c'.repeat(32);
  const turn = {id,sid,phase:'done',status:'待合并',running:false,files:[],steps:[],
    prompt:'改前一行',answer:'候选已生成',canApply:true,canUndo:false,error:''};
  const last = {...turn,id:'d'.repeat(32),prompt:'稍后',status:'已完成',canApply:false,files:[]};
  f.ws.data.projects.push({id:pid,folder});
  f.ws.data.sessions.push({id:sid,pid,title:'合成项目',turns:[turn,last]});
  const job = f.ws.files.job(id);
  for (const rel of names) {
    for (const [root,content] of [[folder,oldText],[path.join(job,'base'),oldText],[path.join(job,'result'),proposed]]) {
      const file = path.join(root,rel);
      await fs.mkdir(path.dirname(file),{recursive:true});
      await fs.writeFile(file,content);
    }
    turn.files.push({path:rel,original:fingerprint(oldText),result:fingerprint(proposed),
      kind:'modified',binary:false,plus:1,minus:1});
  }
  f.ws.emit();
  const action = op => f.ws.mobile('POST','/action',{id,action:op},'isolated-test');
  const session = () => f.ws.mobile('GET','/session?id='+sid+'&details=1');
  const states = async () => {
    const {session:summary,turns:[row,next]} = await session();
    assert.equal(row.id,id);
    assert.equal(next.id,last.id);
    assert.equal(next.status,'已完成');
    return {status:row.status,error:row.error,canApply:row.canApply,canUndo:row.canUndo,
      attention:summary.attentionReason};
  };
  const files = names.map(rel => path.join(folder,rel));
  const disk = () => Promise.all(files.map(read));
  return {f,action,states,disk,files};
}

test('phone file proof: undo keeps later nonoverlapping edits and excludes locally matched files',
  {skip:!hasGit}, async t => {
    const {f,action,states,disk,files} = await sample(t);
    assert.deepEqual(await disk(),[oldText,oldText]);
    await fs.writeFile(files[1],proposed);
    assert.equal((await action('apply')).ok,true);
    assert.deepEqual(await disk(),[proposed,proposed]);
    assert.equal((await states()).canUndo,true);
    const later = proposed.replace('末尾','用户保留');
    await fs.writeFile(files[0],later);
    await fs.writeFile(files[1],newEdit);
    await f.reopen();
    const results = await Promise.allSettled([action('undo'),action('undo')]);
    assert.equal(results.filter(r=>r.status==='fulfilled').length,1);
    assert.deepEqual(await disk(),[oldText.replace('末尾','用户保留'),newEdit]);
    const row = await states();
    assert.equal(row.canUndo,false);
    assert.equal(row.canApply,true);
    t.diagnostic(JSON.stringify({row,disk:await disk()}));
  });

test('phone file proof: same-line undo conflict keeps both project files', {skip:!hasGit}, async t => {
  const {action,states,disk,files} = await sample(t);
  await action('apply');
  await fs.writeFile(files[0],newEdit);
  await assert.rejects(action('undo'),/冲突/);
  assert.deepEqual(await disk(),[newEdit,proposed]);
  const row = await states();
  assert.equal(row.canUndo,true);
  t.diagnostic(JSON.stringify({row,disk:await disk()}));
});

for (const op of ['apply','undo']) for (const when of ['staged','replaced','matched']) {
  test('phone file proof: preserve editor save during '+op+' ('+when+')', async t => {
    const {f,action,states,disk,files} = await sample(t);
    if (op==='undo') await action('apply');
    const before = op==='undo' ? proposed : oldText;
    if (when==='matched') await fs.writeFile(files[0],op==='undo'?oldText:proposed);
    // The editor saves while Liny is awaiting I/O, before the mobile request settles.
    // Intercept completion of a real filesystem operation rather than racing a timer.
    const method = when==='staged'?'writeFile':'rename';
    const original = fs[method], save = fs.writeFile;
    let injected = false;
    const hook = t.mock.method(fs,method,async (...args) => {
      const result = await original(...args);
      const match = when==='staged'
        ? path.dirname(args[0])===path.dirname(files[0]) && path.basename(args[0]).startsWith('.liny-')
        : args[1]===files[when==='matched'?1:0];
      if (!injected && match) {
        injected = true;
        await save(files[0],newEdit);
      }
      return result;
    });
    let outcome;
    try { outcome = await action(op); }
    catch (e) { outcome = {error:e.message}; }
    finally { hook.mock.restore(); }
    assert.ok(injected);
    await f.reopen();
    const row = await states(), actual = await disk();
    t.diagnostic(JSON.stringify({outcome,row,disk:actual}));
    assert.equal(actual[0],newEdit,'must preserve the concurrent user save');
    assert.notEqual(outcome.ok,true,'must not acknowledge a full successful write');
    assert.equal(actual[1],before,'the clean peer should have rolled back');
    assert.equal(op==='undo'?row.canUndo:row.canApply,true);
  });
}
