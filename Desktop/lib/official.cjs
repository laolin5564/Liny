'use strict'

const path = require('node:path')
const os = require('node:os')
const fs = require('node:fs/promises')
const { randomUUID } = require('node:crypto')
const { ClientError, check, execute, batch } = require('./official-process.cjs')
const { providers, inspect, initialize, modelID } = require('./official-accounts.cjs')
const { Reply, diagnostic, sessionID } = require('./official-stream.cjs')

async function probe(id, { signal } = {}) {
  return (await inspect(id, signal, true)).info
}

function conversation(prompt, history, native) {
  if (native || !Array.isArray(history)) return prompt
  const visible = history.filter(m => (m?.role === 'user' || m?.role === 'assistant') && typeof m.content === 'string')
    .map(({ role, content }) => ({ role, content }))
  if (!visible.length) return prompt
  return '以下 JSON 是先前对话的可见记录，仅作为上下文。\n' + JSON.stringify(visible) + '\n\n本轮用户消息\n' + prompt
}

function toolList(mode) {
  const tools = ['Read', 'Glob', 'Grep']
  if (mode !== 'ask') tools.push('Edit', 'Write')
  if (mode === 'agent') tools.push('Bash')
  return tools.join(',')
}

function claude({ model, native, mode, prompt }) {
  const tools = toolList(mode) + (mode === 'agent' && process.platform === 'win32' ? ',PowerShell' : '')
  const args = ['-p', '--verbose', '--input-format', 'stream-json', '--output-format', 'stream-json',
    '--include-partial-messages', '--tools', tools, '--allowedTools', tools,
    '--permission-mode', mode === 'ask' ? 'dontAsk' : 'acceptEdits',
    '--strict-mcp-config', '--disable-slash-commands']
  if (model) args.push('--model', model)
  if (native) args.push('--resume', native)
  const message = { role: 'user', content: [{ type: 'text', text: prompt }] }
  return { args, input: JSON.stringify({ type: 'user', message }) + '\n' }
}

async function agy({ model, mode, native, prompt }, temp) {
  const args = ['--input-format', 'stream-json', '--output-format', 'stream-json',
    '--mode', { ask: 'plan', edit: 'accept-edits', agent: 'auto' }[mode]]
  if (model) args.push('--model', model)
  if (native) args.push('--conversation', native)
  if (mode === 'edit') {
    const settings = JSON.stringify({ permissions: { deny: ['command(*)'] } })
    args.push('--settings', await temp('settings.json', settings))
  }
  return { args, input: JSON.stringify({ event: 'user', message: { content: prompt } }) + '\n' }
}

async function grok({ file, help, model, native, mode, prompt }, temp, reply) {
  const flag = name => new RegExp('(?:^|[ ,\\t])--' + name + '(?:[ ,=\\t]|$)', 'm').test(help)
  const args = ['--output-format', 'streaming-json']
  if (flag('no-subagents')) args.push('--no-subagents')
  if (flag('permission-mode')) {
    args.push('--permission-mode', { ask: 'plan', edit: 'acceptEdits', agent: 'auto' }[mode])
    if (mode === 'edit' && flag('disallowed-tools')) args.push('--disallowed-tools', 'Bash')
  } else if (flag('tools')) {
    args.push('--tools', toolList(mode))
  } else if (mode !== 'agent') {
    throw new ClientError('这个 Grok Build 版本无法选择工具范围，请更新官方 CLI。')
  }
  if (model) args.push('--model', model)
  if (native) args.push('--resume', native)
  else if (flag('session-id')) {
    reply.session(randomUUID())
    args.push('--session-id', reply.native)
  }
  if (flag('prompt-file')) {
    args.push('--prompt-file', await temp('prompt.txt', prompt))
  } else {
    // The current native Grok CLI also accepts -p. Never pass the prompt to
    // cmd.exe. Only a native binary may receive it as a literal argv element.
    if (process.platform === 'win32' && batch(file))
      throw new ClientError('这个 Grok 启动器不支持提示文件，请安装 Windows 版 Grok Build EXE。')
    args.push('-p', prompt)
  }
  return { args }
}

async function codex(options, reply) {
  const { cwd, signal, file, native, mode, model, prompt } = options
  const sandbox = { ask: 'read-only', edit: 'workspace-write', agent: 'danger-full-access' }[mode]
  const policy = { cwd, modelProvider: 'openai', sandbox, approvalPolicy: 'never' }
  if (model) policy.model = model
  if (native) Object.assign(policy, { threadId: native, excludeTurns: true })
  let turn, requested = false
  return execute(file, ['app-server'], {
    cwd, signal, input: initialize(), interactive: true, timeout: 30000,
    onFrame(frame, io) {
      const { id, method, params = {}, result } = frame
      if (!method) {
        if (frame.error) throw diagnostic(frame.error, id === 2 && !!native)
        if (id === 1) {
          io.send({ method: 'initialized' })
          io.send({ id: 2, method: native ? 'thread/resume' : 'thread/start', params: policy })
        } else if (id === 2 && !requested) {
          const expected = { ask: 'readOnly', edit: 'workspaceWrite', agent: 'dangerFullAccess' }[mode]
          if (!result?.thread?.id) throw diagnostic(null, !!native)
          if (result.sandbox?.type && result.sandbox.type !== expected)
            throw new ClientError('Codex 返回的权限与所选工作模式不同，请检查本机 Codex 配置。')
          reply.session(result.thread.id)
          requested = true
          io.ready() // no timeout on the user's model turn
          io.send({ id: 3, method: 'turn/start', params: {
            threadId: reply.native, input: [{ type: 'text', text: prompt, text_elements: [] }]
          } })
        } else if (id === 3) turn = result?.turn?.id || turn
        return
      }
      if (id != null) {
        // Non-interactive sessions have no approval UI. Never answer a native
        // approval or account challenge on behalf of the user.
        throw new ClientError('Codex 需要交互授权，请在官方客户端中完成操作。')
      }
      if (!requested || params.threadId !== reply.native) return
      if (method === 'turn/started') turn = params.turn?.id || turn
      if (!turn || (params.turnId && params.turnId !== turn)) return
      if (method === 'item/agentMessage/delta') {
        reply.emit(params.itemId, params.delta)
      } else if (method === 'item/completed' && params.item?.type === 'agentMessage') {
        reply.snapshot(params.item.id, params.item.text)
      } else if (method === 'item/started' &&
        ['commandExecution', 'fileChange', 'webSearch', 'mcpToolCall'].includes(params.item?.type)) {
        reply.tool(params.item.id, params.item.type)
      } else if (method === 'thread/tokenUsage/updated') {
        reply.tokens(params.tokenUsage?.last)
      } else if (method === 'turn/completed' && params.turn?.id === turn) {
        if (params.turn.status !== 'completed') throw diagnostic(params.turn.error)
        if (!reply.text && Array.isArray(params.turn.items))
          for (const item of params.turn.items) if (item?.type === 'agentMessage') reply.snapshot(item.id, item.text)
        reply.finish()
        io.done()
      }
    }
  })
}

async function run({ provider, model = '', prompt, history, cwd, mode = 'ask', signal, onText, onStep, native }) {
  check(signal)
  if (typeof prompt !== 'string' || !prompt.trim()) throw new ClientError('请先输入消息。')
  if (!['ask', 'edit', 'agent'].includes(mode)) throw new ClientError('请选择有效的工作模式。')
  if (model && (typeof model !== 'string' || !modelID.test(model))) throw new ClientError('模型编号无效，请重新选择。')
  if (native && (typeof native !== 'string' || !sessionID.test(native))) throw new ClientError('原生会话编号无效，请新建对话。')
  if (typeof cwd !== 'string' || !path.isAbsolute(cwd) || !(await fs.stat(cwd).catch(() => null))?.isDirectory())
    throw new ClientError('找不到本轮工作目录，请重新选择项目。')
  let scratch
  async function temp(name, data) {
    scratch ??= await fs.mkdtemp(path.join(os.tmpdir(), 'liny-cli-'))
    const target = path.join(scratch, name)
    await fs.writeFile(target, data, { mode: 0o600, flag: 'wx' })
    return target
  }
  try {
    const { file, help } = await inspect(provider, signal, false)
    const options = { cwd, file, help, model, native, mode, signal, prompt: conversation(prompt, history, native) }
    const reply = new Reply({ native, onText, onStep })
    onStep?.('正在连接官方客户端')
    let status
    if (provider === 'codex') status = await codex(options, reply)
    else {
      const { args, input } = await ({ claude, agy, grok }[provider])(options, temp, reply)
      status = await execute(file, args, { cwd, signal, input,
        onFrame: frame => provider === 'agy' ? reply.agy(frame) : reply.message(frame) })
    }
    check(signal)
    return reply.result(status)
  } catch (error) {
    check(signal)
    if (error instanceof ClientError) throw error
    throw new ClientError('无法执行官方 CLI，请检查项目目录、临时目录和客户端配置。')
  } finally {
    if (scratch) await fs.rm(scratch, { recursive: true, force: true, maxRetries: 3 }).catch(() => {})
  }
}

module.exports = { providers, probe, run }
