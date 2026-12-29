'use strict';
// An actual renderer, isolated library and loopback OpenAI-compatible endpoint.
const {app,dialog}=require('electron');
const fs=require('node:fs');
const path=require('node:path');
const assert=require('node:assert/strict');
const {setTimeout:delay}=require('node:timers/promises');
const root=fs.mkdtempSync(path.join(require('node:os').tmpdir(),'liny-branches-'));
const profile=path.join(root,'profile'),project=path.join(root,'行程规划');
for(const dir of [profile,project]) fs.mkdirSync(dir);
app.setPath('userData',profile);
app.setPath('sessionData',profile);
if (process.platform==='darwin') app.commandLine.appendSwitch('use-mock-keychain');
process.env[process.platform==='win32'?'USERPROFILE':'HOME']=profile;
for(const name of ['CLAUDE','CODEX','AGY','GROK'])process.env['LINY_'+name+'_CLI']=path.join(root,'missing');
dialog.showOpenDialog=async()=>({canceled:false,filePaths:[project]});
const messages=[];
const answers={
  '安排周末一日游':'上午逛老城，下午可以登山或坐船。',
  '有哪些小吃':'午餐可以尝试当地的手工面。',
  '走山路':'上午在老城吃早餐，十点沿古道上山，傍晚回城。',
  '坐游船':'上午逛老城，午饭后从码头乘船，三点回到岸上。'
};
const server=require('node:http').createServer(async(req,res)=>{
  const parts=[];
  for await (const b of req) parts.push(b);
  const turns=JSON.parse(Buffer.concat(parts)).messages;
  messages.push(turns);
  const last=turns.at(-1),prompt=turns.findLast(m=>m.role==='user').content;
  const file={'走山路':'walk.md','坐游船':'boat.md'}[prompt];
  const message=last.role==='user' && file
    ? {role:'assistant',content:null,tool_calls:[{id:'write',type:'function',
        function:{name:'write_file',arguments:JSON.stringify({path:file,content:answers[prompt]})}}]}
    : {role:'assistant',content:answers[prompt] || '已收到。'};
  res.setHeader('content-type','application/json');
  res.end(JSON.stringify({choices:[{message,finish_reason:message.tool_calls?'tool_calls':'stop'}]}));
});
server.listen(0,'127.0.0.1');
app.on('will-quit',()=>{
  server.close();
  try{fs.rmSync(root,{recursive:true,force:true});}catch{}
});
app.once('browser-window-created',(_event,win)=>{
  const wc=win.webContents,js=expr=>wc.executeJavaScript(expr,true);
  wc.on('console-message',e=>{if(e.level==='error')console.error('renderer',e.message,e.lineNumber);});
  wc.once('did-finish-load',async()=>{
    const wait=async expr=>{
      for(let i=0;i<160;i++){if(await js('Boolean('+expr+')'))return;await delay(50);}
      throw Error('timeout '+expr);
    };
    const click=async selector=>{
      const q='document.querySelector('+JSON.stringify(selector)+')';
      await wait(q+'?.getClientRects().length && !'+q+'.disabled');
      await js(q+'.click()');
    };
    const write=value=>js('(()=>{const el=document.getElementById("prompt");el.value='+JSON.stringify(value)+';el.dispatchEvent(new Event("input"));})()');
    const send=async prompt=>{
      await write(prompt);
      await click('#send');
      await wait('document.getElementById("messages").innerText.includes('+JSON.stringify(answers[prompt])+')');
      await wait('document.querySelector(".turn:last-child .branch-at")');
    };
    const mode=async name=>js('(()=>{const el=document.getElementById("mode");el.value='+JSON.stringify(name)+
      ';el.dispatchEvent(new Event("change"));if(document.getElementById("auto").checked)document.getElementById("auto").click();})()');
    const sent=()=>messages.findLast(turns=>turns.at(-1).role==='user').filter(m=>m.role!=='system').map(m=>m.content);
    const call=async (command,arg={})=>{
      const r=await js('liny.call('+JSON.stringify(command)+','+JSON.stringify(arg)+')');
      assert.ok(r.ok,r.error);return r.value;
    };
    const snap=async name=>{
      const dir=process.env.LINY_TEST_SCREENSHOTS;
      if(!dir) return;
      await delay(170);
      fs.mkdirSync(dir,{recursive:true});
      fs.writeFileSync(path.join(dir,name+'.png'),(await wc.capturePage()).toPNG());
    };
    try {
      win.setContentSize(1280,832);
      await wait('document.getElementById("caption").textContent');
      await click('#choose-folder');
      await wait('document.getElementById("location").textContent==="行程规划"');
      await call('save',{source:{id:'demo',title:'本地测试',models:['demo-chat'],protocol:'openai',
        baseURL:'http://127.0.0.1:'+server.address().port+'/v1',apiKey:'fixture',stream:false,tools:true}});
      await wait('document.getElementById("target-name").textContent.includes("本地测试")');
      await mode('ask');
      await send('安排周末一日游');
      await send('有哪些小吃');
      const parent=(await call('state')).current;
      const command=process.platform==='win32'?'if exist boat.md (exit /b 0) else (exit /b 1)':'test -s boat.md';
      const check={pid:parent.session.pid,id:'boat',command};
      await call('workflow',{...check,op:'create',trigger:'afterChanges',name:'包含乘船方案'});
      await call('workflow',{...check,op:'enable',enabled:true});
      await write('原对话的草稿');
      await mode('edit');
      await click('.turn .branch-at');
      await wait('!document.querySelector("#branch-source").hidden');
      assert.equal(await js('document.querySelector("#prompt").value'),'');
      const left=(await call('state')).selected;
      assert.notEqual(left,parent.session.id);
      assert.equal(await js('document.getElementById("mode").value'),'edit');
      await send('走山路');
      assert.deepEqual(sent(),['安排周末一日游',answers['安排周末一日游'],'走山路']);
      await call('session',{id:left,change:{title:'山间古道'}});
      await click('#branch-source .tree-jump');
      await wait('document.querySelector(".turn.located .question")?.textContent==="安排周末一日游"');
      assert.equal(await js('document.querySelector("#prompt").value'),'原对话的草稿');
      await click('#conversation-tree');
      await wait('document.querySelectorAll(".tree-node").length===2');
      await js('document.querySelector(".tree-cutoff").selectedIndex=0');
      await click('.tree-branch');
      await wait('!document.querySelector("#branch-source").hidden');
      const right=(await call('state')).selected;
      assert.notEqual(right,left);
      await send('坐游船');
      assert.deepEqual(sent(),['安排周末一日游',answers['安排周末一日游'],'坐游船']);
      assert.equal(fs.existsSync(path.join(project,'boat.md')),false);
      await call('session',{id:right,change:{title:'水上游船'}});
      const loaded=new Promise(done=>wc.once('did-finish-load',done));
      wc.reload();await loaded;
      await wait('document.getElementById("title").textContent==="水上游船"');
      await click('#conversation-tree');
      await wait('document.querySelectorAll(".tree-node").length===3');
      assert.equal(await js('document.querySelectorAll(".tree-outline ol>li").length'),2);
      await click('.tree-node[title="安排周末一日游"]');
      await wait('document.querySelectorAll(".tree-cutoff option").length===2');
      await click('.tree-node[title="山间古道"]');
      await wait('document.querySelectorAll(".tree-check").length===2');
      assert.match(await js('document.querySelector(".tree-details").innerText'),/两条分支都从第 1 轮继续/);
      assert.deepEqual(await js('[...document.querySelectorAll(".tree-check span")].map(s=>s.textContent)'),['通过','未通过']);
      assert.deepEqual(await js('[...document.querySelectorAll(".tree-path span")].map(s=>s.textContent)'),['boat.md','walk.md']);
      await snap('conversation-tree');
      win.setContentSize(390,575);
      await wait('innerWidth<420');
      await snap('conversation-tree-narrow');
      assert.ok(await js('document.querySelector(".tree-details").scrollWidth<=document.querySelector(".tree-details").clientWidth'));
      await click('.tree-open');
      await wait('document.getElementById("title").textContent==="山间古道"');
      await click('.branch-at');
      await wait('document.querySelector("#branch-source .grow")?.textContent.includes("山间古道")');
      const nested=(await call('state')).selected;
      win.setContentSize(1280,832);
      await wait('innerWidth>1100');
      await click('[aria-label="右侧新对话"]');
      await click('.studio-pane:last-child [aria-label="在此栏打开会话"]');
      await click('.studio-picker [aria-label="山间古道"]');
      await js('window.split=()=>[...document.querySelectorAll(".studio-content")].find(h=>!h.hidden)?.shadowRoot;void 0');
      await wait('split()?.getElementById("title")?.textContent==="山间古道"');
      await click('#branch-source .tree-jump');
      await wait('split()?.querySelector(".turn.located .question")?.textContent==="走山路"');
      await js('split().querySelector(".branch-at").click()');
      await wait('split()?.querySelector("#branch-source .grow")?.textContent.includes("山间古道")');
      assert.equal((await call('state')).selected,nested);
      await click('#branch-source .icon');
      await wait('document.querySelector("#branch-source").hidden');
      const detached=(await call('state')).current;
      assert.equal(detached.turns.length,0);
      assert.equal(detached.session.branch,undefined);
      console.log('Tree cutoff, drafts, source jumps, sibling files and workflow results, narrow and split panes, detach passed');
      app.quit();
    }catch(e){
      console.error(e.stack,await js('document.body.innerText.slice(-600)'));
      app.exit(1);
    }
  });
});
setTimeout(()=>app.exit(2),45000).unref();
require('../main.cjs');
