import {Terminal} from '@xterm/xterm';
import {FitAddon} from '@xterm/addon-fit';
import terminalCss from '@xterm/xterm/css/xterm.css';
import {basicSetup} from 'codemirror';
import {EditorView, keymap} from '@codemirror/view';
import {Compartment,EditorState} from '@codemirror/state';
import {oneDark} from '@codemirror/theme-one-dark';
import {LanguageDescription} from '@codemirror/language';
import {languages} from '@codemirror/language-data';
import {openSearchPanel} from '@codemirror/search';
import {createTwoFilesPatch,diffLines} from 'diff';
import {renderPatch} from './patch.mjs';

export function el(tag,cls,...children){
  const node=document.createElement(tag);
  node.className=cls;
  node.append(...children);
  return node;
}
export async function studio(action,params){
  const reply=await window.liny.call('studio',{...params,action});
  if(!reply.ok)throw Error(reply.error);
  return reply.value;
}

const terminalViews=new Map();
const css=el('style','',terminalCss);
document.head.append(css);
window.liny.terminal?.(event=>terminalViews.get(event.id)?.(event));

export function shellPane(ctx){
  const {host,pid,tab,button,persist}=ctx;
  const status=el('span','ellipsis grow','正在连接…');
  const screen=el('div','tty');
  const term=new Terminal({cursorBlink:true,scrollback:10000,fontFamily:'Consolas, Menlo, monospace',
    fontSize:13,allowProposedApi:false,theme:{background:'#181b20',foreground:'#f1f1f2'}});
  const fit=new FitAddon();
  term.loadAddon(fit);
  let disposed=false,seq=0,running=false,connected=false,waiting=[];
  const send=(action,options={})=>studio(action,{pid,id:tab.tty,...options});
  const io=(action,options)=>{if(running)send(action,options).catch(ctx.notify);};
  const end=button('结束进程',()=>send('kill'));
  const restart=button(tab.host?'重新连接 SSH':'新开终端',()=>start(false));
  const copy=button('复制',()=>navigator.clipboard.writeText(term.getSelection()));
  const paste=button('粘贴',async()=>{
    const result=await window.liny.call('pasteTerminal');
    if(!result.ok)throw Error(result.error);
    term.paste(result.value);
  });
  function state(active,label){
    running=active;
    end.hidden=!active;
    restart.hidden=active;
    paste.disabled=!active;
    status.textContent=(tab.host?'SSH · '+tab.host+' · ':'')+label;
    status.title=status.textContent;
  }
  host.append(el('div','studio-tools',status,copy,paste,end,restart),screen);
  term.open(screen);
  function apply(event){
    if (seq>=event.seq)return;
    seq=event.seq;
    if(event.text)term.write(event.text);
    if(event.exit){
      terminalViews.delete(event.id);
      tab.exit='进程已退出 · '+(event.exit.signal?'信号 '+event.exit.signal:'退出码 '+event.exit.exitCode);
      persist();state(false,tab.exit);
    }
  }
  function measure(){
    if(screen.clientWidth<40 || screen.clientHeight<40)return;
    fit.fit();
  }
  const observer=new ResizeObserver(measure);
  observer.observe(screen);
  term.onResize(({cols,rows})=>io('size',{cols,rows}));
  term.onData(text=>io('input',{text}));
  term.attachCustomKeyEventHandler(e=>{
    if(e.type==='keydown'&&e.ctrlKey&&e.key.toLowerCase()==='c'&&term.hasSelection()){
      copy.click();term.clearSelection();return false;
    }
    return true;
  });
  async function start(restore){
    restart.hidden=true;
    running=connected=false;
    waiting=[];seq=0;
    try {
      if(!restore){
        if(tab.tty)terminalViews.delete(tab.tty);
        tab.tty=(await studio('spawn',{pid,host:tab.host})).id;
        if(disposed)return;
        delete tab.exit;term.reset();ctx.label();persist();
      }
      terminalViews.set(tab.tty,e=>connected?apply(e):waiting.push(e));
      const snap=await send('attach');
      if(disposed)return;
      // Parsing historical ANSI sequences may generate terminal responses.
      // Finish replay before accepting keyboard or terminal-generated input.
      if(snap.text)await new Promise(done=>term.write(snap.text,done));
      if(disposed)return;
      tab.host=snap.host;ctx.label();
      state(true,(restore?'已重新连接':'运行中')+' · '+tab.tty.slice(0,6));
      seq=snap.seq;
      connected=true;
      for(const event of waiting)apply(event);
      waiting=[];
      measure();
      io('size',{cols:term.cols,rows:term.rows});
    } catch(error){
      terminalViews.delete(tab.tty);
      state(false,(restore?'仅恢复记录 · ':'')+(tab.exit||error.message));
      status.title=error.message;
    }
  }
  // Only a user-created tab may spawn. A saved tab with a missing process
  // stays disconnected even when reload interrupted the original spawn.
  if(tab.create){delete tab.create;start(false);}
  else if(tab.tty)start(true);
  else state(false,'仅恢复记录 · 可重新打开终端');
  return {focus(){measure();term.focus();},dispose(){disposed=true;observer.disconnect();terminalViews.delete(tab.tty);term.dispose();}};
}

const lf=s=>s.replace(/\r\n?/g,'\n');
// Align unchanged lines by content instead of indexing into the old line
// numbers. Mixed files keep the original endings even below an insertion.
export function lineEndings(before,after){
  const sep=before.match(/\r\n?|\n/)?.[0]||'\n';
  if(!before.includes('\r'))return after;
  const endings=before.match(/\r\n?|\n/g)||[];
  if(endings.every(e=>e===sep))return after.replaceAll('\n',sep);
  let line=0,result='';
  for(const piece of diffLines(lf(before),after)){
    if(piece.removed)line+=piece.count;
    else result+=piece.value.replace(/\n/g,()=>piece.added?sep:endings[line++]||sep);
  }
  return result;
}
export function editorPane(ctx){
  const {host,pid,tab,button,persist}=ctx;
  const target={pid,path:tab.path,job:tab.job};
  const scratch='editor.'+JSON.stringify([pid,tab.path,tab.job]);
  const title=el('span','ellipsis grow',(tab.job?'候选副本 · ':'项目 · ')+tab.path);
  title.title=title.textContent;
  const status=el('span','ellipsis','正在加载…');
  const mount=el('div','source-mount'),conflict=el('div','disk-conflict');
  const autosave=el('input','');
  autosave.type='checkbox';autosave.checked=!!tab.auto;
  const auto=el('label','check',autosave,'自动保存');
  const save=button('保存',()=>commit());
  const find=button('查找替换',()=>{if(view){view.focus();openSearchPanel(view);}});
  const quote=button('引用选段',()=>{
    if(!view)return;
    const {doc,selection:{main}}=view.state;
    const line=doc.lineAt(main.from);
    ctx.quote(title.textContent+':'+line.number+'\n'+(main.empty?line.text:doc.sliceString(main.from,main.to)));
  });
  const retry=button('重新读取',()=>load());
  host.append(el('div','studio-tools',title,save,auto,find,quote),conflict,mount,el('div','studio-tools',status,retry));
  let view,base,timer,inFlight=false,other,dirty=false,disposed=false;
  let version;
  const dark=matchMedia('(prefers-color-scheme: dark)');
  const theme=new Compartment(),language=new Compartment();
  const code=()=>view.state.doc.toString();
  const setTheme=()=>view?.dispatch({effects:theme.reconfigure(dark.matches?oneDark:[])});
  function update(){
    clearTimeout(timer);
    dirty=code()!==lf(base.text)||!!other;
    save.disabled=!dirty||inFlight;
    tab.dirty=dirty;
    try{
      if(dirty)localStorage.setItem(scratch,JSON.stringify({version,text:code()}));
      else localStorage.removeItem(scratch);
    }catch{ctx.notify('编辑草稿暂未保存到本机，请手动保存文件。');}
    status.textContent=other?'磁盘内容已变化':dirty?'未保存 · '+tab.path:(tab.job?'已保存到独立副本，原交付与项目未改动':'与磁盘一致 · '+tab.path);
    if(dirty&&!other&&autosave.checked&&!inFlight)timer=setTimeout(()=>commit().catch(ctx.notify),800);
    ctx.label();
  }
  function compare(disk){
    other=disk;
    const patch=el('pre','patch');
    const accept=button('采用磁盘',()=>{
      version=other.version;
      base=other;other=null;conflict.replaceChildren();
      view.dispatch({changes:{from:0,to:view.state.doc.length,insert:base.text}});
      update();
    });
    const keep=button('保留编辑并保存',()=>{
      version=other.version;
      base=other;other=null;conflict.replaceChildren();
      return commit();
    });
    conflict.replaceChildren(el('div','studio-tools',el('span','grow','磁盘 → 编辑稿'),accept,keep),patch);
    const diff=createTwoFilesPatch('disk','draft',lf(disk.text),code())
      .replace(/^[=]+\n--- disk\n\+\+\+ draft\n/,'--- 磁盘\n+++ 编辑稿\n')
      .replace(/^\\ No newline at end of file$/gm,'\\ 文件末尾没有换行');
    renderPatch(patch,diff,()=>other===disk).catch(ctx.notify);
  }
  async function commit(){
    if(inFlight||!view)return;
    if(other){compare(other);return;}
    inFlight=true;save.disabled=true;clearTimeout(timer);
    try{
      const result=await studio('save',{...target,text:lineEndings(base.text,code()),version});
      if(result.conflict)compare(result);
      else{base=result;version=base.version;}
    }catch(error){
      tab.auto=autosave.checked=false;
      persist();throw error;
    }finally{inFlight=false;if(!disposed)update();}
  }
  autosave.onchange=()=>{tab.auto=autosave.checked;persist();if(view)update();};
  async function load(){
    retry.hidden=true;save.disabled=true;
    try{
      base=await studio('read',target);
      if(disposed)return;
      if(!tab.job){
        tab.remote=!!base.remote;
        title.textContent=title.title=(tab.remote?'远端挂载 · ':'本机 · ')+tab.path;
        ctx.label();persist();
      }
      let draft;
      try{draft=JSON.parse(localStorage.getItem(scratch));}catch{}
      version=draft?.version||base.version;
      const extensions=[basicSetup,EditorState.phrases.of({'Find':'查找','Replace':'替换','next':'下一处','previous':'上一处','all':'全部','replace':'替换','replace all':'全部替换','match case':'区分大小写','regexp':'正则','by word':'全词'}),
        theme.of(dark.matches?oneDark:[]),language.of([]),
        keymap.of([{key:'Mod-s',run:()=>{commit().catch(ctx.notify);return true;}}]),
        EditorView.updateListener.of(u=>{
          if(u.docChanged)update();
          if(u.selectionSet){tab.cursor=u.state.selection.main.head;persist();}
        })];
      const text=draft?.text??base.text;
      view=new EditorView({parent:mount,state:EditorState.create({doc:text,extensions})});
      if(version!==base.version)compare(base);
      const lang=LanguageDescription.matchFilename(languages,tab.path);
      if(lang)lang.load().then(x=>{if(!disposed)view.dispatch({effects:language.reconfigure(x)});}).catch(ctx.notify);
      const doc=view.state.doc;
      const pos=tab.line?doc.line(Math.min(doc.lines,tab.line)).from:Math.min(doc.length,tab.cursor||0);
      const scroll=tab.scroll||0,going=!!tab.line;
      view.dispatch({selection:{anchor:pos},scrollIntoView:going});
      delete tab.line;
      if(!going)view.scrollDOM.scrollTop=scroll;
      view.scrollDOM.onscroll=()=>{if(host.offsetWidth){tab.scroll=view.scrollDOM.scrollTop;persist();}};
      dark.addEventListener('change',setTheme);
      if(host.closest('.studio-pane')?.classList.contains('focused'))view.focus();
      update();
    }catch(e){status.textContent=e.message+' · '+tab.path;retry.hidden=false;}
  }
  load();
  return {focus(){view?.focus();},goto(line){
    if(!view){tab.line=line;return;}
    const anchor=view.state.doc.line(Math.min(view.state.doc.lines,line)).from;
    view.dispatch({selection:{anchor},scrollIntoView:true});view.focus();
  },dispose(){disposed=true;clearTimeout(timer);dark.removeEventListener('change',setTheme);view?.destroy();}};
}
