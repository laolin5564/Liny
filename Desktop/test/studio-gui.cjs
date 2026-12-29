'use strict';
// Actual isolated Electron window, local PTY and file system. No real services.
const {app,dialog}=require('electron');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {setTimeout:delay}=require('node:timers/promises');
const root=fs.mkdtempSync(path.join(require('node:os').tmpdir(),'liny-studio-'));
const profile=path.join(root,'profile'),project=path.join(root,'示例项目'),other=path.join(root,'其他项目');
for(const dir of [profile,project,other])fs.mkdirSync(dir);
const file=path.join(project,'中文.ts');
fs.writeFileSync(file,'a\r\nb\nc\r\n');
app.setPath('userData',profile);
app.setPath('sessionData',profile);
for(const name of ['CLAUDE','CODEX','AGY','GROK'])process.env['LINY_'+name+'_CLI']=path.join(root,'missing');
if(process.platform!=='win32')process.env.SHELL='/bin/sh';
// Inject a temporary executable so the test cannot contact any real host.
const mockSSH=path.join(root,'fixture-ssh');
if(process.platform!=='win32'){
  fs.writeFileSync(mockSSH,"#!/bin/sh\nprintf '%s\\n' \"$@\" >>ssh-argv.log\nexec /bin/sh\n",{mode:0o755});
  require('../lib/studio.cjs').Studio.prototype.sshCommand=()=>mockSSH;
}
let folder=project;
dialog.showOpenDialog=async()=>({filePaths:[folder],canceled:false});
app.on('will-quit',()=>{try{fs.rmSync(root,{recursive:true,force:true});}catch{}});
const responses=[];
const server=require('node:http').createServer(async(req,res)=>{
  const parts=[];
  for await(const block of req)parts.push(block);
  const body=JSON.parse(Buffer.concat(parts));
  responses.push({res,content:body.messages.at(-1).content});
});
server.listen(0,'127.0.0.1');
app.once('browser-window-created',(_event,win)=>{
  const wc=win.webContents;
  wc.on('console-message',e=>console.log(e.level,e.message,e.lineNumber));
  wc.once('did-finish-load',async()=>{
    const js=expr=>wc.executeJavaScript(expr,true);
    const condition=async expr=>{
      for(let n=0;n<120;n++){if(await js('Boolean('+expr+')'))return;await delay(50);}
      throw Error('timeout '+expr);
    };
    const click=async selector=>{
      const q='document.querySelector('+JSON.stringify(selector)+')';
      await condition(q+'&&!'+q+'.disabled');
      await js(q+'.click()');
      await delay(100);
    };
    const snap=async name=>{
      const dir=process.env.LINY_TEST_SCREENSHOTS;
      if(!dir)return;
      fs.mkdirSync(dir,{recursive:true});
      fs.writeFileSync(path.join(dir,name+'.png'),(await wc.capturePage()).resize({width:1200}).toPNG());
    };
    const label=id=>click('[aria-label="'+id+'"]');
    try{
      win.setContentSize(1320,840);
      await condition('document.querySelector("#caption").textContent');
      await click('#settings');
      await label('新建 Codex 账号');
      await condition('document.querySelector("#subdialog input")');
      await js('document.querySelector("#subdialog input").value="模拟独立账号"');
      await label('保存账号');
      await condition('!document.querySelector("#subdialog").open');
      await label('将 Codex · 模拟独立账号 设为默认');
      const accounts=async()=> (await js('liny.call("state")')).value.accounts;
      const added=(await accounts()).find(row=>row.title==='模拟独立账号');
      assert.ok(added.preferred && fs.statSync(added.home).isDirectory());
      await label('管理 Codex · 模拟独立账号');
      await js('document.querySelector("#subdialog input").value="改名后"');
      await label('保存账号');
      await label('管理 Codex · 改名后');
      await label('移除账号');
      await condition('!document.querySelector("#subdialog").open');
      assert.ok((await accounts()).some(row=>row.id===added.id && row.removed));
      assert.ok(fs.statSync(added.home).isDirectory());
      await label('关闭设置');
      console.log('Codex profile creation, default, rename and removal passed');
      await click('#choose-folder');
      await condition('document.querySelector("#location").textContent==="示例项目"');
      win.setContentSize(390,470);
      await condition('innerWidth<470');
      await js('document.dispatchEvent(new KeyboardEvent("keydown",{key:"f",ctrlKey:true}))');
      await delay(200);
      await condition('document.activeElement.id==="query" && document.querySelector("#feed").inert');
      await click('#collapse');
      win.setContentSize(1320,840);
      await condition('innerWidth>1100');
      const source={id:'demo',title:'测试服务',models:['demo-model'],protocol:'openai',
        baseURL:'http://127.0.0.1:'+server.address().port+'/v1',apiKey:'fixture'};
      const saved=await js("liny.call('save',{source:"+JSON.stringify(source)+"})");
      assert.ok(saved.ok,saved.error);
      await condition('document.getElementById("target-name").textContent.includes("测试服务")');
      await label('右侧新对话');
      await label('右侧新对话');
      await condition('document.querySelectorAll(".studio-pane").length===3');
      await condition('[...document.querySelectorAll(".studio-content")].every(h=>h.shadowRoot?.querySelector("#caption").textContent)');
      await js(`window.chats=()=>[document,...[...document.querySelectorAll('.studio-content')].map(h=>h.shadowRoot).filter(Boolean)];
        chats().forEach((root,i)=>{
          const input=root.getElementById('prompt');
          input.value='同一消息';input.dispatchEvent(new Event('input'));
          const canvas=document.createElement('canvas');
          canvas.width=canvas.height=1;
          const c=canvas.getContext('2d');c.fillStyle=['red','blue','green'][i];c.fillRect(0,0,1,1);
          canvas.toBlob(blob=>{
            const dataTransfer=new DataTransfer();
            dataTransfer.items.add(new File([blob],i+'.png',{type:'image/png'}));
            input.dispatchEvent(new DragEvent('drop',{bubbles:true,dataTransfer}));
          });
        });`);
      await condition('chats().every(r=>r.querySelector("#previews img")&&!r.querySelector("#send").disabled)');
      const urls=await js('chats().map(r=>r.querySelector("#previews img").src)');
      assert.equal(new Set(urls).size,3);
      assert.ok(await js(`chats().every(root=>{
        const box=id=>root.getElementById(id).getBoundingClientRect();
        return Math.abs(box('send').y-box('mode').y)<5;
      })`));
      await snap('three-panes');
      await js(`(()=>{
        const source=document.querySelectorAll('.studio-tab')[2],target=document.querySelector('.studio-pane');
        const r=target.getBoundingClientRect(),dataTransfer=new DataTransfer();
        const emit=(node,type)=>node.dispatchEvent(new DragEvent(type,{dataTransfer,bubbles:true,
            clientX:r.x+r.width/2,clientY:r.y+r.height-5}));
        emit(source,'dragstart');emit(target,'dragover');emit(target,'drop');
      })()`);
      await condition('document.querySelector(".studio-branch.y")');
      await label('撤销布局');
      assert.deepEqual(await js('chats().map(r=>r.querySelector("#previews img").src)'),urls);
      await label('切换最大化');
      await condition('document.querySelectorAll(".studio-pane").length===1');
      await label('切换最大化');
      await condition('document.querySelectorAll(".studio-pane").length===3');
      for(let i=0;i<3;i++){
        await js('chats()['+i+'].querySelector("#send").click()');
        for(let n=0;n<100&&responses.length<=i;n++)await delay(50);
        assert.equal(responses[i]?.content[1].image_url.url,urls[i]);
      }
      await condition('chats().every(r=>!r.querySelector("#stop").hidden)');
      await js('chats()[1].querySelector("#stop").click()');
      await condition('chats().map(r=>r.querySelector("#stop").hidden).join()==="false,true,false"');
      for(const [i,{res}] of responses.entries())if(i!==1){
        res.setHeader('Content-Type','application/json');
        res.end(JSON.stringify({choices:[{message:{role:'assistant',content:'回答 '+i},finish_reason:'stop'}]}));
      }
      await condition('chats().every(r=>r.querySelector("#stop").hidden)');
      assert.equal((await js("liny.call('state')")).value.sessions.length,3);
      server.close();
      console.log('Three independent panes, docking, undo, image sending and cancellation passed');
      win.setContentSize(450,630);
      await condition('document.querySelectorAll(".studio-pane").length===1&&document.querySelector(".studio-list").options.length===3');
      win.setContentSize(1320,840);
      await condition('document.querySelectorAll(".studio-pane").length===3');
      await label('打开文件  Ctrl+P');
      await click('.studio-results button');
      await condition('document.querySelector(".cm-content")');
      await condition('document.body.innerText.includes("本机 · 中文.ts")');
      const insert=text=>js(`document.querySelector('.cm-content').focus();document.execCommand('insertText',false,${JSON.stringify(text)})`);
      await insert('中');
      await click('.studio-tools [aria-label="保存"]');
      assert.equal(fs.readFileSync(file,'utf8'),'中a\r\nb\nc\r\n');
      await insert('另');
      fs.writeFileSync(file,'外部改动');
      await click('.studio-tools [aria-label="保存"]');
      await condition('document.querySelector(".disk-conflict .patch")');
      assert.equal(fs.readFileSync(file,'utf8'),'外部改动');
      await snap('file-conflict');
      await label('采用磁盘');
      await label('引用选段');
      await condition('chats().some(r=>r.querySelector("#prompt").value.includes("外部改动"))');
      console.log('Mixed line endings, file conflict comparison and selection quote passed');
      await click('[aria-label^="终端  Ctrl"]');
      await condition('document.querySelector(".tty .xterm")&&document.body.innerText.includes("运行中")');
      const layout=()=>js("JSON.parse(localStorage.getItem('workbench.v1.'+localStorage.getItem('workbench.active')))");
      await delay(300);
      await snap('terminal');
      const active=await layout();
      const id=active.data[active.focus].tty;
      assert.ok(id);
      const pid=await js("localStorage.getItem('workbench.active')");
      const send=text=>js("liny.call('studio',"+JSON.stringify({action:'input',pid,id,text})+")");
      await js('document.querySelector(".tty textarea").focus()');
      for(const keyCode of 'echo once >>test.txt')wc.sendInputEvent({type:'char',keyCode});
      wc.sendInputEvent({type:'keyDown',keyCode:'Enter'});
      wc.sendInputEvent({type:'keyUp',keyCode:'Enter'});
      for(let i=0;i<80&&!fs.existsSync(path.join(project,'test.txt'));i++)await delay(40);
      assert.ok(fs.existsSync(path.join(project,'test.txt')));
      await click('[aria-label^="关闭视图 · 终端"]');
      await click('[aria-label^="终端  Ctrl"]');
      await click('[aria-label^="连接运行中的终端"]');
      await condition('document.body.innerText.includes("已重新连接")');
      const primary=(await js("liny.call('state')")).value.selected;
      assert.ok(primary);
      folder=other;await click('#folder');
      await condition('document.querySelector("#location").textContent==="其他项目"');
      folder=project;await click('#folder');
      await condition('document.body.innerText.includes("已重新连接")');
      assert.equal((await js("liny.call('state')")).value.selected,primary);
      const ready=new Promise(resolve=>wc.once('did-finish-load',resolve));
      wc.reload();await ready;
      await condition('document.body.innerText.includes("已重新连接")');
      assert.equal(fs.readFileSync(path.join(project,'test.txt'),'utf8').trim(),'once');
      await send('exit 3\r');
      await condition('document.body.innerText.includes("退出码 3")');
      const restored=new Promise(resolve=>wc.once('did-finish-load',resolve));
      wc.reload();await restored;
      await condition('document.body.innerText.includes("仅恢复记录")');
      assert.deepEqual((await js("liny.call('studio',"+JSON.stringify({action:'terminals',pid})+")")).value,[]);
      console.log('Resize, interactive PTY, detach, project switch and reload passed');
      if(process.platform!=='win32'){
        await label('选择终端或 SSH 主机');
        await js('document.querySelector("[aria-label=\\"SSH 主机\\"]").value="demo@fixture.invalid"');
        await label('连接 SSH');
        await condition('document.querySelector(".studio-tab")?.textContent.includes("demo@fixture.invalid") && document.body.innerText.includes("已重新连接")');
        const remote=await layout();
        const sshId=remote.data[remote.focus].tty;
        assert.equal(remote.data[remote.focus].host,'demo@fixture.invalid');
        await click('[aria-label^="关闭视图 · SSH"]');
        await click('[aria-label^="终端  Ctrl"]');
        await click('[aria-label^="连接运行中的终端 · SSH"]');
        await condition('document.body.innerText.includes("已重新连接")');
        const again=new Promise(resolve=>wc.once('did-finish-load',resolve));
        wc.reload();await again;
        await condition('document.body.innerText.includes("已重新连接")');
        const connected=await layout();
        assert.equal(connected.data[connected.focus].tty,sshId);
        assert.deepEqual(fs.readFileSync(path.join(project,'ssh-argv.log'),'utf8').trim().split('\n'),['-t','--','demo@fixture.invalid']);
        await label('结束进程');
        await condition('document.body.innerText.includes("进程已退出")');
        const ended=new Promise(resolve=>wc.once('did-finish-load',resolve));
        wc.reload();await ended;
        await condition('document.body.innerText.includes("仅恢复记录")');
        assert.deepEqual((await js("liny.call('studio',"+JSON.stringify({action:'terminals',pid})+")")).value,[]);
        assert.equal(fs.readFileSync(path.join(project,'ssh-argv.log'),'utf8').trim().split('\n').length,3);
        console.log('Isolated SSH fixture, argv, reattach and no automatic reconnect passed');
      }
      app.quit();
    }catch(e){
      console.error(e.stack,await js('document.body.innerText.slice(-520)'));
      app.exit(1);
    }
  });
});
setTimeout(()=>app.exit(2),60000).unref();
require('../main.cjs');
