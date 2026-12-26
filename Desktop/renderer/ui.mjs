import {createElement, Search, Settings2, Smartphone, SquarePen, FolderPlus, PanelLeft, Files, SlidersHorizontal,
  FolderOpen, Blocks, Box, ChevronDown, UsersRound, Square, ArrowUp, Plus, X, Check, MoreHorizontal, Pin,
  ArrowLeft, RefreshCw, Server, Cpu, Monitor, ChevronRight, MessageSquare, Copy, Pencil, Trash2, Archive,
  Terminal, Unplug, ScanLine, Globe, FileCode2, Undo2, AlertCircle, CheckCircle2, LoaderCircle, Wifi, ShieldCheck,
  Sun, Moon, Laptop, ArrowDown, BookOpen, Folder, Activity, CircleHelp, Circle, BadgeCheck, Save, ClipboardCopy} from 'lucide';
import {marked} from 'marked';
import DOMPurify from 'dompurify';

const icons = {Search, Settings2, Smartphone, SquarePen, FolderPlus, PanelLeft, Files, SlidersHorizontal,
  FolderOpen, Blocks, Box, ChevronDown, UsersRound, Square, ArrowUp, Plus, X, Check, MoreHorizontal, Pin,
  ArrowLeft, RefreshCw, Server, Cpu, Monitor, ChevronRight, MessageSquare, Copy, Pencil, Trash2, Archive,
  Terminal, Unplug, ScanLine, Globe, FileCode2, Undo2, AlertCircle, CheckCircle2, LoaderCircle, Wifi, ShieldCheck,
  Sun, Moon, Laptop, ArrowDown, BookOpen, Folder, Activity, CircleHelp, Circle, BadgeCheck, Save, ClipboardCopy};
const icon = (name,size=17) => createElement(icons[name],{width:size,height:size,'stroke-width':1.85,'aria-hidden':'true'});
const $ = id=>document.getElementById(id);
for (const target of document.querySelectorAll('[data-icon]')) target.prepend(icon(target.dataset.icon.split('-')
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
  if (handler) control.onchange=()=>Promise.resolve(handler(control.checked)).catch(notify);
  return control;
}
let S, project='scratch', picks=[], mode='agent', auto=true, pending=false, dirty=false, page='', editTicket=0;
let displayed='', userChose=false, sidebarKey='', jump=false, toastTimer;
const modeLabels={agent:'开发',edit:'编辑',ask:'问答'};
const auth={official:'官方账号',signedOut:'未登录',key:'API 密钥',missing:'未安装',unknown:'待确认',configured:'已配置'};
const current=()=>S.current?.session;
const provider=id=>S.providers.find(p=>p.id===id);
const enabled=()=>S.providers.filter(p=>p.enabled);
const activeProject=()=>S.projects.find(p=>p.id===project);
const displayName=id=>provider(id)?.title||id;
const pairName = p=>p.title.replace('Google ','').replace(' · Codex','');
const message = err=>err instanceof Error?err.message:String(err);
function notify(err) {
  clearTimeout(toastTimer);
  const host=$('subdialog').open?$('subdialog'):$('dialog').open?$('dialog'):document.body;
  host.append($('toast'));
  $('toast').textContent=message(err);$('toast').hidden=false;
  toastTimer=setTimeout(()=>{$('toast').hidden=true;},3900);
}
async function call(op,arg={}) {
  const result=await window.liny.call(op,arg);
  if (!result.ok) throw Error(result.error);
  return result.value;
}
function copy(value) {
  return navigator.clipboard.writeText(value).then(()=>notify('已复制')).catch(()=>notify('复制失败，请手动选中复制。'));
}
function open(id,...nodes) {
  const dialog=$(id);
  $(id==='dialog'?'panel':'editor').replaceChildren(...nodes);
  if (!dialog.open) dialog.showModal();
}
function close() { $('subdialog').close(); $('dialog').close(); page=''; }
function header(title,which='subdialog',prefix) {
  return el('header','dialog-title',prefix,el('h2','',title),el('div','spacer'),btn('icon','关闭',()=>$(which).close(),icon('X',19)));
}
const go=(id,fn)=>{$(id).onclick=()=>Promise.resolve().then(fn).catch(notify);};
function chooseFirst() {
  const available=enabled();
  const selected=available.find(p=>p.id===S.defaults.provider) || available.find(p=>p.available);
  picks=selected?[{provider:selected.id,model:selected.id===S.defaults.provider?S.defaults.model:''}]:[];
  mode=S.defaults.mode;auto=S.defaults.auto;
}
async function changeSession(id,pid='scratch') {
  await call('select',{id});
  if (!id) {
    project=pid;chooseFirst();userChose=false;
    $('prompt').value=localStorage.getItem('draft.'+pid)||'';
  }
  displayed='';jump=true;
  await refresh();$('prompt').focus();
}
async function addProject() {
  const pid=await call('project');
  if (pid) await changeSession('',pid);
}
function resize() {
  const field=$('prompt');field.style.height='auto';field.style.height=Math.min(Math.max(58,field.scrollHeight),205)+'px';
  $('send').disabled=!field.value.trim() || !picks.length || $('send').dataset.busy==='1';
}
function draftID() { return 'draft.'+(S.selected || project); }
function draftChanged() {
  resize();
  try {localStorage.setItem(draftID(),$('prompt').value);} catch {}
}
async function refresh() {
  if (pending) {dirty=true;return;}
  pending=true;
  try {
    const info=await call('state');
    const previous=S;
    S=info;
    if (!previous || S.selected!==previous.selected) {
      const currentSession=current();
      if (currentSession) {
        project=currentSession.pid;picks=[{provider:currentSession.provider,model:currentSession.model}];
        mode=currentSession.mode;auto=currentSession.auto;
      } else chooseFirst();
      userChose=!!currentSession;
      $('prompt').value=localStorage.getItem(draftID())||'';
      jump=true;
    } else if (!current() && !userChose && (!picks.length || !$('prompt').value.trim())) chooseFirst();
    render();
    if (page==='models' && $('dialog').open) renderSettings();
    if (page==='phone' && $('dialog').open) phoneStatus();
  } finally {pending=false;if (dirty) {dirty=false;void refresh().catch(notify);} }
}
function sidebar() {
  const query=$('query').value.trim().toLowerCase();
  const key=JSON.stringify([S.sessions,S.selected,project,S.projects,S.archived.length,query]);
  if (key===sidebarKey) return;
  sidebarKey=key;
  const list=$('sessions'),fragment=document.createDocumentFragment();
  for (const item of [...S.projects,{id:'scratch',name:'自由对话'}]) {
    const sessions=S.sessions.filter(s=>s.pid===item.id && (s.title+' '+item.name).toLowerCase().includes(query));
    if (!sessions.length && query) continue;
    const group=el('section','project',el('div','group-name',
      btn('name','在此项目新建对话',()=>changeSession('',item.id),icon(item.id==='scratch'?'MessageSquare':'Folder',16),
        el('span','ellipsis',item.name)),btn('icon','新对话',()=>changeSession('',item.id),icon('Plus',16))));
    for (const s of sessions) {
      const leading=s.running?el('span','busy-dot'):s.unread?el('span','unread'):s.pinned?icon('Pin',13):null;
      group.append(el('div','session'+(s.id===S.selected?' selected':''),
        btn('name',s.title,()=>changeSession(s.id),leading,el('span','ellipsis',s.title)),
        btn('icon more','对话菜单',()=>sessionMenu(s),icon('MoreHorizontal',16))));
    }
    if (!sessions.length) group.append(el('p','empty',item.id==='scratch'?'还没有对话':'在这里开启新对话'));
    fragment.append(group);
  }
  if (query && !fragment.children.length) fragment.append(el('p','empty','没有找到相关对话'));
  if (S.archived.length) fragment.append(btn('nav muted','已归档',archived,icon('Archive'),'已归档 · '+S.archived.length));
  list.replaceChildren(fragment);
}
function sessionMenu(s) {
  const title=input(s.title);const act=async change=>{await call('session',{id:s.id,change});$('subdialog').close();};
  title.onkeydown=e=>{if (e.key==='Enter') act({title:title.value}).catch(notify);};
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
  sidebar();
  const folder=activeProject();
  $('location').textContent=folder?.name || '自由对话';
  $('location').disabled=!folder;
  $('title').textContent=current()?.title||'新对话';
  const turns=S.current?.turns||[],running=turns.find(t=>t.canCancel),files=turns.findLast(t=>t.files.length);
  $('changes').hidden=!files;
  $('stop').hidden=!running;
  $('team').hidden=!!current();
  $('participants').hidden=picks.length<2;
  if (picks.length>1) $('participants').replaceChildren(...picks.map(p=>el('span','pill',displayName(p.provider))));
  const target=picks[0], row=provider(target?.provider);
  $('target-name').textContent=picks.length>1?picks.length+' 个并行对话':row ?
    (target.model?row.models.find(m=>m.id===target.model)?.title||target.model:pairName(row)):'选择模型';
  const allowed=['agent','edit','ask'].filter(m=>picks.every(t=>provider(t.provider)?.modes.includes(m)));
  $('mode').hidden=!row;
  if (!allowed.includes(mode)) mode=allowed.at(-1)||'ask';
  $('mode').replaceChildren(...allowed.map(m=>new Option(modeLabels[m],m)));
  $('mode').value=mode;$('auto').checked=auto;
  $('auto-holder').hidden=!row || !folder || mode==='ask';
  $('caption').textContent=folder?'当前项目 · '+folder.name:
    enabled().some(p=>p.available)?'直接开始对话，或打开项目让模型读取和修改代码。':'连接已登录的客户端，或添加自己的模型 API。';
  const device=S.phone;
  $('phone-status').className=device.online?'unread':'';
  const error=!row?'连接模型后就可以发送消息':!row.enabled?'请选择已启用的服务':row.kind==='cli' && !row.available?row.message:'';
  const full=mode==='agent' && picks.some(p=>p.provider==='codex');
  $('hint').textContent=error || (!folder ? '自由对话不关联本机项目' : mode==='ask'?'问答模式不合并文件':mode==='edit'?'在副本中编辑项目文件':'开发模式可执行本机命令') + (full?' · Codex 完全权限':'');
  $('hint').title=$('hint').textContent;
  $('indicator').textContent=running?running.status:row?.kind==='api'?'API':row?.plan||'';
  $('blank').hidden=!!turns.length;
  const feed=$('feed');
  const scroll=jump || feed.scrollHeight-feed.clientHeight-feed.scrollTop<110;
  const signature=JSON.stringify(turns);
  if (displayed!==signature) {
    displayed=signature;
    $('messages').replaceChildren(...turns.map(turnView));
    if (scroll) feed.scrollTop=feed.scrollHeight;
  }
  jump=false;
  resize();
}
function markdown(content) {
  const safe=DOMPurify.sanitize(marked.parse(content,{async:false,gfm:true,breaks:true}),{
    ALLOWED_TAGS:['p','h1','h2','h3','h4','h5','h6','em','strong','del','pre','code','ul','ol','li','hr','br','table','thead','th','td','tbody','tr','blockquote','a'],
    ALLOWED_ATTR:[],RETURN_DOM_FRAGMENT:true});
  const block=el('div','markdown',safe);
  for (const pre of block.querySelectorAll('pre')) {
    const code=pre.textContent;
    pre.prepend(btn('icon','复制代码',()=>copy(code),icon('Copy',15)));
  }
  return block;
}
function turnView(t) {
  const row=el('article','turn', el('div','question',t.prompt));
  const time=t.finished?new Date(t.finished*1000).toLocaleTimeString('zh-CN',{hour:'2-digit',minute:'2-digit'}):'';
  row.append(el('header','turn-meta',badge(t.provider),el('strong','',displayName(t.provider)),
    el('small','ellipsis',t.model),el('div','spacer'),el('span',t.running?'accent':'',t.status),time));
  if (t.steps.length) {
    const details=el('details','steps',el('summary','',t.activity||t.steps.length+' 个执行步骤'));
    details.append(...t.steps.map(s=>el('div','step',icon('Terminal',13),s.body)));row.append(details);
  }
  if (t.answer) row.append(markdown(t.answer));
  else if (t.running) row.append(el('div','muted row',el('span','busy-dot'),t.activity || '等待回复…'));
  if (t.error) row.append(el('div','error row',icon('AlertCircle'),t.error));
  if (t.files.length) {
    const actions=el('div','actions',btn('soft','变更',()=>changes(t),icon('Files'),t.files.length+' 个文件有变化'));
    for (const [key,label] of [['apply','合并'],['undo','撤回']]) {
      if (key==='apply'?t.canApply:t.canUndo) actions.append(btn('soft',label,()=>call('action',{id:t.id,action:key}),icon(key==='apply'?'Check':'Undo2'),label));
    }
    row.append(actions);
  }
  if (t.answer && !t.running) {
    const total=(t.usage?.inputTokens||0)+(t.usage?.outputTokens||0);
    row.append(el('div','actions tiny',btn('icon','复制回复',()=>copy(t.answer),icon('Copy',15)),total?total.toLocaleString()+' tokens':''));
  }
  return row;
}
async function changes(t) {
  const list=select(t.files.map(f=>[f.path,f.path+'  +'+f.plus+'  −'+f.minus]),t.files[0].path);
  const patch=el('pre','patch');
  async function show() {
    const file=list.value;
    const content=await call('diff',{id:t.id,path:file});
    if (list.value!==file) return;
    patch.replaceChildren(...content.split('\n').map(line=>el('div',line[0]==='+'?'plus':line[0]==='-'?'minus':'',line||' ')));
  }
  list.onchange=()=>show().catch(notify);
  open('subdialog',header('文件变更'),el('div','pad stack diff',list,patch));
  await show();
}
function badge(id) {
  const styles={claude:['cl','✳'],codex:['cx','❮❯'],agy:['ag','✦'],grok:['gr','◒'],deepseek:['ds','∿']};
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
function picker(multiple=false) {
  page='pick';
  const search=input('','搜索智能体或模型','search'), box=el('div','picker-list');
  function draw() {
    const rows=[],term=search.value.trim().toLowerCase();
    for (const p of enabled()) {
      const selected=picks.find(item=>item.provider===p.id);
      const options=[{id:'',title:p.defaultModel?'默认 · '+p.defaultModel:'跟随客户端'},...p.models]
        .filter(m=>(p.title+' '+m.id+' '+m.title).toLowerCase().includes(term));
      if (!options.length) continue;
      const head=el('div','row',badge(p.id),el('strong','grow',p.title),el('small','',p.kind==='cli'?(p.plan||auth[p.authState]):'API'));
      if (multiple) {
        const check=toggle(!!selected,'选择 '+p.title,()=>{choose(p.id,'',true);draw();});
        check.disabled=!!selected && picks.length===1;
        head.append(check);
      }
      const section=el('section','picker-section',head);
      if (multiple && selected) {
        const models=select(options.map(m=>[m.id,m.title]),selected.model);
        models.onchange=()=>{selected.model=models.value;render();};section.append(models);
      } else if (!multiple) {
        for (const opt of options) {
          const checked=selected && opt.id===selected.model;
          section.append(btn('choice'+(checked?' picked':''),opt.title,()=>choose(p.id,opt.id),
            el('span','grow',opt.title),checked?icon('Check',15):null));
        }
        if (!p.models.length && p.kind==='cli') {
          const manual=input('','手动指定模型 ID');
          const set=()=>{if (manual.value.trim()) choose(p.id,manual.value.trim());};
          manual.onkeydown=e=>{if(e.key==='Enter') set();};
          section.append(el('div','row',manual,btn('soft','使用',set,'使用')));
        }
      }
      rows.push(section);
    }
    box.replaceChildren(...(rows.length?rows:[el('p','empty','没有匹配的模型。')]));
  }
  draw();search.oninput=draw;
  open('dialog',header(multiple?'并行对话':'选择模型','dialog'),
    el('div','pad stack picker',multiple?el('p','muted','同一条消息发给多位成员，分别创建对话，每位成员使用独立副本。'):search,box,
      el('div','actions',btn('soft','管理模型',()=>settings('models'),icon('Settings2'),'管理模型'),
      el('div','spacer'),btn('primary','完成',close,'完成'))));
}

function settings(section='models') {
  page=section;
  const sidebar=el('aside','settings-rail',el('h2','','设置'));
  for (const [key,name,img] of [['models','模型与智能体','Blocks'],['phone','手机控制','Smartphone'],['general','通用设置','Settings2']]) {
    sidebar.append(btn('nav'+(key===page?' selected':''),name,()=>settings(key),icon(img),name));
  }
  const body=el('div','settings-body');body.id='settings-body';
  const wrap=el('div','settings-wrap',sidebar,body,
    btn('icon dismiss','关闭设置',()=>$('dialog').close(),icon('X',21)));
  if (section!=='phone' && S.phone.paired) call('pairCancel').catch(notify);
  open('dialog',wrap);
  renderSettings();
}
function renderSettings() {
  const pane=$('settings-body');
  if (!pane) return;
  if (page==='phone') return renderPhone(pane);
  if (page==='general') {
    const choice=select([['system','跟随系统'],['light','浅色'],['dark','深色']],S.theme);
    choice.onchange=()=>call('theme',{choice:choice.value}).catch(notify);
    pane.replaceChildren(el('h2','','通用设置'),field('外观',choice),
      el('section','block',el('strong','','本机资料'),el('p','muted','项目列表、会话、设置和用于撤回的文件保存在这台电脑。'),
        btn('soft','打开资料库',()=>call('showData'),icon('FolderOpen'),'打开资料库')),
      el('section','block',el('strong','','快捷键'),
        ...[['新建对话','Ctrl + N'],['打开项目','Ctrl + O'],['手机控制','Ctrl + Shift + M'],
          ['模型与设置','Ctrl + ,'],['切换侧栏','Ctrl + B'],['输入换行','Shift + Enter']].map(([name,key])=>
          el('div','row',el('span','grow',name),el('kbd','',key)))),
      el('small','muted','Liny '+S.version+'  ·  '+(S.platform==='win32'?'Windows':'Linux')+'  ·  MIT License'));
    return;
  }
  const position=pane.scrollTop;
  const checking=S.providers.some(p=>p.checking);
  const label=btn('soft', '刷新连接',()=>call('refresh'),icon('RefreshCw',15),checking?'检查中…':'刷新连接');label.disabled=checking;
  const official=S.providers.filter(p=>p.kind==='cli'), apis=S.providers.filter(p=>p.kind==='api');
  let active=document.activeElement?.dataset.ref;
  pane.replaceChildren(
    el('h2','','模型与智能体'),
    el('div','row',el('h3','grow','官方客户端'),label),
    el('p','muted','通过官方命令行检查登录。只有客户端明确提供时才显示套餐。'),
    el('div','cards',...official.map(providerCard)),
    el('div','row',el('h3','grow','模型 API'),btn('primary','添加模型 API',()=>sourceEditor(),icon('Plus'),'添加模型 API')),
    el('p','muted',S.protected?'密钥使用系统密钥库保护。API 计费与客户端订阅分开。':
      '系统密钥库不可用。密钥会保存为仅当前用户可读的本地文件。'),
    apis.length?el('div','cards',...apis.map(providerCard)):
      btn('first-api','配置 DeepSeek',()=>sourceEditor(),badge('deepseek'),el('div','grow',el('strong','','DeepSeek'),
       el('small','muted','选择预设或添加兼容接口与本机服务')),icon('ChevronRight'))
  );
  pane.scrollTop=position;
  if (active) [...pane.querySelectorAll('[data-ref]')].find(x=>x.dataset.ref===active)?.focus({preventScroll:true});
}
function providerCard(row) {
  const name=el('div','row heading',el('strong','ellipsis',row.title));
  const status=row.enabled?(row.checking?'检查中':row.plan||auth[row.authState]||'待确认'):'已停用';
  name.append(el('span','status '+(!row.enabled||row.checking?'':row.available?'ok':'warn'),status));
  const source=S.sources.find(s=>s.id===row.id);
  const summary=!row.enabled?'原有对话和设置会保留。':row.checking?'正在读取官方客户端…':
    source ? protocols[source.protocol]+' · '+row.models.length+' 个模型 · 发送时连接':
    [row.message,row.models.length?row.models.length+' 个模型':''].filter(Boolean).join(' · ');
  const use=btn('soft','使用 '+row.title,()=>choose(row.id),picks[0]?.provider===row.id?'已选择':'使用');
  use.disabled=!row.enabled;use.dataset.ref='use-'+row.id;
  const on=toggle(row.enabled,'启用 '+row.title,enabled=>call('toggle',{id:row.id,enabled}));on.dataset.ref='on-'+row.id;
  return el('div','provider-card',badge(row.id),el('div','grow stack-sm',name,el('small','muted',summary)),
    source?btn('soft','编辑 '+row.title,()=>sourceEditor(source),'编辑'):null,use,on);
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
    clear=!clear;key.value='';reset();keyLabel();
  },'移除原密钥');
  const maxTokens=field('最大输出 token 数',tokens),info=el('small','muted'),
    warning=el('small','error'),result=el('div','directory'),chosen=el('div','chosen'),
    box=el('div','pad stack source');
  let custom=false,clear=false,selected=[],available=[];
  const reusable=()=>original?.hasKey && original.baseURL===url.value.trim().replace(/\/+$/,'') && original.protocol===protocol.value;
  const keyLabel=()=>{
    key.placeholder=reusable()&&!clear?'已保存，留空保留原密钥':'本机服务无需认证时可以留空';
    removeKey.hidden=!reusable();
    removeKey.textContent=clear?'保留原密钥':'移除原密钥';
    info.textContent=original?.hasKey && (!reusable()||clear)?'保存后会移除原密钥。更换地址或协议时，请填写对应服务的密钥。':'';
    maxTokens.hidden=protocol.value!=='anthropic';
  };
  function source() {
    const value={id:id.value.trim(),title:title.value.trim(),baseURL:url.value.trim(),protocol:protocol.value,
      models:selected,apiKey:key.value,stream:stream.checked,tools:tools.checked,clearKey:clear};
    if (protocol.value==='anthropic') value.maxTokens=Number(tokens.value);
    return {id:original?.id,source:value};
  }
  function draw() {
    chosen.replaceChildren(...selected.map((m,index)=>el('div','row',el('span','grow mono',m),
      index?btn('link','设为默认',()=>{selected=[m,...selected.filter(x=>x!==m)];draw();},'设为默认'):el('small','ok','默认'),
      btn('icon','移除 '+m,()=>{selected=selected.filter(x=>x!==m);draw();},icon('X',14)))));
    filter.hidden=result.hidden=!available.length;
    const rows=available.filter(m=>(m.title+' '+m.id).toLowerCase().includes(filter.value.toLowerCase()));
    result.replaceChildren(...rows.map(m=>{
      const control=input('','','checkbox');control.checked=selected.includes(m.id);
      control.onchange=()=>{if (control.checked) selected.push(m.id);else selected=selected.filter(x=>x!==m.id);draw();};
      return el('label','row',control,m.title===m.id?m.id:m.title+' · '+m.id);
    }));
    if (!rows.length && available.length) result.append(el('small','muted','没有找到匹配的模型。'));
  }
  function reset() {
    ++editTicket;fetch.disabled=false;fetch.textContent='获取可用模型';
    available=[];filter.value='';warning.textContent='';draw();keyLabel();
  }
  function apply() {
    const item=vendors.find(([name])=>choice.value===name);
    const row=original || (custom?{}:{id:item[0],title:item[1],baseURL:item[2],protocol:item[3]});
    id.value=row.id||'';title.value=row.title||'';url.value=row.baseURL||'';
    protocol.value=row.protocol||'openai';key.value='';manual.value='';clear=false;
    tokens.value=row.maxTokens||8192;stream.checked=row.stream!==false;tools.checked=row.tools!==false;
    selected=[...row.models||[]];reset();
    selectVendor.hidden=custom;presetTab.classList.toggle('active',!custom);customTab.classList.toggle('active',custom);
  }
  function add() {
    const next=manual.value.trim();
    if (!next) return;
    if (!selected.includes(next)) selected.push(next);
    manual.value='';warning.textContent='';draw();
  }
  const presetTab=btn('tab','第三方模型提供商',()=>{if(custom){custom=false;apply();}},'第三方模型提供商');
  const customTab=btn('tab','自定义模型 API',()=>{if(!custom){custom=true;apply();}},'自定义模型 API');
  const fetch=btn('soft','获取可用模型',async()=>{
    const ticket=++editTicket;
    fetch.disabled=true;fetch.textContent='正在获取…';warning.textContent='';
    try {
      const data=await call('models',source());
      if (ticket!==editTicket) return;
      available=data;draw();
      if (!data.length) warning.textContent='目录为空，可以手动添加。';
    } catch(e) {if (ticket===editTicket) warning.textContent=message(e);}
    finally {if (ticket===editTicket) {fetch.disabled=false;fetch.textContent='获取可用模型';}}
  },'获取可用模型');
  const save=btn('primary','保存模型服务',async()=>{
    add();save.disabled=true;
    try {
      const saved=await call('save',source());
      key.value='';$('subdialog').close();await refresh();
      if (!current() && !original) {picks=[{provider:saved,model:''}];userChose=true;render();}
      if (picks.some(t=>t.provider===saved && t.model && !selected.includes(t.model))) {
        picks=picks.map(t=>t.provider===saved?{provider:saved,model:''}:t);render();
      }
      notify('模型服务已保存');
    } catch(e) {warning.textContent=message(e);}
    finally {save.disabled=false;}
  },original?'保存':'创建并启用');
  const remove=original?btn('danger','删除服务',async()=>{
    await call('remove',{id:original.id});$('subdialog').close();
    picks=picks.filter(t=>t.provider!==original.id);userChose=false;await refresh();notify('已移除服务，历史对话仍保留');
  },icon('Trash2',15),'删除服务'):null;
  if (!original) box.append(el('div','tabs',presetTab,customTab),selectVendor);
  box.append(el('div','pair',field('提供商 ID',id),field('显示名称',title)),
    field('API 地址',url,'填写包含版本路径的根地址，程序会追加请求路径。'),
    field('API 协议',protocol),maxTokens,el('div','stack-sm',el('div','row',el('strong','grow','API 密钥'),removeKey),key,info),
    el('div','row',el('h3','grow','模型目录'),fetch),el('div','row',manual,btn('soft','添加模型',add,icon('Plus',15),'添加模型')),
    filter,result,chosen,el('small','muted','第一项为默认模型。可以勾选目录，也可以手动添加。'),
    el('div','row',stream,'流式回复',el('div','spacer'),tools,'项目工具'),
    el('small','muted','纯对话服务可关闭项目工具。编辑和开发使用项目副本，开发模式还可以执行命令。'));
  tools.setAttribute('aria-label','项目工具');
  choice.onchange=apply;url.oninput=key.oninput=protocol.onchange=reset;
  filter.oninput=draw;
  manual.onkeydown=e=>{if (e.key==='Enter' && !e.isComposing) add();};
  apply();
  open('subdialog',header(original?'编辑模型 API':'添加模型 API'),box,
    el('footer','actions pad',remove,warning,el('div','spacer'),btn('soft','取消',()=>$('subdialog').close(),'取消'),save));
}
let pairingLink,phoneDetails;
function renderPhone(pane) {
  const p=S.phone,mode=select([['direct','局域网直连'],['relay','自托管 HTTPS 中继']],p.mode);
  const url=input(''),token=input('','可粘贴已有的主机密钥','password');
  const hint=el('small','muted'),status=el('div','row'),devices=el('div','cards'),qr=el('div','qr'),
    digest=el('code','digest'),details=el('section','block stack');
  const copyDigest=btn('soft','复制摘要',()=>copy(S.phone.digest),icon('Copy',15),'复制摘要');
  const prepare=btn('soft','生成摘要',async()=>{
    if (!token.value && S.phone.digest && S.phone.keyOrigin===url.value.trim().replace(/\/+$/,'')) return copy(S.phone.digest);
    await call('phoneRelay',{token:token.value,address:url.value});token.value='';await refresh();
  },'生成主机密钥与摘要');
  const save=btn('primary','开启连接',async()=>{
    if (mode.value==='relay' && token.value) {await call('phoneRelay',{token:token.value,address:url.value});token.value='';}
    await call('phoneConfigure',{enabled:true,mode:mode.value,address:url.value});
    await refresh();
  },'开启连接');
  const stop=btn('soft','关闭手机连接',()=>call('phoneConfigure',{enabled:false}),'关闭连接');
  const issue=btn('primary','配对新手机',async()=>{
    pairingLink=await call('pair');
    qr.replaceChildren(Object.assign(el('img'),{src:pairingLink.qr,alt:'使用 Liny 手机 App 扫码'}),
      el('div','stack',el('strong','','使用手机上的 Liny 扫码'),
      el('p','muted','配对完成前请保持窗口打开。也可以复制完整配对链接。'),
      btn('soft','复制配对链接',()=>copy(pairingLink.url),icon('Copy',15),'复制配对链接'),
      btn('link','取消本次配对',()=>call('pairCancel'),'取消本次配对')));
    await refresh();
  },icon('ScanLine'),'配对新手机');
  const addressCopy=btn('soft','复制地址',()=>copy(S.phone.address),icon('Copy',15),'复制地址');
  details.append(el('strong','','主机凭据'),el('p','muted','在中继上运行 node Relay/setup.mjs 加下方摘要。不需要把原始主机密钥发给中继管理员。'),
    token,el('div','row',prepare,copyDigest),digest);
  function displayAddress() {
    const direct=mode.value==='direct';details.hidden=direct;url.value=direct?p.direct:p.relay;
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
    issue.hidden=addressCopy.hidden=!info.online;stop.hidden=!info.enabled;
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
  const text=$('prompt').value.trim();
  if (!text || !picks.length || $('send').dataset.busy==='1') return;
  const draft=draftID();
  $('send').dataset.busy='1';resize();
  try {
    await call('send',{sid:S.selected,pid:project,prompt:text,targets:picks.map(t=>({...t,mode})),auto});
    if ($('prompt').value.trim()===text) {$('prompt').value='';localStorage.removeItem(draft);}
    jump=true;
    await refresh();
  } finally {$('send').dataset.busy='';resize();}
}
go('collapse',()=>document.body.classList.toggle('fold'));
go('new',()=>changeSession(''));
go('folder',addProject);go('choose-folder',addProject);
go('location',()=>call('showProject',{id:project}));
go('settings',()=>settings());go('model-settings',()=>settings());go('choose-model',()=>settings());
go('phones',()=>settings('phone'));go('team',()=>picker(true));go('target',()=>!picks.length && !enabled().some(p=>p.available)?settings():picker());
go('send',send);
go('stop',()=>call('action',{id:S.current.turns.find(t=>t.canCancel).id,action:'cancel'}));
go('changes',()=>changes(S.current.turns.findLast(t=>t.files.length)));
$('query').oninput=sidebar;
$('mode').onchange=()=>{mode=$('mode').value;userChose=true;render();};
$('auto').onchange=()=>{auto=$('auto').checked;userChose=true;};
$('prompt').oninput=draftChanged;
$('prompt').onkeydown=e=>{if (e.key==='Enter' && !e.shiftKey && !e.isComposing && e.keyCode!==229) {e.preventDefault();send().catch(notify);}};
document.onkeydown=e=>{
  if (e.isComposing || $('dialog').open || $('subdialog').open || !S) return;
  if (e.ctrlKey || e.metaKey) {
    const id=({'n':'new','o':'folder',',':'settings','b':'collapse','f':'query','m':e.shiftKey?'phones':''})[e.key.toLowerCase()];
    if (id) {e.preventDefault();if (id==='query') $('query').focus();else $(id).click();}
  }
};
$('dialog').addEventListener('close',()=>{
  if (page==='phone') {pairingLink=null;phoneDetails=null;call('pairCancel').catch(notify);}
  page='';$('prompt').focus();
});
$('subdialog').addEventListener('close',()=>{
  ++editTicket;
  call('cancelModels').catch(notify);
  $('editor').replaceChildren();
});
window.liny.subscribe(()=>refresh().catch(notify));
refresh().then(()=>$('prompt').focus()).catch(notify);

