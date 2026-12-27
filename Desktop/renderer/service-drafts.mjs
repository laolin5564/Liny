import {modelID} from '../lib/api-common.cjs';

// The host includes the editable metadata and the model choices in one
// directory version. Keep neither if only one half of the pair is available.
export function restoreDirectory(state,previous) {
  if (!state.providersUnchanged) return state;
  if (!previous?.providersTag || state.providersTag!==previous.providersTag ||
      state.providersUnchanged!==true || !Array.isArray(state.sources) || state.sources.length ||
      !Array.isArray(state.providers) || state.providers.length ||
      !Array.isArray(previous.sources) || !Array.isArray(previous.providers)) return null;
  const result={...state,providers:previous.providers,sources:previous.sources};
  delete result.providersUnchanged;
  return result;
}

// Match the address used by api.validate. Proxies on the same host can carry
// unrelated keys for different paths or protocols.
export function serviceRoot(baseURL) {
  return baseURL.trim().replace(/\/+$/,'');
}

export function addModelIDs(selected,value) {
  // Delimiters cannot occur in model IDs. Leave slashes, tags and case intact.
  const additions=value.split(/[\s,，;；、]+/u).filter(Boolean);
  if (!additions.length) throw Error('请输入完整的模型 ID。');
  const bad=additions.findIndex(id=>!modelID(id));
  if (bad>=0) throw Error('第 '+(bad+1)+' 个模型 ID 格式有误，请检查路径和版本标签。');
  return [...new Set([...selected,...additions])];
}

export function canChooseFast(codex,picks) {
  if (!codex?.supportsCodexFast) return false;
  const pick=picks.find(t=>t.provider==='codex');
  if (!pick) return false;
  const model=pick.model || codex.defaultModel;
  return codex.models.find(m=>m.id===model)?.supportsFast!==false;
}

export function modelOptions(provider,selected,query='') {
  const label=provider.defaultModel?'默认 · '+provider.defaultModel:'跟随客户端';
  const options=[{id:'',title:label}];
  if (selected && provider.kind==='cli' && !provider.models.some(m=>m.id===selected))
    options.push({id:selected,title:selected});
  for (const model of provider.models) options.push(model);
  if (!query) return options;
  const term=query.toLowerCase();
  const providerHit=provider.title.toLowerCase().includes(term) || provider.id.toLowerCase().includes(term);
  const matches=providerHit?options:options.filter(m=>m.id.toLowerCase().includes(term) ||
    (m.title!==m.id && m.title.toLowerCase().includes(term)));
  const exact=matches.findIndex(m=>m.id===query);
  if (exact>0) matches.unshift(...matches.splice(exact,1));
  return matches;
}

// One instance per open editor. Never write unsaved credentials to storage.
export class ServiceDrafts {
  endpoints=new Map();
  saved=new Map();

  constructor(original) {
    this.original=original;
  }

  switchEndpoint(slot,protocol,baseURL,leaving) {
    const next=JSON.stringify([slot,protocol,serviceRoot(baseURL)]);
    if (this.current===next) return null;
    if (this.current && (leaving.key || leaving.clear || leaving.available.length || leaving.filter || leaving.titles?.size))
      this.endpoints.set(this.current,leaving);
    this.current=next;
    const state=this.endpoints.get(next);
    this.endpoints.delete(next);
    return state || {};
  }

  profile(slot,id) {
    return this.saved.get(JSON.stringify([slot,id.trim()])) || this.original;
  }

  // The user may keep editing or switch tabs while the OS stores a key.
  // Associate the acknowledgement only with the form that made the request.
  didSave(slot,draft,id) {
    const old=this.profile(slot,id);
    const baseURL=serviceRoot(draft.baseURL), protocol=draft.protocol;
    const reuse=old?.hasKey && old.baseURL===baseURL && old.protocol===protocol && !draft.clearKey;
    const hasKey=!!(draft.apiKey.trim() || reuse);
    this.saved.set(JSON.stringify([slot,id]),{id,protocol,baseURL,hasKey});
  }
}
