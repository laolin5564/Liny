import {leaf,leaves,find,tabs,validate,edit,edge,minimum} from './layout.mjs';
import {el,studio,editorPane,shellPane} from './tools.mjs';
import {renderPatch} from './patch.mjs';

const initial=()=>({tree:leaf('home'),data:{home:{kind:'chat'}},focus:'home',max:false});
const storage=pid=>'workbench.v1.'+pid;
const dragType='application/x-liny-tab';
const zones={group:'合组',left:'左侧',right:'右侧',top:'上方',bottom:'下方',swap:'交换'};
function load(pid){
  try {
    const saved=JSON.parse(localStorage.getItem(storage(pid)));
    if(validate(saved?.tree)&&saved.data.home?.kind==='chat' &&
       tabs(saved.tree).every(k=>Object.hasOwn(saved.data,k)&&['chat','shell','editor','diff'].includes(saved.data[k]?.kind))&&
       find(saved.tree,saved.focus)?.active===saved.focus)return saved;
  }catch{}
  return initial();
}

export function mountStudio({home,spawnChat,notify,openProject,toggleRail}){
  const root=el('div','workbench');
  const bar=el('div','studio-tools');
  const grid=el('div','studio-grid');
  const picker=el('dialog','studio-picker');
  const options=el('select','studio-list');
  const main=document.querySelector('main');
  main.before(root);
  root.append(bar,grid,picker);
  const views=new Map(),history=[];
  let state=initial(),pid='',lastChat='home',compact=false,seen=[],timer;
  function button(text,action,label=text){
    const node=el('button','',label);
    node.type='button';node.title=text;node.setAttribute('aria-label',text);
    node.onclick=()=>Promise.resolve().then(action).catch(notify);
    return node;
  }
  function save(){
    clearTimeout(timer);
    if(!pid)return;
    try{
      const data=Object.fromEntries(tabs(state.tree).map(k=>[k,state.data[k]]));
      localStorage.setItem(storage(pid),JSON.stringify({...state,data}));
      localStorage.setItem('workbench.active',pid);
    }catch{notify('未能保存工作区布局。');}
  }
  function persist(){clearTimeout(timer);timer=setTimeout(save,160);}
  window.addEventListener('pagehide',save);
  function label(key){
    const t=state.data[key];
    if(t.kind==='chat')return (key==='home'?'主 · ':'')+(t.title||'新对话');
    if(t.kind==='shell')return (t.host?'SSH · '+t.host+' · ':'终端 ')+(t.tty||key).slice(0,4);
    return (t.dirty?'● ':'')+(t.kind==='diff'?'差异 · ':t.job?'副本 · ':t.remote?'远端 · ':'')+t.path.split('/').at(-1);
  }
  function labels(){
    for(const node of root.querySelectorAll('[data-title]')){
      const key=node.dataset.title;
      if(state.data[key]){
        node.textContent=label(key);
        node.title=state.data[key].path||label(key);
        if(node.matches('button')){
          node.setAttribute('aria-label',label(key));
          if(key!=='home')node.nextElementSibling?.setAttribute('aria-label','关闭视图 · '+label(key));
        }
      }
    }
  }
  function watch(){
    const ids=leaves(state.tree).map(p=>state.data[p.active].sid).filter(Boolean);
    if(ids.join()!==seen.join()){
      seen=ids;
      studio('watch',{sessions:ids}).catch(notify);
    }
  }
  function focus(key,move=true){
    state.focus=key;
    if(state.data[key].kind==='chat')lastChat=key;
    options.value=key;
    for(const p of grid.querySelectorAll('.studio-pane'))p.classList.toggle('focused',p.dataset.key===key);
    if(move)views.get(key)?.focus?.();
    persist();
  }
  function activate(key){
    const pane=find(state.tree,key);
    if(!pane)return;
    const redraw=pane.active!==key||((state.max||compact)&&state.focus!==key);
    pane.active=state.focus=key;
    if(redraw)draw();
    focus(key);
  }
  function change(key,target,where){
    const next=edit(state.tree,key,target,where);
    if(next===state.tree)return;
    history.push({tree:structuredClone(state.tree),focus:state.focus});
    state.tree=next;
    state.max=false;
    state.focus=where==='close'?leaves(next)[0].active:key;
    if(!find(next,lastChat))lastChat='home';
    draw();focus(state.focus);
  }
  function undo(){
    const prev=history.pop();
    if(!prev)return;
    Object.assign(state,prev,{max:false});
    draw();focus(prev.focus);
  }
  function add(kind,details={},where='group',target=state.focus){
    const key=crypto.randomUUID();
    state.data[key]={kind,...details};
    change(key,target,where);
    return key;
  }
  function session(sid,title,where='right',anchor=state.focus,reposition=false){
    const open=sid&&tabs(state.tree).find(k=>state.data[k].sid===sid);
    if(open){
      if(open!==anchor&&reposition)change(open,anchor,where);
      else activate(open);
      return;
    }
    add('chat',{sid,title},where,anchor);
  }
  function file(path,job='',line=0,kind='editor'){
    const key=tabs(state.tree).find(k=>{
      const t=state.data[k];return t.kind===kind&&t.path===path&&t.job===job;
    });
    if(key){
      activate(key);if(line)views.get(key)?.goto?.(line);
    }else add(kind,{path,job,line},state.data[state.focus].kind==='chat'?'right':'group');
  }
  function quote(text){
    if(!find(state.tree,lastChat))lastChat='home';
    activate(lastChat);
    views.get(lastChat).quote(text);
  }
  function ensure(key){
    const existing=views.get(key);
    if(existing)return existing.host;
    const tab=state.data[key],host=key==='home'?main:el('div','studio-content');
    const context={pid,tab,host,button,persist,watch,label:labels,notify,quote,file};
    let controller;
    if(tab.kind==='shell')controller=shellPane(context);
    if(tab.kind==='editor')controller=editorPane(context);
    if(tab.kind==='diff'){
      const patch=el('pre','patch');
      patch.tabIndex=0;
      host.append(el('div','studio-tools',el('span','ellipsis grow',tab.path),
        button('编辑项目文件',()=>file(tab.path)),button('编辑副本',()=>file(tab.path,tab.job))),patch);
      window.liny.call('diff',{id:tab.job,path:tab.path,independent:true}).then(async result=>{
        if(!result.ok)throw Error(result.error);
        await renderPatch(patch,result.value,()=>patch.isConnected);
        patch.scrollTop=tab.scroll||0;
        patch.onscroll=()=>{if(host.offsetWidth){tab.scroll=patch.scrollTop;persist();}};
      }).catch(e=>patch.textContent=e.message);
      controller={focus:()=>patch.focus()};
    }
    if(tab.kind==='chat')controller=key==='home'?home:spawnChat({...context,key});
    views.set(key,{...controller,host});
    return host;
  }
  function minimumSize(){
    const [w,h]=minimum(state.tree);
    return grid.clientWidth<w||grid.clientHeight<h;
  }
  function mountBranch(n){
    if(n.tabs){
      const k=n.active;
      const strip=el('div','studio-strip');
      const pane=el('section','studio-pane',strip);
      pane.dataset.key=k;
      for(const id of n.tabs){
        const b=button(label(id),()=>activate(id));
        b.dataset.title=id;b.draggable=true;b.className='studio-tab';
        b.setAttribute('aria-pressed',String(id===k));
        b.ondragstart=e=>e.dataTransfer.setData(dragType,id);
        b.ondblclick=()=>{activate(id);maximize();};
        strip.append(b);
        if(id!=='home')strip.append(button('关闭视图 · '+label(id),()=>change(id,id,'close'),'×'));
      }
      strip.append(button('在此栏打开会话',()=>{
        const rows=home.sessions().filter(s=>s.pid===pid);
        const open=(id,title)=>{
          picker.close();
          const key=id&&tabs(state.tree).find(t=>state.data[t].sid===id);
          if(key)activate(key);
          else add('chat',{sid:id,title},'group',k);
        };
        modal('选择会话',el('div','studio-results',
          button('在此栏新建对话',()=>open('','新对话')),
          ...rows.map(s=>button(s.title,()=>open(s.id,s.title)))));
      },'＋'));
      pane.onfocusin=pane.onpointerdown=e=>{if(!strip.contains(e.target))focus(k,false);};
      pane.ondragover=e=>{
        if(!e.dataTransfer.types.includes(dragType))return;
        e.preventDefault();
        const b=pane.getBoundingClientRect();
        pane.dataset.zone=edge((e.clientX-b.left)/b.width,(e.clientY-b.top)/b.height);
      };
      pane.ondragleave=e=>{if(!pane.contains(e.relatedTarget))delete pane.dataset.zone;};
      pane.ondrop=e=>{
        const id=e.dataTransfer.getData(dragType);
        const where=pane.dataset.zone;
        delete pane.dataset.zone;
        if(!where||!id)return;
        e.preventDefault();
        if(id.startsWith('session:')){
          const s=home.sessions().find(s=>s.id===id.slice(8));
          if(s?.pid===pid)session(s.id,s.title,where,k,true);
          else notify('请在该会话所属项目中分屏。');
        }else if(find(state.tree,id))change(id,k,where);
      };
      if(!state.max&&!compact||state.focus===k){
        for(const id of n.tabs){
          const host=ensure(id);
          host.hidden=id!==k;
          pane.append(host);
        }
      }
      return pane;
    }
    const branch=el('div','studio-branch '+n.axis);
    const divider=el('div','studio-divider');
    divider.tabIndex=0;divider.setAttribute('role','separator');
    const horizontal=n.axis==='x';
    divider.setAttribute('aria-orientation',horizontal?'vertical':'horizontal');
    const [first,second]=n.children.map(child=>minimum(child)[horizontal?0:1]);
    branch.style.setProperty('--first',first+'px');
    branch.style.setProperty('--second',second+'px');
    function set(ratio){
      n.ratio=Math.max(.1,Math.min(.9,ratio));
      branch.style.setProperty('--fraction',(n.ratio*100)+'%');
      divider.setAttribute('aria-valuenow',Math.round(n.ratio*100));
      persist();
    }
    set(n.ratio);
    divider.onpointerdown=e=>{
      const before=structuredClone(state.tree);
      divider.setPointerCapture(e.pointerId);
      divider.onpointermove=ev=>{
        const r=branch.getBoundingClientRect();
        set(horizontal?(ev.clientX-r.left)/r.width:(ev.clientY-r.top)/r.height);
      };
      divider.onlostpointercapture=()=>{
        divider.onpointermove=null;
        history.push({tree:before,focus:state.focus});
        back.disabled=false;
      };
    };
    divider.onkeydown=e=>{
      if(!['ArrowLeft','ArrowUp','ArrowRight','ArrowDown'].includes(e.key))return;
      e.preventDefault();
      history.push({tree:structuredClone(state.tree),focus:state.focus});
      back.disabled=false;
      set(n.ratio+(/Left|Up/.test(e.key)?-.05:.05));
    };
    branch.append(mountBranch(n.children[0]),divider,mountBranch(n.children[1]));
    return branch;
  }
  function draw(){
    for(const [key,v] of views)if(!find(state.tree,key)){
      v.dispose?.();
      views.delete(key);
    }
    compact=minimumSize();
    const active=find(state.tree,state.focus);
    const visible=state.max||compact?active:state.tree;
    grid.replaceChildren(mountBranch(visible));
    if(!main.isConnected){main.hidden=true;root.append(main);}
    for(const [key,v] of views)if(key!=='home'&&v.host.isConnected&&!v.host.hidden)v.refresh?.();
    options.replaceChildren(...tabs(state.tree).map(k=>{
      const option=new Option(label(k),k);option.dataset.title=k;return option;
    }));
    options.value=state.focus;
    back.disabled=!history.length;
    max.textContent=state.max?'还原':'最大化';
    const scratch=pid==='scratch';
    term.disabled=locations.disabled=files.disabled=scratch;
    focus(state.focus,false);
    watch();save();
  }
  function maximize(){state.max=!state.max;draw();focus(state.focus);}
  function modal(title,...content){
    picker.replaceChildren(el('div','studio-tools',el('strong','grow',title),button('关闭',()=>picker.close(),'×')),...content);
    picker.showModal();
  }
  function moveMenu(){
    const rows=el('div','stack-sm');
    const current=state.focus;
    for(const k of tabs(state.tree)){
      if(k===current)continue;
      const row=el('div','studio-tools',el('span','ellipsis grow',label(k)));
      for(const [id,name] of Object.entries(zones))row.append(button(name,()=>{picker.close();change(current,k,id);}));
      rows.append(row);
    }
    rows.append(button('向右拆分新对话',()=>{picker.close();session('','新对话','right');}),
      button('向下拆分新对话',()=>{picker.close();session('','新对话','bottom');}));
    modal('移动「'+label(current)+'」到目标标签旁',rows);
  }
  async function terminalMenu(showMenu=false){
    if(!pid||pid==='scratch')return openProject();
    const p=pid,live=await studio('terminals',{pid:p,details:true});
    if(p!==pid)return;
    const open=(id,host='')=>{
      if(p!==pid)return;
      picker.close();
      const key=tabs(state.tree).find(k=>state.data[k].tty===id&&id);
      if(key)activate(key);
      else add('shell',{tty:id,host,create:!id},'bottom');
    };
    if(!live.length&&!showMenu)return open();
    const field=el('input','control'),warning=el('small','error');
    field.placeholder='SSH 配置别名或 user@host';
    field.setAttribute('aria-label','SSH 主机');
    field.autocomplete='off';field.spellcheck=false;
    const connect=button('连接 SSH',async()=>{
      const host=field.value.trim();
      if(!host){field.focus();return;}
      connect.disabled=true;
      try{
        const {id}=await studio('spawn',{pid:p,host});
        if(picker.open&&field.isConnected)open(id,host);
      }catch(e){warning.textContent=e.message;}
      finally{connect.disabled=false;}
    });
    field.onkeydown=e=>{if(e.key==='Enter'&&!e.isComposing&&!e.repeat)connect.click();};
    modal('打开终端',el('div','stack-sm',button('新开终端',()=>open()),
      el('div','row',field,connect),warning,
      ...live.map(({id,host})=>button('连接运行中的终端 · '+(host?'SSH '+host+' · ':'')+id.slice(0,6),()=>open(id,host)))));
    field.focus();
  }
  async function search(){
    const p=pid;
    if(!p||p==='scratch')return openProject();
    const field=el('input','control'),list=el('div','studio-results','正在加载…');
    field.placeholder='文件名或路径，可加 :行号';
    modal('打开项目文件',field,list);
    field.focus();
    const paths=await studio('list',{pid:p});
    if(!field.isConnected||p!==pid)return;
    const update=()=>{
      const [,query,line]=/^(.*?)(?::([1-9]\d*))?$/.exec(field.value);
      const words=query.toLowerCase().split(/\s+/);
      const filtered=paths.filter(path=>words.every(w=>path.toLowerCase().includes(w)));
      let offset=0;
      const more=button('显示更多',()=>append());
      function append(){
        more.remove();
        for(const path of filtered.slice(offset,offset+100)){
          list.append(button(path,()=>{picker.close();file(path,'',Number(line)||0);}));
        }
        offset+=100;
        if(offset<filtered.length)list.append(more);
      }
      list.replaceChildren();
      if(filtered.length)append();else list.textContent='未找到文件。';
    };
    field.onkeydown=e=>{
      if(e.isComposing)return;
      if(e.key==='Enter')list.firstElementChild?.click();
      if(e.key==='ArrowDown')list.firstElementChild?.focus();
    };
    field.oninput=update;update();
  }
  const back=button('撤销布局',undo,'↶'),max=button('切换最大化',maximize,'最大化');
  const files=button('打开文件  Ctrl+P',search,'文件'),term=button('终端  Ctrl+`',terminalMenu,'终端');
  const locations=button('选择终端或 SSH 主机',()=>terminalMenu(true),'⌄');
  const side=button('项目与会话',toggleRail,'☰');
  side.className='studio-side';
  options.setAttribute('aria-label','切换工作区标签');
  options.onchange=()=>activate(options.value);
  bar.append(side,options,button('右侧新对话',()=>session('','新对话'),'＋ 分屏'),files,term,locations,el('div','spacer'),
    button('移动或交换标签',moveMenu,'布局'),max,back);
  new ResizeObserver(()=>{if(pid&&compact!==minimumSize())draw();}).observe(grid);
  document.addEventListener('dragend',()=>{for(const p of grid.querySelectorAll('[data-zone]'))delete p.dataset.zone;});
  document.addEventListener('keydown',e=>{
    if(!pid||e.defaultPrevented||e.isComposing||document.querySelector(':modal')||!(e.ctrlKey||e.metaKey))return;
    if(e.target?.closest?.('.tty')&&e.key!=='`')return;
    if(e.composedPath().some(t=>t instanceof HTMLDialogElement))return;
    const op=e.key.toLowerCase()==='p'?search:e.key==='`'?terminalMenu:null;
    if(op){e.preventDefault();op().catch(notify);}
  },true);
  return {
    file,session,focus:()=>focus(state.focus),
    savedHome(project){return load(project).data.home.sid||'';},
    existing(sid){
      const key=sid&&tabs(state.tree).find(k=>k!=='home'&&state.data[k].sid===sid);
      if(key)activate(key);
      return !!key;
    },
    sync(project,sid,title){
      if(pid!==project){
        save();history.length=0;
        for(const [key,v] of views)if(key!=='home')v.dispose?.();
        views.clear();
        pid=project;lastChat='home';state=load(pid);
        const duplicate=sid&&tabs(state.tree).find(k=>k!=='home'&&state.data[k].sid===sid);
        if(duplicate){
          state.data[duplicate]=state.data.home;
          state.tree=edit(state.tree,duplicate,'home','swap');
          state.focus=find(state.tree,'home').active='home';
        }
        state.data.home={kind:'chat',sid,title};
        draw();
      }else{
        const changed=state.data.home.sid!==sid;
        state.data.home={kind:'chat',sid,title};
        if(changed)activate('home');
        labels();watch();persist();
      }
    },
    update(){
      for(const [k,v] of views)if(k!=='home'&&v.host.isConnected&&!v.host.hidden)v.refresh?.();
    },
    showHome(){activate('home');}
  };
}
