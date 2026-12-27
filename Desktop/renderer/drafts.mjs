// Keep the original storage keys. Quota and access errors must not prevent
// switching projects or turn an accepted send into an apparent failure.
export class Drafts {
  constructor(storage=()=>localStorage) {
    this.storage=storage;
    this.fallback=new Map();
    this.versions=new Map();
  }
  read(id) {
    if (this.fallback.has(id)) return this.fallback.get(id);
    try { return this.storage().getItem(id) || ''; } catch { return ''; }
  }
  write(id,value) {
    this.versions.set(id,(this.versions.get(id)||0)+1);
    try {
      if (value) this.storage().setItem(id,value);
      else this.storage().removeItem(id);
      this.fallback.delete(id);
    } catch { this.fallback.set(id,value); }
  }
  // Startup IPC may finish after typing has already begun. Keep both drafts
  // separate so sending either one never sends the other by accident.
  restore(id,typed='') {
    const saved=this.read(id);
    if (!typed || typed===saved) return saved;
    if (saved) this.storeAlternates(id,[saved,...this.alternates(id).filter(text=>text!==saved && text!==typed)]);
    this.write(id,typed);
    return typed;
  }
  alternates(id) {
    try {
      const items=JSON.parse(this.read('recovered.'+id)||'[]');
      return Array.isArray(items)?items.filter(text=>typeof text==='string' && text):[];
    } catch { return []; }
  }
  storeAlternates(id,items) {
    this.write('recovered.'+id,items.length?JSON.stringify(items):'');
  }
  swap(id,current) {
    const items=this.alternates(id);
    if (!items.length) return current;
    const next=items.shift();
    if (current && current!==next && !items.includes(current)) items.push(current);
    this.storeAlternates(id,items);
    this.write(id,next);
    return next;
  }
  capture(id) {
    const version=this.versions.get(id);
    return () => {
      // A user can type an identical second prompt while the IPC call is in flight.
      if (version!==this.versions.get(id)) return false;
      this.write(id,'');
      return true;
    };
  }
}
