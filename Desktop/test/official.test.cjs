'use strict'

// A child-process integration fixture. Every CLI path is pinned before any
// invocation, even missing-client tests. No installed provider is executed.
const { test, before, after, beforeEach } = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const os = require('node:os')
const { run, probe, providers } = require('../lib/official.cjs')
const { directories, invocation, environment } = require('../lib/official-process.cjs')

const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'liny-cli-test ')))
const cwd = path.join(root, '项目 & test')
const windows = process.platform === 'win32'
const log = path.join(root, 'events.jsonl')
const key = id => 'LINY_' + id.toUpperCase() + '_CLI'
const pinned = id => path.join(root, id + (windows ? '.cmd' : ''))
const transcript = () => fs.existsSync(log) ? fs.readFileSync(log, 'utf8').trim().split('\n').map(line => JSON.parse(line)) : []
const prompt = '只回复“你好”。\n%test% & $HOME ; [ok]'
const history = [{ role: 'user', content: '先前的问题' }, { role: 'assistant', content: '先前的回答' },
  { role: 'system', content: 'PRIVATE_FIXTURE' }]

function fixture() {
  const fs = require('node:fs')
  const [id, ...args] = process.argv.slice(2)
  const command = args.join(' ')
  const scenario = process.env.FIXTURE_CASE
  const session = 'f571f908-e215-469c-9668-62cc88c3de90'
  const secret = 'PRIVATE_FIXTURE'
  const log = entry => fs.appendFileSync(process.env.FIXTURE_LOG, JSON.stringify({ id, ...entry }) + '\n')
  const send = obj => console.log(JSON.stringify(obj))
  const val = name => args.includes(name) ? args[args.indexOf(name) + 1] : ''
  const hold = () => setInterval(() => {}, 1000)
  const usage = { input_tokens: 8, output_tokens: 2, cache_read_tokens: 3, account: secret }
  if (process.env.OPENAI_API_KEY || process.env.ANTHROPIC_API_KEY || process.env.XAI_API_KEY || process.env.GEMINI_API_KEY)
    throw Error('Credentials inherited by CLI')
  log({ args, cwd: process.cwd() })
  console.error(secret)
  if (command === '--version') return console.log(id, '1.2.3', secret)
  if (id === 'claude' && command === 'auth status') {
    if (scenario === 'hang') return hold()
    if (scenario === 'unknown') return console.error('invalid output')
    if (scenario === 'signedOut') { process.exitCode = 1; return send({ loggedIn: false }) }
    return send({ loggedIn: true, apiProvider: 'firstParty', authMethod: scenario === 'key' ? 'api_key' : 'claude.ai',
      email: secret, subscriptionType: scenario === 'badplan' ? secret : 'max' })
  }
  if (id === 'codex' && command === 'login status') {
    if (scenario === 'key') return console.error('Logged in using an API key', secret)
    if (scenario === 'signedOut') return console.log('Not logged in')
    if (scenario === 'rpcOnly' || scenario === 'oldUnknown') return console.error('Unknown login status')
    return console.error('Logged in using ChatGPT', secret)
  }
  if (id === 'codex' && command === 'debug models --bundled' && scenario === 'bundledSpeeds')
    return send({ models: [{ slug: 'gpt-legacy', visibility: 'list', additional_speed_tiers: ['fast'] },
      { slug: 'gpt-standard', visibility: 'list', service_tiers: [] }] })
  if (id === 'agy') {
    if (command === 'login --help') return console.log(scenario === 'unknown' ? 'Options:' : 'Options:\n  --status   Login check')
    if (command === 'login --status') {
      if (scenario === 'key') return console.log('Gemini API key', secret)
      if (scenario === 'signedOut') { process.exitCode = 1; return console.error('Not signed in') }
      if (scenario === 'dns') { process.exitCode = 1; return console.error('lookup test.invalid: no such host') }
      return console.log('Signed in as', secret)
    }
    if (command === 'models') return console.error('gemini-test Gemini Test\nother-provider Other')
  }
  if (id === 'grok') {
    if (command === '--help') {
      if (scenario === 'old') return console.log('Usage: grok PROMPT\nExamples:\n  models')
      if (scenario === 'native') return console.log('Commands:\n  models  Show models\nFlags:\n  --tools <list>\n  -p, --single <prompt>')
      console.log('Commands:\n  models  Show models\n  login  Log in')
      if (!['unknown', 'signedOut'].includes(scenario)) console.log('  auth  Auth\n  usage  Usage')
      return console.log('Flags:\n  --prompt-file <file>\n  --permission-mode <mode>\n  --session-id <id>\n  --no-subagents' +
        (scenario === 'noTools' ? '' : '\n  --tools <list>\n  --allow <rule>'))
    }
    if (command === 'auth --help') return console.log('Commands:\n  status  Read auth')
    if (command === 'auth status') return send({ authenticated: true, authMethod: scenario === 'key' ? 'apiKey' : 'oauth' })
    if (command === 'usage --json') return send({ status: 'ok', usedPercent: 55, plan: 'SuperGrok', email: secret })
    if (command === 'models') {
      if (scenario === 'signedOut') console.error('You are not authenticated. Token expired.')
      return console.log('Default model: grok-demo\n  * grok-demo (default)\n  grok-higher')
    }
  }
  function runText(prompt, sid) {
    log({ prompt, sid })
    if (scenario === 'broken') { console.error('unknown option', secret); process.exitCode = 1; return }
    if (scenario === 'mismatch') sid = '51561505-d333-45b1-a1af-159caaa55e23'
    if (id === 'agy') {
      send({ event: 'init', conversation_id: sid, init: { user: secret } })
      send({ event: 'step_update', step_update: { step_type: 'tool', step_index: 1,
        tool_info: { name: 'read_file', parameters: secret, output: secret } } })
      for (const text_delta of ['你', '好']) send({ event: 'step_update', step_update: {
        step_type: 'agent_response', text_delta, step_index: 2, conversation_id: sid } })
      return send({ event: 'result', result: { status: 'SUCCESS', response: '你好', usage, conversation_id: sid } })
    }
    if (id === 'grok' && scenario !== 'messages') {
      // As recorded from Grok 0.2.93, which reports neither its tools nor its usage.
      send({ type: 'thought', data: secret })
      send({ type: 'text', data: '\n' })
      for (const data of ['你', '好']) send({ type: 'text', data })
      if (scenario === 'steps') {
        send({ type: 'thought', data: secret })
        send({ type: 'text', data: '再见' })
      }
      if (scenario === 'failed') { send({ type: 'error', message: secret }); process.exitCode = 1; return }
      if (scenario === 'truncated') return
      const stopReason = { cancelled: 'Cancelled', tokens: 'MaxTokens' }[scenario] || 'EndTurn'
      return send({ type: 'end', stopReason, sessionId: sid, requestId: secret })
    }
    send({ type: 'system', subtype: 'init', session_id: sid, user: secret })
    send({ type: 'stream_event', event: { type: 'message_start', message: { id: 'answer' } } })
    send({ type: 'stream_event', event: { type: 'content_block_delta', delta: { type: 'thinking_delta', thinking: secret } } })
    send({ type: 'assistant', message: { content: [{ type: 'tool_use', id: 'read', name: 'Read', input: secret }] } })
    send({ type: 'user', message: { content: [{ type: 'tool_result', content: secret }] } })
    for (const text of ['你', '好']) {
      send({ type: 'stream_event', event: { type: 'content_block_delta', delta: { type: 'text_delta', text } } })
      if (scenario === 'streamHang') return hold()
    }
    send({ type: 'assistant', message: { id: 'answer', content: [{ type: 'thinking', text: secret }, { type: 'text', text: '你好' }] } })
    if (scenario !== 'truncated') send({ type: 'result', subtype: 'success', result: '你好', session_id: sid, usage })
  }
  if (id === 'grok') {
    const file = val('--prompt-file')
    const text = file ? fs.readFileSync(file, 'utf8') : val('-p')
    return runText(text, val('--session-id') || val('--resume') || session)
  }
  const input = require('node:readline').createInterface({ input: process.stdin })
  input.on('line', line => {
    const item = JSON.parse(line)
    log({ item })
    if (id === 'claude') {
      if (item.type === 'control_request') return send({ type: 'control_response', response: {
        request_id: item.request_id, subtype: 'success', response: {
          models: [{ value: 'default', resolvedModel: 'claude-opus-4-5' }], user: secret
        } } })
      return runText(item.message.content[0].text, val('--resume') || session)
    }
    if (id === 'agy') {
      if (val('--settings')) log({ settings: JSON.parse(fs.readFileSync(val('--settings'), 'utf8')) })
      return runText(item.message.content, val('--conversation') || session)
    }
    const respond = result => {
      send({ id: item.id, result })
      if (scenario === 'staleProbe' && !item.params?.cursor) {
        send({ id: item.id, result })
        if (item.method === 'model/list') send({ id: item.id, error: { message: 'Token expired' } })
      }
    }
    const notify = (method, params) => send({ method, params: { threadId: session, turnId: 't', ...params } })
    switch (item.method) {
      case 'initialize': return respond({ userAgent: secret })
      case 'account/read':
        if (scenario === 'old' || scenario === 'oldUnknown')
          return send({ id: item.id, error: { code: -32601, message: 'Method not found' } })
        if (scenario === 'rpcSignedOut') return respond({ account: null })
        if (scenario === 'rpcUnknown') return respond({ account: { type: 'other' } })
        if (scenario === 'rpcExpired') return send({ id: item.id, error: { message: 'Token expired' } })
        return respond({ account: { type: scenario === 'rpcKey' ? 'apiKey' : 'chatgpt', planType: 'pro', email: secret } })
      case 'model/list':
        if (scenario === 'bundledSpeeds') return respond({ data: [] })
        if (scenario === 'speeds') return respond({ data: [
          { model: 'gpt-fast', serviceTiers: [{ id: 'priority', description: secret }] },
          { model: 'gpt-legacy', additionalSpeedTiers: ['fast'] },
          { model: 'gpt-standard', serviceTiers: [{ id: 'ultrafast' }], additionalSpeedTiers: ['fast'] },
          { model: 'gpt-unknown' }
        ] })
        if (scenario === 'staleProbe' && item.params.cursor === 'page')
          return respond({ data: [{ model: 'gpt-middle' }], nextCursor: 'last' })
        return item.params.cursor ?
          respond({ data: [{ model: 'gpt-default', isDefault: true, displayName: 'GPT Default' }], nextCursor: null }) :
          respond({ data: [{ model: 'gpt-test' }, { model: 'not-visible', hidden: true }], nextCursor: 'page' })
      case 'thread/start':
      case 'thread/resume':
        return respond({ thread: { id: session }, sandbox: { type: scenario === 'wrongScope' ? 'dangerFullAccess' :
          ({ 'read-only': 'readOnly', 'workspace-write': 'workspaceWrite', 'danger-full-access': 'dangerFullAccess' })[item.params.sandbox] } })
      case 'turn/start':
        log({ prompt: item.params.input[0].text, sid: session })
        if (scenario === 'speedDenied') return send({ id: item.id, error: { message: secret } })
        if (scenario === 'usageReplay') {
          const last = { inputTokens: 8, outputTokens: 2, cachedInputTokens: 3, cacheWriteInputTokens: 1 }
          const first = { inputTokens: 108, outputTokens: 22 }
          const second = { inputTokens: 116, outputTokens: 24 }
          const tokens = (total, turnId = 't', response = last) =>
            notify('thread/tokenUsage/updated', { turnId, tokenUsage: { total, last: response } })
          tokens(first, 'past', { inputTokens: 99 })
          tokens(first)
          respond({ turn: { id: 't' } })
          tokens({ outputTokens: 22, inputTokens: 108 })
          tokens(second, 'past', { inputTokens: 99 })
          tokens(second)
          tokens(first)
          tokens()
          tokens()
          notify('item/agentMessage/delta', { itemId: 'msg', delta: '你好' })
          notify('turn/completed', { turn: { id: 't', status: 'completed' } })
          return tokens()
        }
        if (scenario === 'earlyText' || scenario === 'earlyEnd') {
          notify('turn/started', { turnId: undefined, turn: { id: 'past' } })
          notify('item/agentMessage/delta', { itemId: 'msg', turnId: 'past', delta: secret })
          notify('item/agentMessage/delta', { itemId: 'msg', threadId: 'other', delta: secret })
          notify('thread/tokenUsage/updated', { turnId: 'past', tokenUsage: { last: { inputTokens: 99 } } })
          notify('item/agentMessage/delta', { itemId: 'msg', delta: '你' })
          notify('thread/tokenUsage/updated', { tokenUsage: { last: { inputTokens: 8 } } })
          notify('item/agentMessage/delta', { itemId: 'msg', delta: '好' })
          if (scenario === 'earlyText') respond({ turn: { id: 't' } })
          notify('turn/completed', { turnId: undefined, turn: { id: 't', status: 'completed' } })
          if (scenario === 'earlyEnd') {
            notify('item/agentMessage/delta', { itemId: 'msg', delta: secret })
            respond({ turn: { id: 't' } })
          }
          return
        }
        respond({ turn: { id: 't' } })
        if (scenario === 'staleTurn') {
          notify('turn/started', { turnId: undefined, turn: { id: 'past' } })
          notify('item/agentMessage/delta', { itemId: 'msg', turnId: 'past', delta: secret })
          notify('turn/completed', { turnId: undefined, turn: { id: 'past', status: 'completed' } })
          respond({ turn: { id: 'past' } })
          send({ id: item.id, error: { message: secret } })
        }
        if (scenario === 'partialTurn') {
          notify('item/agentMessage/delta', { itemId: 'msg', delta: 'hel' })
          return notify('turn/completed', { turn: { id: 't', status: 'completed', items: [
            { type: 'agentMessage', id: 'msg', text: 'hello' },
            { type: 'commandExecution', id: 'cmd', text: secret },
            { type: 'agentMessage', id: 'end', text: 'world' }
          ] } })
        }
        if (scenario === 'needsApproval') return send({ id: 50, method: 'item/commandExecution/requestApproval', params: { detail: secret } })
        notify('item/started', { item: { id: 'cmd', type: 'commandExecution', command: secret } })
        notify('item/agentMessage/delta', { itemId: 'msg', turnId: 'past', delta: secret })
        for (const delta of ['你', '好']) notify('item/agentMessage/delta', { itemId: 'msg', delta })
        notify('item/completed', { item: { id: 'msg', type: 'agentMessage', text: '你好' } })
        notify('thread/tokenUsage/updated', { tokenUsage: { last: { inputTokens: 8, outputTokens: 2, cachedInputTokens: 3 } } })
        return notify('turn/completed', { turn: { id: 't', status: 'completed' } })
    }
  })
}

before(() => {
  fs.mkdirSync(cwd)
  process.env.FIXTURE_LOG = log
  for (const name of ['ANTHROPIC_API_KEY', 'OPENAI_API_KEY', 'XAI_API_KEY', 'GEMINI_API_KEY']) process.env[name] = 'PRIVATE_FIXTURE'
  const script = path.join(root, 'fixture.cjs')
  fs.writeFileSync(script, '(' + fixture.toString() + ')()')
  for (const { id } of providers) {
    const shim = windows ? '@echo off\r\n"' + process.execPath + '" "%~dp0fixture.cjs" ' + id + ' %*\r\n' :
      '#!/bin/sh\nexec "' + process.execPath + '" "' + script + '" ' + id + ' "$@"\n'
    process.env[key(id)] = pinned(id)
    fs.writeFileSync(pinned(id), shim, { mode: 0o700 })
  }
})
after(() => fs.rmSync(root, { recursive: true, force: true, maxRetries: 4 }))
beforeEach(() => {
  fs.rmSync(log, { force: true })
  process.env.FIXTURE_CASE = ''
})

test('Windows and Unix paths, cmd launchers and absolute-only lookup', () => {
  const home = 'C:\\Users\\name & more'
  const dirs = directories('win32', { Path: '.;relative;C:\\tools' }, home)
  assert.ok(dirs.includes(home + '\\AppData\\Roaming\\npm'))
  assert.ok(dirs.includes(home + '\\.local\\bin'))
  assert.ok(dirs.includes('C:\\tools'))
  assert.ok(dirs.every(d => path.win32.isAbsolute(d)))
  assert.ok(directories('linux', { PATH: '.:/opt/custom' }, root).includes('/snap/bin'))
  const cli = home + '\\npm\\codex.cmd'
  const call = invocation(cli, ['login', 'status'], { SystemRoot: 'C:\\Windows' }, 'win32')
  assert.equal(call.file, 'C:\\Windows\\System32\\cmd.exe')
  assert.equal(call.env.LINY_ARG_0, cli)
  assert.deepEqual(call.args, ['/d', '/v:off', '/s', '/c', '""%LINY_ARG_0%" "%LINY_ARG_1%" "%LINY_ARG_2%""'])
  assert.throws(() => invocation(cli, ['bad" & call'], {}, 'win32'), /EXE/)
  assert.ok(!('OPENAI_API_KEY' in environment(cwd, pinned('codex'))))
})

for (const [provider, plan, model] of [['claude', 'Max', 'claude-opus-4-5'], ['codex', 'Pro', 'gpt-default'],
  ['agy', '', 'gemini-test'], ['grok', 'SuperGrok', 'grok-demo']]) {
  test(provider + ' account and live model metadata without sending a prompt', async () => {
    const result = await probe(provider)
    assert.equal(result.available, true, result.message)
    assert.equal(result.authState, 'official')
    assert.equal(result.plan, plan)
    assert.equal(result.version, '1.2.3')
    assert.equal(result.defaultModel, model)
    assert.ok(result.models.some(m => m.id === model))
    assert.doesNotMatch(JSON.stringify(result), /PRIVATE_FIXTURE|not-visible/)
    assert.equal(transcript().filter(t => t.prompt).length, 0)
    if (provider === 'codex') {
      assert.deepEqual(transcript().find(t => t.item?.method === 'account/read').item.params, { refreshToken: false })
      assert.equal(result.models.length, 2)
    }
  })

  test(provider + ' missing, API credentials and logged out are distinct', async () => {
    process.env[key(provider)] = path.join(root, 'nonexistent')
    try { assert.equal((await probe(provider)).authState, 'missing') }
    finally { process.env[key(provider)] = pinned(provider) }
    for (const state of ['key', 'signedOut']) {
      process.env.FIXTURE_CASE = state
      const result = await probe(provider)
      assert.equal(result.authState, state, result.message)
      assert.ok(!result.available)
      assert.doesNotMatch(JSON.stringify(result), /PRIVATE_FIXTURE/)
      await assert.rejects(run({ provider, prompt, cwd }), /请先在终端/)
    }
    assert.ok(transcript().every(x => !x.prompt))
  })

  test(provider + ' streaming response, isolated tools, visible history and native resume', async () => {
    let native
    for (const mode of ['ask', 'edit', 'agent']) {
      const chunks = [], steps = []
      const offset = transcript().length
      const result = await run({ provider, model, mode, native, prompt, history, cwd,
        onText: t => chunks.push(t), onStep: t => steps.push(t) })
      assert.deepEqual(chunks, ['你', '好'])
      assert.equal(result.text, chunks.join(''))
      assert.ok(steps.length >= (provider === 'grok' ? 1 : 2))
      assert.doesNotMatch(JSON.stringify([result, steps]), /PRIVATE_FIXTURE/)
      assert.deepEqual(result.usage, provider === 'grok' ? { inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0 } :
        { inputTokens: 8, outputTokens: 2, cachedTokens: 3, writeTokens: 0 })
      assert.ok(result.native)
      const items = transcript()
      const request = items.filter(t => t.prompt).at(-1)
      if (native) {
        assert.equal(result.native, native)
        assert.equal(request.prompt, prompt)
      } else {
        assert.match(request.prompt, /先前的问题/)
        assert.match(request.prompt, /先前的回答/)
        assert.doesNotMatch(request.prompt, /PRIVATE_FIXTURE/)
      }
      const args = items.filter(x => x.args && x.cwd === cwd).at(-1).args
      const val = flag => args[args.indexOf(flag) + 1]
      if (provider === 'codex') {
        const current = items.slice(offset)
        assert.deepEqual(current.filter(x => x.args).map(x => x.args), [['login', 'status'], ['app-server']])
        assert.deepEqual(current.filter(x => x.item).map(x => x.item.method),
          ['initialize', 'initialized', 'account/read', native ? 'thread/resume' : 'thread/start', 'turn/start'])
        assert.deepEqual(current.find(x => x.item?.method === 'account/read').item.params, { refreshToken: false })
        const thread = items.filter(x => x.item?.method?.startsWith('thread/')).at(-1).item
        assert.equal(thread.method, native ? 'thread/resume' : 'thread/start')
        assert.equal(thread.params.sandbox, { ask: 'read-only', edit: 'workspace-write', agent: 'danger-full-access' }[mode])
      } else {
        if (native) assert.equal(val(provider === 'agy' ? '--conversation' : '--resume'), native)
        if (provider === 'claude') assert.equal(val('--tools').includes('Bash'), mode === 'agent')
        if (provider === 'agy' && mode === 'edit') {
          assert.deepEqual(items.find(x => x.settings).settings.permissions.deny, ['command(*)'])
          assert.equal(fs.existsSync(val('--settings')), false)
        }
        if (provider === 'grok') {
          assert.equal(fs.existsSync(val('--prompt-file')), false)
          const look = 'read_file,list_dir,grep'
          assert.equal(args.includes('--tools') && val('--tools'),
            { ask: look, edit: look + ',search_replace', agent: false }[mode])
          assert.equal(args.includes('--allow') && val('--allow'), mode === 'edit' && 'Edit')
        }
      }
      native = result.native
    }
  })
}

test('uncertain status and stale catalogs cannot manufacture a plan', async () => {
  process.env.FIXTURE_CASE = 'unknown'
  for (const id of ['grok', 'agy', 'claude']) {
    const status = await probe(id)
    assert.equal(status.authState, 'unknown')
    assert.equal(status.available, id !== 'claude')
    assert.equal(status.plan, '')
  }
  process.env.FIXTURE_CASE = 'badplan'
  assert.equal((await probe('claude')).plan, '')
})

test('Codex only exposes the Fast capability from the app-server or bundled catalog', async () => {
  for (const [scenario, expected] of [
    ['speeds', [true, true, false, undefined]], ['bundledSpeeds', [true, false]]
  ]) {
    process.env.FIXTURE_CASE = scenario
    const status = await probe('codex')
    assert.deepEqual(status.models.map(m => m.supportsFast), expected)
    assert.doesNotMatch(JSON.stringify(status), /PRIVATE_FIXTURE/)
  }
})

test('Codex applies Fast or Standard to one turn, leaving the native thread unchanged', async () => {
  const first = await run({ provider: 'codex', prompt, cwd, codexFast: true })
  await run({ provider: 'codex', prompt, cwd, native: first.native, codexFast: false })
  await run({ provider: 'codex', prompt, cwd, native: first.native })
  const requests = transcript().map(t => t.item).filter(Boolean)
  const turns = requests.filter(t => t.method === 'turn/start')
  assert.deepEqual(turns.map(t => t.params.serviceTierForTurn), ['priority', 'default', undefined])
  assert.ok(requests.every(t => !t.params || !('serviceTier' in t.params)))
  assert.ok(requests.filter(t => t.method.startsWith('thread/')).every(t => !('serviceTierForTurn' in t.params)))
})

test('Codex does not retry a rejected Fast request or expose the raw server message', async () => {
  await assert.rejects(run({ provider: 'codex', prompt, cwd, codexFast: 'true' }), /快速模式选项无效/)
  process.env.FIXTURE_CASE = 'speedDenied'
  await assert.rejects(run({ provider: 'codex', prompt, cwd, codexFast: true }), error =>
    /快速模式/.test(error.message) && !error.message.includes('PRIVATE_FIXTURE'))
  assert.equal(transcript().filter(t => t.item?.method === 'turn/start').length, 1)
})

test('Codex probe ignores duplicate replies and stale errors across model pages', async () => {
  process.env.FIXTURE_CASE = 'staleProbe'
  const status = await probe('codex')
  assert.equal(status.authState, 'official')
  assert.deepEqual(status.models.map(m => m.id), ['gpt-test', 'gpt-middle', 'gpt-default'])
  assert.equal(status.defaultModel, 'gpt-default')
  assert.deepEqual(transcript().filter(t => t.item).map(({ item }) => [item.id, item.method]), [
    [1, 'initialize'], [undefined, 'initialized'], [2, 'account/read'],
    [3, 'model/list'], [4, 'model/list'], [5, 'model/list']
  ])
})

test('Codex probe and send agree on account errors before starting or resuming a thread', async () => {
  for (const [scenario, authState] of [['rpcKey', 'key'], ['rpcSignedOut', 'signedOut'], ['rpcUnknown', 'unknown'],
    ['rpcExpired', 'signedOut'], ['oldUnknown', 'unknown']]) {
    process.env.FIXTURE_CASE = scenario
    const status = await probe('codex')
    assert.equal(status.authState, authState)
    const offset = transcript().length
    const native = scenario === 'rpcKey' ? 'f571f908-e215-469c-9668-62cc88c3de90' : undefined
    await assert.rejects(run({ provider: 'codex', prompt, cwd, native }), { authState, message: status.message })
    const events = transcript().slice(offset)
    assert.deepEqual(events.filter(x => x.args).map(x => x.args), [['login', 'status'], ['app-server']])
    assert.deepEqual(events.filter(x => x.item).map(x => x.item.method), ['initialize', 'initialized', 'account/read'])
  }
  assert.ok(transcript().every(row => !row.prompt && !row.item?.method?.startsWith('thread/')))
})

test('Codex accepts ChatGPT from account/read or the legacy login status fallback', async () => {
  for (const scenario of ['old', 'rpcOnly']) {
    process.env.FIXTURE_CASE = scenario
    assert.equal((await run({ provider: 'codex', prompt, cwd })).text, '你好')
  }
  assert.equal(transcript().filter(row => row.args?.[0] === 'app-server').length, 2)
  assert.ok(transcript().every(row => row.item?.method !== 'model/list'))
})

test('Codex binds notifications to the acknowledged turn across reordered and stale frames', async () => {
  const native = 'f571f908-e215-469c-9668-62cc88c3de90'
  for (const scenario of ['staleTurn', 'earlyText', 'earlyEnd']) {
    process.env.FIXTURE_CASE = scenario
    const chunks = []
    const result = await run({ provider: 'codex', prompt, cwd, native, signal: AbortSignal.timeout(5000),
      onText: text => chunks.push(text) })
    assert.deepEqual(chunks, ['你', '好'], scenario)
    assert.equal(result.text, '你好', scenario)
    assert.equal(result.usage.inputTokens, 8, scenario)
  }
})

test('Codex counts last once per distinct thread total and keeps entries without totals', async () => {
  process.env.FIXTURE_CASE = 'usageReplay'
  const native = 'f571f908-e215-469c-9668-62cc88c3de90'
  const result = await run({ provider: 'codex', prompt, cwd, native, signal: AbortSignal.timeout(5000) })
  assert.deepEqual(result.usage, { inputTokens: 32, outputTokens: 8, cachedTokens: 12, writeTokens: 4 })
})

test('Codex terminal items complete streamed prefixes and include missing messages once', async () => {
  process.env.FIXTURE_CASE = 'partialTurn'
  const chunks = []
  const result = await run({ provider: 'codex', prompt, cwd, onText: text => chunks.push(text) })
  assert.deepEqual(chunks, ['hel', 'lo', '\n\nworld'])
  assert.equal(result.text, 'hello\n\nworld')
})

test('Antigravity DNS failures leave login unknown and allow a working model directory', async () => {
  process.env.FIXTURE_CASE = 'dns'
  const status = await probe('agy')
  assert.equal(status.authState, 'unknown')
  assert.equal(status.available, true)
  assert.equal((await run({ provider: 'agy', prompt, cwd })).text, '你好')
})

test('unadvertised Grok subcommands never become implicit chat prompts', async () => {
  process.env.FIXTURE_CASE = 'old'
  assert.equal((await probe('grok')).available, false)
  assert.deepEqual(transcript().map(row => row.args), [['--version'], ['--help']])
})

test('current Grok executable can use literal -p while .cmd never receives a user prompt', async () => {
  process.env.FIXTURE_CASE = 'native'
  const action = run({ provider: 'grok', prompt, cwd })
  if (windows) {
    await assert.rejects(action, /EXE/)
    assert.ok(transcript().every(row => !row.prompt))
  } else {
    assert.equal((await action).text, '你好')
    assert.equal(transcript().find(row => row.prompt).prompt, prompt)
  }
})

test('Grok keeps messages apart and still reads the older layout', async () => {
  process.env.FIXTURE_CASE = 'steps'
  assert.equal((await run({ provider: 'grok', prompt, cwd })).text, '你好\n\n再见')
  process.env.FIXTURE_CASE = 'messages'
  const result = await run({ provider: 'grok', prompt, cwd })
  assert.equal(result.text, '你好')
  assert.equal(result.usage.inputTokens, 8)
})

test('Grok that stopped early, or cannot be kept from running commands, has no reply', async () => {
  for (const [scenario, message] of [['cancelled', /需要确认的操作/], ['tokens', /未完成/], ['failed', /未完成/],
    ['truncated', /未完成/], ['mismatch', /其他会话/]]) {
    process.env.FIXTURE_CASE = scenario
    await assert.rejects(run({ provider: 'grok', prompt, cwd }), e => {
      assert.match(e.message, message, scenario)
      assert.doesNotMatch(String(e), /PRIVATE_FIXTURE/)
      return true
    })
  }
  process.env.FIXTURE_CASE = 'noTools'
  const asked = transcript().filter(row => row.prompt).length
  for (const mode of ['ask', 'edit']) await assert.rejects(run({ provider: 'grok', prompt, cwd, mode }), /工具范围/)
  assert.equal(transcript().filter(row => row.prompt).length, asked)
  assert.equal((await run({ provider: 'grok', prompt, cwd, mode: 'agent' })).text, '你好')
})

test('partial response, mismatched session and command errors are never a completed turn', async () => {
  const native = 'f571f908-e215-469c-9668-62cc88c3de90'
  for (const scenario of ['truncated', 'broken', 'mismatch']) {
    process.env.FIXTURE_CASE = scenario
    await assert.rejects(run({ provider: 'claude', cwd, prompt, native }), e => {
      assert.doesNotMatch(String(e), /PRIVATE_FIXTURE|node_modules|Fixture|unknown option/)
      assert.match(e.message, /未完成|参数|其他会话/)
      return true
    })
  }
  assert.equal(transcript().filter(row => row.prompt).length, 3)
})

test('Codex cannot widen the requested sandbox or silently answer an approval', async () => {
  const action = () => run({ provider: 'codex', cwd, mode: 'ask', prompt })
  process.env.FIXTURE_CASE = 'wrongScope'
  await assert.rejects(action(), /权限/)
  assert.ok(transcript().every(row => !row.prompt))
  process.env.FIXTURE_CASE = 'needsApproval'
  await assert.rejects(action(), /授权/)
  assert.ok(transcript().every(row => row.item?.id !== 50))
})

test('preflight validates identities, mode and directory before spawning', async () => {
  const opts = { provider: 'claude', cwd, prompt }
  for (const invalid of [{ native: '--help' }, { mode: 'bogus' }, { model: '--bad' },
    { model: 'gpt & shutdown' }, { provider: 'other' }, { cwd: 'relative' }, { prompt: '' }]) {
    await assert.rejects(run({ ...opts, ...invalid }))
  }
  await assert.rejects(run({ ...opts, signal: AbortSignal.abort() }), { name: 'AbortError' })
  assert.deepEqual(transcript(), [])
})

test('cancellation during login probe and active streams reaps the CLI', { timeout: 15000 }, async () => {
  process.env.FIXTURE_CASE = 'hang'
  const pending = new AbortController()
  const action = probe('claude', { signal: pending.signal })
  const stop = setTimeout(() => pending.abort(), 600)
  try { await assert.rejects(action, { name: 'AbortError' }) }
  finally { clearTimeout(stop) }
  process.env.FIXTURE_CASE = 'streamHang'
  const controller = new AbortController(), chunks = []
  await assert.rejects(run({ provider: 'claude', prompt, cwd, signal: controller.signal,
    onText(text) { chunks.push(text); controller.abort() } }), { name: 'AbortError' })
  assert.deepEqual(chunks, ['你'])
  assert.equal(transcript().filter(r => r.prompt).length, 1)
})
