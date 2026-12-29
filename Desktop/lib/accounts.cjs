'use strict'

// Each extra Codex account is a name plus its own CODEX_HOME. Login files in
// that directory belong to the official CLI. They are never read or copied.
const fs = require('node:fs/promises')
const os = require('node:os')
const path = require('node:path')
const { createHash, randomBytes } = require('node:crypto')
const { ClientError } = require('./official-process.cjs')

const accountID = () => 'codex-' + randomBytes(8).toString('hex')
const systemHome = () => process.env.CODEX_HOME || path.join(os.homedir(), '.codex')
const binding = home => createHash('sha256').update('codex-home\n' + home).digest('hex')

function accountName(value) {
  const name = typeof value === 'string' ? value.trim() : ''
  if (!name || name.length > 40 || /[\p{C}\p{Zl}\p{Zp}]/u.test(name))
    throw new ClientError('请输入 1 至 40 个字的单行账号名称。')
  return name
}

function sameHome(a, b, platform = process.platform) {
  return platform === 'win32' ? a.toLowerCase() === b.toLowerCase() : a === b
}

// An unusable directory is an error. Omitting CODEX_HOME would make the CLI
// silently use the default account instead.
async function verifyHome(home) {
  const valid = typeof home === 'string' && path.isAbsolute(home) && !/[\0\r\n]/.test(home)
  if (!valid || !(await fs.stat(home).catch(() => null))?.isDirectory())
    throw new ClientError('找不到这个 Codex 账号的配置目录，请恢复目录或重新添加账号。')
  return home
}

async function resolveHome(home) {
  return fs.realpath(await verifyHome(home))
}

function loginCommand(home, platform = process.platform) {
  if (platform === 'win32') return "$env:CODEX_HOME='" + home.replaceAll("'", "''") + "'; codex login"
  return "CODEX_HOME='" + home.replaceAll("'", "'\\''") + "' codex login"
}

function duration(minutes, fallback) {
  if (!Number.isSafeInteger(minutes) || minutes <= 0) return fallback
  if (minutes === 10080) return '每周'
  if (minutes % 1440 === 0) return minutes / 1440 + ' 天'
  if (minutes % 60 === 0) return minutes / 60 + ' 小时'
  return minutes + ' 分钟'
}

// Returns null unless the official client reported at least one usable window.
function codexQuota(result) {
  const limits = new Map()
  const add = (key, group) => { if (group && typeof group === 'object') limits.set(group.limitId || key, group) }
  add('codex', result?.rateLimits)
  for (const [key, group] of Object.entries(result?.rateLimitsByLimitId || {})) add(key, group)
  const windows = []
  for (const [key, group] of limits) {
    const name = group.limitName || key
    const prefix = key === 'codex' ? '' :
      (typeof name === 'string' && /^[\w .:/+-]{1,64}$/.test(name) ? name : '其他模型') + ' · '
    for (const [field, fallback] of [['primary', '主额度'], ['secondary', '次额度']]) {
      const row = group[field], used = row?.usedPercent
      if (!Number.isFinite(used) || used < 0 || used > 100) continue
      const resetsAt = row.resetsAt
      windows.push({ label: prefix + duration(row.windowDurationMins, fallback), remaining: 100 - used,
        ...(Number.isFinite(resetsAt) && resetsAt > 0 && resetsAt < 1e11 && { resetsAt }) })
    }
  }
  return windows.length ? { windows } : null
}

module.exports = { accountID, accountName, systemHome, binding, sameHome, verifyHome, resolveHome, loginCommand, codexQuota }
