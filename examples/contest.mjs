// 两个固定候选，供 README 的星图笔记练习使用。只模拟 API 响应。
// 文件访问、工作副本、测试和采纳由 Liny 负责。本服务不执行用户命令。
import { createServer } from 'node:http';
import { json } from 'node:stream/consumers';
import { pathToFileURL } from 'node:url';

const path = 'navigation.js';
const models = ['notes-a', 'notes-b'];
const task = '修复星图笔记返回列表时丢失搜索词和位置的问题。';
const original = "  return { query: '', anchor: null };";
const fixes = {
  'notes-a': '  return { query: saved.query, anchor: saved.anchor };',
  'notes-b': [
    '  const anchor = visibleIDs.includes(saved.anchor) ? saved.anchor : (visibleIDs[0] ?? null);',
    '  return { query: saved.query, anchor };',
  ].join('\n'),
};

function tool(name, args) {
  return { tool_calls: [{
    id: 'notes_' + name, type: 'function', function: { name, arguments: JSON.stringify(args) },
  }], content: null };
}

function reply({ model, messages, tools = [] }) {
  const prompt = messages.findLast(m => m.role === 'user')?.content;
  if (typeof prompt !== 'string' || !prompt.includes(task)) {
    return { content: `这是星图笔记的固定剧本。请发送「${task}」` };
  }
  if (!['read_file', 'replace_text'].every(name => tools.some(t => t.function?.name === name))) {
    return { content: '请打开 examples/star-notes 文件夹，启用项目工具并选择编辑模式。' };
  }
  const last = messages.at(-1);
  if (last.role === 'user') return tool('read_file', { path });
  if (last.role === 'tool' && last.tool_call_id === 'notes_read_file') {
    if (!last.content.includes('// 星图笔记练习') || !last.content.includes(original)) {
      return { content: '没有找到练习的初始版本。请检查项目目录或撤回上次合并，再试一次。' };
    }
    return tool('replace_text', { path, old_text: original, new_text: fixes[model] });
  }
  if (last.role === 'tool' && last.tool_call_id === 'notes_replace_text' &&
      ['已写入 navigation.js。', '已修改 navigation.js。'].includes(last.content)) {
    return { content: model === 'notes-a'
      ? '候选 A 保留原搜索词和笔记 ID。请验收返回列表时的位置。'
      : '候选 B 保留搜索词并按 ID 定位。笔记已删除时回到第一条，没有结果时取消定位。' };
  }
  return { content: '未确认示例文件的改动，请检查工具输出。' };
}

async function serve(req, res) {
  function send(status, value) {
    res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify(value));
  }
  if (req.method === 'GET' && req.url === '/v1/models') {
    return send(200, { object: 'list', data: models.map(id => ({ id, object: 'model' })) });
  }
  if (req.method !== 'POST' || req.url !== '/v1/chat/completions') {
    return send(404, { error: { message: '请使用 /v1 作为 API 根地址。' } });
  }
  try {
    const body = await json(req);
    if (!models.includes(body.model)) return send(400, { error: { message: '请选择 notes-a 或 notes-b。' } });
    const message = { role: 'assistant', ...reply(body) };
    const finish_reason = message.tool_calls ? 'tool_calls' : 'stop';
    const header = { id: 'chatcmpl-notes', model: body.model, created: Math.floor(Date.now() / 1000) };
    if (!body.stream) {
      return send(200, { ...header, object: 'chat.completion', choices: [{ index: 0, message, finish_reason }] });
    }
    if (message.tool_calls) message.tool_calls[0].index = 0;
    res.writeHead(200, { 'Content-Type': 'text/event-stream; charset=utf-8' });
    for (const choice of [{ delta: message, finish_reason: null }, { delta: {}, finish_reason }]) {
      const chunk = { ...header, object: 'chat.completion.chunk', choices: [{ index: 0, ...choice }] };
      res.write('data: ' + JSON.stringify(chunk) + '\n\n');
    }
    res.end('data: [DONE]\n\n');
  } catch {
    send(400, { error: { message: '请发送 OpenAI Chat Completions 请求。' } });
  }
}

export function createContestServer() { return createServer(serve); }

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const server = createContestServer();
  server.on('error', error => {
    console.error('无法启动星图笔记示例服务，请检查本机端口 19982。', error.code);
    process.exitCode = 1;
  });
  server.listen(19982, '127.0.0.1', () => {
    console.log('星图笔记 · http://127.0.0.1:19982/v1 · 两个固定候选 · Ctrl+C 停止');
    console.log('打开 examples/star-notes，选择编辑模式，发送下面这句话');
    console.log(task);
    console.log('也可从手机填入 /skill:restore，在项目工作流中运行「返回列表回归测试」。');
  });
}
