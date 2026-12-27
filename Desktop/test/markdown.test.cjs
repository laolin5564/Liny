'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {marked}=require('marked');
const {renderMarkdown}=require('../renderer/markdown.mjs');
const full=source=>marked.parse(source,{async:false,gfm:true,breaks:true});

// Model a text node append and replacing the last element. Compare the entire
// result at every step, including intermediate, incomplete Markdown.
function replay(snapshots) {
  let state,html='';
  for (const source of snapshots) {
    const update=renderMarkdown(source,state);
    if (update.append) {
      assert.ok(html.endsWith('</p>\n'));
      html=html.slice(0,-5)+update.append+'</p>\n';
    } else if (update.partial) {
      const tag='<'+state.tag.toLowerCase()+'>';
      const start=html.lastIndexOf(tag);
      assert.ok(start>=0);
      html=html.slice(0,start)+update.html;
    } else html=update.html;
    assert.equal(html,full(source),JSON.stringify(source));
    state=update.next;
  }
}

test('a hidden final block cannot append text to an earlier paragraph',()=>{
  replay(['[\\\n\na','[\\\n\na]:b']);
  for (const source of ['abc\n\n[id]:\nabc','abc\n\n<!--\nabc','[id]\n\nabc\n\n[id]:\nabc']) {
    assert.equal(renderMarkdown(source).next,null);
    replay([source,source+'def',source+'def\n\n完成']);
  }
});

test('streaming follows the full parser through punctuation, block changes, and edits',()=>{
  for (const source of [
    '说明\n\n这是 3.14。 还有 **格式** 与 _标注_ 🚀',
    '摘要\n\n1. list\n2. b\n\n标题\n---\n\n---',
    '段落\n\nwww.example.org/a\n\n[x][r]\n\n[r]: https://example.org',
    '表格\n\n|a|b|\n|--|--|\n|中文|🧭|\n|x|y|\n\nok',
    '前言\n\n~~~js\nconst a=3;\n~~~\n\n下一段',
    '提示\r\n\r\n<span>正文 &amp; 其他</span>\r\n',
    '> 引文\n>\n> 继续\n\n- A\n\n  - B\n\nnext',
    'a\n\n  b\n  c\n\nlast\n\n[s]:\n  url\n\n[s]',
  ]) {
    const chunks=Array.from({length:source.length},(_,i)=>source.slice(0,i+1));
    replay([...chunks,source.slice(0,-2),'新回复 **替换**','']);
  }
});

test('task states and image descriptions survive the transcript tag allowlist',()=>{
  const list=renderMarkdown('- [x] 已提交\n- [ ] 待验证').html;
  assert.match(list,/【已完成】\s*已提交/);
  assert.match(list,/【未完成】\s*待验证/);
  assert.doesNotMatch(list,/<input/);

  const first=renderMarkdown('说明\n\n查看');
  const update=renderMarkdown('说明\n\n查看![布局图](demo.png) 和 ![](a.png "示例")',first.next);
  assert.equal(update.partial,true);
  assert.equal(update.html,'<p>查看【图片】布局图 和 【图片】示例</p>\n');
  assert.equal(renderMarkdown('![<b>](a.png)').html,'<p>【图片】&lt;b&gt;</p>\n');
  replay(['`- [x] 示例`','`![说明](a.png)`']);
});

test('plain text and formatted tails avoid reparsing a completed table',()=>{
  const prefix='|a|b|\n|--|--|\n'+'|x|y|\n'.repeat(1000)+'\n';
  const initial=renderMarkdown(prefix+'答');
  const extra=renderMarkdown(prefix+'答案',initial.next);
  assert.equal(extra.append,'案');
  const formatted=renderMarkdown(prefix+'答案 **完成**',extra.next);
  assert.equal(formatted.partial,true);
  assert.equal(formatted.html,full('答案 **完成**'));
  assert.equal(renderMarkdown(prefix+'答案 **完成**\n\n下一段',formatted.next).partial,false);
});
