// 这是一道故意留有缺陷的练习。原始代码应返回 1，全部回归通过才返回 0。
import { strict as assert } from 'node:assert';
import restoreList from './navigation.js';

const saved = Object.freeze({ query: '观星', anchor: 'orion' });
const original = Object.freeze(['geminids', 'lyra', 'orion', 'cygnus']);
const checks = [
  ['返回时保留搜索词', () => {
    assert.equal(restoreList(saved, original).query, '观星');
    assert.equal(restoreList({ ...saved, query: '夜航' }, ['eclipse']).query, '夜航');
  }],
  ['原笔记还在时，按 ID 恢复位置，顺序变化也一样', () => {
    assert.equal(restoreList(saved, original).anchor, 'orion');
    assert.equal(restoreList(saved, ['orion', 'geminids']).anchor, 'orion');
    assert.deepEqual(restoreList({ query: '', anchor: 'lyra' }, original), { query: '', anchor: 'lyra' });
  }],
  ['笔记消失时回到首条，没有结果时取消定位', () => {
    assert.deepEqual(restoreList(saved, ['lyra', 'cygnus']), { query: '观星', anchor: 'lyra' });
    assert.deepEqual(restoreList(saved, []), { query: '观星', anchor: null });
  }],
];

let passed = 0;
for (const [name, check] of checks) {
  try {
    check();
    passed += 1;
    console.log('✓', name);
  } catch (error) {
    console.error('✗', name, '\n ', error.message);
  }
}
console.log(`星图笔记 · ${passed}/${checks.length} 项通过`);
process.exitCode = passed === checks.length ? 0 : 1;
