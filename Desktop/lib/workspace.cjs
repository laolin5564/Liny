'use strict';
const path = require('node:path');
const { createHash } = require('node:crypto');
const { Store, uid, now, idPattern } = require('./store.cjs');
const { Copies } = require('./files.cjs');
const adapters = require('./api.cjs');

const modes = ['ask','edit','agent'];
const safeMessages = (e, fallback) => e?.code && /^E[A-Z_]+$/.test(e.code) ? fallback : e?.message || fallback;
const enabled = (data, id) => !data.disabled.includes(id);
const origin = row => row && createHash('sha256').update(row.protocol + '\n' + row.baseURL).digest('hex');
const cleanTitle = s => String(s || '').replace(/\s+/g, ' ').trim().slice(0,64);
const redact = (s,key) => key ? String(s).split(key).join('••••') : String(s);
const publicFiles = files => files.map(({path,plus,minus,binary,kind}) => ({path,plus,minus,binary,kind}));

function publicTurn(t) {
  const {id,prompt,answer,provider,model,mode,phase,status,running,activity,error,steps,usage,started,finished,
    canApply,canUndo,groupID} = t;
  return {id,prompt,answer,provider,model,mode,phase,status,running,activity,error,usage,started,finished,
    botName:'',canCancel:running && phase !== 'merging',canApply,canUndo,groupID,
    files: publicFiles(t.files),steps:steps.map((body,i)=>({id:id+'-'+i,kind:'tool',body}))};
}

function summary(s) {
  const {id,pid,title,updated,provider,model,mode,auto,groupID,unread,pinned} = s;
  const active = s.turns.find(t=>t.running), last = s.turns.at(-1);
  const pending = s.turns.findLast(t=>t.canApply);
  return {id,pid,title,updated,provider,model,effort:'',mode,auto,botID:'',groupID,pinned,unread,
    running:!!active, status:active?.status || last?.status || '新对话', activeID:active?.id || '',
    attentionReason:pending ? '待合并' : last?.phase === 'failed' ? '任务失败' : '',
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
    this.revision = Date.now();
    for (const session of this.data.sessions) for (const turn of session.turns) {
      if (turn.running) Object.assign(turn,{running:false,status:'已中断',phase:'interrupted',
        activity:'',error:'上次退出时任务还在执行，保留已收到的内容。'});
    }
    this.store.save();
  }
  get clients() { return this.official.providers; }
  source(id) { return this.data.sources.find(p=>p.id===id); }
  emit(save=true) {
    if (save) this.store.save();
    this.revision++;
    this.changed();
  }

  catalog() {
    const rows = this.clients.map(({id,title}) => {
      const result = this.status.get(id);
      return {id,title,host:'本机',kind:'cli',enabled:enabled(this.data,id), checking:this.probes.has(id),
        available:!!result?.available,message:result?.message || '',authState:result?.authState || 'unknown',
        version:result?.version || '',plan:result?.plan || '',defaultModel:result?.defaultModel || '',
        modes, models:(result?.models || []).map(m=>({id:m.id,title:m.title||m.id,efforts:[]}))};
    });
    for (const p of this.data.sources) rows.push({
      id:p.id,title:p.title,kind:'api',host:'自定义 API',enabled:enabled(this.data,p.id),checking:false,
      available:true,message:'已配置，发送时连接',authState:'configured',version:'',defaultModel:p.models[0],
      modes:p.tools ? modes : ['ask'], models:p.models.map(id=>({id,title:id,efforts:[]}))
    });
    return rows;
  }
  async probe(id) {
    if (!this.clients.some(row=>row.id===id) || !enabled(this.data,id)) return;
    this.probes.get(id)?.abort();
    const request = new AbortController();
    this.probes.set(id,request);
    this.emit(false);
    let info;
    try { info = await this.official.probe(id,{signal:request.signal}); }
    catch { info = {available:false,authState:'unknown',message:'无法检查客户端，请确认命令可用。'}; }
    if (this.probes.get(id) === request) {
      this.status.set(id,info);
      this.probes.delete(id);
      this.emit(false);
    }
  }
  refresh() { return Promise.all(this.clients.map(({id})=>this.probe(id))); }
  toggle(id, on) {
    if (!this.catalog().some(p=>p.id===id)) throw Error('服务已经移除。');
    this.data.disabled = this.data.disabled.filter(x=>x!==id);
    if (!on) {
      this.data.disabled.push(id);
      this.probes.get(id)?.abort();
      this.probes.delete(id);
      this.status.delete(id);
    }
    this.emit();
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
    if (!old && this.catalog().some(p=>p.id===profile.id)) throw Error('提供商 ID 已使用，请换一个。');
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
    this.emit(false);
    return profile.id;
  }
  remove(id) {
    const old = this.source(id);
    if (!old) throw Error('服务不存在。');
    const {sources,disabled} = this.data;
    this.data.sources = sources.filter(row=>row!==old);
    this.data.disabled = disabled.filter(x=>x!==id);
    try { this.emit(); }
    catch (e) { Object.assign(this.data,{sources,disabled}); throw e; }
    this.store.retire(old.credential);
  }
  async addProject(folder) {
    const real = await this.files.project(folder);
    let project = this.data.projects.find(p=>p.folder===real);
    if (!project) {
      project = {id:uid(),folder:real,name:path.basename(real) || real};
      this.data.projects.unshift(project);
      this.emit();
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
    if (mark && session.unread) { session.unread=false; this.emit(); }
    return {session:summary(session),turns:session.turns.map(publicTurn)};
  }
  state(desktop=false) {
    const sessions = this.data.sessions.filter(s=>!s.archived).map(summary)
      .sort((a,b)=>Number(!!b.pinned)-Number(!!a.pinned)||b.updated-a.updated);
    const providers = this.catalog();
    const selected = this.data.selected;
    const result = {
      revision:this.revision, sessions, selected, projects:this.data.projects.map(({id,name})=>({id,name})),
      providers:desktop ? providers : providers.filter(p=>p.enabled), bots:[], teamPresets:[],
      orchestration:false,liny2:false,questions:[]
    };
    if (desktop) Object.assign(result,{
      sources:this.data.sources.map(({credential,...row})=>({...row,hasKey:!!credential})),
      defaults:this.data.defaults, theme:this.data.theme, protected:this.store.protected,
      projects:this.data.projects, archived:this.data.sessions.filter(s=>s.archived).map(summary),
      current:selected ? this.conversation(selected) : null
    });
    return result;
  }
  select(id) {
    if (id) {
      const session = this.getSession(id);
      if (session.archived) throw Error('请先恢复已归档的对话。');
      session.unread=false;
    }
    this.data.selected=id;
    this.emit();
  }
  updateSession(id,change) {
    const s = this.getSession(id);
    if (change.title !== undefined) s.title = cleanTitle(change.title) || s.title;
    if (change.pinned !== undefined) s.pinned = !!change.pinned;
    if (change.archived !== undefined) {
      s.archived = !!change.archived;
      if (s.archived && this.data.selected===id) this.data.selected='';
    }
    this.emit();
  }
  findTurn(id) {
    for (const s of this.data.sessions) {
      const turn = s.turns.find(t=>t.id===id);
      if (turn) return {s,turn};
    }
    throw Error('任务不存在。');
  }

  submit(body,device='') {
    const receipt = device ? device+':'+body.requestID : '';
    if (device && !idPattern.test(body.requestID)) throw Error('需要有效的请求编号。');
    if (receipt && Object.hasOwn(this.data.receipts,receipt)) return this.data.receipts[receipt];
    const prior = body.sid ? this.getSession(body.sid) : null;
    const pid = prior?.pid || body.pid || 'scratch';
    const prompt = typeof body.prompt==='string' ? body.prompt.trim() : '';
    if (prior?.archived || !prompt || !Array.isArray(body.targets) || !body.targets.length ||
        (prior && body.targets.length!==1)) throw Error('请确认消息、会话和模型选择。');
    if (pid!=='scratch' && !this.data.projects.some(p=>p.id===pid)) throw Error('请在电脑上重新打开项目。');
    const catalog = this.catalog();
    const groupID = prior?.groupID || (body.targets.length>1 ? uid() : '');
    const batch = body.targets.map(target=>{
      const p = catalog.find(p=>p.enabled && p.id===target.provider);
      if (!p) throw Error('原智能体已移除或已停用，请重新选择。');
      const model = String(target.model || p.defaultModel || '');
      if (p.kind==='api' && !p.models.some(m=>m.id===model)) throw Error('模型目录已改变，请重新选择模型。');
      const mode = p.modes.includes(target.mode) ? target.mode : p.modes[0];
      const options = {provider:p.id,model,mode,auto:!!body.auto};
      const s = prior || {id:uid(),pid,groupID,title:cleanTitle(prompt),turns:[],unread:false};
      const t = {sid:s.id,id:uid(),prompt,answer:'',...options,groupID,status:'等待发送',phase:'queued',activity:'',
        running:true,error:'',steps:[],files:[],canApply:false,canUndo:false,started:now(),origin:origin(this.source(p.id))};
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
      const task = (this.queues.get(s.id) || Promise.resolve()).then(()=>this.run(s,t,controller));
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
    const step = s => { t.activity=redact(s,key);t.steps.push(t.activity);this.emit(false); };
    let lastSave = now();
    try {
      check();
      Object.assign(t,{phase:'preparing',status:'正在准备项目'});
      this.emit();
      const cwd = await this.files.start(t,folder,signal);
      const source = check();
      const prior = s.turns.slice(0,s.turns.indexOf(t)).filter(v=>v.phase==='done');
      const previous = prior.at(-1);
      const native = !source && previous?.provider===t.provider && previous.native || '';
      const history = prior.flatMap(v=>[{role:'user',content:v.prompt},{role:'assistant',content:v.answer}]);
      const opts = {provider:t.provider,model:t.model,prompt:t.prompt,history,native,
        cwd:source && !folder ? '' : cwd,mode:t.mode,signal,onStep:step,
        onText:delta=>{
          t.answer += delta;
          if (key) t.answer=redact(t.answer,key);
          if (now()-lastSave>2) {lastSave=now();this.emit();} else this.emit(false);
        }};
      Object.assign(t,{phase:'run',status:'执行中'});
      this.emit();
      let result;
      if (source) {
        key=await this.store.secret(source.credential);
        if (check()!==source) throw Error('模型服务已更改，请重新发送。');
        const {credential,...profile}=source;
        result=await this.api.run({...opts,profile:{...profile,apiKey:key}});
      } else result=await this.official.run(opts);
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
      const stopped=signal.aborted || e?.name==='AbortError';
      Object.assign(t,{phase:stopped?'cancelled':'failed', status:stopped?'已停止':'未完成',
        error:stopped?'':redact(safeMessages(e,'请检查服务或项目连接。'),key)});
    } finally {
      this.jobs.delete(t.id);
      t.running=false;t.activity='';t.finished=now();s.updated=t.finished;
      s.unread = this.data.selected!==s.id;
      try { this.emit(); }
      finally { await this.files.discard(t,!!t.files.length).catch(()=>{}); }
    }
  }

  async integrate(s,t,undo) {
    const project = this.data.projects.find(p=>p.id===s.pid);
    if (!project) throw Error('找不到项目。');
    const run = (this.merges.get(s.pid)||Promise.resolve()).catch(()=>{}).then(async()=>{
      if (!(undo ? t.canUndo : t.canApply)) throw Error('此操作已完成。');
      const written = await this.files.merge(t,project.folder,undo);
      t.written = undo ? [] : written;
      t.canApply=undo;
      t.canUndo=!undo && written.length>0;
      t.status=undo?'已撤回':written.length?'已合并':'项目已一致';
      t.error='';
      this.emit();
    });
    this.merges.set(s.pid,run);
    try { await run; } finally { if (this.merges.get(s.pid)===run) this.merges.delete(s.pid); }
  }
  async action(id,action) {
    const {s,turn} = this.findTurn(id);
    if (action==='cancel') {
      if (turn.phase!=='merging') this.jobs.get(id)?.abort();
    } else if (['apply','undo'].includes(action) && !turn.running) {
      await this.integrate(s,turn,action==='undo');
    } else throw Error('这项操作当前不可用。');
    return {ok:true};
  }
  async mobile(method, route, body, channel) {
    const url = new URL(route,'https://local.invalid');
    const op = method+' '+url.pathname;
    const id = url.searchParams.get('id');
    if (op==='GET /state') return this.state();
    if (op==='GET /session' && !this.getSession(id).archived) {
      const detail=this.conversation(id,true);
      for (const t of detail.turns) {
        if (t.answer) t.steps.push({id:t.id+'-answer',kind:'text',body:t.answer});
      }
      return detail;
    }
    if (op==='POST /send') return this.submit(body,channel);
    if (op==='GET /diff' || op==='POST /action') {
      const {s,turn} = this.findTurn(op==='GET /diff' ? id : body.id);
      if (s.archived) throw Error('该对话已归档。');
      if (op==='GET /diff') return {text:await this.files.diff(turn,url.searchParams.get('path'))};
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
