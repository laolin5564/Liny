import {createElement, GitBranch, Search, Settings2, Smartphone, SquarePen, FolderPlus, PanelLeft, Files, SlidersHorizontal,
  FolderOpen, Blocks, Box, ChevronDown, UsersRound, Square, ArrowUp, Plus, X, Check, MoreHorizontal, Pin,
  ArrowLeft, RefreshCw, Server, Cpu, Monitor, ChevronRight, MessageSquare, Copy, Pencil, Trash2, Archive,
  Terminal, Unplug, ScanLine, Globe, FileCode2, Undo2, AlertCircle, CheckCircle2, LoaderCircle, Wifi, ShieldCheck,
  Sun, Moon, Laptop, ArrowDown, BookOpen, Folder, Activity, CircleHelp, Circle, BadgeCheck, Save, ClipboardCopy, Zap, Download} from 'lucide';
import {renderMarkdown} from './markdown.mjs';
import DOMPurify from 'dompurify';
import {Drafts} from './drafts.mjs';
import {bindPromptMenu} from './prompt-menu.mjs';
import {bindConversationTree} from './conversation-tree.mjs';
import {matcher, previewMatch} from './literal.mjs';
import {RoundSearch} from './round-search.mjs';
import {TranscriptWindow,patchMarkdown} from './transcript.mjs';
import {clearPatch,renderPatch} from './patch.mjs';
import {ServiceDrafts,serviceRoot,addModelIDs,modelOptions,canChooseFast,restoreDirectory} from './service-drafts.mjs';

import {mountStudio} from './studio.mjs';
import {bindRepos} from './repos.mjs';
import {bindProjectWorkflows} from './project-workflows.mjs';

// The primary pane owns sidebar and app settings. Each extra chat gets its
// own transcript, composer, dialogs and selection, sharing only the engine.
const template=document.body.cloneNode(true);
let workbench;
const attachments=new Map();
const treeViews=new Map();
const pictureDB=new Promise(resolve=>{
  const req=indexedDB.open('liny-composer',1);
  req.onupgradeneeded=()=>req.result.createObjectStore('images');
  req.onsuccess=()=>resolve(req.result);
  req.onerror=()=>resolve(null);
});
function pictures(id){
  if(!attachments.has(id)){
    attachments.set(id,pictureDB.then(db=>new Promise(resolve=>{
      if(!db)return resolve([]);
      const get=db.transaction('images').objectStore('images').get(id);
      get.onsuccess=()=>resolve(get.result||[]);
      get.onerror=()=>resolve([]);
    })));
  }
  return attachments.get(id);
}
function spawnChat(pane){
  const scope=pane.host.attachShadow({mode:'open'});
  scope.append(document.querySelector('link[rel=stylesheet]').cloneNode(),...template.cloneNode(true).children);
  scope.querySelector('#rail').removeAttribute('class');
  for(const selector of ['#rail','#drawer-mask','#collapse','#choose-folder'])scope.querySelector(selector).hidden=true;
  return chat(scope,pane);
}
function chat(scope,pane){
const icons = {GitBranch, Search, Settings2, Smartphone, SquarePen, FolderPlus, PanelLeft, Files, SlidersHorizontal,
  FolderOpen, Blocks, Box, ChevronDown, UsersRound, Square, ArrowUp, Plus, X, Check, MoreHorizontal, Pin,
  ArrowLeft, RefreshCw, Server, Cpu, Monitor, ChevronRight, MessageSquare, Copy, Pencil, Trash2, Archive,
  Terminal, Unplug, ScanLine, Globe, FileCode2, Undo2, AlertCircle, CheckCircle2, LoaderCircle, Wifi, ShieldCheck,
  Sun, Moon, Laptop, ArrowDown, BookOpen, Folder, Activity, CircleHelp, Circle, BadgeCheck, Save, ClipboardCopy, Zap, Download};
const icon = (name,size=17) => createElement(icons[name],{width:size,height:size,'stroke-width':1.85,'aria-hidden':'true'});
const $ = id=>scope.getElementById(id);
for (const target of scope.querySelectorAll('[data-icon]')) target.prepend(icon(target.dataset.icon.split('-')
  .map(s=>s[0].toUpperCase()+s.slice(1)).join('')));
const el = (tag,cls,...children)=>{
  const node=document.createElement(tag);
  if (cls) node.className=cls;
  node.append(...children.filter(x=>x!=null));
  return node;
};
const btn = (cls,title,action,...children)=>{
  const b=el('button',cls,...children);
  b.title=title;b.setAttribute('aria-label',title);
  b.onclick=event=>Promise.resolve().then(()=>action(event)).catch(notify);
  return b;
};
function field(label,input,tip='') {
  return el('label','field',label,input,tip?el('small','',tip):null);
}
function input(value='',placeholder='',type='text') {
  const control=el('input','control');control.type=type;control.value=value;control.placeholder=placeholder;
  control.autocomplete='off';control.spellcheck=false;return control;
}
function select(options, value, style='control') {
  const control=el('select',style);
  for (const [id,name] of options) control.add(new Option(name,id));
  control.value=value;return control;
}
function toggle(on,label,handler) {
  const control=input('','','checkbox');control.checked=on;control.className='toggle';
  control.setAttribute('aria-label',label);
  if (handler) control.onchange=async()=>{
    const checked=control.checked;
    try { await handler(checked); }
    catch (error) {
      if (control.checked===checked) control.checked=!checked;
      notify(error);
    }
  };
  return control;
}
let S, project=pane?.pid||'scratch', picks=[], mode='agent', auto=true, pending=false, dirty=false, page='', editTicket=0;
const drafts=new Drafts();
let selectionTicket=0, destination=null, switching=false, createdDraft=null;
let folded=false,drawer=false;
let userChose=false, codexFast=false, jump=false, toastTimer;
let sidebarState, groups=new Map(), sessionRows=new Map(), turnRows=new Map();
const transcript=new TranscriptWindow();
const modeLabels={agent:'开发',edit:'编辑',ask:'问答'};
const auth={official:'官方账号',signedOut:'未登录',key:'API 密钥',missing:'未安装',unknown:'待确认',configured:'已配置'};
const current=()=>S.current?.session;
const provider=id=>S.providers.find(p=>p.id===id);
const enabled=()=>S.providers.filter(p=>p.enabled);
const activeProject=()=>S.projects.find(p=>p.id===project);
// Includes removed accounts, so old turns keep their name and icon.
const codexAccount=id=>S?.accounts?.find(a=>a.id===id);
const isCodex=id=>id==='codex' || !!codexAccount(id);
const displayName=id=>provider(id)?.title||(codexAccount(id)?.removed?'Codex · '+codexAccount(id).title+'（已移除）':id);
const fastFor=pick=>isCodex(pick.provider) && canChooseFast(provider(pick.provider),[{...pick,provider:'codex'}]);
const pairName = p=>p.title.replace('Google ','').replace(' · Codex','');
const message = err=>err instanceof Error?err.message:String(err);
function notify(err) {
  clearTimeout(toastTimer);
  const host=$('subdialog').open?$('subdialog'):$('dialog').open?$('dialog'):pane?scope:document.body;
  host.append($('toast'));
  $('toast').textContent=message(err);$('toast').hidden=false;
  toastTimer=setTimeout(()=>{$('toast').hidden=true;},3900);
}
async function call(op,arg={}) {
  if(pane && op==='state')arg={...arg,paneSession:pane.tab.sid||''};
  if(pane && op==='send')arg={...arg,detached:true};
  const result=await window.liny.call(op,arg);
  if (!result.ok) throw Error(result.error);
  if(pane && op==='send' && result.value.sids?.length){
    pane.tab.sid=result.value.sids[0];
    pane.persist();pane.watch();
  }
  return result.value;
}
function copy(value) {
  return navigator.clipboard.writeText(value).then(()=>notify('已复制')).catch(()=>notify('复制失败，请手动选中复制。'));
}
function open(id,...nodes) {
  if (drawer) setRail(false);
  const dialog=$(id);
  $(id==='dialog'?'panel':'editor').replaceChildren(...nodes);
  if (!dialog.open) dialog.showModal();
}
function close() { $('subdialog').close(); $('dialog').close(); page=''; }
function header(title,which='subdialog',prefix) {
  $(which).setAttribute('aria-label',title);
  return el('header','dialog-title',prefix,el('h2','',title),el('div','spacer'),btn('icon','关闭',()=>$(which).close(),icon('X',19)));
}
const go=(id,fn)=>{$(id).onclick=()=>Promise.resolve().then(fn).catch(notify);};
function chooseFirst() {
  const available=enabled();
  const selected=available.find(p=>p.id===S.defaults.provider) || available.find(p=>p.available);
  const model=selected?.id===S.defaults.provider?S.defaults.model:'';
  const removed=selected?.kind==='api' && model && !selected.models.some(m=>m.id===model);
  picks=selected?[{provider:selected.id,model:removed?'':model}]:[];
  mode=S.defaults.mode;auto=S.defaults.auto;
}
async function changeSession(id,pid='scratch',restore=false) {
  if(pane)return;
  if(id&&workbench.existing(id))return;
  const switchingProject=!id&&pid!==project;
  if(switchingProject&&restore){
    const saved=workbench.savedHome(pid);
    if(saved&&S?.sessions.some(row=>row.id===saved&&row.pid===pid))id=saved;
  }
  const ticket=++selectionTicket;
  promptMenu.close();
  destination=null;
  createdDraft=null;
  switching=true;
  resize();
  try {
    await call('select',{id});
    if (ticket!==selectionTicket) return;
    // Only a new project without a session needs an explicit draft switch.
    // Reopening the current row must preserve unsent model and mode choices.
    if (!id && pid!==project) destination={id,pid};
    if (id!==S?.selected || destination) jump=true;
    await refresh();
    if (ticket===selectionTicket) {
      if (compactRail?.matches) setRail(false);
      if(switchingProject)workbench.focus();else workbench.showHome();
    }
  } finally {
    if (ticket===selectionTicket) {switching=false;resize();promptMenu.update();}
  }
}
async function addProject() {
  const pid=await call('project');
  if (pid) await changeSession('',pid,true);
}
// Preserve each split's draft and re-use an open view for source jumps.
const conversationTree=bindConversationTree({$,el,btn,icon,call,open,close,header,current,displayName,
  turns:()=>S.current?.turns || [],
  choice:()=>picks[0] && {...picks[0],mode,auto,codexFast},
  source:id=>S.sessions.find(s=>s.id===id&&s.pid===project) || S.archived.find(s=>s.id===id&&s.pid===project),
  async navigate(id,jid) {
    // Activating an off-screen tab may mount its controller for the first time.
    if (workbench.existing(id)) {
      const view=Array.from(treeViews.values()).find(v=>v.id()===id);
      return view?.locate(id,jid);
    }
    const home=treeViews.get(null);
    if (home.id()===id) {
      workbench.showHome();
      return home.locate(id,jid);
    }
    if (!pane) await changeSession(id);
    else {
      selectionTicket++;
      pane.tab.sid=id;
      pane.persist();pane.watch();
    }
    await treeViews.get(pane)?.locate(id,jid);
  }
});
treeViews.set(pane,{
  id:()=>pane?pane.tab.sid:S?.selected,
  async locate(id,jid) {
    await refresh();
    if (S.selected!==id) return;
    if (jid) revealRound(jid,'提问');
    else $('prompt').focus({preventScroll:true});
  }
});
function resize() {
  const field=$('prompt');field.style.height='auto';field.style.height=Math.min(Math.max(58,field.scrollHeight),205)+'px';
  $('send').disabled=switching || !field.value.trim() || !picks.length || $('send').dataset.busy==='1';
}
function saveChoices(){
  if(!S||!userChose||!picks.length)return;
  try{localStorage.setItem('choices.'+draftID(),JSON.stringify({picks,mode,auto,codexFast}));}catch{}
}
function restoreChoices(){
  try{
    const c=JSON.parse(localStorage.getItem('choices.'+draftID()));
    if(!c?.picks?.length||!c.picks.every(t=>provider(t.provider)?.enabled))return;
    ({picks,mode,auto,codexFast}=c);
    userChose=true;
  }catch{}
}
function draftID() { return 'draft.'+(S.selected || (pane?pane.key:project)); }
async function renderPictures(id){
  const items=await pictures(id);
  if(!S||draftID()!==id)return;
  const holder=$('previews');
  holder.hidden=!items.length;
  holder.replaceChildren(...items.map(item=>{
    const img=el('img','');
    img.src=item.url;img.alt=item.name;
    return btn('','移除 '+item.name,()=>savePictures(id,items.filter(x=>x!==item)),img,'×');
  }));
}
async function savePictures(id,items){
  attachments.set(id,Promise.resolve(items));
  renderPictures(id);
  const db=await pictureDB;
  if(!db){notify('图片草稿仅在本次运行中保留。');return;}
  const store=db.transaction('images','readwrite').objectStore('images');
  const request=items.length?store.put(items,id):store.delete(id);
  request.onerror=()=>notify('图片草稿未写入本机。');
}
async function attach(files){
  if(!S)return;
  const id=draftID();
  const additions=await Promise.all([...files].map(file=>new Promise((resolve,reject)=>{
    const reader=new FileReader();
    reader.onload=()=>resolve({url:reader.result,name:file.name});
    reader.onerror=()=>reject(Error('读取图片失败。'));
    reader.readAsDataURL(file);
  })));
  await savePictures(id,[...await pictures(id),...additions]);
}
go('attach',()=>$('pictures').click());
$('pictures').onchange=()=>{
  attach($('pictures').files).catch(notify);
  $('pictures').value='';
};
for(const type of ['paste','drop','dragover'])$('composer').addEventListener(type,e=>{
  const transfer=e.clipboardData||e.dataTransfer;
  if(!transfer?.types.includes('Files'))return;
  e.preventDefault();
  if(type!=='dragover')attach([...transfer.files].filter(f=>f.type.startsWith('image/'))).catch(notify);
});
function otherDraft() {
  renderPictures(draftID());
  const [next]=drafts.alternates(draftID());
  $('other-draft').hidden=!next;
  $('draft-preview').textContent=next?'另一份草稿 · '+next.slice(0,140):'';
}
go('other-draft',()=>{
  const field=$('prompt');
  promptMenu.close();
  field.value=drafts.swap(draftID(),field.value);
  otherDraft();
  resize();
  field.focus();
});
function draftChanged() {
  resize();
  if (S) drafts.write(draftID(),$('prompt').value);
}
const promptMenu=bindPromptMenu({$,el,call,notify,changed:draftChanged,
  owner:()=>S && !switching ? {pid:project,draft:draftID()} : null});
const projectWorkflows=bindProjectWorkflows({$,el,btn,icon,call,open,header,input,field,select,toggle,refresh,platform:()=>S.platform});
function refresh() {
  if (pending) {dirty=true;return pending;}
  pending=refreshAll().finally(()=>{pending=false;});
  return pending;
}
async function refreshAll() {
  do {
    dirty=false;
    // A selection or send can finish while a state request is in flight.
    // Its old reply must not consume the new project destination or scroll jump.
    const ticket=selectionTicket, choice=destination, jumping=jump, created=createdDraft;
    const stale=()=>ticket!==selectionTicket || choice!==destination || jumping!==jump || created!==createdDraft;
    const request=S && !jump && !choice && !created ? {revision:S.revision,selected:S.selected,append:true} : {};
    if (S?.providersTag) request.knownProviders=S.providersTag;
    let info;
    try {
      info=await call('state',request);
      if (stale()) {dirty=true;continue;}
      if (info.partial) {
        if (request.append && request.selected===info.selected && Number.isSafeInteger(info.revision) &&
            info.revision>=request.revision && (info.turn===null || info.revision>request.revision) &&
            applyStream(info.turn)) {
          S.revision=info.revision;
          continue;
        }
        info=null;
      }
      if (info?.providersUnchanged) info=restoreDirectory(info,S);
      if (!info || (S && info.revision<S.revision)) {
        info=await call('state');
        if (stale()) {dirty=true;continue;}
        if (info.partial || info.providersUnchanged || (S && info.revision<S.revision))
          throw Error('对话未能同步，请稍后重试。');
      }
    } catch (error) {
      if (stale()) {dirty=true;continue;}
      throw error;
    }
    const previous=S;
    S=info;
    if(!previous&&!pane&&!S.selected){
      try {
        const active=localStorage.getItem('workbench.active');
        if(S.projects.some(p=>p.id===active))project=active;
      }catch{}
    }
    if (S.unsaved && !previous?.unsaved) notify('这轮内容尚未保存到本机，请检查磁盘空间与目录权限。');
    destination=null;
    if (!previous || S.selected!==previous.selected || choice?.id===S.selected) {
      promptMenu.close();
      if (choice && !choice.id && !S.selected) project=choice.pid;
      const currentSession=current();
      if (currentSession) {
        project=currentSession.pid;picks=[{provider:currentSession.provider,model:currentSession.model}];
        mode=currentSession.mode;auto=currentSession.auto;
      } else chooseFirst();
      codexFast=currentSession?.codexFast===true;
      userChose=!!currentSession;
      if(!currentSession || drafts.read(draftID()))restoreChoices();
      const field=$('prompt');
      // A first send replaces the project draft with a new session. Carry
      // only edits made after sending, never across a manual selection.
      const carry=createdDraft && createdDraft.id===S.selected && !previous?.selected;
      const draft=drafts.restore(draftID(),!previous || carry?field.value:'');
      if (carry && field.value) drafts.write(createdDraft.source,'');
      createdDraft=null;
      if (field.value!==draft) field.value=draft;
      otherDraft();
      promptMenu.update();
      jump=true;
    } else if (!current() && !userChose && (!picks.length || !$('prompt').value.trim())) chooseFirst();
    // Keep intentionally chosen models on other providers. Hidden, disabled
    // entries must not travel with the next parallel send.
    picks=picks.filter(t=>provider(t.provider)?.enabled);
    render();
    if (previous && $('query').value.trim() && (S.sessions.length!==previous.sessions.length ||
        S.sessions.some((row,i)=>row.id!==previous.sessions[i]?.id || row.updated!==previous.sessions[i]?.updated))) {
      queueSearch(false);
    }
    if (page==='models' && $('dialog').open) renderSettings();
    if (page==='phone' && $('dialog').open) phoneStatus();
    if (page==='general' && $('dialog').open) updateStatus();
    if (page==='find' && $('dialog').open) updateFind?.();
  } while (dirty);
}
function applyStream(turn) {
  if (turn===null) return true;
  if (!turn?.id || current()?.id!==S.selected || transcript.session!==S.selected ||
      transcript.turns!==S.current?.turns) return false;
  const rows=S.current?.turns, i=rows?.findLastIndex(t=>t.id===turn.id) ?? -1;
  if (i<0) return false;
  const append=turn.append;
  turn=transcript.expand(rows[i],turn);
  if (!turn) return false;
  if (turn===rows[i]) return true;
  const updateMatches=page==='find' && $('dialog').open && (!append || append.text.length || append.steps.length);
  if (!transcript.includes(i)) {
    // Keep new text available to search and to the next page. There is no
    // reason to fetch the complete conversation while reading an old round.
    rows[i]=turn;
    if (updateMatches) updateFind?.(turn,i);
    return true;
  }
  const view=turnRows.get(turn.id);
  if (!view || !view.node.isConnected) return false;
  const feed=$('feed'), selection=getSelection();
  const following=!transcript.newer && feed.scrollHeight-feed.clientHeight-feed.scrollTop<2 &&
    (selection.isCollapsed || !selection.containsNode($('messages'),true));
  rows[i]=turn;
  turnView(turn,view,append);
  if (updateMatches) updateFind?.(turn,i);
  if (following) feed.scrollTop=feed.scrollHeight;
  else latestButton();
  return true;
}
// Keep existing nodes connected, including selected text and focused controls.
function reconcile(parent,nodes) {
  const keep=new Set(nodes);
  for (const child of [...parent.children]) if (!keep.has(child)) child.remove();
  let cursor=parent.firstElementChild;
  for (const node of nodes) {
    if (cursor===node) cursor=cursor.nextElementSibling;
    else if (node.isConnected && parent.isConnected && parent.moveBefore) parent.moveBefore(node,cursor);
    else parent.insertBefore(node,cursor);
  }
}
let hits=new Map(),searchTimer,searchGeneration=0,searching=false,submitQuery=false;
function queueSearch(typing=true) {
  const term=$('query').value.trim(), ticket=++searchGeneration;
  clearTimeout(searchTimer);
  if (typing || !term) {hits=new Map();submitQuery=false;}
  searching=!!term;
  if (!term) {
    call('search',{term:''}).catch(notify);
    if (S) sidebar();
    return;
  }
  if (S) sidebar();
  searchTimer=setTimeout(async()=>{
    try {
      const rows=await call('search',{term});
      if (ticket!==searchGeneration) return;
      hits=new Map(rows.map(row=>[row.sid,row]));
    } catch (e) {
      if (ticket===searchGeneration) {
        hits=new Map();
        submitQuery=false;
        notify(e);
      }
    }
    finally {
      if (ticket===searchGeneration) {
        searching=false;
        if (S) sidebar();
        if (submitQuery && scope.activeElement===$('query')) $('sessions').querySelector('.session .name')?.click();
        submitQuery=false;
      }
    }
  },typing?85:0);
}
function hitLabel(title,hit) {
  if (!hit) return el('span','ellipsis',title);
  const node=el('small','ellipsis',hit.label+' · ');
  const {snippet,from,to}=hit;
  node.append(snippet.slice(0,from),el('mark','',snippet.slice(from,to)),snippet.slice(to));
  return el('span','match-text',el('span','ellipsis',title),node);
}
let highlightTimer;
function revealRound(id,origin,term,step,index) {
  if (!turnRows.has(id) && transcript.reveal(id,index)) drawTranscript();
  const view=turnRows.get(id), node=view?.node;
  if (!node) {notify('这轮对话已不在当前记录中，请重新查找。');return;}
  let part=origin==='回答'?view.answer:origin==='提问'?view.question:origin==='文件'?view.actions:null;
  if (origin==='步骤' && view.details) {
    view.details.open=true;
    part=view.details.children[step+1]||view.details;
  }
  (part||node).scrollIntoView({block:part===view.actions?'center':'start'});
  // Highlight the rendered text without mutating any Markdown nodes, so a
  // live answer and the user's selection keep their identities.
  if (globalThis.CSS?.highlights && globalThis.Highlight) {
    CSS.highlights.delete('found');
    if (term && part && origin!=='文件') {
      const find=matcher(term), it=document.createTreeWalker(part,NodeFilter.SHOW_TEXT);
      for (let text=it.nextNode();text;text=it.nextNode()) {
        const at=find(text.data);
        if (at<0) continue;
        const range=new Range();
        range.setStart(text,at);range.setEnd(text,Math.min(text.length,at+term.length));
        CSS.highlights.set('found',new Highlight(range));
        const feed=$('feed'), bounds=feed.getBoundingClientRect();
        const match=range.getClientRects()[0]||range.getBoundingClientRect();
        feed.scrollTop+=match.top-bounds.top-feed.clientHeight*0.3;
        // Code and tables have independent horizontal scroll positions.
        const wide=text.parentElement?.closest('pre code, table');
        if (wide && wide.scrollWidth>wide.clientWidth) {
          const box=wide.getBoundingClientRect();
          if (match.left<box.left || match.right>box.right)
            wide.scrollLeft+=match.left-box.left-16;
        }
        clearTimeout(highlightTimer);highlightTimer=setTimeout(()=>CSS.highlights.delete('found'),4800);
        break;
      }
    }
  }
  node.classList.add('located');
  latestButton();
  setTimeout(()=>node.classList.remove('located'),1800);
}
async function openMatch(id,node) {
  const row=sessionRows.get(id), term=$('query').value.trim();
  if (!node.isConnected || row?.node!==node || sidebarState.query!==term) return;
  const hit=row.hit, opening=changeSession(id), ticket=selectionTicket;
  await opening;
  if (!hit || ticket!==selectionTicket || S.selected!==id || $('query').value.trim()!==term) return;
  // A background refresh can return a new object for the same result.
  const fresh=hits.get(id);
  if (fresh?.jid===hit.jid && fresh.label===hit.label) revealRound(hit.jid,hit.label,term);
}
function sidebar() {
  const query=$('query').value.trim(), {sessions,projects,selected}=S;
  const prev=sidebarState,count=S.archived.length;
  if (!prev) $('query').addEventListener('blur',()=>{submitQuery=false;});
  if (prev && prev.hits===hits && prev.searching===searching && query===prev.query && selected===prev.selected && count===prev.count &&
      projects.length===prev.projects.length && projects.every(({id,name},i)=>id===prev.projects[i].id && name===prev.projects[i].name) &&
      sessions.length===prev.sessions.length && sessions.every((s,i)=>{
        const old=prev.sessions[i];
        return s.id===old.id && s.pid===old.pid && s.title===old.title && s.running===old.running &&
          s.pinned===old.pinned && s.unread===old.unread;
      })) return;
  const nextGroups=new Map(),nextRows=new Map(),sections=[];
  const focused=query && scope.activeElement?.matches('.session .name') ? scope.activeElement : null;
  const find=matcher(query);
  const byProject=new Map([...projects,{id:'scratch',name:'自由对话'}].map(p=>[p.id,{...p,rows:[]}]));
  for (const s of sessions) {
    const group=byProject.get(s.pid);
    const hit=query?hits.get(s.id):null;
    if (!group || (query && !hit && find(s.title+' '+group.name)<0)) continue;
    const old=sessionRows.get(s.id), lead=s.running?'busy-dot':s.unread?'unread':s.pinned?'pin':'';
    const node=old?.node || el('div','session',
      btn('name',s.title,e=>e.shiftKey&&project===s.pid?workbench.session(s.id,s.title):openMatch(s.id,node)),
      btn('icon more','对话菜单',()=>sessionMenu(s),icon('MoreHorizontal',16)));
    if (!old || old.hit!==hit || old.title!==s.title || old.lead!==lead || old.pinned!==s.pinned) {
      const leading=lead==='pin'?icon('Pin',13):lead?el('span',lead):null;
      // Preserve the focused button when a text match arrives after a title match.
      const button=node.firstElementChild;
      button.draggable=true;
      button.ondragstart=e=>e.dataTransfer.setData('application/x-liny-tab','session:'+s.id);
      button.title=hit?s.title+' · '+hit.snippet:s.title;
      button.setAttribute('aria-label',button.title);
      button.replaceChildren(...[leading,hitLabel(s.title,hit)].filter(Boolean));
      node.lastElementChild.onclick=()=>sessionMenu(s);
      node.classList.toggle('match',!!hit);
    }
    node.classList.toggle('selected',s.id===selected);
    if (!old || s.id===selected || s.id===prev?.selected)
      node.firstElementChild.setAttribute('aria-current',s.id===selected?'page':'false');
    group.rows.push(node);
    nextRows.set(s.id,{node,title:s.title,lead,pinned:s.pinned,hit});
  }
  for (const {id,name,rows} of byProject.values()) {
    if (!rows.length && query) continue;
    const old=groups.get(id);
    const group=old?.name===name?old.node:el('section','project',el('div','group-name',
      btn('name','打开项目工作区',()=>changeSession('',id,true),icon(id==='scratch'?'MessageSquare':'Folder',16),
        el('span','ellipsis',name)),btn('icon','新对话',()=>changeSession('',id),icon('Plus',16))));
    if (!rows.length) rows.push(el('p','empty',id==='scratch'?'还没有对话':'在这里开启新对话'));
    reconcile(group,[group.firstElementChild,...rows]);
    nextGroups.set(id,{node:group,name});sections.push(group);
  }
  if (query) {
    const status=el('p','search-progress',searching?'正在搜索正文…':nextRows.size?'找到 '+nextRows.size+' 段对话':'没有找到相关对话');
    status.setAttribute('role','status');
    sections.unshift(status);
  }
  if (count) sections.push(btn('nav muted','已归档',archived,icon('Archive'),'已归档 · '+count));
  reconcile($('sessions'),sections);
  groups=nextGroups;sessionRows=nextRows;sidebarState={query,selected,count,projects,sessions,hits,searching};
  if (focused && scope.activeElement===document.body) {
    (focused.isConnected ? focused : $('query')).focus({preventScroll:true});
  }
}
function sessionMenu(s) {
  const title=input(s.title);const act=async change=>{await call('session',{id:s.id,change});$('subdialog').close();};
  title.onkeydown=e=>{if (e.key==='Enter' && !e.repeat && !e.isComposing && e.keyCode!==229) act({title:title.value}).catch(notify);};
  open('subdialog',header('管理对话'),el('div','pad stack',field('对话名称',title),
    el('div','actions',btn('soft','归档',()=>act({archived:true}),icon('Archive'),'归档'),
    btn('soft','置顶',()=>act({pinned:!s.pinned}),icon('Pin'),s.pinned?'取消置顶':'置顶'),el('div','spacer'),
    btn('primary','保存',()=>act({title:title.value}),'保存'))));
  title.select();
}
function archived() {
  open('subdialog',header('已归档'),el('div','pad stack',...S.archived.map(s=>el('div','row',el('span','grow',s.title),
    btn('soft','恢复',async()=>{await call('session',{id:s.id,change:{archived:false}});$('subdialog').close();await changeSession(s.id);},'恢复')))));
}
function render() {
  if(!pane)sidebar();
  const folder=activeProject();
  $('location').textContent=folder?.name || '自由对话';
  $('location').disabled=!folder;
  $('title').textContent=current()?.title||'新对话';
  if(pane){
    if(!S.selected&&pane.tab.sid&&!S.sessions.some(s=>s.id===pane.tab.sid))pane.tab.sid='';
    pane.tab.title=$('title').textContent;
    pane.label();pane.persist();
  }else workbench.sync(project,S.selected,$('title').textContent);
  const turns=S.current?.turns||[],running=turns.find(t=>t.canCancel),files=turns.findLast(t=>t.files.length);
  $('changes').hidden=!files;
  projectWorkflows.render(folder,turns);
  findButton.hidden=!turns.length;
  conversationTree.render();
  $('stop').hidden=!running;
  $('team').hidden=!!current();
  $('participants').hidden=picks.length<2;
  if (picks.length>1) $('participants').replaceChildren(...picks.map(p=>el('span','pill',displayName(p.provider))));
  const target=picks[0], row=provider(target?.provider);
  $('target-name').textContent=picks.length>1?picks.length+' 个并行对话':row ?
    (target.model?row.models.find(m=>m.id===target.model)?.title||target.model:pairName(row)):'选择模型';
  const speed=$('codex-fast');
  speed.hidden=!picks.some(fastFor);
  speed.setAttribute('aria-pressed',String(!speed.hidden && codexFast));
  speed.title=codexFast?'ChatGPT 快速模式已开启，额度消耗更多。点击切回标准模式':'开启 ChatGPT 快速模式，回复更快，额度消耗更多';
  const allowed=['agent','edit','ask'].filter(m=>picks.every(t=>provider(t.provider)?.modes.includes(m)));
  $('mode').hidden=!row;
  if (!allowed.includes(mode)) mode=allowed.at(-1)||'ask';
  const modes=$('mode');
  if (modes.options.length!==allowed.length || allowed.some((m,i)=>modes.options[i].value!==m))
    modes.replaceChildren(...allowed.map(m=>new Option(modeLabels[m],m)));
  if (modes.value!==mode) modes.value=mode;
  $('auto').checked=auto;
  saveChoices();
  $('auto-holder').hidden=!row || !folder || mode==='ask';
  $('caption').textContent=folder?'当前项目 · '+folder.name:
    enabled().some(p=>p.available)?'直接开始对话，或打开项目让模型读取和修改代码。':'连接已登录的客户端，或添加自己的模型 API。';
  const device=S.phone;
  $('phone-status').className=device.online?'unread':'';
  $('update').hidden=!S.update.latest;
  $('update-version').textContent=S.update.latest;
  const error=!row?(enabled().length?'请选择一个模型':'连接模型后就可以发送消息'):!row.enabled?'请选择已启用的服务':row.kind==='cli' && !row.available?row.message:'';
  const full=mode==='agent' && picks.some(p=>isCodex(p.provider));
  $('hint').textContent=error || (!folder ? '自由对话不关联本机项目' : mode==='ask'?'问答模式不合并文件':mode==='edit'?'在副本中编辑项目文件':'开发模式可执行本机命令') + (full?' · Codex 完全权限':'');
  if (!error && !speed.hidden && codexFast) $('hint').prepend('ChatGPT 快速模式 · 额度消耗更多 · ');
  $('hint').title=$('hint').textContent;
  $('indicator').textContent=running?running.status:row?.kind==='api'?'API':row?.plan||'';
  $('blank').hidden=!!turns.length;
  const feed=$('feed'),messages=$('messages'),selection=getSelection();
  const following=jump || (!transcript.newer && feed.scrollHeight-feed.clientHeight-feed.scrollTop<2 &&
    (selection.isCollapsed || !selection.containsNode(messages,true)));
  // Local changes such as switching model or mode reuse the same snapshot.
  if (jump || transcript.turns!==turns || transcript.session!==S.selected) {
    transcript.sync(S.selected,turns,jump);
    drawTranscript();
  }
  resize();
  if (following) feed.scrollTop=feed.scrollHeight;
  latestButton();
  jump=false;
}
function drawTranscript(extension) {
  const {turns,start}=extension || {turns:transcript.visible,start:transcript.start};
  const messages=$('messages'),next=new Map();
  for (const [i,t] of turns.entries()) {
    const view=turnView(t,turnRows.get(t.id));
    const number=start+i+1;
    if (view.number!==number) {
      view.number=number;
      view.node.setAttribute('aria-label','第 '+number+' 轮');
    }
    next.set(t.id,view);
  }
  if (extension) {
    const nodes=Array.from(next.values(),v=>v.node);
    if (extension.older) messages.prepend(...nodes);
    else messages.append(...nodes);
    for (const [id,view] of next) turnRows.set(id,view);
  } else {
    if (next.size!==turnRows.size || turns.some((t,i)=>messages.children[i]!==next.get(t.id).node))
      reconcile(messages,Array.from(next.values(),v=>v.node));
    turnRows=next;
  }
  for (const [id,count,label] of [['earlier',transcript.older,'较早'],['later',transcript.newer,'较新']]) {
    const control=$(id);
    control.hidden=!count;
    if (count) control.textContent='查看'+label+'的消息 · 还有 '+count+' 轮';
  }
}
function latestButton() {
  const feed=$('feed');
  $('latest').hidden=!transcript.turns.length || (!transcript.newer && feed.scrollHeight-feed.clientHeight-feed.scrollTop<140);
}
function extendTranscript(older) {
  if (!(older?transcript.older:transcript.newer)) return;
  const feed=$('feed'),anchor=$('messages').firstElementChild;
  const top=older && anchor?.getBoundingClientRect().top;
  drawTranscript(transcript.extend(older));
  if (older && anchor) feed.scrollTop+=anchor.getBoundingClientRect().top-top;
  latestButton();
}
go('earlier',()=>extendTranscript(true));
go('later',()=>extendTranscript(false));
go('latest',()=>{
  const feed=$('feed');
  if (transcript.newer) {transcript.latest();drawTranscript();}
  feed.scrollTop=feed.scrollHeight;
  latestButton();
});
$('feed').onscroll=()=>{
  const feed=$('feed');
  if (feed.clientHeight && !$('dialog').open && !$('subdialog').open) {
    if (transcript.older && feed.scrollTop<320) extendTranscript(true);
    else if (transcript.newer && feed.scrollHeight-feed.scrollTop-feed.clientHeight<320) extendTranscript(false);
  }
  latestButton();
};
const markdownState=new WeakMap();
function markdown(content,block=el('div','markdown')) {
  const tail=block.lastElementChild;
  const previous=markdownState.get(block);
  let update=renderMarkdown(content,tail?.tagName===previous?.tag?previous:null);
  if (update.append) {
    if (tail.childNodes.length===1 && tail.firstChild.nodeType===Node.TEXT_NODE &&
        tail.firstChild.data===previous.source.slice(previous.start)) {
      tail.firstChild.appendData(update.append);
      markdownState.set(block,update.next);
      return block;
    }
    update=renderMarkdown(content);
  }
  const safe=DOMPurify.sanitize(update.html,{
    ALLOWED_TAGS:['p','h1','h2','h3','h4','h5','h6','em','strong','del','pre','code','ul','ol','li','hr','br','table','thead','th','td','tbody','tr','blockquote','a'],
    ALLOWED_ATTR:[],RETURN_DOM_FRAGMENT:true});
  for (const pre of safe.querySelectorAll('pre'))
    pre.prepend(btn('icon','复制代码',()=>copy(pre.textContent),icon('Copy',15)));
  if (block.hasChildNodes()) patchMarkdown(block,safe,update.partial?tail:block.firstChild);
  else block.append(safe);
  if (update.next) markdownState.set(block,update.next);
  else markdownState.delete(block);
  return block;
}
// Search the data rather than visible DOM nodes. Folded steps and paths
// might be hidden. Only mount the part of the result list near the viewport.
let updateFind;
const findButton=btn('icon','查找当前对话  Ctrl+Shift+F',findRounds,icon('Search'));
findButton.id='find-rounds';
findButton.hidden=true;
$('changes').before(findButton);
function findRounds() {
  if (!S?.current?.turns.length) return;
  const session=S.selected;
  const query=input('','查找提问、回答、执行步骤或文件名','search');
  query.setAttribute('aria-label','查找当前对话');
  const rows=el('div','round-window'),list=el('div','round-list',rows),hint=el('small','muted');
  hint.setAttribute('role','status');
  list.setAttribute('role','listbox');
  query.setAttribute('role','combobox');
  query.setAttribute('aria-expanded','true');
  query.setAttribute('aria-controls','matches');
  list.id='matches';
  list.setAttribute('aria-label','搜索结果');
  const size=40;
  let search,selected=0,first=0,height=0;
  function locate(i) {
    const row=search.rows[i];
    if (!row) return;
    if (session!==S.selected) { $('dialog').close();return; }
    $('dialog').close();
    revealRound(row.id,row.origin,search.text,row.step,row.index);
  }
  function highlight() {
    const node=rows.children[selected-first];
    if (node) {
      node.classList.add('selected');
      node.setAttribute('aria-selected','true');
      query.setAttribute('aria-activedescendant',node.id);
    } else query.removeAttribute('aria-activedescendant');
  }
  function chooseResult(next) {
    const old=rows.children[selected-first];
    old?.classList.remove('selected');
    old?.setAttribute('aria-selected','false');
    selected=next;
    if (selected<first || selected>=first+size) draw(selected-10);
    else highlight();
  }
  function draw(start) {
    const {text,rows:results}=search;
    first=Math.max(0,Math.min(start,results.length-size));
    const end=Math.min(first+size,results.length),nodes=[];
    for (let i=first;i<end;i++) {
      const {id,index,origin,value,begin}=results[i],label='第 '+(index+1)+' 轮 · '+origin;
      const {snippet:preview,from,to}=previewMatch(value,begin,text.length||96);
      const line=el('span','');
      if (text) line.append(preview.slice(0,from),el('mark','',preview.slice(from,to)),preview.slice(to));
      else line.textContent=preview;
      const row=btn('round-result',label,()=>locate(search.rows[i]?.id===id?i:
        search.rows.findIndex(item=>item.id===id)),el('small','',label),line);
      row.id='match-'+i;
      row.setAttribute('aria-label',label+' '+line.textContent);
      row.setAttribute('role','option');
      row.setAttribute('aria-posinset',i+1);
      row.setAttribute('aria-setsize',results.length);
      row.setAttribute('aria-selected','false');
      row.tabIndex=-1;
      nodes.push(row);
    }
    rows.replaceChildren(...nodes);
    height=nodes[0]?.getBoundingClientRect().height||height;
    rows.style.paddingTop=first*height+'px';
    rows.style.paddingBottom=(results.length-end)*height+'px';
    highlight();
  }
  list.onscroll=()=>{
    if (!height || !search.rows.length || !list.clientHeight) return;
    const top=Math.floor(list.scrollTop/height),bottom=Math.ceil((list.scrollTop+list.clientHeight)/height);
    // A sliver at the edge may contain neither the label nor the match.
    // Prefer complete rows when the viewport is tall enough to show one.
    const firstFull=Math.ceil((list.scrollTop-1)/height);
    const lastFull=Math.floor((list.scrollTop+list.clientHeight+1)/height)-1;
    const full=firstFull<=lastFull;
    const nearest=Math.max(full?firstFull:top,Math.min(selected,full?lastFull:bottom-1));
    if (nearest!==selected) chooseResult(Math.max(0,Math.min(search.rows.length-1,nearest)));
    if ((top<first+4 && first>0) || (bottom>first+size-4 && first+size<search.rows.length))
      draw(top-10);
  };
  function scan(reset,turn,index) {
    if (S.selected!==session || !S.current) { $('dialog').close();return; }
    const previous=selected,active=reset?null:search?.rows[selected]?.id;
    if (turn) {
      if (!search.update(turn,index)) return;
    } else search=new RoundSearch(reset?query.value.trim():search.text,S.current.turns);
    const count=search.rows.length;
    selected=active?search.rows.findIndex(row=>row.id===active):0;
    if (selected<0) selected=Math.max(0,Math.min(previous,count-1));
    const status=count?'共 '+count+' 轮　↑ ↓ 选择　Enter 跳转　Esc 关闭':'没有匹配的内容，试试文件名或其他关键词。';
    if (hint.textContent!==status) hint.textContent=status;
    // New hits arrive at the top. Keep the active result at its old screen position.
    const delta=selected-previous,offset=reset?0:list.scrollTop+delta*height;
    draw(reset?0:first+delta);
    list.scrollTop=offset;
  }
  query.onkeydown=e=>{
    if (e.isComposing || e.keyCode===229) return;
    if (e.key==='Enter') {e.preventDefault();if (!e.repeat) locate(selected);}
    const count=search.rows.length;
    const pageKey=e.key==='PageDown' || e.key==='PageUp';
    if ((pageKey || e.key==='ArrowDown' || e.key==='ArrowUp') && count) {
      e.preventDefault();
      const direction=e.key.endsWith('Down')?1:-1;
      const step=Math.max(1,Math.floor(list.clientHeight/(height||1)));
      chooseResult(pageKey?Math.max(0,Math.min(count-1,selected+direction*step)):(selected+direction+count)%count);
      rows.children[selected-first].scrollIntoView({block:'nearest'});
    }
  };
  page='find';
  updateFind=(turn,index)=>scan(false,turn,index);
  const commitQuery=()=>{if (search.text!==query.value.trim()) scan(true);};
  query.oninput=e=>{if (!e.isComposing) commitQuery();};
  query.oncompositionend=commitQuery;
  open('dialog',header('查找当前对话','dialog'),el('div','pad stack',query,list,hint));
  scan(true);
  query.focus();
}

function turnView(t,view={node:el('article','turn')},append) {
  const old=view.turn,name=displayName(t.provider);
  view.turn=t;
  const sameMeta=old && view.name===name && old.provider===t.provider && old.model===t.model && old.codexFast===t.codexFast &&
    old.status===t.status && old.finished===t.finished && old.running===t.running;
  const sameSteps=old && (old.steps===t.steps ||
    (old.steps.length===t.steps.length && t.steps.every((s,i)=>s.body===old.steps[i].body)));
  const sameFiles=old && old.files.length===t.files.length && old.canApply===t.canApply && old.canUndo===t.canUndo &&
    old.running===t.running && old.verifications?.length===t.verifications?.length &&
    old.verifications?.at(-1)?.state===t.verifications?.at(-1)?.state;
  const total=(t.usage?.inputTokens||0)+(t.usage?.outputTokens||0);
  if (old?.answer!==t.answer) view.answer=t.answer?markdown(t.answer,view.answer):undefined;
  if (sameMeta && sameSteps && old.activity===t.activity && sameFiles && view.total===total && old.prompt===t.prompt && old.error===t.error &&
      !!old.answer===!!t.answer) return view;
  if (!old || old.prompt!==t.prompt) view.question=el('div','question',t.prompt,t.imageCount?' · 附图 '+t.imageCount+' 张':'');
  if (!sameMeta) {
    view.name=name;
    const time=t.finished?new Date(t.finished*1000).toLocaleTimeString('zh-CN',{hour:'2-digit',minute:'2-digit'}):'';
    view.meta=el('header','turn-meta',badge(t.provider),el('strong','',name),
      el('small','ellipsis',[t.model,t.codexFast && '快速'].filter(Boolean).join(' · ')),el('div','spacer'),el('span',t.running?'accent':'',t.status),time);
  }
  if (t.steps.length && (!sameSteps || old.activity!==t.activity)) {
    const details=view.details??=el('details','steps',el('summary'));
    const summary=t.activity||t.steps.length+' 个执行步骤';
    if (details.firstChild.textContent!==summary) details.firstChild.textContent=summary;
    const stepNode=s=>el('div','step',icon('Terminal',13),s.body);
    if (append && details.children.length===append.stepOffset+1) {
      for (const s of append.steps) details.append(stepNode(s));
    } else if (!sameSteps) {
      const steps=t.steps.map((s,i)=>old?.steps[i]?.body===s.body?details.children[i+1]:stepNode(s));
      reconcile(details,[details.firstChild,...steps]);
    }
  }
  if (!sameFiles && t.files.length) {
    const actions=view.actions=el('div','actions',btn('soft','变更',()=>changes(view.turn),icon('Files'),t.files.length+' 个文件有变化'));
    if (t.verifications?.length) actions.append(projectWorkflows.badge(t));
    if (!t.running) for (const [key,label] of [['apply','合并'],['undo','撤回']]) {
      if (key==='apply'?t.canApply:t.canUndo) actions.append(btn('soft',label,()=>call('action',{id:t.id,action:key}),icon(key==='apply'?'Check':'Undo2'),label));
    }
  }
  if (!t.running && (!view.copy || view.total!==total || !!old?.answer!==!!t.answer))
    view.copy=el('div','actions tiny',t.answer?btn('icon','复制回复',()=>copy(view.turn.answer),icon('Copy',15)):null,
      conversationTree.button(t.id),total?total.toLocaleString()+' tokens':'');
  view.total=total;
  reconcile(view.node,[view.question,view.meta,t.steps.length && view.details,
    view.answer || (t.running && el('div','muted row',el('span','busy-dot'),t.activity||'等待回复…')),
    t.error && el('div','error row',icon('AlertCircle'),t.error),t.files.length && view.actions,
    !t.running && view.copy].filter(Boolean));
  return view;
}
async function changes(t) {
  if (!t?.files?.length) return;
  const list=select(t.files.map(f=>[f.path,f.path]),t.files[0].path,'control grow');
  list.setAttribute('aria-label','选择变更文件');
  const patch=el('pre','patch'), stats=el('div','row patch-stats');
  patch.tabIndex=0;
  stats.setAttribute('role','status');
  let request=0, source='';
  function move(step) {
    list.selectedIndex=(list.selectedIndex+step+t.files.length)%t.files.length;
    return show();
  }
  const previous=btn('icon','上一个文件',()=>move(-1),icon('ArrowLeft',16));
  const next=btn('icon','下一个文件',()=>move(1),icon('ArrowLeft',16));
  previous.title+='  Alt + Page Up';
  next.title+='  Alt + Page Down';
  previous.setAttribute('aria-keyshortcuts','Alt+PageUp');
  next.setAttribute('aria-keyshortcuts','Alt+PageDown');
  next.classList.add('next-file');
  const wrap=btn('soft','自动换行',()=>{
    wrap.setAttribute('aria-pressed',String(patch.classList.toggle('wrap')));
    patch.scrollLeft=0;
  },'自动换行');
  wrap.setAttribute('aria-pressed','false');
  const copyPatch=btn('soft','复制补丁',()=>copy(source),icon('Copy',15),'复制补丁');
  const position=el('span','muted file-index');
  const nav=t.files.length>1?[previous,position,next]:[];
  async function show() {
    const index=list.selectedIndex, file=t.files[index];
    // A queued click from a replaced dialog must not cancel the next dialog's diff.
    if (!file || !patch.isConnected || !$('subdialog').open) return;
    const ticket=++request;
    const active=()=>ticket===request && index===list.selectedIndex && patch.isConnected && $('subdialog').open;
    if (patch.contains(scope.activeElement)) patch.focus({preventScroll:true});
    else if (scope.activeElement===copyPatch) list.focus({preventScroll:true});
    clearPatch(patch);
    source='';copyPatch.disabled=true;
    list.title=file.path;
    position.textContent=(list.selectedIndex+1)+' / '+t.files.length;
    stats.replaceChildren(el('span','muted',({added:'新增',deleted:'删除',modified:'修改'})[file.kind]||'变更'),
      ...(file.binary?[el('span','muted','二进制文件')]:[el('span','ok','+'+file.plus),el('span','danger','−'+file.minus)]));
    patch.setAttribute('aria-label',file.path+' 的变更');
    patch.setAttribute('aria-busy','true');
    patch.replaceChildren(el('span','row patch-hint',el('span','busy-dot'),'正在读取差异…'));
    patch.scrollTop=patch.scrollLeft=0;
    try {
      const content=await call('diff',{id:t.id,path:file.path});
      if (!active()) return;
      source=content;
      copyPatch.disabled=!source;
      if (source) await renderPatch(patch,content,active);
      else patch.replaceChildren(el('span','row patch-hint','这个文件没有可显示的文本差异。'));
    } catch (error) {
      if (active()) {
        clearPatch(patch);
        patch.replaceChildren(el('span','row patch-hint',el('span','error',message(error)),btn('soft','重试',show,'重试')));
      }
    } finally {
      if (active()) patch.setAttribute('aria-busy','false');
    }
  }
  list.onchange=()=>show().catch(notify);
  const body=el('div','pad stack diff',
    el('div','row file-picker',list,...nav),el('div','row',stats,el('div','spacer'),wrap,copyPatch),patch);
  const heading=header('文件变更');
  if(workbench){
    const tab=mode=>{
      $('subdialog').close();
      workbench.file(list.value,mode==='local'?'':t.id,0,mode==='diff'?'diff':'editor');
    };
    body.insertBefore(el('div','studio-tools',
      btn('soft','分屏查看差异',()=>tab('diff'),'分屏查看差异'),
      btn('soft','编辑项目文件',()=>tab('local'),'编辑项目文件'),
      btn('soft','编辑候选副本',()=>tab('copy'),'编辑候选副本')),patch);
  }
  if (nav.length) heading.onkeydown=body.onkeydown=e=>{
    if (e.defaultPrevented || e.isComposing || e.keyCode===229 || !e.altKey || e.ctrlKey || e.metaKey || e.shiftKey) return;
    if (e.key!=='PageUp' && e.key!=='PageDown') return;
    e.preventDefault();
    move(e.key==='PageUp'?-1:1).catch(notify);
  };
  open('subdialog',heading,body);
  (nav.length?list:patch).focus({preventScroll:true});
  await show();
}
function badge(id) {
  const styles={claude:['cl','✳'],codex:['cx','❮❯'],agy:['ag','✦'],grok:['gr','◒'],deepseek:['ds','∿']};
  if (isCodex(id)) id='codex';
  const item=Object.hasOwn(styles,id)?styles[id]:null;
  return item?el('span','agent-logo '+item[0],item[1]):el('span','agent-logo',icon('Server',18));
}
function choose(id,model='',multiple=false) {
  if (multiple) {
    const index=picks.findIndex(p=>p.provider===id);
    if (index!==-1 && picks.length>1) picks.splice(index,1);
    else if (index===-1) picks.push({provider:id,model});
    else picks[0].model=model;
  } else {picks=[{provider:id,model}];close();}
  userChose=true;render();
}
function picker(multiple=false,member=null) {
  page='pick';
  const search=input('','搜索智能体或模型','search'), box=el('div','picker-list');
  search.setAttribute('aria-label','按名称或 ID 搜索模型');
  const label=opt=>opt.id && opt.title!==opt.id?opt.title+' · '+opt.id:opt.title;
  const remembered=new Map(picks.map(p=>[p.provider,p.model]));
  const pages=new WeakMap();
  const pick=(id,model)=>{
    if (!member) return choose(id,model);
    member.select(model);
    $('subdialog').close();
  };
  function draw() {
    const rows=[],exact=[],named=[],term=search.value.trim(),providers=enabled();
    const query=term.toLowerCase();
    const more=[];
    for (const p of providers) {
      if (member && p.id!==member.id) continue;
      const selected=picks.find(item=>item.provider===p.id);
      const large=multiple && p.models.length>64;
      const options=multiple && (!selected || large)?[]:modelOptions(p,selected?.model,term);
      if (!multiple && !options.length) continue;
      // A provider or its default can also match the query. Prefer the named model on Enter.
      const match=term?options.findIndex(m=>m.id && m.id.toLowerCase()===query):-1;
      if (match>0) options.unshift(...options.splice(match,1));
      const sameName=providers.some(other=>other.id!==p.id && other.title===p.title);
      const providerTitle=sameName?p.title+' · '+p.id:p.title;
      const status=p.checking?'检查中':p.kind==='cli'?(p.plan||auth[p.authState]||'待确认'):
        p.modes.length===1 && p.modes[0]==='ask'?'API · 仅问答':'API';
      const head=el('div','row',badge(p.id),el('strong','grow',providerTitle),el('small','',status));
      if (multiple) {
        const check=toggle(!!selected,'选择 '+providerTitle,()=>{
          if (selected) remembered.set(p.id,selected.model);
          choose(p.id,remembered.get(p.id)||'',true);
          draw();
          const row=box.children[providers.indexOf(p)];
          row?.querySelector('input:enabled,select,.model-lookup')?.focus();
        });
        check.disabled=!!selected && picks.length===1;
        head.append(check);
      }
      const section=el('section','picker-section',head);
      if (!p.checking && !p.available && p.message) section.append(el('p','muted',p.message));
      const missing=selected?.model && p.kind==='api' && !p.models.some(m=>m.id===selected.model);
      const warning=missing && !term?el('p','muted','原模型已移出目录，请重新选择。'):null;
      if (warning) section.append(warning);
      if (multiple && selected) {
        const update=model=>{
          if (!picks.includes(selected)) return;
          selected.model=model;
          warning?.remove();
          remembered.set(p.id,model);
          userChose=true;
          render();
        };
        if (large) {
          const name=el('span','ellipsis grow');
          const button=btn('soft model-lookup',providerTitle+' 的模型',()=>picker(false,{
            id:p.id,title:providerTitle,select(model){update(model);refreshName();}
          }),icon('Search',15),name,el('small','muted',p.models.length+' 个模型'));
          function refreshName() {
            const model=selected.model && p.models.find(m=>m.id===selected.model);
            name.textContent=model?label(model):selected.model || (p.defaultModel?'默认 · '+p.defaultModel:'跟随客户端');
            button.title=providerTitle+' · '+name.textContent;
            button.setAttribute('aria-label','选择 '+button.title);
          }
          refreshName();
          button.setAttribute('aria-haspopup','dialog');
          section.append(button);
        } else {
          const models=select(options.map(m=>[m.id,label(m)]),selected.model);
          if (missing) {
            const stale=new Option('已移除 · '+selected.model,selected.model,false,true);
            stale.disabled=true;
            models.add(stale);
          }
          models.setAttribute('aria-label',providerTitle+' 的模型');
          models.onchange=()=>{
            update(models.value);
            if (missing) models.querySelector('option:disabled')?.remove();
          };
          section.append(models);
        }
      } else if (!multiple) {
        // Keep the current choice reachable even in a directory with thousands of IDs.
        if (!term && selected?.model) {
          const index=options.findIndex(opt=>opt.id===selected.model);
          if (index>1) options.splice(1,0,...options.splice(index,1));
        }
        let offset=0;
        function appendOptions() {
          const end=Math.min(offset+64,options.length);
          const fragment=document.createDocumentFragment();
          for (;offset<end;offset++) {
            const opt=options[offset],checked=selected && opt.id===selected.model;
            const name=el('span','grow',opt.title);
            if (opt.id && opt.title!==opt.id) name.append(el('small','mono',opt.id));
            const button=btn('choice'+(checked?' picked':''),label(opt),()=>pick(p.id,opt.id),
              name,checked?icon('Check',15):null);
            button.setAttribute('aria-pressed',String(!!checked));
            fragment.append(button);
          }
          section.append(fragment);
        }
        appendOptions();
        if (offset<options.length) {
          const group={section,appendOptions,remaining:()=>offset<options.length};
          more.push(group);
          pages.set(section,group);
        }
        if (!p.models.length && p.kind==='cli') {
          const manual=input('','手动指定模型 ID');
          const set=()=>{if (manual.value.trim()) pick(p.id,manual.value.trim());};
          manual.onkeydown=e=>{if(e.key==='Enter'&&!e.isComposing&&e.keyCode!==229&&!e.repeat) {e.preventDefault();set();}};
          section.append(el('div','row',manual,btn('soft','使用',set,'使用')));
        }
      }
      if (term && options[0]?.id===term) exact.push(section);
      else if (term && match>=0) named.push(section);
      else rows.push(section);
    }
    box.replaceChildren(...exact,...named,...rows);
    if (!box.childElementCount) box.append(el('p','empty',term?'没有匹配的模型。':'尚未启用智能体，请在「管理模型」中添加或启用服务。'));
    if (!multiple) box.scrollTop=0;
    box.onscroll=more.length?()=>{
      const bottom=box.getBoundingClientRect().bottom;
      for (const group of more)
        if (group.remaining() && group.section.getBoundingClientRect().bottom<bottom+140) group.appendOptions();
    }:null;
  }
  draw();search.oninput=draw;
  box.onkeydown=event=>{
    if (multiple || event.isComposing || event.keyCode===229 ||
        (event.key!=='ArrowDown' && event.key!=='ArrowUp')) return;
    if (!event.target.matches('.choice')) return;
    event.preventDefault();
    const group=pages.get(event.target.parentElement);
    if (event.key==='ArrowDown' && !event.target.nextElementSibling && group?.remaining()) group.appendOptions();
    const choices=[...box.querySelectorAll('.choice')],index=choices.indexOf(event.target);
    if (index===0 && event.key==='ArrowUp') search.focus();
    else choices[index+(event.key==='ArrowDown'?1:-1)]?.focus();
  };
  search.onkeydown=event=>{
    if (event.isComposing || event.keyCode===229 || event.repeat) return;
    const first=box.querySelector('.choice');
    if (event.key==='ArrowDown' && first) {event.preventDefault();first.focus();}
    else if (event.key==='Enter' && first && search.value.trim()) {event.preventDefault();first.click();}
  };
  const dialog=member?'subdialog':'dialog';
  const title=member?'选择模型 · '+member.title:multiple?'并行对话':'选择模型';
  open(dialog,header(title,dialog),
    el('div','pad stack picker',multiple?el('p','muted','同一条消息发给多位成员，分别创建对话，每位成员使用独立副本。'):search,box,
      member?null:el('div','actions',btn('soft','管理模型',()=>settings('models'),icon('Settings2'),'管理模型'),
        el('div','spacer'),btn('primary','完成',close,'完成'))));
  if (!multiple) search.focus();
}

function settings(section='models') {
  if (page==='phone') {
    if (section==='phone' && $('dialog').open) return;
    leavePhone();
  }
  page=section;
  $('dialog').setAttribute('aria-label','设置');
  const sidebar=el('aside','settings-rail',el('h2','','设置'));
  for (const [key,name,img] of [['models','模型与智能体','Blocks'],['phone','手机控制','Smartphone'],['general','通用设置','Settings2']]) {
    const tab=btn('nav'+(key===page?' selected':''),name,()=>settings(key),icon(img),name);
    tab.setAttribute('aria-current',key===page?'page':'false');
    sidebar.append(tab);
  }
  const body=el('div','settings-body');body.id='settings-body';
  const wrap=el('div','settings-wrap',sidebar,body,
    btn('icon dismiss','关闭设置',()=>$('dialog').close(),icon('X',21)));
  open('dialog',wrap);
  renderSettings();
}
// Only this text changes while the page is open. The other controls keep their focus.
function updateStatus() {
  const {phase,latest}=S.update,note=$('update-note'),button=$('update-action');
  if (!note) return;
  note.textContent=phase==='checking'?'正在检查更新…':phase==='failed'?'无法连接 GitHub，请检查网络后重试。':
    latest?'Liny '+latest+' 可以更新，当前版本 '+S.version+'。下载安装后，会话和设置会保留。':
    phase==='current'?'已是最新版本。':'当前版本 '+S.version+'。';
  const title=latest?'打开下载页':phase==='checking'?'检查中…':'检查更新';
  button.textContent=button.title=title;
  button.setAttribute('aria-label',title);
  button.disabled=!latest && phase==='checking';
}
function renderSettings() {
  const pane=$('settings-body');
  if (!pane) return;
  if (page==='phone') return renderPhone(pane);
  if (page==='general') {
    const choice=select([['system','跟随系统'],['light','浅色'],['dark','深色']],S.theme);
    let savedTheme=S.theme;
    choice.onchange=async()=>{
      const value=choice.value;
      try { await call('theme',{choice:value});savedTheme=value; }
      catch (error) {
        if (choice.value===value) choice.value=savedTheme;
        notify(error);
      }
    };
    const note=el('p','muted'),release=btn('soft','检查更新',()=>call(S.update.latest?'updatePage':'updateCheck'));
    note.id='update-note';note.setAttribute('role','status');release.id='update-action';
    const checks=toggle(S.update.automatic,'自动检查更新',on=>call('updateAutomatic',{on}));
    pane.replaceChildren(el('h2','','通用设置'),field('外观',choice),
      el('section','block',el('strong','','本机资料'),el('p','muted','项目列表、会话、设置和用于撤回的文件保存在这台电脑。'),
        btn('soft','打开资料库',()=>call('showData'),icon('FolderOpen'),'打开资料库')),
      el('section','block',el('div','row',el('strong','grow','软件更新'),release),note,
        el('label','row',el('span','grow','自动检查更新'),checks),
        el('small','','启动后每 6 小时向 GitHub 查询一次新版本，不发送项目和账号信息。')),
      el('section','block',el('strong','','快捷键'),
        ...[['新建对话','Ctrl + N'],['打开项目','Ctrl + O'],['搜索全部对话','Ctrl + F / Ctrl + K'],
          ['查找当前对话','Ctrl + Shift + F'],['手机控制','Ctrl + Shift + M'],
          ['模型与设置','Ctrl + ,'],['切换侧栏','Ctrl + B'],['输入换行','Shift + Enter']].map(([name,key])=>
          el('div','row',el('span','grow',name),el('kbd','',key)))),
      el('small','muted','Liny '+S.version+'  ·  '+(S.platform==='win32'?'Windows':'Linux')+'  ·  MIT License'));
    updateStatus();
    return;
  }
  const position=pane.scrollTop;
  const checking=S.providers.some(p=>p.checking);
  const label=btn('soft', '刷新连接',()=>call('refresh'),icon('RefreshCw',15),checking?'检查中…':'刷新连接');label.disabled=checking;
  const official=S.providers.filter(p=>p.kind==='cli' && !isCodex(p.id)), codex=S.providers.filter(p=>isCodex(p.id)), apis=S.providers.filter(p=>p.kind==='api');
  let active=scope.activeElement?.dataset.ref;
  pane.replaceChildren(
    el('h2','','模型与智能体'),
    el('div','row',el('h3','grow','官方客户端'),label),
    el('p','muted','通过官方命令行检查登录。只有客户端明确提供时才显示套餐。'),
    el('div','cards',...official.map(row=>providerCard(row))),
    el('div','row',el('h3','grow','Codex 账号'),btn('soft','新建 Codex 账号',()=>accountEditor(),icon('Plus',15),'新建账号')),
    el('p','muted','每个账号使用独立的配置目录和官方登录，对话与队列互不混用。Liny 不读取或复制登录凭据。'),
    el('div','cards',...codex.map(row=>providerCard(row,codexAccount(row.id)))),
    el('div','row',el('h3','grow','模型 API'),btn('primary','添加模型 API',()=>sourceEditor(),icon('Plus'),'添加模型 API')),
    el('p','muted',S.protected?'密钥使用系统密钥库保护。API 计费与客户端订阅分开。':
      '系统密钥库不可用。密钥会保存为仅当前用户可读的本地文件。'),
    apis.length?el('div','cards',...apis.map(row=>providerCard(row))):
      btn('first-api','配置 DeepSeek',()=>sourceEditor(),badge('deepseek'),el('div','grow',el('strong','','DeepSeek'),
       el('small','muted','选择预设或添加兼容接口与本机服务')),icon('ChevronRight'))
  );
  pane.scrollTop=position;
  if (active) [...pane.querySelectorAll('[data-ref]')].find(x=>x.dataset.ref===active)?.focus({preventScroll:true});
}
function quotaText(account,row) {
  if (!row.enabled || row.checking) return '';
  if (!account.quota) return '可用额度：未上报';
  return '可用额度：'+account.quota.windows.map(({label,remaining,resetsAt})=>label+' 剩余 '+Math.round(remaining)+'%'+
    (resetsAt?'（'+new Date(resetsAt*1000).toLocaleString('zh-CN',{month:'numeric',day:'numeric',hour:'2-digit',minute:'2-digit'})+' 重置）':'')).join(' · ');
}
function accountDetails(account,row) {
  const action=(key,...args)=>{const b=btn(...args);b.dataset.ref=key+'-'+account.id;return b;};
  const preferred=account.preferred?el('small','ok','默认账号'):
    action('default','link','将 '+row.title+' 设为默认',async()=>{
      await call('accountDefault',{id:account.id});
      await refresh();
      if (!current()) {chooseFirst();userChose=false;render();}
      notify('新对话将默认使用 '+row.title);
    },'设为默认');
  if (!account.preferred) preferred.disabled=!row.enabled;
  const check=action('check','link','刷新 '+row.title,()=>call('accountRefresh',{id:account.id}),'刷新状态');
  check.disabled=!row.enabled || row.checking;
  return [el('small','muted',(account.system?'系统默认位置：':'位置：')+account.home),el('small','muted',quotaText(account,row)),
    el('div','actions',preferred,check,
      action('login','link','复制 '+row.title+' 的登录命令',()=>copy(account.command),'复制登录命令'),
      account.system?null:action('manage','link','管理 '+row.title,()=>accountEditor(account),'管理'))];
}
function accountEditor(account) {
  const title=input(account?.title||'','例如 工作'),home=input(account?.home||'','留空则新建独立目录'),warning=el('small','error');
  title.maxLength=40;
  warning.setAttribute('role','alert');
  home.disabled=!!account;
  const active=()=>$('subdialog').open && title.isConnected;
  const pick=account?null:btn('soft','选择已有的 Codex 配置目录',async()=>{
    const folder=await call('accountFolder');
    if (folder && active()) home.value=folder;
  },icon('FolderOpen',15),'选择目录');
  const save=btn('primary','保存账号',async()=>{
    save.disabled=true;warning.textContent='';
    try {
      if (account) await call('accountRename',{id:account.id,title:title.value});
      else await call('accountAdd',{title:title.value,home:home.value.trim()});
    } catch (error) {
      if (active()) warning.textContent=message(error);
      else notify(error);
      return;
    } finally { save.disabled=false; }
    if (active()) $('subdialog').close();
    await refresh();
    notify(account?'账号名称已保存':'账号已添加。如显示未登录，请复制登录命令到终端运行，再刷新状态。');
  },account?'保存':'新建账号');
  const remove=account?btn('danger','移除账号',async()=>{
    remove.disabled=true;
    try { await call('accountRemove',{id:account.id}); }
    finally { remove.disabled=false; }
    if (active()) $('subdialog').close();
    if (!current()) userChose=false;
    await refresh();
    notify('已移除账号，历史对话和配置目录仍保留');
  },icon('Trash2',15),'移除账号'):null;
  title.onkeydown=e=>{if (e.key==='Enter' && !e.repeat && !e.isComposing && e.keyCode!==229) {e.preventDefault();save.click();}};
  open('subdialog',header(account?'管理 Codex 账号':'新建 Codex 账号'),
    el('div','pad stack',field('账号名称',title),field('配置目录（CODEX_HOME）',home,
      account?'如需更换目录，请新建另一个账号。':'选择已登录过的目录可直接沿用原登录。新目录需要在终端登录一次。'),
      pick?el('div','row',pick):null,
      account?el('small','muted','移除后，正在执行的任务会继续完成，排队的任务会停止，不会改用其他账号。目录和其中的登录不会删除。'):null),
    el('footer','actions pad',remove,warning,el('div','spacer'),btn('soft','取消',()=>$('subdialog').close(),'取消'),save));
  title.focus();
}
function providerCard(row,account) {
  const sameName=S.providers.some(other=>other.id!==row.id && other.title===row.title);
  const title=sameName?row.title+' · '+row.id:row.title;
  const name=el('div','row heading',el('strong','ellipsis',title));
  name.title=title;
  const status=row.enabled?(row.checking?'检查中':row.plan||auth[row.authState]||'待确认'):'已停用';
  name.append(el('span','status '+(!row.enabled||row.checking?'':row.available?'ok':'warn'),status));
  const source=S.sources.find(s=>s.id===row.id);
  const summary=!row.enabled?'原有对话和设置会保留。':row.checking?'正在读取官方客户端…':
    source ? protocols[source.protocol]+' · '+row.models.length+' 个模型 · 发送时连接':
    [row.message,row.models.length?row.models.length+' 个模型':''].filter(Boolean).join(' · ');
  const picked=picks.some(t=>t.provider===row.id);
  const use=btn('soft','使用 '+title,()=>picked?close():choose(row.id),picked?'已选择':'使用');
  use.disabled=!row.enabled;use.dataset.ref='use-'+row.id;
  const on=toggle(row.enabled,'启用 '+title,async enabled=>{
    await call('toggle',{id:row.id,enabled});
    await refresh();
  });on.dataset.ref='on-'+row.id;
  return el('div','provider-card',badge(row.id),el('div','grow stack-sm',name,el('small','muted',summary),
    ...(account?accountDetails(account,row):[])),
    source?btn('soft','编辑 '+title,()=>sourceEditor(source),'编辑'):null,use,on);
}
const protocols={openai:'OpenAI Chat Completions',anthropic:'Anthropic Messages',gemini:'Gemini generateContent'};
const vendors=[
  ['deepseek','DeepSeek','https://api.deepseek.com','openai'],
  ['openai','OpenAI','https://api.openai.com/v1','openai'],
  ['anthropic','Anthropic','https://api.anthropic.com/v1','anthropic'],
  ['gemini','Google Gemini','https://generativelanguage.googleapis.com/v1beta','gemini'],
  ['ollama','Ollama','http://localhost:11434/v1','openai'],
  ['lm-studio','LM Studio','http://localhost:1234/v1','openai']
];

function sourceEditor(original) {
  const id=input('','my-service'),title=input('','本地推理'),url=input('','https://gateway.example/v1'),
    protocol=select(Object.entries(protocols),'openai'), key=input('','','password'), filter=input('','搜索目录','search'),
    manual=input('','模型 ID，例如 org/model 或 model:tag'),tokens=input('8192','','number');
  id.disabled=!!original;
  const stream=toggle(true,'流式回复'),tools=toggle(true,'项目工具'),choice=select(vendors.map(([i,t])=>[i,t]),'deepseek');
  const selectVendor=field('提供商',choice);
  const removeKey=btn('link','移除原密钥',()=>{
    revision++;clear=!clear;reset();
  },'移除原密钥');
  const maxTokens=field('最大输出 token 数',tokens),info=el('small','muted'),
    warning=el('small','error'),directoryStatus=el('small','muted'),result=el('div','directory'),chosen=el('div','chosen'),
    box=el('div','pad stack source');
  // Form data lives only as long as this editor. Presets are keyed by the
  // selector, never by an editable provider ID or a shared network origin.
  const forms=new Map(), edits=new ServiceDrafts(original);
  let custom=false,clear=false,selected=[],available=[],slot,revision=0,titles=new Map();
  const count=el('span','muted model-count');
  count.setAttribute('role','status');
  warning.setAttribute('role','alert');
  directoryStatus.setAttribute('role','status');
  directoryStatus.hidden=true;
  box.addEventListener('input',event=>{if (event.target!==filter) revision++;});
  const active=()=>$('subdialog').open && box.isConnected;
  let directoryRows=[],directoryQuery=null,checked=new Map(),selectedIDs=new Set(),lastSelection,lastTitles;
  let selectionQuery='',matches=[];
  const addMatches=btn('soft','添加匹配项',()=>{
    if (!matches.length) return;
    revision++;
    selected=[...new Set([...selected,...matches.map(row=>row.id)])];
    warning.textContent='';
    draw();
  },'添加匹配项');
  const queryBar=el('div','row',filter,addMatches);
  function remember() {
    if (!slot || original) return;
    const {apiKey,...form}=source().source;
    forms.set(slot,{...form,manual:manual.value,tokens:tokens.value});
  }
  const profile=()=>edits.profile(slot,id.value);
  let linkedProfile;
  const keyLabel=()=>{
    const saved=profile();
    linkedProfile=saved;
    const reusable=saved?.hasKey && saved.baseURL===serviceRoot(url.value) && saved.protocol===protocol.value;
    key.placeholder=reusable&&!clear?'已保存，留空保留原密钥':'本机服务无需认证时可以留空';
    const replacing=!!key.value.trim();
    removeKey.hidden=!reusable || replacing;
    removeKey.textContent=clear?'保留原密钥':'移除原密钥';
    removeKey.title=removeKey.textContent;
    removeKey.setAttribute('aria-label',removeKey.title);
    info.textContent=!saved?.hasKey?'':replacing?'保存后将用新密钥替换原密钥。':
      !reusable||clear?'保存后会移除原密钥。更换地址或协议时，请填写对应服务的密钥。':'';
    maxTokens.hidden=protocol.value!=='anthropic';
    save.textContent=saved?'保存':'创建并启用';
  };
  function source() {
    const value={id:id.value.trim(),title:title.value.trim(),baseURL:url.value.trim(),protocol:protocol.value,
      models:selected,apiKey:key.value,stream:stream.checked,tools:tools.checked,clearKey:clear};
    if (titles.size) value.modelTitles=Object.fromEntries(selected.filter(m=>titles.has(m)).map(m=>[m,titles.get(m)]));
    if (protocol.value==='anthropic') value.maxTokens=Number(tokens.value);
    return {id:profile()?.id,source:value};
  }
  function drawSelection(query) {
    if (lastSelection===selected && lastTitles===titles && selectionQuery===query) return;
    selectedIDs=new Set(selected);
    const sameQuery=selectionQuery===query;
    const top=sameQuery?chosen.scrollTop:0, visible=sameQuery?chosen.children.length:0;
    selectionQuery=query;
    lastSelection=selected;lastTitles=titles;
    const filtered=query?selected.filter(id=>id.toLowerCase().includes(query) ||
      titles.get(id)?.toLowerCase().includes(query)):selected;
    chosen.replaceChildren();
    let offset=0;
    function appendSelection(size=50) {
      const page=document.createDocumentFragment();
      const end=Math.min(filtered.length,offset+size);
      for (;offset<end;offset++) {
        const m=filtered[offset], label=el('span','grow mono',m);
        if (titles.has(m)) label.title=titles.get(m);
        page.append(el('div','row',label,
          m!==selected[0]?btn('link','设为默认',()=>{
            revision++;chosen.scrollTop=0;
            selected=[m,...selected.filter(x=>x!==m)];draw();
          },'设为默认'):el('small','ok','默认'),
          btn('icon','移除 '+m,()=>{revision++;selected=selected.filter(x=>x!==m);draw();},icon('X',14))));
      }
      chosen.append(page);
    }
    appendSelection(Math.max(50,visible));
    if (!filtered.length && selected.length) chosen.append(el('small','muted','已选模型中没有匹配项。'));
    chosen.scrollTop=top;
    chosen.onscroll=()=>{
      if (offset<filtered.length && chosen.scrollTop+chosen.clientHeight+80>=chosen.scrollHeight) appendSelection();
    };
  }
  function draw() {
    const query=filter.value.trim().toLowerCase();
    drawSelection(query);
    queryBar.hidden=!available.length && selected.length<=8 && !filter.value;
    result.hidden=addMatches.hidden=!available.length;
    const same=directoryRows===available && directoryQuery===query;
    if (!same) matches=query?available.filter(m=>(m.title+' '+m.id).toLowerCase().includes(query)):available;
    count.textContent='已选 '+selected.length+(available.length?' · '+(query?'匹配 '+matches.length+' / ':'目录 ')+available.length:'');
    addMatches.disabled=!matches.length;
    if (same) {
      for (const [model,control] of checked) control.checked=selectedIDs.has(model);
      return;
    }
    directoryRows=available;directoryQuery=query;checked=new Map();
    const rows=matches;
    result.replaceChildren();
    let offset=0;
    function appendPage() {
      const fragment=document.createDocumentFragment();
      const limit=Math.min(offset+60,rows.length);
      for (;offset<limit;offset++) {
        const m=rows[offset],control=input('','','checkbox');
        control.checked=selectedIDs.has(m.id);checked.set(m.id,control);
        control.onchange=()=>{
          selected=control.checked?[...selected,m.id]:selected.filter(x=>x!==m.id);
          draw();
        };
        fragment.append(el('label','row',control,m.title===m.id?m.id:m.title+' · '+m.id));
      }
      result.append(fragment);
    }
    appendPage();
    result.scrollTop=0;
    result.onscroll=()=>{
      if (offset<rows.length && result.scrollTop+result.clientHeight+80>=result.scrollHeight) appendPage();
    };
    if (!rows.length && available.length) result.append(el('small','muted','没有找到匹配的模型。'));
  }
  function reset(restored={}) {
    if (fetch.disabled) call('cancelModels').catch(notify);
    ++editTicket;fetch.disabled=false;fetch.textContent='获取可用模型';
    directoryStatus.hidden=true;
    available=restored.available||[];filter.value=restored.filter||'';warning.textContent='';draw();keyLabel();
  }
  function switchEndpoint() {
    const restored=edits.switchEndpoint(slot,protocol.value,url.value,{key:key.value,clear,available,filter:filter.value,titles});
    if (!restored) {keyLabel();return;}
    clear=!!restored.clear;
    const same=original && original.protocol===protocol.value && original.baseURL===serviceRoot(url.value);
    titles=restored.titles || new Map(Object.entries((same && original.modelTitles)||{}));
    key.value=restored.key||'';
    reset(restored);
  }
  function apply() {
    revision++;remember();
    slot=custom?'custom':choice.value;
    const item=vendors.find(([name])=>choice.value===name);
    const row=original || forms.get(slot) || (custom?{}:{id:item[0],title:item[1],baseURL:item[2],protocol:item[3]});
    forms.delete(slot);
    id.value=row.id||'';title.value=row.title||'';url.value=row.baseURL||'';
    protocol.value=row.protocol||'openai';manual.value=row.manual||'';
    tokens.value=row.tokens??row.maxTokens??8192;stream.checked=row.stream!==false;tools.checked=row.tools!==false;
    selected=[...row.models||[]];switchEndpoint();
    selectVendor.hidden=custom;presetTab.classList.toggle('active',!custom);customTab.classList.toggle('active',custom);
  }
  function add() {
    const next=manual.value.trim();
    if (!next) return true;
    try { selected=addModelIDs(selected,next); }
    catch (error) { warning.textContent=message(error);manual.focus();return false; }
    revision++;
    manual.value='';filter.value='';warning.textContent='';draw();
    return true;
  }
  const presetTab=btn('tab','第三方模型提供商',()=>{if(custom){custom=false;apply();}},'第三方模型提供商');
  const customTab=btn('tab','自定义模型 API',()=>{if(!custom){custom=true;apply();}},'自定义模型 API');
  const fetch=btn('soft','获取可用模型',async()=>{
    const ticket=++editTicket;
    fetch.disabled=true;fetch.textContent='正在获取…';directoryStatus.hidden=true;
    try {
      const data=await call('models',source());
      if (ticket!==editTicket || !active()) return;
      available=data;
      titles=new Map(titles);
      for (const row of data) {
        if (row.title && row.title!==row.id) titles.set(row.id,row.title);
        else titles.delete(row.id);
      }
      draw();
      if (!data.length) {
        directoryStatus.textContent='目录为空，可以手动添加模型 ID。';
        directoryStatus.hidden=false;
      }
    } catch(e) {
      if (ticket!==editTicket || !active()) return;
      directoryStatus.textContent=message(e)+(available.length?' 下方仍显示上次获取的目录。':'');
      directoryStatus.hidden=false;
    }
    finally {if (ticket===editTicket) {fetch.disabled=false;fetch.textContent='获取可用模型';}}
  },'获取可用模型');
  const save=btn('primary','保存模型服务',async()=>{
    if (!add()) return;
    save.disabled=true;warning.textContent='';
    if (remove) remove.disabled=true;
    const submitted=source(), submittedAt=revision, submittedSlot=slot;
    submitted.source.models=selected.slice();
    let committed=false;
    try {
      const saved=await call('save',submitted);
      committed=true;
      if (!active()) return;
      edits.didSave(submittedSlot,submitted.source,saved);
      if (revision!==submittedAt) {
        if (slot===submittedSlot && id.value.trim()===saved) {
          const sent=submitted.source;
          if (serviceRoot(sent.baseURL)===serviceRoot(url.value) && sent.protocol===protocol.value &&
              sent.apiKey===key.value && sent.clearKey===clear) {
            key.value='';
            clear=false;
          }
          keyLabel();
        }
        notify('已保存刚才的配置。窗口中还有新修改，已为你保留。');
        return;
      }
      key.value='';forms.clear();$('subdialog').close();await refresh();
      if ($('subdialog').open) return;
      if (!current() && !original) {picks=[{provider:saved,model:''}];userChose=true;render();}
      if (picks.some(t=>t.provider===saved && t.model && !submitted.source.models.includes(t.model))) {
        picks=picks.map(t=>t.provider===saved?{provider:saved,model:''}:t);render();
      }
      notify('模型服务已保存');
    } catch(e) {
      if (committed) notify('模型服务已保存，刷新失败。'+message(e));
      else if (active() && revision===submittedAt) warning.textContent=message(e);
      else notify('刚才的配置未保存。'+message(e));
    } finally {
      save.disabled=false;
      if (remove) remove.disabled=false;
    }
  },original?'保存':'创建并启用');
  const remove=original?btn('danger','删除服务',async()=>{
    save.disabled=remove.disabled=true;
    try {await call('remove',{id:original.id});}
    finally {save.disabled=remove.disabled=false;}
    if (!active()) return;
    $('subdialog').close();
    picks=picks.filter(t=>t.provider!==original.id);userChose=false;await refresh();notify('已移除服务，历史对话仍保留');
  },icon('Trash2',15),'删除服务'):null;
  if (!original) box.append(el('div','tabs',presetTab,customTab),selectVendor);
  box.append(el('div','pair',field('提供商 ID',id),field('显示名称',title)),
    field('API 地址',url,'填写包含版本路径的根地址，程序会追加请求路径。'),
    field('API 协议',protocol),maxTokens,el('div','stack-sm',el('div','row',el('strong','grow','API 密钥'),removeKey),key,info),
    el('div','row',el('h3','grow','模型目录'),count,fetch),el('div','row',manual,btn('soft','添加模型',add,icon('Plus',15),'添加模型')),
    directoryStatus,queryBar,result,chosen,el('small','muted','第一项为默认模型。可勾选目录，或粘贴多个模型 ID，用逗号或换行分隔。'),
    el('div','row',stream,'流式回复',el('div','spacer'),tools,'项目工具'),
    el('small','muted','纯对话服务可关闭项目工具。编辑和开发使用项目副本，开发模式还可以执行命令。'));
  tools.setAttribute('aria-label','项目工具');
  choice.onchange=apply;url.oninput=protocol.onchange=switchEndpoint;
  key.setAttribute('aria-label','API 密钥');
  id.oninput=()=>{if (linkedProfile!==profile()) reset();else keyLabel();};
  key.oninput=()=>reset();
  filter.oninput=draw;
  filter.setAttribute('aria-label','搜索可用和已选模型');
  manual.setAttribute('aria-label','输入或粘贴模型 ID');
  manual.onpaste=e=>{
    const text=e.clipboardData?.getData('text/plain');
    if (!text || !/[\r\n]/.test(text)) return;
    e.preventDefault();
    manual.setRangeText(text.trim().replace(/[\r\n]+/g,', '),manual.selectionStart,manual.selectionEnd,'end');
    revision++;
  };
  manual.onkeydown=e=>{if (e.key==='Enter' && !e.isComposing && e.keyCode!==229) { e.preventDefault(); add(); }};
  apply();
  open('subdialog',header(original?'编辑模型 API':'添加模型 API'),box,
    el('footer','actions pad',remove,warning,el('div','spacer'),btn('soft','取消',()=>$('subdialog').close(),'取消'),save));
}
let pairingLink,phoneDetails,pairTicket=0,phoneTicket=0;
function leavePhone() {
  ++pairTicket;
  pairingLink=null;
  phoneDetails=null;
  // A QR request can be in progress before the first paired flag arrives.
  call('pairCancel').catch(notify);
}
function renderPhone(pane) {
  const p=S.phone,mode=select([['direct','局域网直连'],['relay','自托管 HTTPS 中继']],p.mode);
  const addresses={direct:p.direct,relay:p.relay};
  let editing,configuring=false;
  const url=input(''),token=input('','可粘贴已有的主机密钥','password');
  const hint=el('small','muted'),status=el('div','row'),devices=el('div','cards'),qr=el('div','qr'),
    digest=el('code','digest'),details=el('section','block stack');
  const copyDigest=btn('soft','复制摘要',()=>copy(S.phone.digest),icon('Copy',15),'复制摘要');
  const prepare=btn('soft','生成摘要',async()=>{
    if (!token.value && S.phone.digest && S.phone.keyOrigin===url.value.trim().replace(/\/+$/,'')) return copy(S.phone.digest);
    const ticket=++phoneTicket, value=token.value;
    configuring=false;
    const result=await call('phoneRelay',{token:value,address:url.value});
    if (ticket!==phoneTicket || result===null) return;
    if (token.value===value) token.value='';
    await refresh();
  },'生成主机密钥与摘要');
  const save=btn('primary','开启连接',()=>configure(true),'开启连接');
  const stop=btn('soft','关闭手机连接',()=>configure(false),'关闭连接');
  function resetPair() {
    ++pairTicket;
    pairingLink=null;qr.hidden=true;qr.replaceChildren();
  }
  async function configure(enabled) {
    const ticket=++phoneTicket;
    const request=enabled?{enabled,mode:mode.value,address:url.value}:{enabled};
    if (enabled && mode.value==='relay' && token.value) request.token=token.value;
    resetPair();
    configuring=enabled;
    stop.hidden=!enabled;
    try {
      // A relay key and its endpoint are one operation. A late response must
      // not issue a second "enable" after the user has already disconnected.
      const result=await call('phoneConfigure',request);
      if (ticket!==phoneTicket || result===null) return;
      if (request.token && token.value===request.token) token.value='';
      await refresh();
    } finally {
      if (ticket===phoneTicket) {configuring=false;phoneStatus();}
    }
  }
  const issue=btn('primary','配对新手机',async()=>{
    resetPair();
    const ticket=pairTicket, link=await call('pair');
    if (!link || ticket!==pairTicket || page!=='phone') return;
    pairingLink=link;
    qr.replaceChildren(Object.assign(el('img'),{src:link.qr,alt:'使用 Liny 手机 App 扫码'}),
      el('div','stack',el('strong','','使用手机上的 Liny 扫码'),
      el('p','muted','配对完成前请保持窗口打开。也可以复制完整配对链接。'),
      btn('soft','复制配对链接',()=>copy(link.url),icon('Copy',15),'复制配对链接'),
      btn('link','取消本次配对',()=>{resetPair();return call('pairCancel');},'取消本次配对')));
    await refresh();
  },icon('ScanLine'),'配对新手机');
  const addressCopy=btn('soft','复制地址',()=>copy(S.phone.address),icon('Copy',15),'复制地址');
  details.append(el('strong','','主机凭据'),el('p','muted','在中继上运行 node Relay/setup.mjs 加下方摘要。不需要把原始主机密钥发给中继管理员。'),
    token,el('div','row',prepare,copyDigest),digest);
  function displayAddress() {
    if (editing) addresses[editing]=url.value;
    editing=mode.value;
    const direct=editing==='direct';details.hidden=direct;url.value=addresses[editing];
    hint.textContent=direct?'填写手机可以访问的 IP 或主机名和端口。两端连接同一局域网即可。':'填写中继根地址，例如 https://link.example.org。网页和手机 App 均可使用。';
  }
  const choices=el('datalist');choices.id='ip-list';
  for (const s of p.suggestions) choices.append(new Option(s,s));
  url.setAttribute('list','ip-list');
  mode.onchange=displayAddress;displayAddress();
  phoneDetails=()=>{
    const info=S.phone;
    status.replaceChildren(el('span','status '+(info.online?'ok':''),info.online?'已连接':info.enabled?'正在连接':'未开启'),
      el('span','muted',info.error||info.address));
    save.textContent=info.enabled?'保存连接':'开启连接';
    issue.hidden=addressCopy.hidden=!info.online;stop.hidden=!info.enabled&&!configuring;
    if (!info.paired) {qr.replaceChildren();pairingLink=null;}
    qr.hidden=!pairingLink;
    digest.hidden=copyDigest.hidden=!info.digest;digest.textContent=info.digest;
    devices.replaceChildren(...info.devices.map(d=>el('div','provider-card',icon('Smartphone'),el('span','grow',d.name),
      el('small','muted',new Date(d.added*1000).toLocaleDateString()),btn('danger','断开 '+d.name,()=>call('revoke',{id:d.id}),'断开'))));
    if (!info.devices.length) devices.append(el('p','empty','配对后，手机会显示在这里。'));
  };
  pane.replaceChildren(el('h2','','手机控制'),status,field('连接方式',mode),field('连接地址',url),choices,hint,details,
    el('div','actions',save,stop,el('div','spacer'),addressCopy,issue),qr,el('h3','','已配对设备'),devices);
  phoneStatus();
}
function phoneStatus(){if (page==='phone') phoneDetails?.();}
async function send() {
  const field=$('prompt'),original=field.value,text=original.trim();
  if (!S || switching || !text || !picks.length || $('send').dataset.busy==='1') return;
  promptMenu.close();
  // The first message was accepted but its state refresh failed. Resolve the
  // new session before sending a follow-up, or an empty sid creates a second one.
  if (createdDraft && !S.selected) {
    const expected=createdDraft.id, selection=selectionTicket;
    $('send').dataset.busy='1';resize();
    try { await refresh(); }
    finally { $('send').dataset.busy='';resize(); }
    if (selection!==selectionTicket || field.value!==original) return;
    if (S.selected!==expected) throw Error('未能同步刚创建的对话，草稿已保留，请重新打开对话。');
    if (!picks.length) return;
  }
  const draft=draftID(),clear=drafts.capture(draft),sid=S.selected,ticket=selectionTicket;
  // Leave the stored draft intact until acceptance, but let the next
  // keystroke start a separate message, even on a slow IPC round trip.
  field.value='';
  if (scope.activeElement===$('send')) field.focus();
  $('send').dataset.busy='1';resize();
  try {
    let receipt;
    try {
      const targets=picks.map(t=>({...t,mode,...(isCodex(t.provider) && {codexFast:codexFast && fastFor(t)})}));
      const pid=project,selectedAuto=auto;
      const items=await pictures(draft);
      receipt=await call('send',{sid,pid,prompt:text,targets,auto:selectedAuto,images:items.map(i=>i.url)});
      if(!sid)try{localStorage.removeItem('choices.'+draft);}catch{}
      if(items.length)savePictures(draft,(await pictures(draft)).filter(i=>!items.includes(i))).catch(notify);
    } catch (error) {
      const newer=drafts.read(draft);
      if (!newer) drafts.write(draft,original);
      else if (newer!==original) {
        const others=drafts.alternates(draft);
        if (!others.includes(original)) drafts.storeAlternates(draft,[original,...others]);
      }
      if (draftID()===draft) {
        if (!field.value) field.value=drafts.read(draft);
        otherDraft();
      }
      throw error;
    }
    if (clear() && draftID()===draft && field.value===original) field.value='';
    if (draftID()===draft && ticket===selectionTicket) {
      if (!sid && receipt?.sids?.[0]) createdDraft={id:receipt.sids[0],source:draft};
      jump=true;
    }
    try { await refresh(); }
    catch (error) { notify('消息已发送，刷新对话失败。'+message(error)); }
  } finally {$('send').dataset.busy='';resize();}
}
// Keep the wide layout preference separate from the temporary narrow drawer.
const compactRail=pane?null:globalThis.matchMedia?.('(max-width:580px)');
function setRail(open) {
  const fromRail=scope.activeElement?.closest?.('#rail');
  const wasDrawer=drawer;
  if (compactRail?.matches) drawer=open;
  else {folded=!open;drawer=false;}
  document.body.classList.toggle('fold',folded);
  document.body.classList.toggle('drawer',drawer);
  $('collapse').setAttribute('aria-expanded',String(open));
  // Keep Tab away from the covered workspace. The collapse button remains
  // reachable next to the drawer, including when the window changes size.
  if (drawer!==wasDrawer) {
    for (const area of document.querySelectorAll('main > :not(#top), #top > :not(#collapse)')) area.inert=drawer;
  }
  if (drawer && !fromRail) $('query').focus();
  else if (!open && (wasDrawer || fromRail)) $('prompt').focus();
}
function resizeRail() {
  setRail(compactRail?.matches ? drawer : !folded);
  // Chromium can blur the focused search input as soon as the media query
  // hides it, before this change event is dispatched.
  if (S && scope.activeElement===document.body && !$('dialog').open && !$('subdialog').open)
    $('prompt').focus({preventScroll:true});
}
compactRail?.addEventListener('change',resizeRail);
if(!pane)resizeRail();
go('collapse',()=>setRail(compactRail?.matches?!drawer:folded));
go('drawer-mask',()=>{setRail(false);$('prompt').focus();});
go('new',()=>changeSession(''));
go('folder',addProject);go('choose-folder',addProject);
go('location',()=>call('showProject',{id:project}));
go('settings',()=>settings());go('model-settings',()=>settings());go('choose-model',()=>settings());
go('update',()=>call('updatePage'));
go('phones',()=>settings('phone'));go('team',()=>picker(true));go('target',()=>!picks.length && !enabled().some(p=>p.available)?settings():picker());
go('codex-fast',()=>{
  if (!picks.some(fastFor)) return;
  codexFast=!codexFast;userChose=true;render();
});
go('send',send);
go('stop',()=>call('action',{id:S.current.turns.find(t=>t.canCancel).id,action:'cancel'}));
go('changes',()=>changes(S.current.turns.findLast(t=>t.files.length)));
go('workflows',()=>projectWorkflows.show());
bindRepos({$,call,el,btn,field,input,select,open,header,notify,close});
$('query').oninput=()=>queueSearch();
$('query').onkeydown=e=>{
  if (e.isComposing || e.keyCode===229) return;
  if (e.key==='Escape') {
    e.preventDefault();$('query').value='';queueSearch();
    if (drawer) setRail(false);
    $('prompt').focus();return;
  }
  if (!$('query').value.trim()) return;
  if (e.key==='Enter') {
    e.preventDefault();
    if (e.repeat) return;
    const first=$('sessions').querySelector('.session .name');
    if (first) first.click();else if (searching) submitQuery=true;
  } else if (e.key==='ArrowDown' || e.key==='ArrowUp') {
    e.preventDefault();
    const rows=$('sessions').querySelectorAll('.session .name');
    rows[e.key==='ArrowDown'?0:rows.length-1]?.focus();
  }
};
$('sessions').onkeydown=e=>{
  if (!e.target.matches('.session .name') || !$('query').value.trim()) return;
  if (e.key==='Escape') {e.preventDefault();$('query').focus();return;}
  if (e.key!=='ArrowUp' && e.key!=='ArrowDown') return;
  e.preventDefault();
  const rows=[...$('sessions').querySelectorAll('.session .name')];
  (rows[rows.indexOf(e.target)+(e.key==='ArrowDown'?1:-1)]||$('query')).focus();
};
$('mode').onchange=()=>{mode=$('mode').value;userChose=true;render();};
$('auto').onchange=()=>{auto=$('auto').checked;userChose=true;saveChoices();};
$('prompt').oninput=draftChanged;
$('prompt').onkeydown=e=>{
  if (promptMenu.keydown(e)) return;
  if (e.key==='Enter' && !e.shiftKey) {e.preventDefault();if (!e.repeat) send().catch(notify);}
};
const keyboard=e=>{
  if(!pane && (e.target?.shadowRoot || e.target?.closest?.('.tty,.cm-editor')))return;
  if(pane&&!(e.shiftKey&&e.key.toLowerCase()==='f'))return;
  if (e.defaultPrevented || e.isComposing || e.keyCode===229 || $('dialog').open || $('subdialog').open || !S) return;
  if (e.key==='Escape' && drawer) {e.preventDefault();setRail(false);$('prompt').focus();return;}
  if (e.ctrlKey || e.metaKey) {
    if (e.shiftKey && e.key.toLowerCase()==='f') {e.preventDefault();findRounds();return;}
    const id=({'k':'query','n':'new','o':'folder',',':'settings','b':'collapse','f':'query','m':e.shiftKey?'phones':''})[e.key.toLowerCase()];
    if (id) {e.preventDefault();if (id==='query') { setRail(true);$('query').focus();$('query').select(); }else $(id).click();}
  }
};
$('dialog').addEventListener('close',()=>{
  if ($('dialog').open) return;
  updateFind=null;
  if (page==='phone') leavePhone();
  page='';$('prompt').focus();
});
$('subdialog').addEventListener('close',()=>{
  if ($('subdialog').open) return;
  ++editTicket;
  call('cancelModels').catch(notify);
  const patch=$('editor').querySelector('.patch');
  if (patch) {
    clearPatch(patch);
    call('cancelDiff').catch(notify);
  }
  $('editor').replaceChildren();
});
scope.addEventListener('keydown',keyboard);
const controller={
  focus:()=>$('prompt').focus({preventScroll:true}),
  refresh:()=>refresh().catch(notify),
  quote(text){
    const field=$('prompt');
    promptMenu.close();
    field.value+=(field.value?'\n':'')+text+'\n';
    draftChanged();field.focus();
  },
  sessions:()=>S.sessions,
  dispose(){treeViews.delete(pane);promptMenu.close();clearTimeout(toastTimer);clearTimeout(searchTimer);scope.removeEventListener('keydown',keyboard);}
};
if(!pane){
  workbench=mountStudio({home:controller,spawnChat,notify,openProject:addProject,
    toggleRail:()=>setRail(compactRail?.matches?!drawer:folded)});
  window.liny.subscribe(()=>{controller.refresh();workbench.update();});
}
refresh().then(()=>{if(!pane)workbench.focus();}).catch(notify);
return controller;
}
chat(document,null);

