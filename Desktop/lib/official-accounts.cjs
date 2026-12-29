'use strict'

const { ClientError, check, executable, execute } = require('./official-process.cjs')
const { verifyHome, codexQuota } = require('./accounts.cjs')

const providers = [
  { id: 'claude', title: 'Claude Code', subtitle: 'Anthropic · Claude 账号' },
  { id: 'codex', title: 'Codex · ChatGPT', subtitle: 'OpenAI · ChatGPT 账号' },
  { id: 'agy', title: 'Google Antigravity', subtitle: 'Google · Gemini' },
  { id: 'grok', title: 'Grok Build', subtitle: 'Grok · 官方账号' }
]
const login = {
  claude: '请先在终端运行 claude auth login 并使用 Claude 账号登录。',
  codex: '请先在终端运行 codex login 并使用 ChatGPT 账号登录。',
  agy: '请先在终端运行 agy login 并使用 Google 账号登录。',
  grok: '请先在终端运行 grok login 并使用官方账号登录。'
}
const modelID = /^[a-z0-9][\w.+:/-]*(?:\[1m\])?$/i
const signedOut = /not (?:authenticated|signed in|logged in)|please (?:log ?in|sign ?in)|(?:signed|logged)[_ -]out|authentication (?:required|failed)|unauthenticated|invalid_grant|unauthorized|(?:session|sign-in|login|token) (?:has )?expired|login[_ -]required|未登录|登录已失效/i
const keyMode = /(?:logged in|signed in|authenticated) (?:using|with|via) (?:an? )?(?:[\w.-]+ )?api[_ -]?key|auth(?:entication)?(?: mode| method)?\s*[:=]\s*api[_ -]?key|\bgemini api key\b/i
const knownPlans = {
  claude: ['Pro', 'Max', 'Team', 'Enterprise'],
  codex: ['Free', 'Go', 'Plus', 'Pro', 'ProLite', 'ProMax', 'Team', 'Business', 'Enterprise', 'Edu',
    'Self_Serve_Business_ProLite', 'Self_Serve_Business_Usage_Based', 'Enterprise_Cb', 'Enterprise_Ub'],
  grok: ['Free', 'Plus', 'Premium', 'Super', 'Ultra', 'SuperGrok', 'SuperGrok Heavy', 'Hobby', 'Start',
    'Pro', 'Pro+', 'Team', 'Teams', 'Business', 'Enterprise']
}

function authError(id, state) {
  const info = { key: '当前使用 API 密钥。', signedOut: '账号未登录或登录已过期。', unknown: '暂时无法确认官方账号登录。' }
  return new ClientError(info[state] + login[id], state)
}
// A plain "codex login" would sign in to the default account. These messages
// also reach phones, so point to the desktop command without including a path.
function accountError(error, home) {
  if (home === undefined || !error.authState || !error.message.includes(login.codex)) return error
  return new ClientError(error.message.replace(login.codex,
    '请在电脑的「模型与设置」中复制该账号的登录命令，在终端登录后刷新。'), error.authState)
}
function verify(id, raw) {
  if (keyMode.test(raw)) throw authError(id, 'key')
  if (signedOut.test(raw)) throw authError(id, 'signedOut')
}
function validPlan(id, plan) {
  if (typeof plan !== 'string') return ''
  return (knownPlans[id].find(s => s.toLowerCase() === plan.toLowerCase()) || '').replaceAll('_', ' ')
}
function models(report, rows, preferred) {
  const unique = new Map()
  for (const [id, title, supportsFast] of rows) {
    if (typeof id !== 'string' || !modelID.test(id) || unique.has(id)) continue
    const label = typeof title === 'string' && /^[\p{L}\p{N}][\p{L}\p{N} ()._+\[\]/:-]*$/u.test(title) ? title : id
    unique.set(id, { id, title: label, ...(typeof supportsFast === 'boolean' && { supportsFast }) })
  }
  report.models = [...unique.values()]
  report.defaultModel = unique.has(preferred) ? preferred : (report.models[0]?.id || '')
}
function json(raw) {
  try { return JSON.parse(raw.slice(raw.indexOf('{'), raw.lastIndexOf('}') + 1)) || {} }
  catch { return {} }
}
async function optional(fn) {
  try { return await fn() } catch (e) {
    if (e.name === 'AbortError' || e.authState) throw e
    return null
  }
}
function commands(raw) {
  // In older Grok versions an unknown subcommand is a chat prompt.
  const result = new Set()
  let section = false, indent
  for (const line of raw.split(/\r?\n/)) {
    if (!section) { section = /^(?:available )?commands:$/i.test(line.trim()); continue }
    if (!line.trim()) continue
    const n = line.search(/\S/)
    if (!n) break
    indent ??= n
    if (n === indent) result.add(line.trim().split(/\s+/)[0])
  }
  return result
}
const clean = raw => raw.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, '')
function checker(file, signal, home) {
  return async (args, timeout = 9000) => {
    const { code, stdout, stderr } = await execute(file, args, { signal, timeout, home })
    return { code, stdout: clean(stdout), raw: clean(stdout + '\n' + stderr) }
  }
}

async function claude(info, query, file, signal, probing) {
  const reply = await query(['auth', 'status'])
  const account = json(reply.stdout)
  if (account.loggedIn === false) throw authError('claude', 'signedOut')
  if (/^api[_-]?key(?:_helper)?$/i.test(account.authMethod)) throw authError('claude', 'key')
  if (reply.code !== 0 || !account.loggedIn || account.authMethod !== 'claude.ai' || account.apiProvider !== 'firstParty') {
    verify('claude', reply.raw)
    throw authError('claude', 'unknown')
  }
  info.authState = 'official'
  info.plan = validPlan('claude', account.subscriptionType)
  if (!probing) return
  // This is a protocol initialization only. It has no user message.
  const request = { type: 'control_request', request_id: 'liny-menu', request: { subtype: 'initialize', hooks: {} } }
  await optional(() => execute(file, ['-p', '--verbose', '--input-format', 'stream-json', '--output-format',
    'stream-json', '--no-session-persistence', '--strict-mcp-config', '--disable-slash-commands',
    '--setting-sources', 'user', '--tools', ''], {
    signal, input: request, interactive: true, timeout: 7000,
    onFrame(frame, io) {
      const reply = frame.response
      if (frame.type !== 'control_response' || reply?.request_id !== request.request_id) return
      const rows = reply.response?.models
      if (reply.subtype === 'success' && Array.isArray(rows)) {
        const entries = rows.map(m => {
          const model = m?.resolvedModel || m?.value
          if (!/^claude-/.test(model)) return []
          return [model, m?.value === 'default' ? model : m?.displayName]
        })
        models(info, entries, rows.find(m => m?.value === 'default')?.resolvedModel)
      }
      io.done()
    }
  }))
}

const initialize = () => ({
  id: 1, method: 'initialize',
  params: { clientInfo: { name: 'liny', title: 'Liny', version: '1.0.0' }, capabilities: { experimentalApi: true } }
})

function readCodexAccount(io) {
  io.send({ method: 'initialized' })
  io.send({ id: 2, method: 'account/read', params: { refreshToken: false } })
}

function checkCodexAccount(info, { result, error }) {
  if (error) {
    verify('codex', error.message || '')
  } else {
    const account = result?.account
    if (account === null) throw authError('codex', 'signedOut')
    if (account?.type === 'apiKey') throw authError('codex', 'key')
    if (account?.type && account.type !== 'chatgpt') throw authError('codex', 'unknown')
    if (account?.type === 'chatgpt') {
      info.authState = 'official'
      info.plan = validPlan('codex', account.planType)
    }
  }
  if (info.authState !== 'official') throw authError('codex', 'unknown')
}

// app-server uses camelCase. The bundled CLI catalog uses snake_case.
// An old CLI with no tier metadata doesn't establish lack of support.
function codexFastSupport(item) {
  const tiers = item.serviceTiers ?? item.service_tiers
  const speeds = item.additionalSpeedTiers ?? item.additional_speed_tiers
  if (Array.isArray(tiers)) return tiers.some(t => t?.id === 'priority')
  if (Array.isArray(speeds)) return speeds.includes('fast')
  return undefined
}

async function codex(info, query, file, signal, probing, { home, quota }) {
  const status = await query(['login', 'status'])
  verify('codex', status.raw)
  // Older clients may lack account/read. Use login status as a fallback, but
  // honor an explicit app-server account on both the settings and send paths.
  if (status.code === 0 && /^\s*logged in (?:using|with|via) chatgpt\b/im.test(status.raw)) info.authState = 'official'
  // Sending completes the check inside the app-server that owns the turn.
  if (!probing) return
  const pages = new Set(), found = []
  let preferred, pendingId = 1, readingQuota = false
  await optional(() => execute(file, ['app-server'], {
    signal, home, input: initialize(), interactive: true, timeout: quota ? 15000 : 9000,
    onFrame(frame, io) {
      if (frame.method || frame.id !== pendingId) return
      if (readingQuota) {
        // Optional metadata. Its absence says nothing about the login.
        info.quota = frame.error ? null : codexQuota(frame.result)
        return io.done()
      }
      if (frame.error) {
        verify('codex', frame.error.message || '')
        return io.done()
      }
      pendingId++
      if (frame.id === 1) {
        readCodexAccount(io)
      } else if (frame.id === 2) {
        checkCodexAccount(info, frame)
        io.send({ id: pendingId, method: 'model/list', params: {} })
      } else {
        const { data, nextCursor } = frame.result || {}
        if (Array.isArray(data)) for (const item of data) {
          if (!item || item.hidden) continue
          const model = item.model || item.id
          if (item.isDefault) preferred = model
          found.push([model, item.displayName, codexFastSupport(item)])
        }
        models(info, found, preferred)
        if (typeof nextCursor !== 'string' || !nextCursor || pages.has(nextCursor)) {
          if (!quota) return io.done()
          readingQuota = true
          return io.send({ id: pendingId, method: 'account/rateLimits/read', params: {} })
        }
        pages.add(nextCursor)
        io.send({ id: pendingId, method: 'model/list', params: { cursor: nextCursor } })
      }
    }
  }))
  if (info.authState !== 'official') throw authError('codex', 'unknown')
  if (!info.models.length) {
    const list = await optional(() => query(['debug', 'models', '--bundled']))
    const rows = list?.code === 0 && json(list.stdout).models
    if (Array.isArray(rows)) models(info, rows.filter(m => m?.visibility === 'list').map(m => [m.slug, m.display_name, codexFastSupport(m)]))
  }
}

const agyNetwork = /timeout|timed out|network|connection|deadline exceeded|no such host|temporary failure in name resolution|ENOTFOUND|EAI_AGAIN|bad gateway|service unavailable/i
async function agy(info, query, probing) {
  const help = await optional(() => query(['login', '--help']))
  if (help?.code === 0 && /^\s*--status(?:\s|$)/m.test(help.raw)) {
    const status = await optional(() => query(['login', '--status']))
    if (status) {
      verify('agy', status.raw)
      if (status.code === 1 && !agyNetwork.test(status.raw)) throw authError('agy', 'signedOut')
      if (status.code === 0) info.authState = 'official'
    }
  }
  if (!probing && info.authState === 'official') return
  const reply = await query(['models'], 30000)
  verify('agy', reply.raw)
  if (/\bagy login\b|\b(?:status|http)[: =]+401\b/i.test(reply.raw)) throw authError('agy', 'signedOut')
  if (reply.code !== 0) throw new ClientError('读取 Antigravity 模型失败，请检查网络。')
  const rows = reply.raw.split(/\r?\n/).map(line => line.trim().match(/^[* -]*(gemini-[\w.+-]+)(?:\s+(.+))?$/i))
  models(info, rows.filter(Boolean).map(m => [m[1], m[2]]))
  if (!info.models.length) throw new ClientError('Antigravity 暂未返回 Gemini 模型。')
}

function grokIdentity(info, reply, usage = false) {
  if (!reply) return
  verify('grok', reply.raw)
  const data = json(reply.raw)
  if (data.authenticated === false || data.loggedIn === false) throw authError('grok', 'signedOut')
  if (/^api[_-]?key$/i.test(data.authMethod)) throw authError('grok', 'key')
  if (reply.code !== 0) return
  const oauth = (data.authenticated === true || data.loggedIn === true) && data.authMethod === 'oauth'
  const marker = /^\s*(?:(?:logged in|authenticated) (?:using|with|via)|auth(?:entication)?(?: mode| method)?\s*:)\s+(?:Grok\s+)?OAuth\b/im
  if (oauth || marker.test(reply.raw) || (usage && data.status === 'ok' &&
      (Number.isFinite(data.usedPercent) || Number.isFinite(data.remainingRequests)))) {
    info.authState = 'official'
    info.plan = validPlan('grok', data.plan) || info.plan
  }
}

async function grok(info, query) {
  const help = await query(['--help'])
  const supported = commands(help.raw)
  if (help.code !== 0 || !supported.has('models')) throw new ClientError('未找到 Grok Build 的模型查询命令，请检查 CLI 版本。')
  if (supported.has('auth')) {
    const auth = await optional(() => query(['auth', '--help']))
    if (auth?.code === 0 && commands(auth.raw).has('status')) grokIdentity(info, await optional(() => query(['auth', 'status'])))
  }
  if (supported.has('usage') && !info.plan) grokIdentity(info, await optional(() => query(['usage', '--json'])), true)
  const reply = await query(['models'])
  grokIdentity(info, reply)
  if (reply.code !== 0) throw new ClientError('无法读取 Grok Build 模型，请检查登录和网络。')
  const rows = reply.raw.split(/\r?\n/).map(line => line.match(/^\s*[*-]?\s*(grok[\w.+-]+)(?:\s+\(default\))?\s*$/i))
  const entries = rows.filter(Boolean).map(m => [m[1]])
  models(info, entries, reply.raw.match(/default model:\s*(grok[\w.+-]+)/i)?.[1])
  if (!info.models.length) throw new ClientError('Grok Build 暂未返回可用模型。')
  return help.raw
}

async function inspect(id, signal, probing, { home, quota } = {}) {
  check(signal)
  const provider = providers.find(p => p.id === id)
  if (!provider) throw new ClientError('不支持该官方客户端。')
  const info = { id, title: provider.title, available: false, authState: 'unknown', plan: '', version: '',
    message: '', models: [], defaultModel: '' }
  try {
    if (home !== undefined) {
      if (id !== 'codex') throw new ClientError('只有 Codex 支持独立账号目录。')
      await verifyHome(home)
    }
    const file = await executable(id, signal), query = checker(file, signal, home)
    if (probing) {
      const version = await optional(() => query(['--version']))
      info.version = version?.raw.match(/\b\d+\.\d+\.\d+\b/)?.[0] || ''
    }
    let help = ''
    if (id === 'claude') await claude(info, query, file, signal, probing)
    if (id === 'codex') await codex(info, query, file, signal, probing, { home, quota })
    if (id === 'agy') await agy(info, query, probing)
    if (id === 'grok') help = await grok(info, query)
    check(signal)
    if (id === 'codex' && !probing) return { info, file, help }
    info.available = true
    info.message = info.authState === 'official'
      ? (info.plan ? info.plan + ' 已登录。' : '官方账号已登录。')
      : '可读取模型目录，当前 CLI 未提供明确的登录状态。'
    return { info, file, help }
  } catch (error) {
    const e = accountError(error, home)
    if (e.name === 'AbortError' || !probing) throw e
    if (e instanceof ClientError && e.authState) {
      info.authState = e.authState
      info.plan = ''
    }
    info.message = e instanceof ClientError ? e.message : '无法读取官方客户端，请检查安装和网络。'
    return { info }
  }
}

module.exports = { providers, inspect, accountError,initialize, readCodexAccount, checkCodexAccount, modelID, signedOut }
