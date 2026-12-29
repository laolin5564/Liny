'use strict';
// Windows and Linux only mention a new release. The user downloads and installs it from the page.
const RELEASES='https://github.com/laolin5564/Liny/releases/latest';
const MANIFEST=RELEASES+'/download/latest.json';
const MINUTE=60_000, INTERVAL=6*60*MINUTE;

const numbers=value=>/^\d{1,9}(?:\.\d{1,9}){2}$/.test(value) ? value.split('.').map(Number) : null;
function newer(candidate,current) {
  const next=numbers(candidate), now=numbers(current);
  if (!next || !now) return false;
  const place=next.findIndex((part,i)=>part!==now[i]);
  return place>=0 && next[place]>now[place];
}

class Updates {
  constructor({version,fetch,automatic,changed}) {
    Object.assign(this,{version,fetch,automatic,changed});
    this.phase='idle';
    this.latest='';
    this.checked=-Infinity;
  }

  info() { return {phase:this.phase,latest:this.latest,automatic:this.automatic()}; }

  start() {
    const due=()=>{
      if (this.automatic() && Date.now()-this.checked>=INTERVAL) void this.check(true);
    };
    this.first=setTimeout(due,8000);
    this.later=setInterval(due,30*MINUTE);
  }
  stop() {
    clearTimeout(this.first);
    clearInterval(this.later);
    this.job?.abort();
  }

  show(phase,latest=this.latest) {
    if (phase===this.phase && latest===this.latest) return;
    this.phase=phase;
    this.latest=latest;
    this.changed();
  }

  // A background check says nothing about network problems and keeps a release it already found.
  check(quiet=false) {
    if (!quiet) { this.asked=true; this.show('checking'); }
    this.running ||= this.request().finally(()=>{this.running=null;this.asked=false;});
    return this.running;
  }
  async request() {
    this.job=new AbortController();
    try {
      const reply=await this.fetch(MANIFEST,{cache:'no-store',credentials:'omit',
        signal:AbortSignal.any([this.job.signal,AbortSignal.timeout(30_000)])});
      if (!reply.ok) throw Error('HTTP '+reply.status);
      const {desktop}=await reply.json();
      if (!numbers(desktop)) throw Error('没有版本号');
      this.checked=Date.now();
      const latest=newer(desktop,this.version) ? desktop : '';
      this.show(latest ? 'available' : 'current',latest);
    } catch {
      if (this.asked && !this.job.signal.aborted) this.show('failed');
    }
  }
}

module.exports={Updates,RELEASES,MANIFEST,newer};
