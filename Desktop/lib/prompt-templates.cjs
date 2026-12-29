'use strict';
const fs = require('node:fs/promises');
const {constants} = require('node:fs');
const {homedir} = require('node:os');
const path = require('node:path');

const key = text => text.normalize('NFC').toLowerCase();
const headerBytes = 8192;
const normal = (bytes,stream=false) => new TextDecoder('utf-8',{fatal:true})
  .decode(bytes,{stream}).replace(/\r\n?/g,'\n');

// Only whole, balanced quoted words group arguments. Keep apostrophes in
// words and backslashes in Windows paths, even when a quote is unfinished.
function renderTemplate(body,raw='') {
  const words=raw.matchAll(/("(?:[^"\\]|\\(?!")|\\")*"|'(?:[^'\\]|\\(?!')|\\')*')(?=\s|$)|\S+/gu);
  const args=Array.from(words,([word,quoted])=>quoted
    ? quoted.slice(1,-1).replace(quoted[0]==='"' ? /\\"/g : /\\'/g,quoted[0])
    : word);
  let used=false;
  // A single pass also keeps dollar signs in supplied arguments literal.
  const text=body.replace(/\$(?:([1-9]\d*)|(@|ARGUMENTS\b)|\{(@|[1-9]\d*):-([^}]*)\}|\{@:([1-9]\d*)(?::(\d+))?\})/g,
    (_,position,all,target,fallback,start,count)=>{
      used=true;
      if (start!==undefined) {
        const from=Math.max(0,Number(start)-1);
        return args.slice(from,count===undefined ? undefined : from+Number(count)).join(' ');
      }
      const value=all || target==='@' ? args.join(' ') : args[Number(position || target)-1];
      return value || fallback || '';
    });
  return !used && raw ? text+'\n\n'+raw : text;
}

function metadata(prefix) {
  const fields={};
  const opening=/^---[ \t]*\n/.exec(prefix);
  let offset=0;
  if (opening) {
    const rest=prefix.slice(opening[0].length);
    const closing=/^---[ \t]*(?:\n|$)/m.exec(rest);
    if (closing) {
      for (const line of rest.slice(0,closing.index).split('\n')) {
        const field=/^(name|description|argument-hint):\s*(.*)$/.exec(line);
        if (field) fields[field[1]]=field[2].trim().replace(/^(["'])(.*)\1$/,'$2');
      }
      offset=opening[0].length+closing.index+closing[0].length;
    }
  }
  const first=prefix.slice(offset).split('\n').find(line=>line.trim());
  return {offset,name:fields.name,description:fields.description || '',preview:first?.trim() || '',hint:fields['argument-hint'] || ''};
}

function stripBlankLines(text) {
  const first=text.search(/\S/);
  if (first<0) return '';
  const last=text.indexOf('\n',text.trimEnd().length);
  return text.slice(text.lastIndexOf('\n',first)+1,last<0 ? undefined : last);
}

// Project folders come from the desktop's own registry. Discover candidates
// from directory entries on both requests, never from a renderer-supplied path.
async function entries(root,relative) {
  let dir=root;
  try {
    for (const part of relative.split('/')) {
      dir=path.join(dir,part);
      if (!(await fs.lstat(dir)).isDirectory()) return [];
    }
    return (await fs.readdir(dir,{withFileTypes:true})).sort((a,b)=>a.name.localeCompare(b.name,'en'));
  } catch { return []; }
}

async function read(root,relative,expand) {
  const file=path.join(root,relative);
  const info=await fs.lstat(file);
  if (!info.isFile()) return null;
  const handle=await fs.open(file,constants.O_RDONLY | (constants.O_NOFOLLOW || 0) | (constants.O_NONBLOCK || 0));
  try {
    const opened=await handle.stat();
    if (!opened.isFile() || opened.ino!==info.ino || opened.dev!==info.dev) return null;
    const rel=path.relative(root,await fs.realpath(file));
    if (rel==='..' || rel.startsWith('..'+path.sep) || path.isAbsolute(rel)) return null;
    const buffer=Buffer.alloc(headerBytes);
    const {bytesRead}=await handle.read(buffer,0,buffer.length,0);
    const prefix=normal(buffer.subarray(0,bytesRead),bytesRead<opened.size);
    if (prefix.includes('\0')) return null;
    const meta=metadata(prefix);
    if (expand) {
      const text=bytesRead===opened.size ? prefix : normal(await handle.readFile());
      if (text.includes('\0')) return null;
      meta.body=stripBlankLines(text.slice(meta.offset));
    }
    return meta;
  } finally { await handle.close(); }
}

async function promptTemplates(projects,{pid,id,args=''},home=homedir(),bundled,{preview=true}={}) {
  const project=projects.find(p=>p.id===pid);
  if (pid!=='scratch' && !project) throw Error('项目已变更，请重新打开。');
  const scopes=[];
  if (project) scopes.push({folder:project.folder,scope:'项目',pi:'.pi'});
  scopes.push({folder:home,scope:'个人',pi:'.pi/agent'});
  if (bundled) scopes.push({folder:bundled,scope:'Liny 内置'});
  const found=new Map();
  for (const {folder,scope,pi} of scopes) {
    let root;
    try {
      if (!(await fs.lstat(folder)).isDirectory()) continue;
      root=await fs.realpath(folder);
    } catch { continue; }
    for (const skill of [false,true]) {
      const bases=!pi ? [''] : skill ? ['.liny',pi,'.agents'] : ['.liny',pi];
      for (const base of bases) {
        const dir=(base ? base+'/' : '')+(skill ? 'skills' : 'prompts');
        for (const entry of await entries(root,dir)) {
          if (entry.name.startsWith('.')) continue;
          if (skill ? !entry.isDirectory() : !entry.isFile() || !/\.md$/i.test(entry.name)) continue;
          const source=dir+'/'+entry.name;
          const relative=source+(skill ? '/SKILL.md' : '');
          const origin=JSON.stringify([pid,scope,relative]);
          const chosen=id?.origin===origin;
          let meta;
          try { meta=await read(root,relative,chosen); } catch { continue; }
          if (!meta) continue;
          const name=skill ? meta.name || entry.name : entry.name.slice(0,-3);
          if (!name || name.startsWith('.') || /[\s/:\\\x00-\x1f]/.test(name)) continue;
          const command=(skill ? '/skill:' : '/')+name;
          if (found.has(key(command))) continue;
          const description=meta.description || (preview ? meta.preview : '');
          const item={id:{origin,command},command,description,hint:meta.hint,source:pi ? scope+' · '+source : scope};
          found.set(key(command),item);
          if (chosen && id.command===command) {
            if (!meta.body) throw Error('文件没有正文，已保留原草稿。');
            const raw=args.trim();
            if (!skill) {
              const text=renderTemplate(meta.body,raw);
              if (!text.trim()) throw Error('模板填入后为空，请补充参数。');
              return text;
            }
            const location=scope==='项目' ? '项目目录 '+source : scope;
            return '技能：'+name+'（'+location+'）\n\n'+meta.body+(raw ? '\n\n'+raw : '');
          }
        }
      }
    }
  }
  if (id!==undefined) throw Error('原模板或技能已移除或更名，请重新选择。');
  return [...found.values()];
}

module.exports={promptTemplates,renderTemplate};
