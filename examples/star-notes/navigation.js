// 星图笔记练习 · 把列表页从详情页恢复。只需修改这个函数。
// saved 是进入详情前的 { query, anchor }，visibleIDs 是匹配原搜索词的笔记 ID。
function restoreList(saved, visibleIDs) {
  return { query: '', anchor: null };
}

if (typeof module !== 'undefined') module.exports = restoreList;
