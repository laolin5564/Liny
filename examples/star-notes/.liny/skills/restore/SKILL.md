---
name: restore
description: 让星图笔记回到原来的搜索结果和笔记位置
argument-hint: 可选，填写希望重点关注的返回场景
---
修复星图笔记返回列表时丢失搜索词和位置的问题。

只修改 navigation.js 里的 restoreList。用稳定的笔记 ID 定位，考虑排序改变、原笔记已删除和列表为空三种情况。说明你的方案在每种情况下如何选择位置。
