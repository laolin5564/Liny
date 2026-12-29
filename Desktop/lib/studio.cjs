'use strict';
const {uid,idPattern}=require('./store.cjs');
const path=require('node:path');
const fs=require('node:fs/promises');
const {isUtf8}=require('node:buffer');
const {createHash}=require('node:crypto');
const execFile=require('node:util').promisify(require('node:child_process').execFile);

function sshArguments(host) {
  // A destination is one argv entry. Leave SSH options, keys and jump
  // hosts in the user's OpenSSH configuration.
  if(typeof host!=='string'||!/^(?:[\p{L}\p{N}_.+-]+@)?[\p{L}\p{N}_.:][\p{L}\p{N}_.:%-]*$/u.test(host)||host.startsWith('-'))
    throw Error('请输入 SSH 配置别名、主机名或 user@host。');
  return ['-t','--',host];
}

function networkMount(file,mounts='') {
  if(/^\\\\(?:\?\\UNC\\|[^?.\\])/i.test(file))return true;
  // mountinfo contains escaped mount points and optional fields before " - ".
  // The deepest matching mount wins, including a local submount of a share.
  let length=-1,remote=false;
  for(const row of mounts.split('\n')){
    const [metadata,details]=row.split(' - ');
    if(!details)continue;
    const point=metadata.split(' ')[4]?.replace(/\\([0-7]{3})/g,(_,oct)=>String.fromCharCode(parseInt(oct,8)));
    if(!point||point.length<length||!(file===point||file.startsWith(point==='/'?'/':point+'/')))continue;
    length=point.length;
    remote=/^(nfs4?|cifs|smb3?|smbfs|ceph|9p|afs|glusterfs|(?:fuse\.)?(?:sshfs|rclone|davfs2?|s3fs|curlftpfs|gvfsd-fuse))$/.test(details.split(' ')[0]);
  }
  return remote;
}
async function remoteFile(file){
  if(process.platform==='linux'){
    const mounts=await fs.readFile('/proc/self/mountinfo','utf8').catch(()=>'');
    return networkMount(file,mounts);
  }
  if(networkMount(file))return true;
  if(process.platform==='win32'){
    const drive=/^[A-Z]:/i.exec(file)?.[0];
    if(drive){
      // Query a single existing drive mapping without mounting a share.
      const net=path.join(process.env.SystemRoot||'C:\\Windows','System32','net.exe');
      return execFile(net,['use',drive],{windowsHide:true}).then(()=>true,()=>false);
    }
  }
  return false;
}

class Studio {
  constructor(workspace,emit) {
    this.ws=workspace;
    this.terminals=new Map();
    this.emit=emit;
    this.writes=new Map();
  }

  async dispatch(arg) {
    if (arg.action==='watch') {
      this.ws.visibleSessions=new Set(arg.sessions);
      return;
    }
    if (arg.action==='readSession') return this.ws.conversation(arg.sid,true).session;
    const project=this.ws.data.projects.find(p=>p.id===arg.pid);
    if (!project) throw Error('请先打开项目。');
    if (arg.action==='terminals') {
      return [...this.terminals.values()].filter(t=>t.pid===arg.pid && !t.exit)
        .map(t=>arg.details?{id:t.id,host:t.host}:t.id);
    }
    if (['input','size','kill','attach'].includes(arg.action)) {
      const t=this.terminals.get(arg.id);
      if (!t || t.pid!==arg.pid) throw Error('原终端进程已结束，可在此目录新开终端。');
      if (arg.action==='attach') return {id:t.id,host:t.host,seq:t.seq,text:t.history,exit:t.exit};
      if (t.exit) throw Error('终端已退出。');
      if (arg.action==='input') t.proc.write(arg.text);
      if (arg.action==='size' && arg.cols>=2 && arg.rows>0) t.proc.resize(arg.cols,arg.rows);
      if (arg.action==='kill') t.proc.kill();
      return;
    }
    const checkFolder=async()=>{
      const folder=await this.ws.files.project(project.folder);
      if(folder!==project.folder)throw Error('项目位置发生变化，请重新打开。');
      return folder;
    };
    switch(arg.action) {
      case 'spawn': return this.spawn(arg.pid,await checkFolder(),arg.host);
      case 'list': return this.ws.files.editorPaths(await checkFolder());
      case 'read':
      case 'save': {
        const key=JSON.stringify([arg.pid,arg.job||'',arg.path]);
        const write=arg.action==='save';
        const update=write?{version:arg.version,text:arg.text}:undefined;
        // Serialize before realpath as well: asynchronous path resolution
        // must not reorder two saves made against the same file version.
        const queue=(this.writes.get(key)||Promise.resolve()).catch(()=>{}).then(checkFolder).then(folder=>
          arg.job?this.candidate(arg,update):this.ws.files.editorDocument(folder,arg.path,update));
        this.writes.set(key,queue);
        try {
          const result=await queue;
          if(!write&&!arg.job)result.remote=await remoteFile(path.join(project.folder,arg.path));
          return result;
        }
        finally {if(this.writes.get(key)===queue) this.writes.delete(key);}
      }
      default: throw Error('未知工作区操作。');
    }
  }

  // Edits of a proposed file live beside the saved result, not inside either
  // side of the immutable patch used by merge, undo and phone review.
  async candidate({job,pid,path:rel},update) {
    if(!idPattern.test(job))throw Error('交付编号无效。');
    const {s,turn}=this.ws.findTurn(job);
    if (s.pid!==pid || rel.endsWith('/')) throw Error('候选文件不在此项目。');
    const [,source]=await this.ws.files.pair(turn,rel);
    if(!source || !isUtf8(source) || source.includes(0)) throw Error('此候选没有可编辑的文本。');
    const hash=b=>createHash('sha256').update(b).digest('hex');
    const file=path.join(this.ws.files.job(job),'editor',hash(rel));
    let body;
    try {body=await fs.readFile(file);}
    catch(e){if(e.code!=='ENOENT')throw e; body=source;}
    const version=hash(body);
    if(!update || update.version!==version) return {text:body.toString(),version,conflict:!!update};
    await fs.mkdir(path.dirname(file),{recursive:true});
    const tmp=file+'.'+uid();
    try {await fs.writeFile(tmp,update.text,{flag:'wx'});await fs.rename(tmp,file);}
    finally {await fs.rm(tmp,{force:true});}
    return {text:update.text,version:hash(update.text)};
  }

  sshCommand(){
    return process.platform==='win32'
      ?path.join(process.env.SystemRoot||'C:\\Windows','System32','OpenSSH','ssh.exe')
      :'ssh';
  }

  spawn(pid,folder,host='') {
    const shell=process.platform==='win32'?process.env.ComSpec||'cmd.exe':process.env.SHELL||'/bin/sh';
    const id=uid();
    const args=host===''?[]:sshArguments(host);
    const proc=require('@lydell/node-pty').spawn(host?this.sshCommand():shell,args,{
      name:'xterm-256color',cols:80,rows:24,cwd:folder,env:{...process.env,TERM:'xterm-256color'}
    });
    const t={proc,id,pid,host,seq:0,history:'',exit:null};
    this.terminals.set(id,t);
    proc.onData(text=>{
      t.history+=text;
      if(t.history.length>2*1024*1024)t.history=t.history.slice(-1024*1024);
      this.emit({id,seq:++t.seq,text});
    });
    proc.onExit(({exitCode,signal})=>{
      t.exit={exitCode,signal};
      this.emit({id,seq:++t.seq,exit:t.exit});
      this.terminals.delete(id);
    });
    return {id};
  }

  close(){
    for(const t of this.terminals.values()) if (!t.exit) t.proc.kill();
    this.terminals.clear();
  }
}
module.exports={Studio,sshArguments,networkMount};
