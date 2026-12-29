'use strict';
// Run in Electron with an isolated user profile and an in-process loopback API.
;(() => {
  const {app,dialog,net,shell}=require('electron');
  const http=require('node:http');
  const assert=require('node:assert').strict;
  const fs=require('node:fs');
  const path=require('node:path');
  const root=fs.mkdtempSync(path.join(require('node:os').tmpdir(),'liny-desktop-test-'));
  const profile=path.join(root,'profile');
  fs.mkdirSync(profile);
  app.setPath('userData',profile);
  app.setPath('sessionData',profile);
  if (process.platform==='darwin') app.commandLine.appendSwitch('use-mock-keychain');
  process.env[process.platform==='win32'?'USERPROFILE':'HOME']=profile;
  app.on('will-quit',()=>{
    try { fs.rmSync(root,{recursive:true,force:true}); } catch { /* OS may still have a window open */ }
  });
  const output=process.env.LINY_TEST_SCREENSHOTS;
  if (output) fs.mkdirSync(output,{recursive:true});
  for(const name of ['CLAUDE','CODEX','AGY','GROK']) process.env['LINY_'+name+'_CLI']=path.join(root,'missing');
  const p=path.join(root,'示例项目');
  fs.mkdirSync(p);
  fs.writeFileSync(p+'/hello.txt','Hello\n');
  fs.mkdirSync(p+'/.liny/prompts',{recursive:true});
  fs.writeFileSync(p+'/.liny/prompts/check.md','---\ndescription: 检查文件\n---\n检查 $1');
  fs.writeFileSync(p+'/.liny/prompts/compare.md','对比 $1');
  dialog.showOpenDialog=async()=>({filePaths:[p],canceled:false});
  const opened=[];
  let desktop=require('../package.json').version;
  net.fetch=async()=>Response.json({desktop});
  shell.openExternal=async url=>{opened.push(url);};
  const turns=[];
  let stream;
  function sendChunk(content,done=false) {
    const choices=[{delta:{content},finish_reason:done?'stop':null}];
    stream.write('data: '+JSON.stringify({choices})+'\n\n');
    if (done) stream.end('data: [DONE]\n\n');
  }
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
    if(body.messages.length>=3) {
      res.setHeader('content-type','text/event-stream');
      stream=res;
      return sendChunk('切换模型后');
    }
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
        const promptKey=(key,isComposing=false)=>js('document.querySelector("#prompt").dispatchEvent(new KeyboardEvent("keydown",'+
          JSON.stringify({key,bubbles:true,cancelable:true,isComposing})+'))');
        await js('document.querySelector("#prompt").focus()');
        await fill('#prompt','/c "hello world"');
        await condition('document.querySelectorAll("#prompt-options button").length===2');
        assert(await promptKey('Tab',true));
        assert.equal(await js('document.querySelector("#prompt").value'),'/c "hello world"');
        assert.equal(await promptKey('ArrowDown'),false);
        await snap('prompt-choices');
        assert(await js('(()=>{const bounds=id=>document.getElementById(id).getBoundingClientRect();'+
          'const menu=bounds("prompt-menu"), input=bounds("composer");'+
          'return menu.bottom<=input.top || menu.top>=input.bottom;})()'));
        assert.equal(await promptKey('Tab'),false);
        await condition('document.querySelector("#prompt").value==="对比 hello world"');
        await fill('#prompt','/check hello.txt');
        await condition('!document.querySelector("#prompt-menu").hidden');
        await promptKey('Escape');
        assert(await js('document.querySelector("#prompt-menu").hidden'));
        assert.equal(await js('document.querySelector("#prompt").value'),'/check hello.txt');
        await fill('#prompt','/ch hello.txt');
        await click('#prompt-options button');
        await condition('document.querySelector("#prompt").value==="检查 hello.txt"');
        await fill('#prompt','/');
        await condition('document.querySelectorAll("#prompt-options button").length===5');
        await snap('prompt-catalog');
        await fill('#prompt','/review 手机消息重试');
        await condition('document.querySelectorAll("#prompt-options button").length===1');
        await promptKey('Tab');
        await condition('document.querySelector("#prompt").value.startsWith("请审查手机消息重试")');
        await fill('#prompt','/skill:triage 连接断开');
        await condition('document.querySelector("#prompt-options").textContent.includes("skill:triage")');
        await promptKey('Tab');
        await condition('document.querySelector("#prompt").value.startsWith("技能：triage（Liny 内置）")'+
          ' && document.querySelector("#prompt").value.endsWith("连接断开")');
        assert.equal(turns.length,0);
        await fill('#prompt','');
        fs.rmSync(p+'/.liny',{recursive:true});
        await click('#settings');await snap('clients');
        await label('添加模型 API');await snap('preset');
        const modelDraft=()=>js(`(()=>{
          const value=selector=>document.querySelector('#editor '+selector).value;
          return {id:value('[placeholder="my-service"]'),title:value('[placeholder="本地推理"]'),
            url:value('[placeholder="https://gateway.example/v1"]'),key:value('input[type=password]'),
            manual:value('[placeholder^="模型 ID"]'),
            models:[...document.querySelectorAll('#editor .chosen .mono')].map(el=>el.textContent)};
        })()`);
        const preset=await modelDraft(),url='http://127.0.0.1:'+server.address().port+'/v1';
        await label('自定义模型 API');await snap('custom');
        // Even matching provider IDs must keep separate credentials and model drafts.
        await fill('[placeholder="my-service"]',preset.id);
        await fill('[placeholder="本地推理"]','本地模型');
        await fill('[placeholder="https://gateway.example/v1"]',url);
        await fill('#editor input[type="password"]','temporary-key-for-demo');
        await fill('[placeholder^="模型 ID"]','demo-chat');await label('添加模型');
        await fill('[placeholder^="模型 ID"]','demo-pending');
        await label('第三方模型提供商');
        assert.deepEqual(await modelDraft(),preset);
        await fill('#editor input[type="password"]','preset-key-for-demo');
        await label('自定义模型 API');
        assert.deepEqual(await modelDraft(),{id:preset.id,title:'本地模型',url,key:'temporary-key-for-demo',
          manual:'demo-pending',models:['demo-chat']});
        await label('移除 demo-chat');await fill('[placeholder^="模型 ID"]','');
        await fill('[placeholder="my-service"]','demo');
        await label('获取可用模型');
        await condition('document.querySelectorAll(".directory input").length===2');
        await click('.directory input');
        await fill('[placeholder="搜索目录"]','code');await click('.directory input');
        await js('document.querySelector(".chosen").scrollIntoView({block:"center"})');await snap('directory');
        await label('保存模型服务');await condition('!document.querySelector("#subdialog").open');
        await snap('saved');
        await label('使用 本地模型');
        // A large member directory should not turn into thousands of native options.
        await click('#settings');await label('编辑 本地模型');
        await fill('[placeholder^="模型 ID"]',Array.from({length:200},(_,i)=>'org/parallel-'+i).join('，'));
        await label('保存模型服务');await condition('!document.querySelector("#subdialog").open');
        await js('document.querySelector("#dialog").close()');
        await click('#team');
        await click('#panel .model-lookup');
        assert.equal(await js('document.querySelectorAll("#editor .choice").length'),64);
        await fill('#editor input[type=search]','org/parallel-199');
        await click('#editor .choice');
        assert(await js('document.querySelector("#panel .model-lookup").textContent.includes("org/parallel-199")'));
        assert(await js('document.querySelector("#dialog").open && !document.querySelector("#subdialog").open'));
        await click('#panel .model-lookup');
        await fill('#editor input[type=search]','demo-chat');
        await click('#editor [aria-label="demo-chat"]');
        await click('#panel [aria-label="完成"]');
        // No real CLI is present. An unknown catalog still allows selecting Fast.
        assert(await js('document.querySelector("#codex-fast").hidden'));
        await click('#team');await label('选择 Codex · ChatGPT');await click('#panel [aria-label="完成"]');
        await condition('!document.querySelector("#codex-fast").hidden');
        await click('#codex-fast');
        assert(await js('document.querySelector("#codex-fast").ariaPressed==="true"'));
        assert(await js('document.querySelector("#hint").textContent.includes("额度消耗更多")'));
        await click('#team');await label('选择 Codex · ChatGPT');await click('#panel [aria-label="完成"]');
        assert(await js('document.querySelector("#codex-fast").hidden'));
        await fill('#mode','ask','change');
        await send('这个项目里有什么文件？');
        await condition('document.querySelector(".markdown table")');await snap('chat');
        assert.equal(await js('document.querySelectorAll(".markdown script").length'),0);
        await click('#target');await fill('#panel [type="search"]','demo-code');await snap('picker');await label('demo-code');
        await send('换一个模型后还记得上文吗？');
        await condition('document.querySelectorAll(".markdown").length===2');
        // Release each SSE packet only after the renderer has shown its predecessor.
        await js(`(()=>{
          const text=document.querySelector('.turn:last-child .markdown p').firstChild;
          window.streamCheck={table:document.querySelector('.markdown table'),text};
          getSelection().setBaseAndExtent(text,0,text,4);
        })()`);
        sendChunk('，我仍然记得');
        await condition('document.querySelector(".turn:last-child .markdown").textContent.includes("仍然记得")');
        assert(await js('streamCheck.text===document.querySelector(".turn:last-child .markdown p").firstChild'));
        sendChunk('上一轮提到的 `hello.txt`。',true);
        await condition('document.querySelector(".turn:last-child [aria-label=复制回复]")');
        assert(await js('streamCheck.table===document.querySelector(".markdown table")'));
        assert.equal(await js('getSelection().toString()'),'切换模型');
        assert.equal(await js('document.querySelector(".turn:last-child .markdown code").textContent'),'hello.txt');
        await js('getSelection().removeAllRanges();delete window.streamCheck');
        await click('#find-rounds');
        assert.equal(await js('document.querySelectorAll("#matches .round-result").length'),2);
        await fill('#panel input','no such [file]');
        assert.equal(await js('document.querySelectorAll("#matches .round-result").length'),0);
        await fill('#panel input','');
        assert.equal(await js('document.querySelectorAll("#matches .round-result").length'),2);
        await fill('#panel input','hello.txt');
        await condition('document.querySelector("#matches mark")');
        assert.equal(await js('document.querySelector("#matches mark").textContent.toLowerCase()'),'hello.txt');
        await snap('find');
        await js('document.querySelector("#panel input").dispatchEvent(new KeyboardEvent("keydown",{key:"Enter"}))');
        await condition('!document.querySelector("#dialog").open && document.querySelector(".turn.located")');
        await fill('#query','仍然记得');
        await condition('document.querySelector(".session.match mark")?.textContent==="仍然记得"');
        assert.equal(await js('document.querySelectorAll(".session.match").length'),1);
        await js('document.querySelector("#query").dispatchEvent(new KeyboardEvent("keydown",{key:"ArrowDown"}))');
        assert(await js('document.activeElement.matches(".session.match .name")'));
        await js('document.querySelectorAll(".turn.located").forEach(row=>row.classList.remove("located"))');
        await click('.session.match .name');
        await condition('document.querySelector(".turn:last-child.located")');
        await fill('#query','');
        assert.equal(turns.at(-1).model,'demo-code');
        assert.equal(turns.at(-1).messages.filter(m=>m.role==='user').length,2);
        await fill('#mode','edit','change');
        if (await js('document.querySelector("#auto").checked')) await click('#auto');
        await click('#workflows');await click('#workflow-new');
        await fill('#workflow-id','greeting');
        await fill('#workflow-name','检查问候语');
        await fill('#workflow-description','确认候选版本已经换成中文。');
        await fill('#workflow-trigger','afterChanges','change');
        await fill('#workflow-command',process.platform==='win32'?'if exist hello.txt (echo verified) else exit /b 1':
          'grep -q 你好 hello.txt && echo verified');
        await click('#workflow-create');
        const selection='.workflow-item[data-id="greeting"]';
        await click(selection+' input.toggle');
        await condition('document.querySelector(".workflow-item input.toggle:checked")');
        await js('document.querySelector("#dialog").close()');
        await send('把问候语改成中文。');
        await condition('document.querySelector("[aria-label=合并]")');await snap('tools');
        await click('#workflows');
        const count=qty=>'document.querySelectorAll(".workflow-check[data-state=passed]").length==='+qty;
        await condition(count(1));
        assert(await js('document.querySelector(".workflow-output").textContent.includes("verified")'));
        await click(selection+' .workflow-run');await condition(count(2));
        await click('.workflow-rerun');await condition(count(3));
        await snap('workflow');
        await js('document.querySelector("#dialog").close()');
        assert(!JSON.stringify(turns).includes('echo verified'));
        assert.equal(fs.readFileSync(p+'/hello.txt','utf8'),'Hello\n');
        await label('变更');await condition('document.querySelector(".patch").textContent.includes("你好")');await snap('diff');
        await js('document.querySelector("#subdialog").close()');
        await label('合并');await condition('document.querySelector("[aria-label=撤回]")');
        assert.equal(fs.readFileSync(p+'/hello.txt','utf8'),'你好，世界！\n');
        await label('撤回');await condition('document.querySelector("[aria-label=合并]")');
        assert.equal(fs.readFileSync(p+'/hello.txt','utf8'),'Hello\n');
        const wide=win.getContentSize();
        win.setContentSize(390,470);
        await condition('innerWidth <= 464');
        assert(await js(`(()=>{
          const box=id=>document.getElementById(id).getBoundingClientRect();
          return box('send').right>innerWidth-54 && Math.abs(box('send').y-box('mode').y)<4 &&
            box('send').bottom<innerHeight && box('target').bottom<=box('mode').top;
        })()`));
        const shortcut=key=>js('document.dispatchEvent(new KeyboardEvent("keydown",{key:'+JSON.stringify(key)+',ctrlKey:true}))');
        await shortcut('f');
        await condition('document.activeElement.id==="query" && document.querySelector("#feed").inert');
        await shortcut('b');
        await condition('document.activeElement.id==="prompt" && !document.querySelector("#feed").inert');
        await shortcut('k');
        await click('#settings');
        await condition('document.querySelector("#dialog").open && !document.body.classList.contains("drawer")');
        await label('关闭设置');
        await condition('document.activeElement.id==="prompt"');
        win.setContentSize(...wide);
        await condition('innerWidth>580 && !document.querySelector("#feed").inert');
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
        await click('#settings');await label('通用设置');
        await click('#update-action');
        await condition('document.querySelector("#update-note").textContent==="已是最新版本。"');
        assert(await js('document.querySelector("#update").hidden'));
        desktop='99.0.0';
        await click('#update-action');
        await condition('document.querySelector("#update-action").textContent==="打开下载页"');
        await snap('update');
        await click('#update-action');
        await label('自动检查更新');
        await condition('!document.querySelector("#settings-body [aria-label=自动检查更新]").checked');
        await js('document.querySelector("#dialog").close()');
        assert.equal(await js('document.querySelector("#update-version").textContent'),'99.0.0');
        await click('#update');
        assert.deepEqual(opened,Array(2).fill('https://github.com/laolin5564/Liny/releases/latest'));
        assert.equal((await js('window.liny.call("state")')).value.update.automatic,false);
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
