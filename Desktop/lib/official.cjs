'use strict'

const path = require('node:path')
const os = require('node:os')
const fs = require('node:fs/promises')
const { randomUUID } = require('node:crypto')
const { ClientError, check, execute, batch } = require('./official-process.cjs')
const { providers, inspect, accountError, initialize, readCodexAccount, checkCodexAccount, modelID } = require('./official-accounts.cjs')
const { Reply, diagnostic, sessionID } = require('./official-stream.cjs')

// home selects one Codex account. undefined keeps the client's own default.
async function probe(id, { signal, home, quota } = {}) {
  return (await inspect(id, signal, true, { home, quota })).info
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

function claude({ model, native, mode, prompt, images }) {
  const tools = toolList(mode) + (mode === 'agent' && process.platform === 'win32' ? ',PowerShell' : '')
  const args = ['-p', '--verbose', '--input-format', 'stream-json', '--output-format', 'stream-json',
    '--include-partial-messages', '--tools', tools, '--allowedTools', tools,
    '--permission-mode', mode === 'ask' ? 'dontAsk' : 'acceptEdits',
    '--strict-mcp-config', '--disable-slash-commands']
  if (model) args.push('--model', model)
  if (native) args.push('--resume', native)
  const message = { role: 'user', content: [...images.map(url => ({ type: 'image', source: {type: 'base64', media_type: url.slice(5, url.indexOf(';')), data: url.split(',')[1]} })), { type: 'text', text: prompt }] }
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

// Grok Build's own names. A single unknown one keeps the CLI from starting.
const grokTools = { ask: 'read_file,list_dir,grep', edit: 'read_file,list_dir,grep,search_replace' }

async function grok({ file, help, model, native, mode, prompt }, temp, reply) {
  const flag = name => new RegExp('(?:^|[ ,\\t])--' + name + '(?:[ ,=\\t]|$)', 'm').test(help)
  const args = ['--output-format', 'streaming-json']
  if (flag('no-subagents')) args.push('--no-subagents')
  // The CLI does not enforce its permission modes without a terminal, so the
  // modes that must not run commands name the tools they may use.
  if (grokTools[mode]) {
    if (!flag('tools')) throw new ClientError('这个 Grok Build 版本无法选择工具范围，请更新官方 CLI。')
    args.push('--tools', grokTools[mode])
    if (mode === 'edit' && flag('allow')) args.push('--allow', 'Edit')
  }
  if (flag('permission-mode')) args.push('--permission-mode', { ask: 'plan', edit: 'acceptEdits', agent: 'auto' }[mode])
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

async function codex(options, reply, info) {
  const { cwd, signal, file, native, mode, model, prompt, codexFast, home } = options
  const sandbox = { ask: 'read-only', edit: 'workspace-write', agent: 'danger-full-access' }[mode]
  const policy = { cwd, modelProvider: 'openai', sandbox, approvalPolicy: 'never' }
  if (model) policy.model = model
  if (native) Object.assign(policy, { threadId: native, excludeTurns: true })
  let turn, pendingId = 1
  const early = []
  const usageTotals = new Set()
  function onTurn({ method, params }, io) {
    if (params.turnId != null && params.turnId !== turn) return
    if (method === 'item/agentMessage/delta') {
      reply.emit(params.itemId, params.delta)
    } else if (method === 'item/completed' && params.item?.type === 'agentMessage') {
      reply.snapshot(params.item.id, params.item.text)
    } else if (method === 'item/started' &&
      ['commandExecution', 'fileChange', 'webSearch', 'mcpToolCall'].includes(params.item?.type)) {
      reply.tool(params.item.id, params.item.type)
    } else if (method === 'thread/tokenUsage/updated') {
      // The total includes resumed turns. Use it only to identify replays,
      // since distinct model responses can have identical last counts.
      const { total, last } = params.tokenUsage || {}
      if (!last) return
      const fields = total && typeof total === 'object' ? Object.keys(total) : []
      if (fields.length) {
        const key = JSON.stringify(total, fields.sort())
        if (usageTotals.has(key)) return
        usageTotals.add(key)
      }
      reply.tokens(last)
    } else if (method === 'turn/completed' && params.turn?.id === turn) {
      if (params.turn.status !== 'completed') throw diagnostic(params.turn.error)
      if (Array.isArray(params.turn.items))
        for (const item of params.turn.items) if (item?.type === 'agentMessage') reply.snapshot(item.id, item.text)
      reply.finish()
      io.done()
    }
  }
  return execute(file, ['app-server'], {
    cwd, signal, home, input: initialize(), interactive: true, timeout: 30000,
    onFrame(frame, io) {
      const { id, method, params = {}, result } = frame
      if (!method) {
        if (pendingId == null || id !== pendingId) return
        if (frame.error && id !== 2) {
          if (id === 1) checkCodexAccount(info, frame)
          if (id === 4 && codexFast)
            throw new ClientError('ChatGPT 快速模式未能启动，请检查模型、账号或 Codex 版本，也可以切回标准速度。')
          throw diagnostic(frame.error, id === 3 && !!native)
        }
        if (id === 1) {
          pendingId = 2
          readCodexAccount(io)
        } else if (id === 2) {
          checkCodexAccount(info, frame)
          pendingId = 3
          io.send({ id: pendingId, method: native ? 'thread/resume' : 'thread/start', params: policy })
        } else if (id === 3) {
          const expected = { ask: 'readOnly', edit: 'workspaceWrite', agent: 'dangerFullAccess' }[mode]
          if (!result?.thread?.id) throw diagnostic(null, !!native)
          if (result.sandbox?.type && result.sandbox.type !== expected)
            throw new ClientError('Codex 返回的权限与所选工作模式不同，请检查本机 Codex 配置。')
          reply.session(result.thread.id)
          pendingId = 4
          io.ready() // no timeout on the user's model turn
          const params = { threadId: reply.native, input: [{ type: 'text', text: prompt, text_elements: [] }, ...options.images.map(url => ({ type: 'image', url }))] }
          // Override just this turn, including when resuming a fast CLI thread.
          if (typeof codexFast === 'boolean') params.serviceTierForTurn = codexFast ? 'priority' : 'default'
          io.send({ id: pendingId, method: 'turn/start', params })
        } else if (id === 4) {
          pendingId = null
          turn = result?.turn?.id
          if (!turn) throw diagnostic(null)
          for (const event of early) {
            onTurn(event, io)
            if (reply.complete) break
          }
          early.length = 0
        }
        return
      }
      if (id != null) {
        // Non-interactive sessions have no approval UI. Never answer a native
        // approval or account challenge on behalf of the user.
        throw new ClientError('Codex 需要交互授权，请在官方客户端中完成操作。')
      }
      if (params?.threadId !== reply.native) return
      // A resumed thread can replay older turns. Only turn/start identifies
      // ours, but its notifications may already have reached the pipe.
      if (turn) onTurn(frame, io)
      else if (pendingId === 4 && (params.turnId || method === 'turn/completed')) early.push(frame)
    }
  })
}

async function run({ provider, model = '', prompt, history, cwd, mode = 'ask', signal, onText, onStep, native, codexFast, home, images = [] }) {
  check(signal)
  if (images.length && !['codex', 'claude'].includes(provider)) throw new ClientError('此客户端不支持发送图片。')
  if (typeof prompt !== 'string' || !prompt.trim()) throw new ClientError('请先输入消息。')
  if (!['ask', 'edit', 'agent'].includes(mode)) throw new ClientError('请选择有效的工作模式。')
  if (model && (typeof model !== 'string' || !modelID.test(model))) throw new ClientError('模型编号无效，请重新选择。')
  if (provider === 'codex' && codexFast !== undefined && typeof codexFast !== 'boolean')
    throw new ClientError('快速模式选项无效。')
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
    const { file, help, info } = await inspect(provider, signal, false, { home })
    const options = { cwd, file, images, help, model, native, mode, signal, prompt: conversation(prompt, history, native) }
    const reply = new Reply({ native, onText, onStep })
    onStep?.('正在连接官方客户端')
    let status
    if (provider === 'codex') status = await codex({ ...options, codexFast, home }, reply, info)
    else {
      const { args, input } = await ({ claude, agy, grok }[provider])(options, temp, reply)
      status = await execute(file, args, { cwd, signal, input,
        onFrame: frame => reply[{ agy: 'agy', grok: 'grok' }[provider] || 'message'](frame) })
    }
    check(signal)
    return reply.result(status)
  } catch (error) {
    check(signal)
    if (error instanceof ClientError) throw accountError(error, home)
    throw new ClientError('无法执行官方 CLI，请检查项目目录、临时目录和客户端配置。')
  } finally {
    if (scratch) await fs.rm(scratch, { recursive: true, force: true, maxRetries: 3 }).catch(() => {})
  }
}

module.exports = { providers, probe, run }
