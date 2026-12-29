'use strict'

const { ClientError } = require('./official-process.cjs')
const { signedOut } = require('./official-accounts.cjs')

const sessionID = /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i

// Keep CLI diagnostics, tool arguments, shell output, raw RPC frames, reasoning
// and billing metadata out of the renderer and out of persisted messages.
function diagnostic(raw, resume = false) {
  const text = typeof raw === 'string' ? raw : JSON.stringify(raw) || ''
  if (signedOut.test(text) || /authentication_error|invalid api key|please run \/login/i.test(text))
    return new ClientError('登录已失效，请在官方 CLI 重新登录并刷新连接。')
  if (/usage limit|rate.?limit|quota exceeded|out of extra usage|hit your limit/i.test(text))
    return new ClientError('当前账号已达到用量限制，请在官方客户端查看可用额度。')
  if (/model.*(?:not available|does not exist|not found)|invalid model/i.test(text))
    return new ClientError('这个模型暂时不可用，请刷新模型目录并重新选择。')
  if (resume || /session not found|no conversation found|cannot resume|unable to resume/i.test(text))
    return new ClientError('无法恢复官方客户端的原会话，请检查登录账号和项目目录，或新建对话。')
  if (/unknown (?:option|argument|flag)|unrecognized (?:option|argument)|invalid choice|unexpected argument/i.test(text))
    return new ClientError('这个 CLI 版本不支持当前命令参数，请更新官方 CLI。')
  if (/permission denied|access denied|not permitted|operation not allowed/i.test(text))
    return new ClientError('官方客户端未获操作权限，请检查工作模式和项目目录权限。')
  if (/connection (?:failed|reset|refused)|econnreset|network|timed? ?out|overloaded/i.test(text))
    return new ClientError('官方客户端暂时无法连接服务，请检查网络。')
  return new ClientError('官方客户端未完成本轮，请检查登录、模型、用量和 CLI 版本。')
}

const tools = {
  bash: '运行命令', powershell: '运行命令', commandexecution: '运行命令', run_command: '运行命令', shell: '运行命令',
  filechange: '更新文件', write: '写入文件', edit: '编辑文件', edit_file: '编辑文件',
  write_to_file: '写入文件', write_file: '写入文件', replace_file_content: '编辑文件',
  read: '读取文件', read_file: '读取文件', view_file: '读取文件',
  glob: '查找文件', grep: '搜索项目', grep_search: '搜索项目', find_by_name: '查找文件',
  websearch: '搜索网页', web_search: '搜索网页', search_web: '搜索网页',
  webfetch: '读取网页', mcptoolcall: '调用 MCP 工具'
}
const count = n => Number.isSafeInteger(n) && n > 0 ? n : 0

class Reply {
  constructor({ native, onText, onStep }) {
    this.native = native || ''
    this.onText = onText
    this.onStep = onStep
    this.text = ''
    this.blocks = new Map()
    this.calls = new Set()
    this.usage = { inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0 }
    this.current = ''
    this.complete = false
  }
  session(id) {
    if (!id) return
    if (typeof id !== 'string' || !sessionID.test(id)) throw new ClientError('官方客户端返回了无效的会话编号。')
    if (this.native && id !== this.native) throw new ClientError('官方客户端返回了其他会话，本轮已停止。')
    this.native = id
  }
  emit(key, delta) {
    if (typeof delta !== 'string' || !delta) return
    const prior = this.blocks.get(key) || ''
    this.blocks.set(key, prior + delta)
    if (!prior && this.text && !this.text.endsWith('\n') && !delta.startsWith('\n')) delta = '\n\n' + delta
    this.text += delta
    this.onText?.(delta)
  }
  snapshot(key, value) {
    if (typeof value !== 'string' || !value.trim()) return
    const prior = this.blocks.get(key) || ''
    // Protocols send complete assistant messages after streaming the same
    // content, then often include it a third time in the terminal result.
    if (prior && !value.startsWith(prior)) return
    if (this.text.trimEnd().endsWith(value.trimEnd())) return
    this.emit(key, value.slice(prior.length))
  }
  tool(key, name) {
    if (key && this.calls.has(key)) return
    if (key) this.calls.add(key)
    const label = tools[String(name || '').toLowerCase()]
    this.onStep?.(typeof label === 'string' ? label : '使用项目工具')
  }
  tokens(usage = {}) {
    if (!usage) return
    this.usage.inputTokens += count(usage.input_tokens ?? usage.inputTokens)
    this.usage.outputTokens += count(usage.output_tokens ?? usage.outputTokens)
    this.usage.cachedTokens += count(usage.cache_read_input_tokens ?? usage.cachedInputTokens ?? usage.cache_read_tokens ?? usage.cached_input_tokens)
    this.usage.writeTokens += count(usage.cache_creation_input_tokens ?? usage.cacheWriteInputTokens ?? usage.cache_write_input_tokens)
  }
  finish(result) {
    this.complete = true
    const answer = result?.result ?? result?.response
    if (typeof answer === 'string' && answer.trim() && !this.text.trimEnd().endsWith(answer.trimEnd())) {
      if (this.text && answer.startsWith(this.text)) this.emit(this.current || 'answer', answer.slice(this.text.length))
      else this.snapshot('answer', answer)
    }
    this.tokens(result?.usage)
  }
  // Claude Code's message / tool / result layout.
  message(frame) {
    if (frame.parent_tool_use_id) return
    this.session(frame.session_id)
    if (frame.type === 'stream_event') {
      const e = frame.event
      if (e?.type === 'message_start') this.current = e.message?.id || 'reply-' + this.blocks.size
      if (e?.type === 'content_block_start' && e.content_block?.type === 'tool_use')
        this.tool(e.content_block.id, e.content_block.name)
      if (e?.type === 'content_block_delta' && e.delta?.type === 'text_delta')
        this.emit(this.current || 'answer', e.delta.text)
    } else if (frame.type === 'assistant' || (frame.type === 'message' && frame.message?.role === 'assistant')) {
      if (frame.error) throw diagnostic(frame.error)
      const content = frame.message?.content
      const key = frame.message?.id || this.current || 'reply-' + this.blocks.size
      if (typeof content === 'string') this.snapshot(key, content)
      if (Array.isArray(content)) {
        this.snapshot(key, content.filter(c => c?.type === 'text' && typeof c.text === 'string').map(c => c.text).join('\n'))
        for (const part of content) if (part?.type === 'tool_use') this.tool(part.id, part.name)
      }
    } else if (frame.type === 'tool_use' || frame.type === 'tool_call') {
      this.tool(frame.id, frame.name)
    } else if (frame.type === 'result') {
      if (frame.is_error || frame.error || (frame.subtype && frame.subtype !== 'success')) throw diagnostic(frame)
      this.finish(frame)
    } else if (frame.type === 'error') throw diagnostic(frame)
  }
  // Grok Build reports text, reasoning and how it ended, but not its tools.
  // Only new reasoning marks where the next message starts. It is never shown.
  grok(frame) {
    if (frame.type === 'thought') this.current = ''
    else if (frame.type === 'text') {
      if (typeof frame.data !== 'string' || (!this.current && !frame.data.trim())) return
      this.current ||= 'message-' + this.blocks.size
      this.emit(this.current, frame.data)
    } else if (frame.type === 'end') {
      this.session(frame.sessionId)
      const reason = String(frame.stopReason ?? '').toLowerCase().replace(/[^a-z]/g, '')
      if (reason === 'cancelled') throw new ClientError('Grok 想执行一步需要确认的操作，后台运行时无法确认，本轮已停止。')
      if (reason && reason !== 'endturn') throw diagnostic(frame.stopReason)
      this.finish(frame)
    } else this.message(frame)
  }
  agy(frame) {
    this.session(frame.conversation_id)
    if (frame.event === 'step_update') {
      const step = frame.step_update || {}
      this.session(step.conversation_id)
      if (step.step_type === 'agent_response') this.emit('step-' + step.step_index, step.text_delta)
      if (step.step_type === 'tool') this.tool('step-' + step.step_index, step.tool_name || step.tool_info?.name)
    } else if (frame.event === 'result') {
      const result = frame.result
      if (result?.status !== 'SUCCESS' || result?.error) throw diagnostic(result)
      this.session(result.conversation_id)
      this.finish(result)
    } else if (frame.event === 'error') throw diagnostic(frame)
  }
  result({ code, stderr }) {
    if (code !== 0 || !this.complete) throw diagnostic(stderr)
    if (!this.text.trim()) throw new ClientError('官方客户端已结束，但没有返回可显示的答复。')
    return { text: this.text, ...(this.native ? { native: this.native } : {}), usage: this.usage }
  }
}

module.exports = { Reply, diagnostic, sessionID }
