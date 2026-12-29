// A leaf groups tabs. Branch ratios and stable tab identities survive moves;
// live views and running processes are deliberately outside undo snapshots.
export const leaf=tab=>({tabs:[tab],active:tab});
export const leaves=node=>node.tabs?[node]:node.children.flatMap(leaves);
export const find=(tree,tab)=>leaves(tree).find(p=>p.tabs.includes(tab));
export const tabs=tree=>leaves(tree).flatMap(p=>p.tabs);
export function validate(node) {
  const keys=new Set();
  function visit(n){
    if(Array.isArray(n?.tabs)){
      if(!n.tabs.includes(n.active))return false;
      for(const key of n.tabs){
        if(typeof key!=='string'||keys.has(key))return false;
        keys.add(key);
      }
      return true;
    }
    return ['x','y'].includes(n?.axis)&&n.ratio>0&&n.ratio<1&&n.children?.length===2&&n.children.every(visit);
  }
  return visit(node)&&keys.has('home');
}
function replace(node,target,value){
  if(node===target)return value;
  if(node.tabs)return node;
  const children=node.children.map(c=>replace(c,target,value)).filter(Boolean);
  return children.length===2?{...node,children}:children[0];
}
function remove(node,key){
  const from=find(node,key);
  if(!from)return node;
  const left=from.tabs.filter(k=>k!==key);
  return replace(node,from,left.length?{tabs:left,active:from.active===key?left[0]:from.active}:null);
}
export function edit(tree,tab,anchor,where){
  if(where==='close')return tab==='home'?tree:remove(tree,tab);
  if(tab===anchor || !find(tree,anchor))return tree;
  if(where==='swap'){
    if(!find(tree,tab))return tree;
    const next=structuredClone(tree);
    const swap=k=>k===tab?anchor:k===anchor?tab:k;
    for(const pane of leaves(next)){pane.tabs=pane.tabs.map(swap);pane.active=swap(pane.active);}
    return next;
  }
  const next=remove(tree,tab);
  const to=find(next,anchor);
  if(where==='group')return replace(next,to,{tabs:[...to.tabs,tab],active:tab});
  const children=[to,leaf(tab)];
  if(where==='left'||where==='top')children.reverse();
  return replace(next,to,{axis:['left','right'].includes(where)?'x':'y',ratio:0.5,children});
}
export function edge(x,y){
  const candidates={left:x,right:1-x,top:y,bottom:1-y};
  const first=Object.keys(candidates).sort((a,b)=>candidates[a]-candidates[b])[0];
  return candidates[first]<0.27?first:'group';
}
export function minimum(n){
  if(n.tabs)return [290,245];
  const [a,b]=n.children.map(minimum);
  return a.map((v,i)=>i===(n.axis==='x'?0:1)?v+b[i]+5:Math.max(v,b[i]));
}
