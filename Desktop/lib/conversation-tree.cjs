'use strict';
const {uid,now} = require('./store.cjs');

// The excerpt belongs to the new session. No native thread IDs, attachments,
// pending jobs, sibling replies or live references to the source are inherited.
function clip(text='',size) {
  if (text.length<=size) return text;
  const lead=Math.floor(size/3), mark=' … ';
  return (text.slice(0,lead)+mark+text.slice(lead+mark.length-size)).toWellFormed();
}

function snapshot(turns,end) {
  const recentFirst=[];
  let remaining=16000;
  for(let i=end;i>=0 && remaining>0;i--) {
    const t=turns[i];
    if (t.running) continue;
    const recent=i>end-4;
    const reply=t.phase==='done' ? t.answer : '（'+t.status+'，记录可能不完整）'+t.answer;
    // Keep complete recent exchanges whenever possible. Condense older
    // progress in its original order and preserve the end of long answers.
    const question=clip(t.prompt,recent?Math.min(6000,Math.floor(remaining/2)):100);
    const answer=clip(reply,recent?remaining-question.length:240);
    if (question.length+answer.length>remaining) break;
    recentFirst.push({role:'assistant',content:answer},{role:'user',content:question});
    remaining-=question.length+answer.length;
    if (remaining<16) break;
  }
  return recentFirst.reverse();
}

function makeBranch(source,jid,siblings) {
  const index=source.turns.findIndex(t=>t.id===jid);
  if (index<0) throw Error('在来源对话中找不到这轮记录。');
  const anchor=source.turns[index];
  if (anchor.running) throw Error('这轮仍在进行，请选取已结束的一轮。');
  const {id:sid,pid,title,provider,model,mode,auto}=source, round=index+1;
  const latest=source.turns.at(-1);
  const names=new Set(siblings.filter(s=>s.pid===pid).map(s=>s.title));
  const base='第 '+round+' 轮分支 · '+clip(anchor.prompt.replace(/\s+/g,' '),40);
  let name=base;
  for(let i=2;names.has(name);i++) name=base+' ('+i+')';
  return {id:uid(),pid,provider,model,mode,auto,title:name,groupID:'',unread:false,turns:[],updated:now(),
    ...(typeof latest.codexFast==='boolean'?{codexFast:latest.codexFast}:{}),
    branch:{sid,jid,round,title,prompt:clip(anchor.prompt,120),history:snapshot(source.turns,index)}};
}

function sourceLabel(branch) {
  if (!branch) return;
  const {sid,jid,round,title,prompt}=branch;
  return {sid,jid,round,title,prompt};
}

function sessionHistory(s,prior) {
  const inherited=s.branch?.history?.map(({role,content})=>({role,content})) || [];
  return inherited.concat(prior.flatMap(t=>[{role:'user',content:t.prompt},{role:'assistant',content:t.answer}]));
}

// Project boundaries and missing ancestors are respected when reconstructing
// the tree. The saved excerpt remains available without a live parent.
function conversationTree(sessions,current) {
  const rows=new Map(sessions.filter(s=>s.pid===current.pid).map(s=>[s.id,s]));
  const children=new Map(), seen=new Set();
  for(const s of rows.values()) {
    if (!s.branch) continue;
    const parent=s.branch.sid;
    if (!children.has(parent)) children.set(parent,[]);
    children.get(parent).push(s);
  }
  let root=current;
  while(root.branch && rows.has(root.branch.sid) && !seen.has(root.id)) {
    seen.add(root.id);
    root=rows.get(root.branch.sid);
  }
  seen.clear();
  const stack=[root],nodes=[];
  while(stack.length) {
    const row=stack.pop();
    if (seen.has(row.id)) continue;
    seen.add(row.id);
    const {id,title,provider,model,archived,turns}=row;
    const latest=turns.at(-1), last=turns.findLast(t=>!t.running);
    nodes.push({id,title,provider,model,archived:!!archived,count:turns.length,branch:sourceLabel(row.branch),
      status:latest?.status || '新对话',latest:last && {jid:last.id,round:turns.lastIndexOf(last)+1,prompt:clip(last.prompt,160),
        answer:clip(last.answer,620),status:last.status,files:last.files.map(f=>f.path),
        checks:(last.verifications || []).map(({state,workflowName,command})=>({state,name:workflowName || command}))}});
    const list=children.get(id);
    if(list) {
      list.sort((a,b)=>b.branch.round-a.branch.round || b.updated-a.updated);
      for (const child of list) stack.push(child);
    }
  }
  return {nodes,history:current.branch?.history || []};
}

module.exports={makeBranch,sourceLabel,sessionHistory,conversationTree};
