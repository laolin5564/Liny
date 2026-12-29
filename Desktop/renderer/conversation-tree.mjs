const checkLabels={running:'正在验收',passed:'通过',failed:'未通过',error:'出错',cancelled:'已取消',interrupted:'已中断'};

// The renderer only receives display data. Cutoff, project, history and new
// session identity are all resolved from the saved source in the main process.
export function bindConversationTree({$,el,btn,icon,call,open,close,header,current,turns,choice,displayName,navigate,source}) {
  let busy=false;
  async function visit(id,jid,archived=false) {
    if (archived) await call('session',{id,change:{archived:false}});
    close();
    await navigate(id,jid);
  }
  async function fork(sid,jid) {
    if (busy) return;
    busy=true;
    try {
      const starting=current()?.id;
      const id=await call('branch',{sid,jid,choice:sid===starting?choice():undefined});
      if(current()?.id===starting) await visit(id);
    } finally {busy=false;}
  }
  function jump(branch) {
    const parent=source(branch.sid);
    if (!parent) return el('small','muted','来源已不在项目中');
    const label=(parent.archived?'恢复并定位':'定位来源')+' · 第 '+branch.round+' 轮';
    return btn('link tree-jump',label,()=>visit(parent.id,branch.jid,parent.archived),icon('ArrowLeft',15),label);
  }

  function result(row,base) {
    const latest=row.latest;
    const box=el('section','tree-result',el('strong','',row.title),
      el('small','',[displayName(row.provider),row.model,row.status].filter(Boolean).join(' · ')));
    if (!latest) {
      box.append(el('p','muted',row.count?'等待首轮结束':'还没有发送消息'));
      return box;
    }
    box.append(el('h3','','第 '+latest.round+' 轮 · '+latest.status),
      el('p','muted',latest.prompt),el('p','tree-answer',latest.answer||'暂无回复'));
    const other=new Set(base?.latest?.files);
    box.append(el('h3','','变更文件 · '+latest.files.length));
    for (const path of latest.files) box.append(el('div','tree-path',icon('FileCode2',14),el('span','',path),
      base&&!other.has(path)?el('small','accent','仅此处'):null));
    box.append(el('h3','','项目验收'));
    if (!latest.checks.length) box.append(el('small','','本轮无验收记录'));
    for(const {name,state} of latest.checks) {
      const tone=state==='passed'?'ok':state==='failed'||state==='error'?'error':'muted';
      box.append(el('div','tree-check',el('span',tone,checkLabels[state]||state),name));
    }
    box.append(btn('link tree-locate','查看第 '+latest.round+' 轮',()=>visit(row.id,latest.jid,row.archived),
      row.archived?'恢复并查看这轮':'查看这轮',icon('ChevronRight',14)));
    return box;
  }

  async function show() {
    const sid=current()?.id;
    if (!sid) return;
    const {nodes,history}=await call('tree',{sid});
    if (current()?.id!==sid) return;
    const rows=new Map(nodes.map(row=>[row.id,row])),active=rows.get(sid);
    const outline=el('ol','tree-outline'), buttons=new Map(), children=new Map();
    const details=el('div','tree-details');
    const caption=el('small','',nodes.length+' 个对话');
    const navigator=el('nav','tree-navigator',el('div','row',caption,el('div','spacer'),
      btn('icon','刷新会话树',show,icon('RefreshCw',15))),outline);
    navigator.setAttribute('aria-label','会话分支');

    const rounds=new Map();
    let selected;
    async function choose(row) {
      selected=row.id;
      for(const [id,button] of buttons) button.setAttribute('aria-pressed',String(id===row.id));
      if (row.latest && row.id!==sid && !rounds.has(row.id)) {
        details.replaceChildren(el('p','muted','正在读取轮次…'));
        rounds.set(row.id,await call('treeRounds',{sid:row.id}));
        if (selected!==row.id) return;
      }
      const actions=el('div','actions');
      if (row.id!==sid) {
        const label=row.archived?'恢复并打开':'打开对话';
        actions.append(btn('primary tree-open',label,()=>visit(row.id,null,row.archived),label));
      }
      if (row.branch) actions.append(jump(row.branch));
      const anchor=row.latest;
      if (anchor) {
        const chooseRound=el('select','control tree-cutoff');
        chooseRound.setAttribute('aria-label','选择分支起点');
        if (row.id===sid) {
          for(const [i,t] of turns().entries()) {
            if (!t.running) chooseRound.add(new Option('第 '+(i+1)+' 轮 · '+t.prompt.slice(0,46),t.id));
          }
          chooseRound.value=anchor.jid;
        } else {
          for(const t of rounds.get(row.id)) chooseRound.add(new Option('第 '+t.round+' 轮 · '+t.prompt,t.id));
          chooseRound.value=anchor.jid;
        }
        actions.append(chooseRound,btn('soft tree-branch','新建分支',()=>fork(row.id,chooseRound.value),
          icon('GitBranch',15),'新建分支'));
      }
      const compare=row.id!==sid;
      const body=el('div','tree-results',compare?result(active,row):null,result(row,compare?active:null));
      details.replaceChildren(el('h3','',compare?'当前对话与所选对话':'当前对话'),actions);
      if(!compare && history.length) {
        const preview=el('details','tree-preview',el('summary','','查看带入的问答 · 截至第 '+row.branch.round+' 轮'));
        for(const item of history) preview.append(el('p','',
          el('strong','',item.role==='user'?'提问　':'回答　'),item.content));
        details.append(preview);
      }
      if (compare && row.branch && row.branch.sid===active.branch?.sid && row.branch.jid===active.branch?.jid)
        details.append(el('small','accent','两条分支都从第 '+row.branch.round+' 轮继续'));
      details.append(body);
      details.scrollTop=0;
    }

    // Nodes arrive in parent-first order. Keep actual nested lists, including
    // archived ancestors, so connector lines track wrapped titles and zoom.
    for(const row of nodes) {
      const here=row.id===sid, parent=children.get(row.branch?.sid);
      const context=[row.branch?'从第 '+row.branch.round+' 轮分出':'起点',row.count+' 轮',row.archived?'已归档':''];
      const button=btn('tree-node',row.title,()=>choose(row),
        el('span','tree-line',el('strong','ellipsis',row.title),here?el('small','accent','当前'):null),
        el('small','',context.filter(Boolean).join(' · ')));
      if (here) button.setAttribute('aria-current','true');
      const sub=el('ol','');
      buttons.set(row.id,button);
      children.set(row.id,sub);
      (parent||outline).append(el('li','',button,sub));
    }
    await choose(active);
    open('dialog',header('会话树','dialog',icon('GitBranch',19)),el('div','conversation-tree',navigator,details));
    buttons.get(sid).scrollIntoView({block:'nearest',inline:'nearest'});
  }

  const entry=btn('','会话树',show,icon('GitBranch'),el('span','','会话树'));
  entry.id='conversation-tree';
  entry.setAttribute('aria-haspopup','dialog');
  entry.hidden=true;
  $('changes').before(entry);
  const origin=el('div','row');
  origin.id='branch-source';
  origin.hidden=true;
  $('top').after(origin);
  return {
    render() {
      const row=current(),branch=row?.branch;
      entry.hidden=!row;
      origin.hidden=!branch;
      if (!branch) {origin.replaceChildren();return;}
      const parent=source(branch.sid);
      const label=(parent?.title || branch.title)+' · '+branch.prompt;
      const preview=btn('ellipsis grow',label,show,icon('GitBranch',14),el('span','ellipsis',label));
      origin.replaceChildren(preview,jump(branch));
      if (!turns().length) origin.append(btn('icon','移除来源，独立对话',
        ()=>call('detachBranch',{sid:row.id}),icon('X',15)));
    },
    button(jid) {
      return btn('branch-at','从这轮新建分支',()=>fork(current().id,jid),icon('GitBranch',14),'分支');
    }
  };
}
