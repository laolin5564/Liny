'use strict';
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {patchBlocks,renderPatch,clearPatch} = require('../renderer/patch.mjs');

test('preview highlights hunks, not path headers, preserving CRLF and missing final newlines', () => {
  const header='--- a/file\r\n+++ b/file\r\n', hunk='@@ -1,3 +1,2 @@\r\n';
  const before='--- old\r\n-中文\r\n', after='+++ new\r\n';
  const tail=' hello\n\\ No newline at end of file';
  assert.deepEqual([...patchBlocks(header+hunk+before+after+tail)],[
    ['',header],['hunk',hunk],['minus',before],['plus',after],['',tail],
  ]);
  assert.deepEqual([...patchBlocks('')],[]);
  assert.deepEqual([...patchBlocks('二进制文件有变化。')],[['','二进制文件有变化。']]);
});

test('large patches keep every line without creating a DOM node per line', () => {
  const patch='@@ -0,0 +1,150000 @@\n' + '+<code> & 中文\n'.repeat(150000);
  const blocks=[...patchBlocks(patch)];
  assert.equal(blocks.map(b=>b[1]).join(''),patch);
  assert.ok(blocks.length < 300);
  assert.ok(blocks.slice(1).every(b=>b[0]==='plus'));
});

test('offscreen alternating lines remain selectable before and after lazy colouring', async t => {
  class Element {
    children=[];
    append(child) {
      if (child.fragment) this.children.push(...child.children.splice(0));
      else this.children.push(child);
    }
    replaceChildren() { this.children=[]; }
    set textContent(text) { this.children=[text]; }
    get textContent() { return this.children.map(x=>x.textContent??x).join(''); }
  }
  const view=new Element();
  view.ownerDocument={
    createDocumentFragment:()=>Object.assign(new Element(),{fragment:true}),
    createElement:()=>new Element(),
  };
  const pages=new Set();
  let reveal;
  global.IntersectionObserver=class {
    constructor(fn) { reveal=page=>fn([{target:page,isIntersecting:true}]); }
    observe(page) { pages.add(page); }
    unobserve(page) { pages.delete(page); }
    disconnect() { pages.clear(); }
  };
  global.requestAnimationFrame=setImmediate;
  t.after(()=>{delete global.IntersectionObserver;delete global.requestAnimationFrame;});
  const patch='--- a\n+++ b\n@@ -1 +1 @@\n'+'-a\n+b\r\n'.repeat(65536)+'+末行';
  await renderPatch(view,patch,()=>true);
  assert.equal(view.textContent,patch);
  assert.ok(view.children.length<800 && pages.size>500);
  const last=view.children.at(-1);
  reveal(last);
  assert.equal(last.children.at(-1).className,'plus');
  assert.equal(view.textContent,patch);
  clearPatch(view);
  assert.equal(pages.size,0);
});

test('changing files while the renderer yields stops the old preview', async t => {
  const output=[];
  const batch=[];
  batch.append=node=>batch.push(node);
  const ownerDocument={createDocumentFragment:()=>batch,createElement:()=>({})};
  const view={ownerDocument,replaceChildren:()=>{output.length=0;},append:nodes=>output.push(...nodes.splice(0))};
  let now=0;
  t.mock.method(performance,'now',()=>now+=7);
  const old=global.requestAnimationFrame;
  t.after(()=>{if (old) global.requestAnimationFrame=old; else delete global.requestAnimationFrame;});
  global.requestAnimationFrame=resolve=>{output.splice(0,output.length,{textContent:'下一份补丁'});resolve();};
  await renderPatch(view,'@@ -1 +1 @@\n'+'-旧\n+新\n'.repeat(256),()=>false);
  assert.deepEqual(output,[{textContent:'下一份补丁'}]);
});
