'use strict'

// No shell on Unix or for Windows executables. Only .cmd/.bat launchers need
// cmd.exe. Prompts, JSON, account data and project paths never enter its script.
const { spawn } = require('node:child_process')
const { constants, promises: fs, readdirSync } = require('node:fs')
const os = require('node:os')
const path = require('node:path')

class ClientError extends Error {
  constructor(message, state) {
    super(message)
    this.authState = state
  }
}
function cancelled() {
  const e = new ClientError('已停止本次请求。')
  e.name = 'AbortError'
  return e
}
function check(signal) {
  if (signal?.aborted) throw cancelled()
}

function directories(platform = process.platform, env = process.env, home = os.homedir()) {
  const win = platform === 'win32'
  const p = win ? path.win32 : path.posix
  const dirs = (env.PATH || env.Path || '').split(p.delimiter).map(s => s.replace(/^"(.*)"$/, '$1'))
  const add = (base, ...parts) => { if (base) dirs.push(p.join(base, ...parts)) }
  add(home, '.local/bin')
  add(env.GROK_HOME || p.join(home, '.grok'), 'bin')
  add(env.AGY_HOME, 'bin')
  add(home, '.antigravity/bin')
  add(env.CODEX_HOME || p.join(home, '.codex'), 'packages/standalone/current/bin')
  add(home, '.volta/bin')
  add(home, '.npm-global/bin')
  add(home, '.bun/bin')
  add(env.NVM_SYMLINK)
  if (win) {
    const local = env.LOCALAPPDATA || p.join(home, 'AppData/Local')
    add(env.APPDATA || p.join(home, 'AppData/Roaming'), 'npm')
    add(home, 'scoop/shims')
    add(local, 'Microsoft/WinGet/Links')
    add(local, 'Microsoft/WindowsApps')
    add(local, 'Volta/bin')
    add(env.ProgramFiles, 'nodejs')
    add(env.ChocolateyInstall, 'bin')
    for (const base of [p.join(local, 'Programs'), env.ProgramFiles]) {
      for (const app of ['Antigravity', 'Google Antigravity', 'Grok', 'Grok Build', 'Claude', 'Codex', 'ChatGPT']) {
        for (const suffix of ['bin', 'resources', 'resources/bin', 'resources/codex-cli/bin']) add(base, app, suffix)
      }
    }
  } else {
    dirs.push('/usr/local/bin', '/usr/bin', '/bin', '/snap/bin', '/opt/homebrew/bin', '/opt/antigravity/bin')
    const versions = p.join(env.NVM_DIR || p.join(home, '.nvm'), 'versions/node')
    try {
      const names = readdirSync(versions).filter(n => /^v\d+\.\d+\.\d+$/.test(n))
      for (const n of names.sort((a, b) => b.localeCompare(a, 'en', { numeric: true }))) add(versions, n, 'bin')
    } catch { /* nvm is optional */ }
  }
  return [...new Set(dirs.filter(s => p.isAbsolute(s)))]
}

async function executable(id, signal) {
  const override = process.env['LINY_' + id.toUpperCase() + '_CLI']
  const names = process.platform === 'win32' ? ['.exe', '.cmd', '.bat'] : ['']
  const candidates = override ? [override] :
    directories().flatMap(dir => names.map(ext => path.join(dir, id + ext)))
  for (const file of candidates) {
    check(signal)
    if (!path.isAbsolute(file)) continue
    try {
      if (!(await fs.stat(file)).isFile()) continue
      await fs.access(file, constants.X_OK)
      return file
    } catch { /* fall through to the next installed executable */ }
  }
  throw new ClientError(override ? '指定的命令行工具路径不可用，请检查路径和执行权限。' :
    '未找到 ' + id + ' 命令。请安装官方 CLI 并重启 Liny。', 'missing')
}

function environment(cwd, exe, home) {
  const out = {}
  for (const [k, v] of Object.entries(process.env)) {
    if (/^(PATH|PWD|ELECTRON_RUN_AS_NODE)$/i.test(k)) continue
    // Client-specific data directories are meaningful. Secret or API endpoint
    // overrides from the Electron process do not select a subscription.
    if (!/^(CODEX_HOME|CLAUDE_CONFIG_DIR|CLAUDE_CODE_GIT_BASH_PATH|CLAUDE_CODE_USE_POWERSHELL_TOOL|AGY_HOME|GROK_HOME)$/i.test(k) &&
        /^(LINY_|OPENAI_|AZURE_OPENAI_|ANTHROPIC_|CLAUDE_|CLAUDECODE$|CODEX_|XAI_|X_AI_|GROK_|GEMINI_|GOOGLE_|CLOUDSDK_|AGY_|ANTIGRAVITY_|OPENROUTER_|DEEPSEEK_)/i.test(k)) continue
    out[k] = v
  }
  if (home !== undefined) {
    // Parallel accounts share this process, so process.env can't select one.
    if (typeof home !== 'string' || !path.isAbsolute(home)) throw new ClientError('Codex 账号的配置目录无效。')
    for (const k of Object.keys(out)) if (/^CODEX_HOME$/i.test(k)) delete out[k]
    out.CODEX_HOME = home
  }
  out.PATH = [...new Set([path.dirname(exe), ...directories()])].join(path.delimiter)
  out.PWD = cwd
  out.NO_COLOR = '1'
  return out
}

const batch = exe => /\.(?:cmd|bat)$/i.test(exe)
function invocation(exe, args, env, platform = process.platform) {
  if (platform !== 'win32' || !batch(exe)) return { file: exe, args, env }
  const file = path.win32.join(env.SystemRoot || env.SYSTEMROOT || 'C:\\Windows', 'System32', 'cmd.exe')
  // Keep the command string constant with respect to user input. Quoted
  // variable expansion also preserves spaces, %, ! and & in installed paths.
  const vars = [exe, ...args].map((value, i) => {
    if (/["\r\n\0]/.test(value)) throw new ClientError('Windows 命令启动器不支持此参数，请使用官方 EXE。')
    if (value === '') return '""'
    const name = 'LINY_ARG_' + i
    env[name] = value
    return '"%' + name + '%"'
  })
  return { file, args: ['/d', '/v:off', '/s', '/c', '"' + vars.join(' ') + '"'], env, windowsVerbatimArguments: true }
}

function stopTree(child) {
  if (!child.pid || child.exitCode !== null || child.signalCode !== null) return
  if (process.platform === 'win32') {
    const kill = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'taskkill.exe')
    const killer = spawn(kill, ['/pid', String(child.pid), '/t', '/f'], { windowsHide: true, stdio: 'ignore' })
    killer.once('error', () => child.kill())
    killer.once('exit', code => { if (code) child.kill() })
    return
  }
  // Unix children get a dedicated process group. Cancel the whole CLI tree
  // before unblocking the next turn, including any noninteractive shell tools.
  try { process.kill(-child.pid, 'SIGKILL') } catch { child.kill('SIGKILL') }
}

function execute(exe, args, options = {}) {
  const { cwd = os.homedir(), signal, input, timeout, onFrame, interactive, home } = options
  check(signal)
  const launch = invocation(exe, args, environment(cwd, exe, home))
  return new Promise((resolve, reject) => {
    const child = spawn(launch.file, launch.args, {
      cwd, env: launch.env, windowsHide: true, windowsVerbatimArguments: launch.windowsVerbatimArguments,
      detached: process.platform !== 'win32', stdio: ['pipe', 'pipe', 'pipe']
    })
    let stdout = '', stderr = '', pending = '', failure, done = false, timer, closing
    const fail = err => {
      if (failure) return
      failure = err instanceof ClientError ? err : new ClientError('处理官方客户端的响应时出错。')
      stopTree(child)
    }
    const abort = () => fail(cancelled())
    const io = {
      ready() { clearTimeout(timer) },
      send(frame) {
        if (!done && !failure && child.stdin.writable) child.stdin.write(JSON.stringify(frame) + '\n')
      },
      done() {
        if (done) return
        done = true
        child.stdin.end()
        // A terminal JSON response was received. Older app-server builds may
        // keep the process alive after EOF; no model turn is pending here.
        clearTimeout(timer)
        closing = setTimeout(() => stopTree(child), 800)
      }
    }
    function parse(line) {
      if (!line || failure || done) return
      let frame
      try { frame = JSON.parse(line) } catch { return } // e.g. an update notice
      if (!frame || typeof frame !== 'object' || Array.isArray(frame)) return
      try { onFrame(frame, io) } catch (e) { fail(e) }
    }
    child.stdout.setEncoding('utf8').on('data', chunk => {
      if (done || failure) return
      if (!onFrame) { stdout += chunk; return }
      pending += chunk
      let end
      while ((end = pending.indexOf('\n')) >= 0) {
        parse(pending.slice(0, end))
        pending = pending.slice(end + 1)
      }
    })
    child.stderr.setEncoding('utf8').on('data', chunk => { stderr = (stderr + chunk).slice(-32768) })
    child.stdin.on('error', () => {}) // early exit / EPIPE is checked with the exit code
    child.stdout.on('error', fail)
    child.stderr.on('error', fail)
    child.once('error', () => fail(new ClientError('无法启动官方 CLI，请核对安装路径和项目目录权限。')))
    child.once('close', code => {
      clearTimeout(timer)
      clearTimeout(closing)
      signal?.removeEventListener('abort', abort)
      if (onFrame && pending) parse(pending)
      clearTimeout(closing)
      if (failure) reject(failure)
      else resolve({ code: done ? 0 : code, stdout, stderr })
    })
    signal?.addEventListener('abort', abort, { once: true })
    if (timeout) timer = setTimeout(() => fail(new ClientError('读取官方客户端状态超时，请检查网络后重试。')), timeout)
    if (interactive) io.send(input)
    else child.stdin.end(input)
  })
}

module.exports = { ClientError, check, directories, executable, environment, invocation, execute, batch, stopTree }
