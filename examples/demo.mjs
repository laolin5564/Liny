// 本地固定剧本。它只回应两句示例，不做模型推理，也不读写文件。
// 在 Liny 中打开 examples/hello，选择 OpenAI Chat Completions 并开启项目工具。
import { realpathSync } from 'node:fs';
import { createServer } from 'node:http';
import { resolve } from 'node:path';
import { json } from 'node:stream/consumers';
import { fileURLToPath } from 'node:url';

const models = ['demo-chat', 'demo-code'];
const ask = '这个项目里有什么文件？';
const edit = '把问候语改成中文。';
const path = 'hello.txt';

// 只读取真实用户消息正文，不按旧前缀猜测或裁剪内容。
export function prompt(content) {
  if (typeof content === 'string') return content.trim();
  if (!Array.isArray(content)) return '';
  return content
    .filter(part => part?.type === 'text' && typeof part.text === 'string')
    .map(part => part.text)
    .join('\n')
    .trim();
}

function tool(name, args) {
  return { content: null, tool_calls: [{
    id: 'demo_' + name, type: 'function', function: { name, arguments: JSON.stringify(args) }
  }] };
}

export function reply({ model, messages = [], tools = [] }) {
  const list = Array.isArray(messages) ? messages : [];
  const request = prompt(list.findLast(row => row?.role === 'user')?.content);
  const writing = model === 'demo-code' && request === edit;
  if (!writing && !(model === 'demo-chat' && request === ask)) {
    return { content: `这是固定剧本演示。用 demo-chat 问「${ask}」，再用 demo-code 编辑「${edit}」` };
  }
  const has = name => tools.some(item => item.function?.name === name);
  if (!has('read_file')) return { content: '请打开 examples/hello 文件夹并在模型设置中开启项目工具。' };
  if (writing && !has('write_file')) return { content: '请切到编辑模式，选择手动合并，再发送这句话。' };

  const last = list.at(-1);
  if (last?.role === 'user') return tool('read_file', { path });
  if (last?.role === 'tool' && last.tool_call_id === 'demo_read_file') {
    if (last.content !== 'Hello\n' && last.content !== 'Hello\r\n') {
      return { content: '示例需要 examples/hello 中原始的 hello.txt，内容为一行 Hello 并以换行结束。本轮没有修改文件。' };
    }
    if (!writing) return { content: '我读到了 `hello.txt`，里面只有一行 `Hello`。换到 demo-code，试试把问候语改成中文。' };
    return tool('write_file', { path, content: '你好，世界！\n' });
  }
  if (writing && last?.role === 'tool' && last.tool_call_id === 'demo_write_file' && last.content === '已写入 hello.txt。') {
    return { content: '已将副本中 `hello.txt` 的 `Hello` 改为「你好，世界！」。可以查看差异，合并后还能撤回。' };
  }
  return { content: '未能确认工具执行结果，请检查示例项目和执行步骤。' };
}

const server = createServer(async (req, res) => {
  function send(status, data) {
    res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify(data));
  }
  if (req.method === 'GET' && req.url === '/v1/models') {
    return send(200, { object: 'list', data: models.map(id => ({ id, object: 'model' })) });
  }
  if (req.method !== 'POST' || req.url !== '/v1/chat/completions') {
    return send(404, { error: { message: '请使用 /v1 作为 API 根地址。' } });
  }
  try {
    const body = await json(req);
    if (!models.includes(body.model)) return send(400, { error: { message: '请选择 demo-chat 或 demo-code。' } });
    const message = { role: 'assistant', ...reply(body) };
    const finish_reason = message.tool_calls ? 'tool_calls' : 'stop';
    const header = { id: 'chatcmpl-demo', model: body.model, created: Math.floor(Date.now() / 1000) };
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
    send(400, { error: { message: '请发送 OpenAI Chat Completions 格式的请求。' } });
  }
});

function isMain() {
  if (!process.argv[1]) return false;
  try {
    return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return resolve(process.argv[1]) === fileURLToPath(import.meta.url);
  }
}

if (isMain()) {
  server.on('error', error => {
    console.error('无法启动演示服务，请检查本机端口 19981。', error.code);
    process.exitCode = 1;
  });
  server.listen(19981, '127.0.0.1', () => {
    console.log('Liny 本地演示 · http://127.0.0.1:19981/v1 · 固定剧本，无需密钥 · Ctrl+C 停止');
    console.log('1. demo-chat · 问答 · ' + ask);
    console.log('2. demo-code · 编辑 · 手动合并 · ' + edit);
  });
}
