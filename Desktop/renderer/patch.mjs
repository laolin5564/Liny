// Keep the exact line endings for selection and group runs of the same kind.
// A hunk can itself contain lines beginning with +++ or ---.
export function* patchBlocks(content,hunk=false) {
  let start=0, style='', count=0;
  for (let at=0; at<content.length;) {
    let kind='';
    if (content.startsWith('@@',at)) {kind='hunk';hunk=true;}
    else if (hunk && content[at]==='+') kind='plus';
    else if (hunk && content[at]==='-') kind='minus';
    if (count && (kind!==style || count===512)) {
      yield [style,content.slice(start,at)];
      count=0;start=at;
    }
    style=kind;
    count++;
    const lf=content.indexOf('\n',at);
    at=lf===-1?content.length:lf+1;
  }
  if (count) yield [style,content.slice(start)];
}

// Large diffs can alternate between additions and deletions on every line.
// Keep all text selectable. Only construct coloured rows near the viewport.
function* pages(content) {
  let start=0, inHunk=false, pageHunk=false, count=0;
  for (let at=0; at<content.length;) {
    if (content.startsWith('@@',at)) inHunk=true;
    const lf=content.indexOf('\n',at);
    at=lf===-1?content.length:lf+1;
    if (++count===256 || at===content.length) {
      yield [content.slice(start,at),pageHunk];
      start=at;pageHunk=inHunk;count=0;
    }
  }
}

const observers=new WeakMap();
export function clearPatch(view) {
  observers.get(view)?.disconnect();
  observers.delete(view);
}

export async function renderPatch(view,content,active) {
  clearPatch(view);
  const doc=view.ownerDocument;
  const batch=doc.createDocumentFragment();
  function colour(parent,value,hunk) {
    for (const [kind,text] of patchBlocks(value,hunk)) {
      const block=doc.createElement('div');
      block.className=kind;
      block.textContent=text;
      parent.append(block);
    }
  }
  let observer;
  const states=new WeakMap();
  if (content.length>32768 && typeof IntersectionObserver!=='undefined') {
    observer=new IntersectionObserver(entries=>{
      if (!active()) return observer.disconnect();
      for (const {target,isIntersecting} of entries) {
        if (!isIntersecting || !states.has(target)) continue;
        observer.unobserve(target);
        const hunk=states.get(target);
        states.delete(target);
        const selection=doc.getSelection?.();
        if (selection && !selection.isCollapsed && selection.containsNode(target,true)) continue;
        const text=target.textContent;
        target.replaceChildren();
        colour(target,text,hunk);
      }
    },{root:view,rootMargin:'480px 0px'});
    observers.set(view,observer);
  }
  let deadline=performance.now()+6;
  view.replaceChildren();
  let first=true, pending=0;
  for (const [text,hunk] of pages(content)) {
    if (!observer || first) colour(batch,text,hunk);
    else {
      const page=doc.createElement('div');
      page.className='patch-page';
      page.textContent=text;
      states.set(page,hunk);
      batch.append(page);
      observer.observe(page);
    }
    first=false;
    if (++pending>=(observer?64:8) || performance.now()>=deadline) {
      view.append(batch);
      await new Promise(requestAnimationFrame);
      if (!active()) return;
      pending=0;
      deadline=performance.now()+6;
    }
  }
  view.append(batch);
}
