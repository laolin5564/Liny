const labels = {running:'运行中',passed:'通过',failed:'未通过',error:'出错',cancelled:'已停止',interrupted:'已中断'};
const requestID = ()=>crypto.randomUUID().replaceAll('-','');
const time = value=>new Date(value*1000).toLocaleString('zh-CN',{hour12:false});

// A rerun replaces that workflow's badge, while keeping all its history.
export function workflowState(turn) {
  const latest = new Map((turn.verifications || []).map(row=>[row.workflowID,row.state]));
  const states = new Set(latest.values());
  return ['running','error','failed','interrupted','cancelled','passed'].find(state=>states.has(state));
}

export function bindProjectWorkflows({$,el,btn,icon,call,open,header,input,field,select,toggle,refresh,platform}) {
  let folder,turns=[],update;
  const named=(id,node)=>{ node.id='workflow-'+id; return node; };
  $('dialog').addEventListener('close',()=>{if (!$('dialog').open) update=null;});
  function show(jid) {
    if (!folder) return;
    const {id:pid,name}=folder;
    const catalog=el('section','stack workflow-list'),runs=el('section','stack workflow-results');
    const picker=named('turn',select([],'')),empty=el('small','muted','在这个项目里完成一次文件改动后，即可选择轮次运行。');
    const choice=field('在这轮改动的独立副本上运行',picker);
    const note=el('small','muted','在本机运行，验收结果不改变自动合并设置。');
    const newButton=named('new',btn('soft','新建工作流',()=>edit(true),icon('Plus'),'新建'));
    const reload=btn('icon','刷新工作流',()=>load('list'),icon('RefreshCw'));
    const folderButton=btn('link workflow-folder','打开工作流目录',()=>invoke('folder'),icon('FolderOpen',15),'.liny/workflows');
    const title=el('div','row',el('div','stack-sm grow',el('strong','',name),folderButton),reload,newButton);
    const file=named('id',input('','例如 check')),display=named('name',input('','默认使用文件名'));
    const description=named('description',input('','简要说明检查的内容'));
    const trigger=named('trigger',select([['manual','手动运行'],['afterChanges','文件变更后可自动运行']],'manual'));
    const command=named('command',el('textarea','control'));
    command.spellcheck=false;
    command.rows=3;
    command.placeholder='例如 npm test';
    const create=named('create',btn('primary','创建工作流',async()=>{
      create.disabled=true;
      try {
        await load('create',{id:file.value.trim(),name:display.value.trim(),description:description.value.trim(),
          trigger:trigger.value,command:command.value});
        file.value=display.value=description.value=command.value='';
        trigger.value='manual';
        edit(false);
      } finally { create.disabled=false; }
    },'创建工作流'));
    const author=el('section','stack block workflow-create',
      el('div','pair',field('文件名（不含 .json）',file),field('显示名称',display)),
      field('说明（可选）',description),field('触发方式',trigger),
      field('命令 · '+(platform()==='win32'?'cmd.exe':'/bin/sh'),command,
        '创建后可在项目中编辑 JSON 文件。自动运行需在下方单独开启。'),
      el('div','actions',el('div','spacer'),btn('soft','取消新建工作流',()=>edit(false),'取消'),create));
    author.hidden=true;
    const panel=el('div','project-workflows pad stack',title,author,choice,empty,note,catalog,runs);
    const live=()=>folder?.id===pid && panel.isConnected && $('dialog').open;
    const selected=()=>turns.find(t=>t.id===picker.value);
    const invoke=(op,args)=>call('workflow',{op,pid,...args});
    let pending=false,serial=0,optionsKey,lastChecks,lastTurn;
    function edit(on) {
      author.hidden=!on;
      newButton.hidden=on;
      (on?file:newButton).focus();
    }
    function availability() {
      const t=selected();
      const busy=pending || !t || t.running || t.verifications?.some(row=>row.state==='running');
      for (const b of panel.querySelectorAll('.workflow-run,.workflow-rerun')) b.disabled=busy;
    }
    async function action(op,args) {
      if (pending || !live()) return;
      pending=true;
      availability();
      try {
        await invoke(op,{jid:picker.value,requestID:requestID(),...args});
        await refresh();
        if (live() && op!=='cancel') runs.scrollIntoView({block:'nearest'});
      } finally {pending=false;availability();}
    }
    function entry(item) {
      const row=el('article','block workflow-item stack-sm');
      row.dataset.id=item.id;
      const label=el('div','stack-sm grow',el('strong','',item.name),el('small','',item.id+'.json'));
      if (item.error) {
        row.append(label,el('p','error',item.error));
        return row;
      }
      const run=btn('soft workflow-run','运行 '+item.name,()=>action('run',{id:item.id,command:item.command}),
        icon('Terminal',15),'运行');
      row.append(el('div','row',label,run));
      if (item.description) row.append(el('small','',item.description));
      row.append(el('pre','workflow-command',item.command));
      if (item.trigger==='afterChanges') {
        const auto=toggle(item.enabled,'自动运行 '+item.name,enabled=>load('enable',{id:item.id,command:item.command,enabled}));
        row.append(el('label','row',auto,'文件变更后自动运行'));
        if (item.changed) row.append(el('small','accent','命令已变更，重新打开开关即可启用新命令。'));
      } else row.append(el('small','','仅手动运行'));
      return row;
    }
    async function load(op,args) {
      const ticket=++serial,items=await invoke(op,args);
      if (!live() || ticket!==serial) return;
      catalog.replaceChildren(...items.map(entry));
      if (!items.length) catalog.append(el('p','muted','还没有工作流。新建一项，或将 JSON 文件放入上面的目录后刷新。'));
      availability();
    }
    function record(row,index) {
      const checkID=row.id,active=row.state==='running';
      const button=active
        ? btn('soft workflow-cancel','停止 '+row.workflowName,()=>action('cancel',{checkID}),icon('Square',14),'停止')
        : btn('soft workflow-rerun','重跑 '+row.workflowName,()=>action('rerun',{checkID}),icon('RefreshCw',14),'重跑');
      const status=el('span','workflow-state',labels[row.state] || row.state);
      if (row.exitCode!=null) status.append(' · 退出码 '+row.exitCode);
      const head=el('div','row',el('strong','grow',row.workflowName),status,button);
      const log=el('details','workflow-log',el('summary','','命令与输出'),
        el('pre','workflow-command',row.command),el('pre','workflow-output',row.output || (active?'等待输出…':'没有输出')));
      log.open=index===0;
      if (row.truncated) log.append(btn('link','查看完整输出',async()=>{
        const output=await invoke('output',{jid:picker.value,checkID});
        if (live()) open('subdialog',header(row.workflowName+' · 完整输出'),el('pre','pad workflow-output',output));
      },'查看完整输出'));
      const stamp=time(row.started)+(row.ended?' 至 '+time(row.ended):'');
      const result=el('article','block workflow-check stack-sm',head,el('small','',stamp),log);
      result.dataset.state=row.state;
      return result;
    }
    function sync() {
      if (!live()) return;
      const options=[];
      for (let i=turns.length-1;i>=0;i--) {
        const t=turns[i];
        if (t.files.length) options.push([t.id,'第 '+(i+1)+' 轮 · '+t.files.length+' 项改动 · '+t.prompt.slice(0,56)]);
      }
      const key=options.map(o=>o[0]).join();
      if (key!==optionsKey) {
        const prior=picker.value || jid;
        optionsKey=key;
        picker.replaceChildren(...options.map(([id,label])=>new Option(label,id)));
        if (options.some(([id])=>id===prior)) picker.value=prior;
      }
      empty.hidden=!!options.length;
      choice.hidden=!options.length;
      const t=selected(),checks=t?.verifications || [];
      note.textContent=(t && !t.canApply && !t.running ? '改动已合并，将在当前项目的副本上运行。' : '在本机运行，')+
        '验收结果不改变自动合并设置。';
      const items=checks.map(row=>row.id+'-'+row.state+'-'+!!row.truncated).join();
      if (lastTurn!==t?.id || lastChecks!==items) {
        lastTurn=t?.id;
        lastChecks=items;
        runs.replaceChildren();
        if (checks.length) runs.append(el('h3','','运行记录'),...checks.slice().reverse().map(record));
      } else if (checks.at(-1)?.state==='running') {
        const output=runs.querySelector('.workflow-output');
        output.textContent=checks.at(-1).output || '等待输出…';
        output.scrollTop=output.scrollHeight;
      }
      availability();
    }
    picker.onchange=sync;
    open('dialog',header('项目工作流','dialog'),panel);
    update=sync;
    sync();
    return load('list');
  }
  return {
    show,
    render(project,rows) {
      folder=project;
      turns=rows;
      $('workflows').hidden=!folder;
      update?.();
    },
    badge(turn) {
      const state=workflowState(turn);
      const button=btn('soft workflow-badge','查看本轮工作流',()=>show(turn.id),
        icon('Activity',15),'工作流 · '+labels[state]);
      button.dataset.state=state;
      return button;
    }
  };
}
