'use strict';
// Run in Electron with an isolated user profile and an in-process loopback API.
;(() => {
  const {app,dialog}=require('electron');
  const http=require('node:http');
  const assert=require('node:assert').strict;
  const fs=require('node:fs');
  const path=require('node:path');
  const root=fs.mkdtempSync(path.join(require('node:os').tmpdir(),'liny-desktop-test-'));
  const profile=path.join(root,'profile');
  fs.mkdirSync(profile);
  app.setPath('userData',profile);
  app.setPath('sessionData',profile);
  app.on('will-quit',()=>{
    try { fs.rmSync(root,{recursive:true,force:true}); } catch { /* OS may still have a window open */ }
  });
  const output=process.env.LINY_TEST_SCREENSHOTS;
  if (output) fs.mkdirSync(output,{recursive:true});
  for(const name of ['CLAUDE','CODEX','AGY','GROK']) process.env['LINY_'+name+'_CLI']=path.join(root,'missing');
  const p=path.join(root,'示例项目');
  fs.mkdirSync(p);
  fs.writeFileSync(p+'/hello.txt','Hello\n');
  dialog.showOpenDialog=async()=>({filePaths:[p],canceled:false});
  const turns=[];
  const server=http.createServer(async(req,res)=>{
    const answer=msg=>res.end(JSON.stringify({choices:[{message:{role:'assistant',...msg},finish_reason:msg.tool_calls?'tool_calls':'stop'}],usage:{prompt_tokens:28,completion_tokens:10}}));
    res.setHeader('content-type','application/json');
    if(req.headers.authorization!=='Bearer temporary-key-for-demo') {res.statusCode=401;return res.end('{}');}
    if(req.url==='/v1/models') return res.end(JSON.stringify({data:[{id:'demo-chat'},{id:'demo-code'}]}));
    const parts=[];
    for await (const b of req) parts.push(b);
    const body=JSON.parse(Buffer.concat(parts));
    console.log('request',body.model,body.messages.map(x=>x.role).join('-'));
    turns.push(body);
    if(body.messages.at(-1).role==='tool') return answer({content:'已把 `hello.txt` 的问候语改为中文。您可以查看文件差异，合并后还可以撤回。'});
    if(body.messages.at(-1).content.includes('改成中文')) return answer({content:null,tool_calls:[{id:'sample',type:'function',function:{name:'write_file',arguments:JSON.stringify({path:'hello.txt',content:'你好，世界！\n'})}}]});
    if(body.messages.length>=3) return answer({content:'切换模型后，我仍然记得上一轮提到的 `hello.txt`。'});
    answer({content:'## 项目检查\n\n在示例项目里找到了一个文本文件。\n\n| 文件 | 内容 |\n| --- | --- |\n| `hello.txt` | Hello |\n\n可以把问候语改成中文，再查看差异。<script>alert(1)</script>'});
  });
  server.listen(0,'127.0.0.1');
  const wait=t=>new Promise(r=>setTimeout(r,t));
  app.once('browser-window-created',(_e,win)=>{
    const wc=win.webContents;
    wc.on('console-message',(e)=>{if(e.level==='error')console.log('ui-error',e.message)});
    wc.once('did-finish-load',async()=>{
      const js=expr=>wc.executeJavaScript(expr,true);
      const snap=async (name)=> {
        await wait(230);
        if (output) fs.writeFileSync(path.join(output,name+'.png'),(await wc.capturePage()).toPNG());
        console.log('snapshot',name);
      };
      const condition=async q=>{
        for(let i=0;i<100;i++) {
          if(await js('Boolean('+q+')'))return;
          await wait(70);
        }
        throw Error('timeout '+q);
      };
      const click=async sel=>{
        const q='document.querySelector('+JSON.stringify(sel)+')';
        await condition(q+' && !'+q+'.disabled');
        await js(q+'.click()');await wait(160);
      };
      const label=s=>click('[aria-label="'+s+'"]');
      const fill=async (selector,value,ev='input')=>{
        await js('(()=>{const a=document.querySelector('+JSON.stringify(selector)+');a.value='+JSON.stringify(value)+';a.dispatchEvent(new Event("'+ev+'",{bubbles:true}));})()');
        await wait(80);
      };
      const send=async text=>{await fill('#prompt',text);await click('#send');};
      try {
        await condition('document.querySelector("#caption").textContent');
        await snap('start');
        await click('#choose-folder');await condition('document.querySelector("#location").textContent.includes("示例项目")');
        await click('#settings');await snap('clients');
        await label('添加模型 API');await snap('preset');
        await label('自定义模型 API');await snap('custom');
        await fill('[placeholder="my-service"]','demo');
        await fill('[placeholder="本地推理"]','本地模型');
        await fill('[placeholder="https://gateway.example/v1"]','http://127.0.0.1:'+server.address().port+'/v1');
        await fill('#editor input[type="password"]','temporary-key-for-demo');
        await label('获取可用模型');
        await condition('document.querySelectorAll(".directory input").length===2');
        await click('.directory input');
        await fill('[placeholder="搜索目录"]','code');await click('.directory input');
        await js('document.querySelector(".chosen").scrollIntoView({block:"center"})');await snap('directory');
        await label('保存模型服务');await condition('!document.querySelector("#subdialog").open');
        await snap('saved');
        await label('使用 本地模型');
        await fill('#mode','ask','change');
        await send('这个项目里有什么文件？');
        await condition('document.querySelector(".markdown table")');await snap('chat');
        assert.equal(await js('document.querySelectorAll(".markdown script").length'),0);
        await click('#target');await fill('#panel [type="search"]','demo-code');await snap('picker');await label('demo-code');
        await send('换一个模型后还记得上文吗？');
        await condition('document.querySelectorAll(".markdown").length===2');
        assert.equal(turns.at(-1).model,'demo-code');
        assert.equal(turns.at(-1).messages.filter(m=>m.role==='user').length,2);
        await fill('#mode','edit','change');
        if (await js('document.querySelector("#auto").checked')) await click('#auto');
        await send('把问候语改成中文。');
        await condition('document.querySelector("[aria-label=合并]")');await snap('tools');
        assert.equal(fs.readFileSync(p+'/hello.txt','utf8'),'Hello\n');
        await label('变更');await condition('document.querySelector(".patch").textContent.includes("你好")');await snap('diff');
        await js('document.querySelector("#subdialog").close()');
        await label('合并');await condition('document.querySelector("[aria-label=撤回]")');
        assert.equal(fs.readFileSync(p+'/hello.txt','utf8'),'你好，世界！\n');
        await label('撤回');await condition('document.querySelector("[aria-label=合并]")');
        assert.equal(fs.readFileSync(p+'/hello.txt','utf8'),'Hello\n');
        await click('#phones');await fill('#settings-body input[list]','127.0.0.1:19208');
        await label('开启连接');await condition('document.querySelector(".status.ok")');await snap('phone');
        await label('配对新手机');await condition('document.querySelector(".qr img")');
        await label('取消本次配对');await condition('!document.querySelector(".qr img")');
        await js('document.querySelector("#dialog").close()');
        await click('#settings');await label('编辑 本地模型');
        assert.equal(await js('document.querySelector("#editor input[type=password]").value'),'');
        await label('删除服务');await condition('!document.querySelector("#subdialog").open');
        await js('document.querySelector("#dialog").close()');
        const state=await js('window.liny.call("state")');
        assert.equal(state.value.sources.length,0);
        assert.equal(state.value.current.turns.length,3);
        assert(!JSON.stringify(state).includes('temporary-key-for-demo'));
        await js('window.liny.call("theme",{choice:"dark"})');
        await wait(400);
        await snap('dark');
        win.setSize(805,580);await click('#settings');await label('添加模型 API');await snap('compact');
        console.log('Liny desktop GUI passed on',process.platform,process.arch);
        server.close();
        app.quit();
      } catch(e) {
        console.error(e.stack);
        console.error(await js('document.body.innerText.slice(-650)'));
        await snap('failure');
        app.exit(1);
      }
    });
  });
  setTimeout(()=>{console.log('FAIL timed out');app.exit(2);},60000).unref();
  require('../main.cjs');
})();
