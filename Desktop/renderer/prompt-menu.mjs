const key=text=>text.normalize('NFC').toLowerCase();

export function promptQuery(text) {
  if (!text.startsWith('/') || /[\r\n\u2028\u2029]/.test(text)) return null;
  const split=text.search(/\s/);
  const command=split<0 ? text : text.slice(0,split);
  if (/[\\/]/.test(command.slice(1)) || (command==='/' && split>=0)) return null;
  return {prefix:key(command),args:split<0 ? '' : text.slice(split).trim()};
}

export function promptMatches(items,prefix) {
  const matches=items.filter(row=>key(row.command).startsWith(prefix));
  const exact=matches.findIndex(row=>key(row.command)===prefix);
  if (exact>0) matches.unshift(...matches.splice(exact,1));
  return matches;
}

// Each pane owns its catalogue request and selection. A request stays reusable
// while typing the same slash command, never across a draft or focus change.
export function bindPromptMenu({$,el,call,notify,owner,changed}) {
  const field=$('prompt'), menu=$('prompt-menu'), list=$('prompt-options');
  let revision=0, catalog, composing=false, expanding=false, selected=0, rows=[], query;
  const active=()=>field.isConnected && field.getRootNode().activeElement===field;

  function place() {
    const pane=field.closest('main').getBoundingClientRect();
    const parent=menu.parentElement.getBoundingClientRect();
    // Leave both the text and the send/attachment controls reachable.
    const box=field.closest('#composer').getBoundingClientRect();
    const above=box.top-pane.top, below=pane.bottom-box.bottom;
    menu.style.bottom=above>=below ? parent.bottom-box.top+6+'px' : 'auto';
    menu.style.top=above>=below ? 'auto' : box.bottom-parent.top+6+'px';
    menu.style.maxHeight=Math.min(312,Math.max(80,Math.max(above,below)-12))+'px';
  }
  const observer=new ResizeObserver(place);
  function hide() {
    if (menu.hidden) return;
    observer.disconnect();
    menu.hidden=true;
    list.replaceChildren();
    field.removeAttribute('aria-activedescendant');
    field.setAttribute('aria-describedby','hint');
    rows=[];
  }
  function close() {
    ++revision;
    expanding=false;
    catalog=query=undefined;
    hide();
  }
  function highlight(index) {
    list.children[selected]?.setAttribute('aria-selected','false');
    selected=index;
    const button=list.children[index];
    button.setAttribute('aria-selected','true');
    field.setAttribute('aria-activedescendant',button.id);
    button.scrollIntoView({block:'nearest',container:'nearest'});
  }
  function valid(ticket,context,text) {
    const now=owner();
    return ticket===revision && active() && !composing && field.value===text &&
      context?.pid===now?.pid && context?.draft===now?.draft;
  }
  async function choose(row) {
    const context=owner(), text=field.value, parsed=promptQuery(text);
    if (!row || !context || !parsed || !active() || composing || !rows.includes(row) ||
        catalog?.pid!==context.pid || catalog?.draft!==context.draft || query!==parsed.prefix) return;
    close();
    expanding=true;
    const ticket=revision;
    try {
      const value=await call('promptTemplates',{pid:context.pid,id:row.id,args:parsed.args});
      if (!valid(ticket,context,text)) return;
      field.value=value;
      field.setSelectionRange(value.length,value.length);
      changed();
    } catch (error) {
      if (valid(ticket,context,text)) notify(error);
    } finally {
      if (ticket===revision) expanding=false;
    }
  }
  async function update() {
    const text=field.value, parsed=promptQuery(text), context=owner();
    if (!active() || !context || !parsed || composing) return close();
    expanding=false;
    const ticket=++revision;
    if (catalog?.draft!==context.draft || catalog?.pid!==context.pid) {
      hide();
      query=undefined;
      catalog={...context,items:call('promptTemplates',{pid:context.pid})};
    }
    let items;
    try { items=await catalog.items; }
    catch (error) {
      if (valid(ticket,context,text)) { close();notify(error); }
      return;
    }
    if (!valid(ticket,context,text) || query===parsed.prefix) return;
    query=parsed.prefix;
    hide();
    rows=promptMatches(items,parsed.prefix);
    if (!rows.length) return;
    list.replaceChildren(...rows.map((row,i)=>{
      const label=el('span','prompt-name',el('strong','ellipsis',row.command),
        row.hint ? el('small','ellipsis',row.hint) : null,el('small','ellipsis',row.source));
      const button=el('button','',label,row.description ? el('small','ellipsis',row.description) : null);
      button.id='prompt-option-'+i;
      button.type='button';
      button.tabIndex=-1;
      button.title=[row.command,row.hint,row.source,row.description].filter(Boolean).join('\n');
      button.setAttribute('role','option');
      button.setAttribute('aria-selected','false');
      button.onclick=()=>choose(row);
      return button;
    }));
    menu.hidden=false;
    field.setAttribute('aria-describedby','prompt-help hint');
    place();
    observer.observe(menu.parentElement);
    observer.observe(field.closest('main'));
    highlight(0);
  }
  menu.onmousedown=e=>e.preventDefault();
  field.addEventListener('input',update);
  field.addEventListener('focus',update);
  field.addEventListener('blur',()=>{composing=false;close();});
  field.addEventListener('compositionstart',()=>{composing=true;close();});
  field.addEventListener('compositionend',()=>{composing=false;update();});
  function keydown(e) {
    if (composing || e.isComposing || e.keyCode===229) return true;
    if (e.key==='Escape' && (catalog || expanding)) {
      if (rows.length || expanding) e.preventDefault();
      close();
      return e.defaultPrevented;
    }
    if (!rows.length || e.altKey || e.shiftKey || e.metaKey || e.ctrlKey) return false;
    if (e.key==='Tab') {
      e.preventDefault();
      if (!e.repeat) choose(rows[selected]);
      return true;
    }
    if (e.key==='ArrowDown' || e.key==='ArrowUp') {
      e.preventDefault();
      highlight((selected+rows.length+(e.key==='ArrowDown'?1:-1))%rows.length);
      return true;
    }
    return false;
  }
  return {close,keydown,update};
}
