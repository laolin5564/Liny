// Keep all turn data searchable, but parse rich text only for the pages the
// reader visits. Expanding a page never drops text the reader has selected.
const pageSize=24;
export class TranscriptWindow {
  start=0;
  end=0;
  turns=[];
  get older() { return this.start; }
  get newer() { return this.turns.length-this.end; }
  get visible() { return this.turns.slice(this.start,this.end); }
  includes(index) { return index>=this.start && index<this.end; }
  // Return null on a missing prefix so the caller requests an authoritative snapshot.
  expand(previous,update) {
    if (!update) return null;
    if (!Object.hasOwn(update,'append')) return update;
    if (!update.append) return null;
    const {offset,stepOffset,text,steps,activity}=update.append;
    if (!previous || previous.id!==update.id || typeof previous.answer!=='string' ||
        previous.answer.length!==offset || !Array.isArray(previous.steps) ||
        previous.steps.length!==stepOffset || typeof text!=='string' || !Array.isArray(steps)) return null;
    if (!text && !steps.length && activity===previous.activity) return previous;
    return {...previous,answer:previous.answer+text,activity,
      steps:steps.length?previous.steps.concat(steps):previous.steps};
  }
  sync(session,turns,jump=false) {
    const previous=this.turns,atEnd=!this.newer;
    this.turns=turns;
    if (session!==this.session || jump || !previous.length || !turns.length) {
      this.session=session;
      this.latest();
      return;
    }
    const same=i=>previous[i]?.id===turns[i]?.id;
    if (same(this.start) && (atEnd || same(this.end-1))) {
      if (atEnd) this.end=turns.length;
      return;
    }
    // A refreshed history can lose either boundary. Keep the surviving rows
    // instead of jumping to the latest reply while reading a search result.
    const visible=new Set(previous.slice(this.start,this.end).map(t=>t.id));
    const start=turns.findIndex(t=>visible.has(t.id));
    if (start<0) { this.latest();return; }
    this.start=start;
    this.end=atEnd?turns.length:turns.findLastIndex(t=>visible.has(t.id))+1;
  }
  latest() {
    this.end=this.turns.length;
    this.start=Math.max(0,this.end-pageSize);
  }
  reveal(id,hint) {
    // RoundSearch already knows the index. Verify its identity after a refresh.
    const index=Number.isInteger(hint) && hint>=0 && hint<this.turns.length && this.turns[hint].id===id
      ? hint : this.turns.findIndex(turn=>turn.id===id);
    if (index<0) return false;
    if (!this.includes(index)) {
      this.start=Math.max(0,Math.min(index-8,this.turns.length-pageSize));
      this.end=Math.min(this.turns.length,this.start+pageSize);
    }
    return true;
  }
  extend(older) {
    // Only the new page needs mounting. Existing rows keep their numbers,
    // live selections, disclosure state and horizontal scroll offsets.
    const {start,end}=this;
    if (older) this.start=Math.max(0,start-pageSize);
    else this.end=Math.min(this.turns.length,end+pageSize);
    return older ? {older,start:this.start,turns:this.turns.slice(this.start,start)}
      : {older,start:end,turns:this.turns.slice(end,this.end)};
  }
}

// Keep both ends of the text node live across a rewritten answer prefix.
// Insert before deleting so a Range starting just after the replaced span
// follows the unchanged suffix, including the first character of a match.
function patchText(node,value) {
  const before=node.data;
  let start=0,end=before.length,stop=value.length;
  while (start<end && before[start]===value[start]) start++;
  while (end>start && stop>start && before[end-1]===value[stop-1]) {end--;stop--;}
  const replacement=value.slice(start,stop);
  if (end===before.length) node.replaceData(start,end-start,replacement);
  else {
    if (replacement) node.insertData(start,replacement);
    if (end>start) node.deleteData(start+replacement.length,end-start);
  }
}

// Only accepts the sanitized fragment supplied by the renderer. Later
// Markdown can change earlier blocks, e.g. by completing a link definition.
// Preserve a common suffix even when entire paragraphs are inserted or lost.
export function patchMarkdown(parent,fresh,current=parent.firstChild) {
  let next=fresh.firstChild;
  while (current && next && current.isEqualNode(next)) {
    current=current.nextSibling;
    next=next.nextSibling;
  }
  const firstChanged=current;
  let keep=null,stop=null;
  if (current && next) {
    let oldTail=parent.lastChild,newTail=fresh.lastChild;
    while ((oldTail!==current || newTail!==next) && oldTail.isEqualNode(newTail)) {
      keep=oldTail;stop=newTail;
      if (oldTail===current || newTail===next) break;
      oldTail=oldTail.previousSibling;newTail=newTail.previousSibling;
    }
  }
  while (next!==stop) {
    const replacement=next;next=next.nextSibling;
    if (current===keep) {parent.insertBefore(replacement,keep);continue;}
    const node=current;current=current.nextSibling;
    if (node!==firstChanged && node.isEqualNode(replacement)) continue;
    if (node.nodeType===Node.TEXT_NODE && replacement.nodeType===Node.TEXT_NODE)
      patchText(node,replacement.data);
    else if (node.nodeName===replacement.nodeName && node.nodeType===Node.ELEMENT_NODE &&
        !node.attributes.length && !replacement.attributes.length) patchMarkdown(node,replacement);
    else node.replaceWith(replacement);
  }
  while (current!==keep) {const after=current.nextSibling;current.remove();current=after;}
}
