'use strict';
const path = require('node:path');
const { createHash } = require('node:crypto');
const { Store, uid, now, idPattern } = require('./store.cjs');
const { Copies } = require('./files.cjs');
const adapters = require('./api.cjs');
const { output } = require('./api-common.cjs');

const modes = ['ask','edit','agent'];
const safeMessages = (e, fallback) => e?.code && /^E[A-Z_]+$/.test(e.code) ? fallback : e?.message || fallback;
const enabled = (data, id) => !data.disabled.includes(id);
const origin = row => row && createHash('sha256').update(row.protocol + '\n' + row.baseURL).digest('hex');
const cleanTitle = s => String(s || '').replace(/\s+/g, ' ').trim().slice(0,64);
const redact = (s,key) => key ? String(s).split(key).join('••••') : String(s);
const publicFiles = files => files.map(({path,plus,minus,binary,kind}) => ({path,plus,minus,binary,kind}));
const publicSteps = (turn,offset=0) => (offset ? turn.steps.slice(offset) : turn.steps)
  .map((body,i)=>({id:turn.id+'-'+(offset+i),kind:'tool',body}));

const codexSpeed = t => t?.provider==='codex' && typeof t.codexFast==='boolean' ? {codexFast:t.codexFast} : {};

function publicTurn(t) {
  const {id,prompt,answer,provider,model,mode,phase,status,running,activity,error,usage,started,finished,
    canApply,canUndo,groupID} = t;
  return {id,prompt,answer,provider,model,mode,phase,status,running,activity,error,usage,started,finished,
    ...codexSpeed(t),botName:'',canCancel:running && phase !== 'merging',canApply,canUndo,groupID,
    files: publicFiles(t.files),steps:publicSteps(t)};
}

// Do not persist an in-flight operation as a completed task result.
const localFileOps = new WeakMap();
function phoneTurn(t) {
  const row=publicTurn(t);
  if (row.files.length) row.reviewTarget={provider:t.provider,model:t.model || '',mode:t.mode,
    effort:'',botID:'',...codexSpeed(t)};
  const op=localFileOps.get(t);
  if (op || t.phase==='merging') {
    const localOp=op || 'apply';
    Object.assign(row,{localOp,canApply:false,canUndo:false,status:localOp==='undo'?'正在撤回':'正在合并'});
  } else if (t.phase==='done' && t.files.length) {
    // Only commit() assigns written, including [] for an already matching
    // project or a completed undo. Never infer a write from the file list.
    const failed=t.mergeFailure, committed=Array.isArray(t.written);
    // A failed rollback can leave an unknown subset on disk. Keep the undo
    // journal for recovery without presenting it as a current file count.
    if (!failed?.uncertain) row.written=committed ? t.written.slice() : [];
    row.conflicts=failed?.path ? [failed.path] : [];
    row.mergeError=failed || t.canApply ? t.error || '' : '';
    if (failed) row.merge=failed.undo ? 'undoConflict' : failed.path ? 'conflict' : 'preview';
    else if (t.canApply) row.merge=committed && !t.written.length ? 'reverted' : 'preview';
    else if (committed) row.merge=t.written.length ? 'applied' : 'unchanged';
    if (row.merge==='reverted' && Array.isArray(t.revertedPaths)) row.revertedPaths=t.revertedPaths.slice();
    if (!failed?.uncertain && (row.merge==='preview' || row.merge==='conflict')) row.pendingPaths=row.files.map(f=>f.path);
    else if (row.merge==='applied' || row.merge==='unchanged') row.pendingPaths=[];
  }
  if (row.answer) row.steps.push({id:row.id+'-answer',kind:'text',body:row.answer});
  return row;
}

function summary(s) {
  const {id,pid,title,updated,provider,model,mode,auto,groupID,unread,pinned} = s;
  const active = s.turns.find(t=>t.running || localFileOps.has(t)), last = s.turns.at(-1);
  const op=active?.phase==='merging' ? 'apply' : localFileOps.get(active);
  const pending = s.turns.findLast(t=>(t.mergeFailure || (t.canApply && t.written?.length!==0)) &&
    t.phase!=='merging' && !localFileOps.has(t));
  return {id,pid,title,updated,provider,model,effort:'',mode,auto,botID:'',groupID,pinned,unread,
    ...codexSpeed(last),running:!!active, activeID:active?.id || '',
    status:op ? (op==='undo'?'正在撤回':'正在合并') : active?.status || last?.status || '新对话',
    ...(last ? {lastTurnID:last.id, lastPhase:last.phase} : {}),
    attentionReason:pending?.mergeFailure ? pending.status : pending ? '待合并' : last?.phase === 'failed' ? '任务失败' : '',
    attentionID:pending?.id || last?.id || ''};
}

class Workspace {
  constructor({root, safeStorage, official, api = adapters, changed = ()=>{}}) {
    this.store = new Store(root, safeStorage);
    this.data = this.store.data;
    this.files = new Copies(root);
    this.official = official;
    this.api = api;
    this.changed = changed;
    this.status = new Map();
    this.probes = new Map();
    this.jobs = new Map();
    this.queues = new Map();
    this.merges = new Map();
    this.captures = new Map();
    this.revision = Date.now();
    this.fullRevision = this.revision;
    this.streaming = null;
    this.phoneTags = new Map();
    this.providersTag = uid();
    let needsSave = !this.store.saved;
    for (const session of this.data.sessions) for (const turn of session.turns) {
      if (!turn.running) continue;
      Object.assign(turn,{running:false,status:'已中断',phase:'interrupted',
        activity:'',error:'上次退出时任务还在执行，保留已收到的内容。'});
      needsSave = true;
    }
    if (needsSave) this.store.save();
  }
  get clients() { return this.official.providers; }
  source(id) { return this.data.sources.find(p=>p.id===id); }
  // Keep references held by in-flight turns and restore absent optional fields
  // as well as values. Only a successful disk commit can publish this edit.
  saveFields(...edits) {
    const previous=[];
    for (const [record,fields] of edits) {
      for (const [name,value] of Object.entries(fields)) {
        previous.push([record,name,Object.hasOwn(record,name),record[name]]);
        record[name]=value;
      }
    }
    try { this.store.save(); }
    catch (error) {
      for (const [record,name,had,value] of previous.reverse()) {
        if (had) record[name]=value; else delete record[name];
      }
      throw error;
    }
    this.unsaved=false;
    this.emit(false);
  }
  setTheme(theme) {
    if (!['system','light','dark'].includes(theme)) throw Error('无法识别这个外观选项。');
    this.saveFields([this.data,{theme}]);
  }
  emit(save=true, stream=null) {
    if (save) {
      this.store.save();
      if (this.unsaved) {
        this.unsaved=false;
        stream=null;
      }
    }
    this.revision++;
    if (stream) {
      const known=this.phoneTags.get(stream.sid);
      if (known?.last===stream && known.prefix) known.tag='';
      else this.phoneTags.delete(stream.sid);
    } else this.phoneTags.clear();
    // Only body, tool text and activity change on these events. Any change to
    // the catalog, selection, order, status, files or phone invalidates deltas.
    if (!stream) {
      this.fullRevision = this.revision;
      this.streaming = null;
      this.delivered = null;
    } else {
      // Phones poll their own tags above. Background text and tools don't
      // change the desktop summary, so they need no renderer wake-up.
      if (stream.sid !== this.data.selected) return;
      if (this.streaming && this.streaming !== stream) {
        this.fullRevision = this.revision;
        this.delivered = null;
      }
      this.streaming = stream;
      this.streamRevision = this.revision;
    }
    this.changed();
  }

  appendReply(turn,delta,save=false) {
    // Track only output appended through this path. Comparing the current
    // immutable string to our last write avoids flattening a long rope or
    // scanning its entire prefix on every refresh. Rewrites get a full turn.
    const base=this.delivered;
    const tracking=base?.turn===turn && base.latest===turn.answer;
    turn.answer+=delta;
    if (tracking) {
      base.pending+=delta;
      base.latest=turn.answer;
    } else if (base?.turn===turn) this.delivered=null;
    this.emit(save,turn);
  }
  desktopState(cursor) {
    const {selected} = this.data;
    if (cursor && cursor.selected === selected && Number.isSafeInteger(cursor.revision) &&
        cursor.revision >= this.fullRevision && cursor.revision <= this.revision) {
      const reply={partial:true,revision:this.revision,selected,turn:null};
      const t=this.streaming,base=this.delivered;
      if (!t || cursor.revision>=this.streamRevision) {
        // A manual poll can advance over background-only revisions. Carry
        // forward a proven prefix without resending the selected turn.
        if (cursor.append===true && base?.revision===cursor.revision) base.revision=this.revision;
        return reply;
      }
      let steps;
      // Only use the prefix this reader actually received. A missed reply,
      // changed prefix or older client gets a complete public turn instead.
      if (cursor.append===true && base?.turn===t && base.revision===cursor.revision &&
          base.latest===t.answer && base.steps.length<=t.steps.length &&
          base.steps.every((step,i)=>step===t.steps[i])) {
        reply.turn={id:t.id,append:{offset:base.offset,stepOffset:base.steps.length,
          text:base.pending,steps:publicSteps(t,base.steps.length),activity:t.activity}};
        if (base.steps.length===t.steps.length) steps=base.steps;
      } else reply.turn=publicTurn(t);
      if (cursor.append===true) {
        this.delivered={revision:this.revision,turn:t,offset:t.answer.length,latest:t.answer,
          pending:'',steps:steps || t.steps.slice()};
      }
      return reply;
    }
    return this.state(true,cursor?.knownProviders);
  }

  catalog(includeModels=true) {
    const rows = this.clients.map(({id,title}) => {
      const result = this.status.get(id);
      return {id,title,host:'本机',kind:'cli',enabled:enabled(this.data,id), checking:this.probes.has(id),
        available:!!result?.available,message:result?.message || '',authState:result?.authState || 'unknown',
        version:result?.version || '',plan:result?.plan || '',defaultModel:result?.defaultModel || '',
        ...(id==='codex' && {supportsCodexFast:true}),
        modes, models:includeModels ? (result?.models || []).map(m=>({id:m.id,title:m.title||m.id,efforts:[],
          ...(id==='codex' && typeof m.supportsFast==='boolean' && {supportsFast:m.supportsFast})})) : []};
    });
    for (const p of this.data.sources) rows.push({
      id:p.id,title:p.title,kind:'api',host:'自定义 API',enabled:enabled(this.data,p.id),checking:false,
      available:true,message:'已配置，发送时连接',authState:'configured',version:'',defaultModel:p.models[0],
      modes:p.tools ? modes : ['ask'],
      models:includeModels ? p.models.map(id=>({id,title:adapters.modelTitle(p.modelTitles,id),efforts:[]})) : []
    });
    return rows;
  }
  async probe(id) {
    if (!this.clients.some(row=>row.id===id) || !enabled(this.data,id)) return;
    this.probes.get(id)?.abort();
    const request = new AbortController();
    this.probes.set(id,request);
    this.providersTag=uid();
    this.emit(false);
    let info;
    try { info = await this.official.probe(id,{signal:request.signal}); }
    catch { info = {available:false,authState:'unknown',message:'无法检查客户端，请确认命令可用。'}; }
    if (this.probes.get(id) === request) {
      this.status.set(id,info);
      this.probes.delete(id);
      this.providersTag=uid();
      this.emit(false);
    }
  }
  refresh() { return Promise.all(this.clients.map(({id})=>this.probe(id))); }
  toggle(id, on) {
    if (!this.clients.some(p=>p.id===id) && !this.source(id)) throw Error('服务已经移除。');
    const previous=this.data.disabled;
    this.data.disabled = this.data.disabled.filter(x=>x!==id);
    if (!on) this.data.disabled.push(id);
    try { this.store.save(); }
    catch (error) { this.data.disabled=previous; throw error; }
    if (!on) {
      this.probes.get(id)?.abort();
      this.probes.delete(id);
      this.status.delete(id);
    }
    this.unsaved=false;
    this.providersTag=uid();
    this.emit(false);
    if (on) this.probe(id);
  }
  prepare(draft, originalID, list=false) {
    const old = this.source(originalID);
    const profile = this.api.validate({...draft, models:list ? [] : draft.models,
      apiKey:String(draft.apiKey || '').trim()}, {requireModels:!list});
    if (originalID && (!old || old.id!==profile.id)) throw Error('服务已更改，请重新打开编辑。');
    const reuse = old && origin(old)===origin(profile) && !draft.clearKey && !profile.apiKey;
    return {old,profile,reuse};
  }
  async directory(draft, originalID, signal) {
    const {profile,old,reuse} = this.prepare({...draft,id:draft.id||'preview',title:draft.title||'目录'},originalID,true);
    if (reuse) {
      profile.apiKey = await this.store.secret(old.credential);
      if (this.source(originalID)!==old) throw Error('服务已更改，请重试。');
    }
    return this.api.directory(profile,{signal});
  }
  async put(draft, originalID) {
    const {profile,old,reuse} = this.prepare(draft,originalID);
    if (!old && (this.source(profile.id) || this.clients.some(p=>p.id===profile.id)))
      throw Error('提供商 ID 已使用，请换一个。');
    const {apiKey,...metadata} = profile;
    const credential = reuse ? old.credential : await this.store.putSecret(apiKey);
    const before = this.data.sources;
    try {
      if (this.source(profile.id)!==old) throw Error('服务已更改，请重新打开编辑。');
      const item = {...metadata,credential};
      this.data.sources = old ? before.map(row=>row===old ? item : row) : [...before,item];
      this.store.save();
    } catch(e) {
      this.data.sources=before;
      if (!reuse) this.store.retire(credential);
      throw e;
    }
    if (!reuse) this.store.retire(old?.credential);
    this.providersTag=uid();
    this.emit(false);
    return profile.id;
  }
  remove(id) {
    const old = this.source(id);
    if (!old) throw Error('服务不存在。');
    const {sources,disabled} = this.data;
    this.data.sources = sources.filter(row=>row!==old);
    this.data.disabled = disabled.filter(x=>x!==id);
    this.providersTag=uid();
    try { this.emit(); }
    catch (e) { Object.assign(this.data,{sources,disabled}); throw e; }
    this.store.retire(old.credential);
  }
  async addProject(folder) {
    const real = await this.files.project(folder);
    let project = this.data.projects.find(p=>p.folder===real);
    if (!project) {
      project = {id:uid(),folder:real,name:path.basename(real) || real};
      this.saveFields([this.data,{projects:[project,...this.data.projects]}]);
    }
    return project.id;
  }
  getSession(sid) {
    const session = this.data.sessions.find(s=>s.id===sid);
    if (!session) throw Error('找不到对话。');
    return session;
  }
  conversation(sid, mark=false) {
    const session = this.getSession(sid);
    if (mark && session.unread) this.saveFields([session,{unread:false}]);
    return {session:summary(session),turns:session.turns.map(publicTurn)};
  }
  state(desktop=false, knownProviders=null) {
    const sessions = this.data.sessions.filter(s=>!s.archived).map(summary)
      .sort((a,b)=>Number(!!b.pinned)-Number(!!a.pinned)||b.updated-a.updated);
    // The desktop includes disabled providers and editable source metadata.
    // A phone snapshot must never be accepted in place of that directory.
    const providersTag = desktop ? 'desktop:' + this.providersTag : this.providersTag;
    const reuse = !!knownProviders && knownProviders===providersTag;
    const providers = reuse ? [] : this.catalog();
    const selected = this.data.selected;
    const result = {
      revision:this.revision, sessions, selected, projects:this.data.projects.map(({id,name})=>({id,name})),
      providers:desktop ? providers : providers.filter(p=>p.enabled), bots:[], teamPresets:[],
      orchestration:false,liny2:false,questions:[]
    };
    if (!desktop) result.receiptLookup = true;
    result.providersTag=providersTag;
    if (reuse) result.providersUnchanged=true;
    if (desktop) Object.assign(result,{
      sources:reuse ? [] : this.data.sources.map(({credential,...row})=>({...row,hasKey:!!credential})),
      defaults:this.data.defaults, theme:this.data.theme, protected:this.store.protected, unsaved:!!this.unsaved,
      projects:this.data.projects, archived:this.data.sessions.filter(s=>s.archived).map(summary),
      current:selected ? this.conversation(selected) : null
    });
    return result;
  }
  select(id) {
    const edits=[[this.data,{selected:id}]];
    if (id) {
      const session = this.getSession(id);
      if (session.archived) throw Error('请先恢复已归档的对话。');
      edits.push([session,{unread:false}]);
    }
    this.saveFields(...edits);
  }
  updateSession(id,change) {
    const s = this.getSession(id), fields={}, edits=[[s,fields]];
    if (change.title !== undefined) fields.title = cleanTitle(change.title) || s.title;
    if (change.pinned !== undefined) fields.pinned = !!change.pinned;
    if (change.archived !== undefined) {
      fields.archived = !!change.archived;
      if (fields.archived && this.data.selected===id) edits.push([this.data,{selected:''}]);
    }
    this.saveFields(...edits);
  }
  findTurn(id) {
    for (const s of this.data.sessions) {
      const turn = s.turns.find(t=>t.id===id);
      if (turn) return {s,turn};
    }
    throw Error('任务不存在。');
  }

  submit(body,device='') {
    if (device && (typeof body.requestID!=='string' || !idPattern.test(body.requestID)))
      throw Error('需要有效的请求编号。');
    const receipt = device ? device+':'+body.requestID : '';
    if (receipt && Object.hasOwn(this.data.receipts,receipt)) return this.data.receipts[receipt];
    // This mobile route only delivers text. Never acknowledge a partial turn.
    if (device && [body.images, body.attachments].some(items => items != null && (!Array.isArray(items) || items.length)))
      throw Error('当前桌面版暂不支持接收手机图片或附件。');
    const prior = body.sid ? this.getSession(body.sid) : null;
    if (device && prior && body.pid && body.pid !== prior.pid) throw Error('当前对话不在这个项目中，请重新选择。');
    const pid = prior?.pid || body.pid || 'scratch';
    const prompt = typeof body.prompt==='string' ? body.prompt.trim() : '';
    if (prior?.archived || !prompt || !Array.isArray(body.targets) || !body.targets.length ||
        (prior && body.targets.length!==1)) throw Error('请确认消息、会话和模型选择。');
    if (pid!=='scratch' && !this.data.projects.some(p=>p.id===pid)) throw Error('请在电脑上重新打开项目。');
    // Sending needs the mode, default and exact selected ID. Skip building
    // display names and option objects for every model on every provider.
    const catalog = this.catalog(false);
    const groupID = prior?.groupID || (body.targets.length>1 ? uid() : '');
    const batch = body.targets.map(target=>{
      const p = catalog.find(p=>p.enabled && p.id===target.provider);
      if (!p) throw Error('原智能体已移除或已停用，请重新选择。');
      const model = String(target.model || p.defaultModel || '');
      const source=this.source(p.id);
      if (p.kind==='api' && !source?.models.includes(model)) throw Error('模型目录已改变，请重新选择模型。');
      const mode = p.modes.includes(target.mode) ? target.mode : p.modes[0];
      const options = {provider:p.id,model,mode,auto:!!body.auto};
      const s = prior || {id:uid(),pid,groupID,title:cleanTitle(prompt),turns:[],unread:false};
      const t = {sid:s.id,id:uid(),prompt,answer:'',...options,groupID,status:'等待发送',phase:'queued',activity:'',
        running:true,error:'',steps:[],files:[],canApply:false,canUndo:false,started:now(),origin:origin(source)};
      // Keep speed with the queued turn. Session summaries restore it from
      // the last turn, while new conversations always start at Standard.
      if (p.id==='codex') {
        if (target.codexFast!==undefined && typeof target.codexFast!=='boolean') throw Error('快速模式选项无效。');
        t.codexFast=target.codexFast===true &&
          this.status.get(p.id)?.models?.find(m=>m.id===model)?.supportsFast!==false;
      }
      return {s,t,options};
    });
    const {selected,defaults} = this.data;
    const previous = prior && {...prior,turns:[...prior.turns]};
    for (const {s,t,options} of batch) {
      if (!prior) this.data.sessions.unshift(s);
      Object.assign(s,options,{updated:now()});
      s.turns.push(t);
    }
    const response = {sids:batch.map(r=>r.s.id),jids:batch.map(r=>r.t.id)};
    if (receipt) this.data.receipts[receipt] = response;
    if (!device) {
      this.data.selected = batch[0].s.id;
      this.data.defaults = batch[0].options;
    }
    try { this.emit(); }
    catch (e) {
      // A failed write cannot count as a receipt. Leave running job references intact.
      if (prior) Object.assign(prior,previous);
      else this.data.sessions.splice(0,batch.length);
      if (receipt) delete this.data.receipts[receipt];
      Object.assign(this.data,{selected,defaults});
      throw e;
    }
    for (const {s,t} of batch) {
      const controller = new AbortController();
      this.jobs.set(t.id,controller);
      // The preceding turn may have failed to save its final checkpoint. It
      // must finish first, but cannot strand another already accepted request.
      const task = (this.queues.get(s.id) || Promise.resolve()).catch(()=>{}).then(()=>this.run(s,t,controller));
      this.queues.set(s.id,task);
      task.finally(()=>{if (this.queues.get(s.id)===task) this.queues.delete(s.id);}).catch(()=>{});
    }
    return response;
  }

  async run(s,t,controller) {
    const signal=controller.signal;
    const folder = this.data.projects.find(p=>p.id===s.pid)?.folder;
    let key='';
    const check = () => {
      signal.throwIfAborted();
      const row = this.source(t.provider);
      if (!enabled(this.data,t.provider) || (!row && !this.clients.some(p=>p.id===t.provider)))
        throw Error('模型服务已停用或移除。');
      if (t.origin !== origin(row)) throw Error('模型服务地址已改变，请确认后重新发送。');
      return row;
    };
    // A late adapter callback must not alter the final answer or revive
    // activity on a cancelled turn while another turn is streaming.
    let receiving=true;
    const step = s => {
      if (!receiving || signal.aborted) return;
      t.activity=redact(s,key);t.steps.push(t.activity);this.emit(false,t);
    };
    let lastSave = now();
    try {
      check();
      Object.assign(t,{phase:'preparing',status:'正在准备项目'});
      this.emit();
      const cwd = await this.captureProject(t,folder,signal);
      const source = check();
      const prior = s.turns.slice(0,s.turns.indexOf(t)).filter(v=>v.phase==='done');
      const previous = prior.at(-1);
      const native = !source && previous?.provider===t.provider && previous.native || '';
      const history = prior.flatMap(v=>[{role:'user',content:v.prompt},{role:'assistant',content:v.answer}]);
      const opts = {provider:t.provider,model:t.model,prompt:t.prompt,history,native,...codexSpeed(t),
        cwd:source && !folder ? '' : cwd,mode:t.mode,signal,onStep:step,
        onText:delta=>{
          if (!receiving || signal.aborted) return;
          const time=now(),save=time-lastSave>2;
          if (save) lastSave=time;
          this.appendReply(t,delta,save);
        }};
      Object.assign(t,{phase:'run',status:'执行中'});
      this.emit();
      let result;
      if (source) {
        key=await this.store.secret(source.credential);
        if (check()!==source) throw Error('模型服务已更改，请重新发送。');
        const {credential,modelTitles,...profile}=source;
        // The native adapter filters split credentials before delivering chunks.
        // Injected adapters use the same incremental filter, never a rescan of
        // the entire answer on every token.
        const filter = this.api!==adapters && key ? output(key,opts.onText,signal) : null;
        if (filter) opts.onText=filter.write;
        try { result=await this.api.run({...opts,profile:{...profile,apiKey:key}}); }
        finally { if (filter && !signal.aborted) filter.finish(); }
      } else result=await this.official.run(opts);
      receiving=false;
      signal.throwIfAborted();
      t.answer=redact(result.text || t.answer,key);
      t.native=result.native || '';
      t.usage=result.usage;
      if (folder && t.mode!=='ask') {
        t.files=await this.files.collect(t,signal);
        t.canApply=!!t.files.length;
      }
      signal.throwIfAborted();
      t.status=t.canApply ? '待合并' : '已完成';
      if (t.canApply && t.auto) {
        t.phase='merging';
        this.emit();
        try { await this.integrate(s,t,false); }
        catch (e) { t.error=safeMessages(e,'暂时无法自动合并。'); }
      }
      t.phase='done';
    } catch(e) {
      receiving=false;
      const stopped=signal.aborted || e?.name==='AbortError';
      Object.assign(t,{phase:stopped?'cancelled':'failed', status:stopped?'已停止':'未完成',
        error:stopped?'':redact(safeMessages(e,'请检查服务或项目连接。'),key)});
    } finally {
      this.jobs.delete(t.id);
      t.running=false;t.activity='';t.finished=now();s.updated=t.finished;
      s.unread = this.data.selected!==s.id;
      try { this.emit(); }
      catch (error) {
        this.unsaved=true;
        this.emit(false);
        throw error;
      }
      finally { await this.files.discard(t,!!t.files.length).catch(()=>{}); }
    }
  }

  // Readers may run together. A merge waits for readers already enqueued,
  // and later readers wait for that merge (including rollback) to settle.
  async captureProject(turn,folder,signal) {
    if (!folder) return this.files.start(turn,folder,signal);
    const pid=this.getSession(turn.sid).pid;
    const readers=this.captures.get(pid) || new Set();
    this.captures.set(pid,readers);
    const read=(this.merges.get(pid)||Promise.resolve()).catch(()=>{}).then(()=>{
      signal.throwIfAborted();
      return this.files.start(turn,folder,signal);
    });
    readers.add(read);
    try { return await read; }
    finally {
      readers.delete(read);
      if (!readers.size) this.captures.delete(pid);
    }
  }

  async integrate(s,t,undo) {
    const project = this.data.projects.find(p=>p.id===s.pid);
    if (!project) throw Error('找不到项目。');
    const prior=[this.merges.get(s.pid),...(this.captures.get(s.pid)||[])];
    const run = Promise.allSettled(prior).then(async()=>{
      if (!(undo ? t.canUndo : t.canApply)) throw Error('此操作已完成。');
      await this.files.merge(t,project.folder,undo,written=>{
        const {written:prior,canApply,canUndo,status,error,mergeFailure,revertedPaths}=t;
        t.written=undo ? [] : written;
        // A user may already have restored one path. Only label actual writes.
        if (undo) t.revertedPaths=written;
        else delete t.revertedPaths;
        t.canApply=undo;
        t.canUndo=!undo && written.length>0;
        t.status=undo?'已撤回':written.length?'已合并':'项目已一致';
        t.error='';
        delete t.mergeFailure;
        try { this.store.save(); this.unsaved=false; }
        catch (failure) {
          Object.assign(t,{written:prior,canApply,canUndo,status,error,mergeFailure,revertedPaths});
          throw failure;
        }
      }).catch(failure=>{
        // File rollback has settled. Preserve the last committed
        // undo set and publish the failed attempt even if its reply is lost.
        const path=failure.conflictPath;
        t.status=(undo?'撤回':'合并') + (path?'遇到冲突':'未完成');
        t.error=safeMessages(failure,'请检查项目和电脑上的记录。');
        const uncertain=failure instanceof AggregateError || t.mergeFailure?.uncertain;
        t.mergeFailure={undo,path,...(uncertain && {uncertain:true})};
        try { this.store.save(); this.unsaved=false; } catch { this.unsaved=true; }
        throw failure;
      });
    });
    this.merges.set(s.pid,run);
    try { await run; } finally { if (this.merges.get(s.pid)===run) this.merges.delete(s.pid); }
  }
  async action(id,action) {
    const {s,turn} = this.findTurn(id);
    if (action==='cancel') {
      const job=this.jobs.get(id);
      if (!turn.running || turn.phase==='merging' || !job) throw Error('任务状态已更新，请刷新后核对。');
      job.abort();
    } else if (['apply','undo'].includes(action) && !turn.running) {
      if (localFileOps.has(turn) || !(action==='undo' ? turn.canUndo : turn.canApply))
        throw Error('任务状态已更新，请刷新后核对。');
      localFileOps.set(turn,action);
      this.phoneTags.delete(s.id);
      try { await this.integrate(s,turn,action==='undo'); }
      finally { localFileOps.delete(turn); this.emit(false); }
    } else throw Error('这项操作当前不可用。');
    return {ok:true};
  }
  async mobile(method, route, body, channel) {
    const url = new URL(route,'https://local.invalid');
    const op = method+' '+url.pathname;
    const id = url.searchParams.get('id');
    if (op==='GET /state') return this.state(false,url.searchParams.get('knownProviders'));
    if (op==='GET /session' && !this.getSession(id).archived) {
      const session=this.getSession(id);
      if (session.unread) this.saveFields([session,{unread:false}]);
      const last=session.turns.at(-1),count=session.turns.length,details=url.searchParams.get('details')==='1';
      let cached=this.phoneTags.get(id);
      if (!cached || cached.last!==last || cached.count!==count || cached.details!==details) {
        cached={tag:uid(),prefix:count>1?uid():'',last,count,details};
        this.phoneTags.set(id,cached);
      }
      const known=url.searchParams.get('knownTurns'), turnsTag=cached.tag ||= uid();
      const reply={session:summary(session),turnsTag};
      if (known===turnsTag) return {...reply,turnsUnchanged:true};
      if (cached.prefix) {
        reply.prefixTag=cached.prefix;
        if (known && idPattern.test(known) && url.searchParams.get('knownPrefix')===cached.prefix) {
          return {...reply,turnCount:count,lastTurn:phoneTurn(last)};
        }
      }
      return {...reply,turnCount:count,turns:session.turns.map(phoneTurn)};
    }
    if (op==='GET /receipt') {
      if (!channel || !idPattern.test(id || '')) throw Error('请检查原发送编号。');
      const key = channel + ':' + id;
      const receipt = Object.hasOwn(this.data.receipts, key) && this.data.receipts[key];
      return receipt
        ? {found:true, requestID:id, sids:receipt.sids, jids:receipt.jids, hasImages:false}
        : {found:false, requestID:id};
    }
    if (op==='POST /send') return this.submit(body,channel);
    if (op==='GET /diff' || op==='POST /action') {
      const {s,turn} = this.findTurn(op==='GET /diff' ? id : body.id);
      if (s.archived) throw Error('该对话已归档。');
      if (op==='GET /diff') {
        // File paths are URI components, not form fields. Older iPhones send
        // a literal + and %20 for spaces. Keep A+B distinct from A B.
        const file = new URLSearchParams(url.search.replaceAll('+','%2B')).get('path');
        const {pid, id:sid} = s, jid = turn.id;
        const text = await this.files.diff(turn,file);
        const revision = createHash('sha256').update(text,'utf8').digest('hex');
        if (url.searchParams.get('meta')==='1') return {pid,sid,jid,path:file,revision};
        return {text,pid,sid,jid,path:file,revision};
      }
      return this.action(body.id,body.action);
    }
    throw Error('当前桌面版暂不支持此操作。');
  }
  async close() {
    for (const handle of [...this.probes.values(),...this.jobs.values()]) handle.abort();
    await Promise.allSettled([...this.queues.values(), ...this.merges.values()]);
    this.store.save();
  }
}
module.exports = { Workspace, publicTurn, summary };
