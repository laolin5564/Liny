'use strict';
const fs = require('node:fs');
const path = require('node:path');
const { spawn } = require('node:child_process');
const { createHash } = require('node:crypto');
const { Copies } = require('./files.cjs');
const { environment, stopTree } = require('./official-process.cjs');
const { uid, now, idPattern } = require('./store.cjs');

const disk = fs.promises;
const digest = value => createHash('sha256').update(value).digest('hex');
const validID = id => typeof id==='string' && id.trim() && !id.startsWith('.') && !/[\/\\\0]/.test(id) &&
  (process.platform!=='win32' || !id.includes(':'));

// submit() is synchronous. Read just the enabled definitions at the point
// where the turn is accepted, before it can wait behind an earlier turn.
function directory(project, create=false) {
  let folder = project.folder;
  for (const part of ['.liny','workflows']) {
    folder = path.join(folder,part);
    if (create) {
      try { fs.mkdirSync(folder); }
      catch (e) { if (e.code!=='EEXIST') throw e; }
    }
    const info = fs.lstatSync(folder,{throwIfNoEntry:false});
    if (!info) return;
    if (!info.isDirectory()) throw Error('请使用项目内的普通 .liny/workflows 文件夹。');
  }
  return folder;
}

function definition(id, data) {
  if (!validID(id)) throw Error('请填写不带路径和扩展名的工作流文件名。');
  if (data?.version!==1) throw Error('不支持此版本，请使用 version 1。');
  if (!['manual','afterChanges'].includes(data.trigger)) throw Error('触发方式须为 manual 或 afterChanges。');
  if (typeof data.command!=='string' || !data.command.trim() || data.command.includes('\0')) throw Error('请填写要运行的命令。');
  if (['name','description'].some(key=>data[key]!==undefined && typeof data[key]!=='string') || data.name?.includes('\0'))
    throw Error('名称和说明须为文本。');
  if (data.requires!==undefined && (!Array.isArray(data.requires) || data.requires.some(item=>item!=='shell')))
    throw Error('当前电脑只支持 shell 能力。');
  return {id,name:data.name?.trim() || id,description:data.description?.trim() || '',
    command:data.command,trigger:data.trigger};
}

function read(project, folder, id) {
  if (!validID(id) || !folder) throw Error('找不到这项工作流，请刷新。');
  const file = path.join(folder,id+'.json');
  if (!fs.lstatSync(file,{throwIfNoEntry:false})?.isFile()) throw Error('请使用项目内的普通 JSON 文件。');
  let data,fd;
  try {
    fd=fs.openSync(file,fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    if (!fs.fstatSync(fd).isFile()) throw Error();
    data=JSON.parse(new TextDecoder('utf-8',{fatal:true}).decode(fs.readFileSync(fd)));
  }
  catch { throw Error('无法读取工作流，请检查 UTF-8 和 JSON 格式。'); }
  finally { if (fd!=null) fs.closeSync(fd); }
  const item = definition(id,data);
  const pin = project.workflowPins?.find(p=>p.id===id);
  const changed = !!pin && pin.digest!==digest(item.command);
  return {...item,changed,enabled:item.trigger==='afterChanges' && !!pin && !changed};
}

function list(project) {
  const folder = directory(project);
  if (!folder) return [];
  return fs.readdirSync(folder).filter(name=>!name.startsWith('.') && name.endsWith('.json')).sort()
    .map(name=>{
      const id = name.slice(0,-5);
      try { return read(project,folder,id); }
      catch (e) { return {id,name:id,error:e.message}; }
    });
}

function snapshot(project) {
  if (!project?.workflowPins?.length) return [];
  let folder;
  try { folder=directory(project); } catch { return []; }
  if (!folder) return [];
  const items=[];
  for (const id of project.workflowPins.map(p=>p.id).sort()) {
    try {
      const {enabled,name,trigger,command}=read(project,folder,id);
      if (enabled) items.push({id,name,trigger,command});
    } catch { /* A missing or invalid definition is shown in the manager. */ }
  }
  return items;
}

// A check rehearses Apply using the same project reader lock, patch hashes,
// three-way merge and branch rules. Its work tree AND undo journal are private.
async function candidate(ws, project, turn, root, signal) {
  const source = new Copies(path.join(root,'snapshot'));
  const rehearsal = new Copies(path.join(root,'rehearsal'));
  await disk.mkdir(source.root,{recursive:true});
  const snap = {id:uid(),sid:turn.sid};
  const {cwd,pending} = await ws.readProject(project.id,signal,async()=>{
    const cwd = await source.start(snap,project.folder,signal);
    if (turn.branch!=null && snap.branch!==turn.branch) throw Error('项目分支已改变，请切回原分支。');
    return {cwd,pending:turn.canApply};
  });
  if (pending) {
    const patch = {id:turn.id,files:structuredClone(turn.files)};
    for (const side of ['base','result']) {
      signal.throwIfAborted();
      const from = path.join(ws.files.job(turn.id),side);
      if (side==='result' && !fs.existsSync(from)) continue; // deletions only
      await disk.cp(from,path.join(rehearsal.job(turn.id),side),{recursive:true,mode:fs.constants.COPYFILE_FICLONE});
    }
    signal.throwIfAborted();
    await rehearsal.merge(patch,await disk.realpath(cwd));
  }
  return cwd;
}

// Windows cmd.exe needs a batch file for multi-line commands. The script
// lives outside the candidate, and the path passed to cmd is always relative.
function shell(cwd, command, platform=process.platform) {
  if (platform!=='win32') return {file:'/bin/sh',args:['-c',command]};
  const file=process.env.ComSpec || 'cmd.exe';
  const script=path.win32.join(path.win32.dirname(cwd),'workflow.cmd');
  return {file,args:['/d','/s','/c','..\\workflow.cmd'],script,
    body:'@echo off\r\n@chcp 65001 >nul\r\n'+command.replace(/\r?\n/g,'\r\n')+'\r\n'};
}

async function execute(cwd, command, output, signal, update) {
  const launch=shell(cwd,command);
  if (launch.script) await disk.writeFile(launch.script,launch.body);
  const env=environment(cwd,launch.file);
  for (const name of Object.keys(env)) if (/^(GIT_|OLDPWD$)/i.test(name)) delete env[name];
  env.GIT_CEILING_DIRECTORIES=path.dirname(cwd);
  const log=await disk.open(output,'wx+');
  // Send a short live tail to the renderer. The complete output stays on disk.
  let length=0;
  const refresh=()=>{
    const size=fs.fstatSync(log.fd).size;
    if (size===length) return;
    const tail=Buffer.alloc(Math.min(size,16384));
    fs.readSync(log.fd,tail,0,tail.length,size-tail.length);
    update(tail.toString('utf8'),size>tail.length);
    length=size;
  };
  let timer,stop;
  try {
    signal.throwIfAborted();
    const child=spawn(launch.file,launch.args,{cwd,env,windowsHide:true,detached:process.platform!=='win32',
      stdio:['ignore',log.fd,log.fd]});
    stop=()=>stopTree(child);
    signal.addEventListener('abort',stop,{once:true});
    timer=setInterval(()=>{try { refresh(); } catch { /* retry when the command exits */ }},250);
    const code=await new Promise((resolve,reject)=>{
      child.once('error',reject);
      child.once('close',resolve);
    });
    refresh();
    signal.throwIfAborted();
    return code;
  } finally {
    clearInterval(timer);
    if (stop) signal.removeEventListener('abort',stop);
    await log.close();
  }
}

class ProjectWorkflows {
  constructor(ws) {
    this.ws=ws;
    this.active=new Map();
    this.closing=false;
  }
  restore(turn) {
    let changed=false;
    for (const row of turn.verifications || []) if (row.state==='running') {
      Object.assign(row,{state:'interrupted',ended:now()});
      changed=true;
    }
    return changed;
  }
  snapshot(pid) {
    return snapshot(this.ws.data.projects.find(p=>p.id===pid));
  }
  async call({op,pid,id,jid,checkID,requestID,enabled,command,...form}) {
    const ws=this.ws, project=ws.data.projects.find(p=>p.id===pid);
    if (!project) throw Error('请先打开项目。');
    if (op==='list') return list(project);
    if (op==='folder') return directory(project,true);
    if (op==='create') {
      const {name,trigger,description}=definition(id,{...form,command,version:1});
      const data={version:1,name,description,trigger,command,requires:['shell']};
      const file=path.join(directory(project,true),id+'.json');
      try { fs.writeFileSync(file,JSON.stringify(data,null,2)+'\n',{flag:'wx'}); }
      catch (e) { if (e.code==='EEXIST') throw Error('同名工作流已存在，请换一个文件名。'); throw e; }
      return list(project);
    }
    if (op==='enable') {
      const pins=(project.workflowPins || []).filter(p=>p.id!==id);
      if (enabled) {
        const item=read(project,directory(project),id);
        if (item.trigger!=='afterChanges') throw Error('此工作流仅可手动运行。');
        if (command!==item.command) throw Error('命令已改变，请刷新工作流。');
        pins.push({id,digest:digest(command)});
      }
      ws.saveFields([project,{workflowPins:pins}]);
      return list(project);
    }
    const {s,turn}=ws.findTurn(jid);
    if (s.pid!==pid) throw Error('任务与项目不匹配。');
    const checks=turn.verifications || [], prior=checks.find(row=>row.id===checkID);
    if (op==='cancel' || op==='output') {
      if (!prior || !idPattern.test(checkID)) throw Error('找不到这次运行。');
      if (op==='output') return disk.readFile(path.join(ws.files.job(jid),'checks',checkID,'output.log'),'utf8');
      const job=this.active.get(jid);
      if (job?.row===prior) job.controller.abort();
      return;
    }
    if (!['run','rerun'].includes(op) || typeof requestID!=='string' || !idPattern.test(requestID))
      throw Error('工作流请求无效。');
    const same=checks.find(row=>row.requestID===requestID);
    if (same) return same.id;
    if (turn.running || !turn.files.length) throw Error('请选择已有文件改动的已结束轮次。');
    let item;
    if (op==='rerun') {
      if (!prior) throw Error('找不到要重跑的记录。');
      item={id:prior.workflowID,name:prior.workflowName,command:prior.command};
    } else {
      item=read(project,directory(project),id);
      if (command!==item.command) throw Error('命令已改变，请刷新工作流。');
    }
    return this.start(project,turn,item,requestID).row.id;
  }
  async afterChanges(project,turn,signal) {
    for (const item of turn.projectWorkflows || []) {
      signal.throwIfAborted();
      const requestID=digest(turn.id+'\0'+item.id).slice(0,32);
      if (turn.verifications?.some(row=>row.requestID===requestID)) continue;
      turn.status='运行工作流 · '+item.name;
      await this.start(project,turn,item,requestID,signal).done;
    }
  }
  start(project,turn,item,requestID,parent) {
    if (this.closing) throw Error('正在关闭工作区。');
    if (this.active.has(turn.id)) throw Error('这一轮已有工作流在运行。');
    const row={id:uid(),workflowID:item.id,workflowName:item.name,requestID,
      command:item.command,source:'candidate',host:process.platform,state:'running',started:now(),ended:0,output:''};
    this.ws.saveFields([turn,{verifications:[...(turn.verifications || []),row]}]);
    const controller=new AbortController();
    const signal=parent ? AbortSignal.any([controller.signal,parent]) : controller.signal;
    const job={row,controller};
    this.active.set(turn.id,job);
    job.done=this.run(project,turn,row,signal);
    return job;
  }
  async run(project,turn,row,signal) {
    const dir=path.join(this.ws.files.job(turn.id),'checks',row.id), temp=path.join(dir,'temp');
    try {
      const cwd=await candidate(this.ws,project,turn,temp,signal);
      const code=await execute(cwd,row.command,path.join(dir,'output.log'),signal,(output,truncated)=>{
        Object.assign(row,{output,truncated});
        this.ws.emit(false);
      });
      if (code!==null) row.exitCode=code;
      row.state=code===0 ? 'passed' : 'failed';
    } catch (e) {
      row.state=signal.aborted ? this.closing ? 'interrupted' : 'cancelled' : 'error';
      if (!signal.aborted) row.output+=(row.output?'\n':'')+'工作流未能完成，'+e.message;
    } finally {
      row.ended=now();
      await disk.rm(temp,{recursive:true,force:true,maxRetries:3}).catch(()=>{});
      this.active.delete(turn.id);
      try { this.ws.emit(); }
      catch { this.ws.unsaved=true; this.ws.emit(false); }
    }
  }
  async close() {
    this.closing=true;
    const jobs=[...this.active.values()];
    for (const job of jobs) job.controller.abort();
    await Promise.allSettled(jobs.map(job=>job.done));
  }
}

module.exports = { ProjectWorkflows, shell };
