'use strict';
const crypto = require('node:crypto');
const net = require('node:net');
const os = require('node:os');
const QRCode = require('qrcode');
const {setTimeout: delay} = require('node:timers/promises');
const {idPattern, now} = require('./store.cjs');

const key = () => crypto.randomBytes(32).toString('base64url');
const digest = bytes => crypto.createHash('sha256').update(bytes).digest('hex');
const channel = code => digest(Buffer.from(code,'base64url'));
const MAX_IN = 8*1024*1024;
const MAX_OUT = 64*1024*1024;
const temporaryIO = new Set(['EAGAIN','EBUSY','EDQUOT','EINTR','EIO','EMFILE','ENFILE','ENOSPC','ETIMEDOUT']);
const aad = (direction,id,code) => Buffer.from(['minicode1',direction,channel(code),id].join('|'));

function seal(value,code,id,direction='out') {
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm',Buffer.from(code,'base64url'),iv);
  cipher.setAAD(aad(direction,id,code));
  const encrypted = Buffer.concat([cipher.update(JSON.stringify(value),'utf8'),cipher.final()]);
  return Buffer.concat([iv,encrypted,cipher.getAuthTag()]).toString('base64url');
}
function open(packet,code,id,direction='in') {
  const data = Buffer.from(packet,'base64url');
  const cipher = crypto.createDecipheriv('aes-256-gcm',Buffer.from(code,'base64url'),data.subarray(0,12));
  cipher.setAAD(aad(direction,id,code));
  cipher.setAuthTag(data.subarray(-16));
  return JSON.parse(Buffer.concat([cipher.update(data.subarray(12,-16)),cipher.final()]).toString('utf8'));
}
function addresses() {
  const entries = Object.values(os.networkInterfaces()).flat().filter(i=>i && !i.internal && i.family==='IPv4');
  const local = a => /^(192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.)/.test(a.address);
  return [...new Set(entries.sort((a,b)=>Number(local(b))-Number(local(a))).map(i=>i.address))];
}
function endpoint(input, mode) {
  let raw=String(input||'').trim();
  if (!raw || /[\\?#@\s]/.test(raw)) throw Error('请填写主机名或 IP 地址和端口。');
  if (!raw.includes('://')) raw=(mode==='relay'?'https://':'liny://')+raw;
  let url;
  try { url=new URL(raw); } catch { throw Error('地址格式无效。'); }
  if (!url.hostname || url.username || url.password || !['','/'].includes(url.pathname) || url.port==='0')
    throw Error('连接地址仅包含主机和端口。');
  if (mode==='relay') {
    if (url.protocol!=='https:') throw Error('中继地址必须是 HTTPS 站点。');
    return url.origin;
  }
  if (mode!=='direct' || url.protocol!=='liny:' || !url.port ||
    !/^[a-z0-9._-]+$|^\[[a-f\d:]+\]$/i.test(url.hostname)) throw Error('直连格式为局域网 IP 或主机名加端口。');
  return 'liny://'+url.host;
}

class Phone {
  constructor(workspace, request = fetch) {
    this.ws=workspace;
    this.request=request;
    this.settings=workspace.data.phone;
    this.code='';
    this.online=false;
    this.error='';
    this.used=new WeakMap();
    this.sockets=new Set();
    this.generation=0;
    this.configRevision=0;
  }
  notify() { this.ws.emit(false); }
  channels() { return [...this.ws.data.devices.map(d=>d.id),...(this.code?[channel(this.code)]:[])]; }
  info() {
    const config=this.settings;
    const {enabled,mode,address,direct,relay}=config;
    const suggestions=addresses().map(ip=>ip+':19028');
    return {enabled,mode,address,online:this.online,error:this.error,suggestions,
      direct:direct || suggestions[0] || os.hostname()+':19028',relay:relay || '',keyOrigin:config.keyOrigin || '',
      devices:this.ws.data.devices.map(({id,name,added})=>({id,name,added})),paired:!!this.code,
      digest:this.settings.digest || ''};
  }
  setupRelay(token,address) {
    return this.updateSettings({mode:'relay',token,address},true);
  }
  configure(options) {
    return this.updateSettings(options,false);
  }
  async updateSettings({enabled,mode,address,token},prepareOnly) {
    // Staging a vault write must not interrupt the live connection or a scan.
    const revision=++this.configRevision;
    const before=this.settings, next={...before};
    const activeRelay=before.enabled && before.mode==='relay';
    let value;
    if (prepareOnly) {
      next.keyOrigin=address?endpoint(address,'relay'):before.relay || '';
      if (activeRelay && next.keyOrigin && next.keyOrigin!==before.address) next.enabled=false;
      value=token?.trim() || key();
    } else if (enabled) {
      const url=endpoint(address,mode);
      Object.assign(next,{enabled:true,mode,address:url,[mode]:mode==='relay'?url:url.slice(7)});
      if (mode==='relay') {
        const bound=before.keyOrigin || before.relay;
        next.keyOrigin=url;
        value=token?.trim();
        if (!value && (!before.credential || (bound && bound!==url))) value=key();
      }
    } else next.enabled=false;
    if (value) {
      if (!/^[\w-]{43}$/.test(value)) throw Error('主机密钥应为 43 位 URL 安全字符。');
      next.digest=digest(value);
      try { next.credential=await this.ws.store.putSecret(value); }
      catch (e) { if (revision!==this.configRevision) return null; throw e; }
      if (revision!==this.configRevision) {
        this.ws.store.retire(next.credential);
        return null;
      }
    }
    this.ws.data.phone=this.settings=next;
    try { this.ws.emit(); }
    catch (e) {
      this.ws.data.phone=this.settings=before;
      if (next.credential!==before.credential) this.ws.store.retire(next.credential);
      throw e;
    }
    if (next.credential!==before.credential) this.ws.store.retire(before.credential);
    if (!prepareOnly) return this.start();
    if (activeRelay) await this.start();
    return this.settings===next ? next.digest : null;
  }
  async start() {
    this.stop();
    if (!this.settings.enabled) return;
    const epoch=this.generation;
    this.controller=new AbortController();
    this.notify();
    if (this.settings.mode==='relay') {
      void this.poll(epoch,this.controller.signal);
      return;
    }
    const url = new URL(this.settings.address);
    const listenHost = ['127.0.0.1','[::1]'].includes(url.hostname) ? url.hostname.replace(/[\[\]]/g,'') : undefined;
    this.listener = net.createServer(socket=>this.handle(socket,epoch));
    await new Promise(resolve=>{
      const listener=this.listener;
      listener.once('close',resolve);
      listener.on('error',e=>{
        if (epoch===this.generation) {
          this.online=false;
          this.error=e.code==='EADDRINUSE'?'端口已占用，请换用其他端口。':'局域网连接失败，请检查地址及防火墙。';
          this.notify();
        }
        resolve();
      });
      listener.listen({host:listenHost,port:Number(url.port)},()=>{
        if (epoch===this.generation) {this.online=true;this.notify();}
        else if (listener.listening) listener.close();
        resolve();
      });
    });
    if (epoch!==this.generation) return null;
  }
  stop() {
    this.configRevision++;
    this.generation++;
    this.online=false;
    this.error='';
    this.code='';
    this.controller?.abort();
    this.livePoll?.abort();
    this.listener?.close();
    this.listener=null;
    for (const s of this.sockets) s.destroy();
  }
  async pair() {
    if (!this.online) throw Error('请先开启手机连接。');
    const code=this.code=key();
    this.livePoll?.abort();
    this.notify();
    const url=this.settings.address+'/#pair='+code;
    try {
      const qr=await QRCode.toDataURL(url,{width:380,margin:3,errorCorrectionLevel:'M',color:{dark:'#171819'}});
      return this.code===code ? {url,qr} : null;
    } catch (e) {
      if (this.code!==code) return null;
      this.clearPair();
      throw e;
    }
  }
  clearPair() {
    if (!this.code) return;
    this.code='';
    this.livePoll?.abort();
    this.notify();
  }
  revoke(id) {
    const device=this.ws.data.devices.find(d=>d.id===id);
    if (!device) return;
    const {devices,receipts}=this.ws.data;
    this.ws.data.devices=devices.filter(d=>d.id!==id);
    this.ws.data.receipts={...receipts};
    for (const k of Object.keys(this.ws.data.receipts)) if (k.startsWith(id+':')) delete this.ws.data.receipts[k];
    try { this.ws.emit(); }
    catch(e) {
      Object.assign(this.ws.data,{devices,receipts});
      throw e;
    }
    this.ws.store.retire(device.credential);
    this.livePoll?.abort();
  }
  async process(msg,relaySignal) {
    const {id,channel:route,packet}=msg || {};
    if (!this.settings.enabled || typeof id!=='string' || !idPattern.test(id) || typeof packet!=='string') return null;
    const pairing=this.code && channel(this.code)===route;
    const device=this.ws.data.devices.find(d=>d.id===route);
    if (!pairing && !device) return null;
    const epoch=this.generation;
    const secret=pairing ? this.code : await this.ws.store.secret(device.credential);
    if (this.generation!==epoch || (!pairing && !this.ws.data.devices.includes(device))) return null;
    // Check after the asynchronous vault read, before any operation can start.
    // Each paired device keeps its own write IDs across transport changes.
    const peer=device || this, stamp=pairing ? route+':'+id : id;
    let seen=this.used.get(peer);
    if (!seen) this.used.set(peer,seen={reads:new Set(),writes:new Set()});
    if (seen.reads.has(stamp) || seen.writes.has(stamp)) return null;
    let call;
    try { call=open(packet,secret,id); } catch {return null;}
    if (!call || !['GET','POST'].includes(call.method) || typeof call.path!=='string' ||
        !call.body || typeof call.body!=='object' || Array.isArray(call.body)) return null;
    if (pairing || call.method==='GET') {
      seen.reads.add(stamp);
      if (seen.reads.size>8192) seen.reads.delete(seen.reads.values().next().value);
    } else seen.writes.add(stamp);
    const pending=this.respond(call,{id,route,secret,device,pairing,epoch});
    if (relaySignal && !pairing && call.method==='GET' && /^\/diff(?:\?|$)/.test(call.path)) {
      // Keep polling while a diff runs. A late response must never republish stale routes.
      pending.then(reply=>reply && this.post('reply',reply,relaySignal,device)).catch(()=>{});
      return null;
    }
    return pending;
  }
  async respond({path,method,body},{id,route,secret,device,pairing,epoch}) {
    const removing = path==='/revoke' && method==='POST';
    let result;
    try {
      if (pairing) {
        if (method!=='POST' || path!=='/pair' || body.code!==secret) throw Error('请扫描最新配对码。');
        const token=key();
        const name=String(body.name||'手机').trim().slice(0,64)||'手机';
        const credential=await this.ws.store.putSecret(token);
        if (this.generation!==epoch || this.code!==secret) {
          this.ws.store.retire(credential);
          throw Error('请扫描最新配对码。');
        }
        this.ws.data.devices.push({id:channel(token),name,added:now(),credential});
        this.code='';
        try { this.ws.emit(); }
        catch(e) {
          this.ws.data.devices.pop();
          this.ws.store.retire(credential);
          this.code=secret;
          throw e;
        }
        result={status:200,body:{token}};
      } else if (removing) {
        this.revoke(route);
        result={status:200,body:{ok:true}};
      } else result={status:200,body:await this.ws.mobile(method,path,body,route)};
    } catch(e) {
      // /send and the read marker in /session can both need a library write.
      // A 400 discards the phone's pending send or closes its current session.
      const op=method+' '+path.split('?',1)[0];
      if ((op==='POST /send' || op==='GET /session') && temporaryIO.has(e.code)) {
        const message=e.code==='ENOSPC' || e.code==='EDQUOT'
          ? '电脑暂时无法保存记录，请检查磁盘空间后重试。' : '电脑暂时无法保存记录，请稍后重试。';
        result={status:503,body:{retryable:true,message}};
      } else result={status:400,body:{error:e.code?'无法访问对应的项目或记录。':e.message||'操作失败，请刷新。'}};
    }
    if (epoch!==this.generation || (!pairing && !removing && !this.ws.data.devices.includes(device))) return null;
    return {id,channel:route,packet:seal(result,secret,id)};
  }
  handle(socket,epoch) {
    if (epoch!==this.generation) return socket.destroy();
    this.sockets.add(socket);
    socket.once('close',()=>this.sockets.delete(socket));
    socket.on('error',()=>socket.destroy());
    socket.setTimeout(40000,()=>socket.destroy());
    let size=0,total=0,received=false;
    const chunks=[];
    socket.on('data',chunk=>{
      if (received || epoch!==this.generation || socket.destroyed) return socket.destroy();
      total+=chunk.length;
      if (total>MAX_IN+4) return socket.destroy();
      chunks.push(chunk);
      if (total<4) return;
      if (!size) size=(chunks.length===1 ? chunk : Buffer.concat(chunks,4)).readUInt32BE();
      if (size===0 || size>MAX_IN || total>size+4) return socket.destroy();
      if (total!==size+4) return;
      received=true;
      let message;
      try {message=JSON.parse((chunks.length===1 ? chunk : Buffer.concat(chunks)).subarray(4));}
      catch {return socket.destroy();}
      chunks.length=0;
      this.process(message).then(reply=>{
        if (!reply || epoch!==this.generation || socket.destroyed) return socket.destroy();
        const text=JSON.stringify(reply), length=Buffer.byteLength(text);
        if (length>MAX_OUT) return socket.destroy();
        const frame=Buffer.allocUnsafe(4+length);
        frame.writeUInt32BE(length);
        frame.write(text,4);
        socket.end(frame);
      }).catch(()=>socket.destroy());
    });
  }
  async post(path,body,signal,diffDevice) {
    const {address,credential,keyOrigin}=this.settings;
    if (keyOrigin && address!==keyOrigin) throw Error('中继地址与主机密钥不匹配。');
    const device=diffDevice || (path==='reply' && this.ws.data.devices.find(d=>d.id===body.channel));
    const token=await this.ws.store.secret(credential);
    signal.throwIfAborted();
    // Pairings can change while the system vault is unlocking.
    if (device && !this.ws.data.devices.includes(device)) return;
    if (path==='reply' && !diffDevice) body={...body,channels:this.channels()};
    const res=await this.request(address+'/link/'+path,{
      method:'POST',redirect:'error',signal:AbortSignal.any([signal,AbortSignal.timeout(35000)]),
      headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify(body)});
    if (path==='reply' && res.status===410) {
      // This phone disconnected; the host can serve the next request immediately.
      await res.body?.cancel().catch(()=>{});
      return {};
    }
    if (!res.ok) throw Error(res.status===401?'中继主机密钥与摘要不匹配。':'中继暂时无法连接。');
    return res.json();
  }
  async poll(epoch,signal) {
    while (!signal.aborted && epoch===this.generation) {
      const current = this.livePoll=new AbortController();
      try {
        const msg=await this.post('poll',{channels:this.channels(), hello:!this.online},
          AbortSignal.any([signal,current.signal]));
        if (signal.aborted || epoch!==this.generation) return;
        if (!this.online) { this.online=true; this.error=''; this.notify(); }
        if (!msg.id) continue;
        const reply=await this.process(msg,signal);
        if (reply && !signal.aborted && epoch===this.generation)
          await this.post('reply',reply,signal);
      } catch(e) {
        if (signal.aborted || epoch!==this.generation) return;
        if (current.signal.aborted) continue;
        this.error=e.message?.startsWith('中继') ? e.message : '中继暂时无法连接，正在重试。';
        this.online=false;
        this.notify();
        try {await delay(2500,undefined,{signal});} catch {return;}
      }
    }
  }
}
module.exports={Phone,seal,open,key,digest,channel,endpoint};
