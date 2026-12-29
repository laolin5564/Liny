'use strict';
const fs = require('node:fs/promises');
const {createHash} = require('node:crypto');
const {homedir} = require('node:os');
const path = require('node:path');
const {promptTemplates} = require('./prompt-templates.cjs');

const digest = value => createHash('sha256').update(JSON.stringify(value),'utf8').digest('hex');
const changed = () => Error('模板或技能内容已变化，请重新选择。');

// The desktop's registry decides the project. A session never lends its
// resources to another project, and an archived one offers none.
function resolve(data,body) {
  const {pid,sid=''} = body && typeof body==='object' ? body : {};
  if (typeof pid!=='string' || !pid || typeof sid!=='string') throw Error('请确认项目和对话后重试。');
  const project = data.projects.find(p=>p.id===pid);
  if (pid!=='scratch' && !project) throw Error('项目已变更，请重新打开。');
  if (sid) {
    const session = data.sessions.find(s=>s.id===sid);
    if (!session) throw Error('找不到对话。');
    if (session.archived) throw Error('该对话已归档。');
    if (session.pid!==pid) throw Error('当前对话不在这个项目中，请重新选择。');
  }
  return {pid,folder:project?.folder || ''};
}

// Null means the file disappeared or is no longer a regular file. Its metadata
// is part of the version, so an edit between listing and stat cannot be hidden.
async function versionOf(row,file) {
  let info;
  try { info = await fs.lstat(file,{bigint:true}); } catch { return null; }
  if (!info.isFile()) return null;
  return digest([row.command,row.description,row.hint,row.source,
    String(info.size),String(info.mtimeNs),String(info.ctimeNs),String(info.ino)]);
}

async function phonePrompts(data,route,body,bundled,home=homedir()) {
  if (route!=='/prompts' && route!=='/prompt') throw Error('当前桌面版暂不支持此操作。');
  const {pid,folder} = resolve(data,body);
  // Use one registry snapshot throughout, then check it again after file reads.
  const projects = folder ? [{id:pid,folder}] : [];
  const recheck = () => {
    if (resolve(data,body).folder!==folder) throw Error('项目已变更，请重新打开。');
  };
  const roots = {'项目':folder,'个人':home,'Liny 内置':bundled};
  const locate = row => {
    const [,scope,relative] = JSON.parse(row.id.origin);
    return path.join(roots[scope],relative);
  };
  // The folder is hashed too: reusing a project number for another directory
  // must not map an old choice onto a file there.
  const idOf = row => digest([folder,row.id.origin,row.id.command]);

  const rows = await promptTemplates(projects,{pid},home,bundled,{preview:false});
  if (route==='/prompts') {
    const items = await Promise.all(rows.map(async row=>{
      const version = await versionOf(row,locate(row));
      const {command,description,hint,source} = row;
      return version && {id:idOf(row),version,command,description,hint,source,
        kind:command.startsWith('/skill:') ? 'skill' : 'prompt'};
    }));
    recheck();
    return {items:items.filter(Boolean)};
  }

  const {id,version,args=''} = body;
  if (typeof id!=='string' || !id || typeof version!=='string' || !version || typeof args!=='string')
    throw Error('请重新选择模板或技能。');
  const row = rows.find(item=>idOf(item)===id);
  if (!row) throw Error('原模板或技能已移除或更名，请重新选择。');
  const file = locate(row);
  if (await versionOf(row,file)!==version) throw changed();
  const text = await promptTemplates(projects,{pid,id:row.id,args},home,bundled);
  // The file may have been saved while its body was being read.
  if (await versionOf(row,file)!==version) throw changed();
  recheck();
  return {text};
}

module.exports={phonePrompts};
