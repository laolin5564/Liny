import {matcher,snippet} from './literal.mjs';

// Keep one hit per round, newest first. Streaming changes one turn at a time,
// so there is no need to search the rest of a long transcript again.
export class RoundSearch {
  constructor(text,turns) {
    this.text=text;
    this.find=matcher(text);
    this.rows=[];
    for (let i=turns.length-1;i>=0;i--) {
      const hit=this.match(turns[i],i);
      if (hit) this.rows.push(hit);
    }
  }
  match(turn,index) {
    const hit=(origin,value,step)=>{
      if (!value) return;
      const begin=this.find(value);
      if (begin>=0) return {id:turn.id,index,origin,value,begin,step};
    };
    const main=hit('提问',turn.prompt)||hit('回答',turn.answer);
    if (main) return main;
    for (const file of turn.files||[]) {
      const row=hit('文件',file.path);
      if (row) return row;
    }
    for (const [i,step] of (turn.steps||[]).entries()) {
      const row=hit('步骤',step.body,i);
      if (row) return row;
    }
  }
  update(turn,index) {
    let slot=this.rows.findIndex(item=>item.index<=index);
    if (slot<0) slot=this.rows.length;
    const old=this.rows[slot]?.index===index?this.rows[slot]:null;
    const hit=this.match(turn,index);
    if (!hit && !old) return false;
    if (hit && old && hit.origin===old.origin && hit.step===old.step) {
      if (hit.value===old.value) return false;
      // A longer answer often leaves the short preview unchanged.
      if (hit.begin===old.begin && snippet(hit.value,hit.begin,this.text.length||96)===
          snippet(old.value,old.begin,this.text.length||96)) {
        this.rows[slot]=hit;
        return false;
      }
    }
    if (hit) this.rows.splice(slot,old?1:0,hit);
    else this.rows.splice(slot,1);
    return true;
  }
}
