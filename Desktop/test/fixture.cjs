'use strict';
// Disposable loopback host shared by desktop and phone integration checks.
const {mkdtempSync, rmSync, mkdirSync, writeFileSync} = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const http = require('node:http');
const {once} = require('node:events');
const {Workspace} = require('../lib/workspace.cjs');
const {Phone} = require('../lib/phone.cjs');

async function fixture(options={}) {
  const temp = mkdtempSync(path.join(os.tmpdir(),'liny-peer-'));
  const project = path.join(temp,'示例项目');
  mkdirSync(project);
  writeFileSync(path.join(project,'info.txt'),'这是一份临时测试项目。\n');
  const requests=[];
  const server=http.createServer(async(req,res)=>{
    const data=[];
    for await (const chunk of req) data.push(chunk);
    res.setHeader('Content-Type','application/json; charset=utf-8');
    if (req.url==='/v1/models') return res.end(JSON.stringify({data:[{id:'demo-chat'},{id:'demo-code'}]}));
    if (req.url!=='/v1/chat/completions') {res.writeHead(404);return res.end('{}');}
    const request=JSON.parse(Buffer.concat(data));
    requests.push(request);
    res.end(JSON.stringify({choices:[{message:{role:'assistant',content:'收到第 '+requests.length+' 条消息。Liny 跨端连接成功。'}}],
      usage:{prompt_tokens:14,completion_tokens:8}}));
  });
  server.listen(0,'127.0.0.1');
  await once(server,'listening');
  const official=options.official||{providers:[]};
  const ws=new Workspace({root:path.join(temp,'store'),official,changed:options.changed});
  const baseURL='http://127.0.0.1:'+server.address().port+'/v1';
  const source={id:'demo-api',title:'本地示例',baseURL,protocol:'openai',models:['demo-chat','demo-code'],
    apiKey:'synthetic-model-key',stream:false,tools:false};
  await ws.put(source);
  const pid=await ws.addProject(project);
  const phone=new Phone(ws);
  async function close() {
    phone.stop();await ws.close();server.close();server.closeAllConnections();
    rmSync(temp,{recursive:true,force:true});
  }
  return {temp,project,requests,source,ws,pid,phone,close};
}
module.exports={fixture};

if (require.main===module) (async()=>{
  const f=await fixture();
  const port=Number(process.argv[2] || 19029);
  await f.phone.configure({enabled:true,mode:'direct',address:'127.0.0.1:'+port});
  if (!f.phone.online) throw Error(f.phone.error);
  const {url}=await f.phone.pair();
  process.stdout.write(url+'\n');
  const done=async()=>{await f.close();process.exit(0);};
  process.once('SIGINT',done);
  process.once('SIGTERM',done);
})().catch(e=>{console.error(e.message);process.exit(1);});
