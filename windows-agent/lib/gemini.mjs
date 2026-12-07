import { createHash } from 'node:crypto'
import { execFile } from 'node:child_process'
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from 'node:fs'
import https from 'node:https'
import os from 'node:os'
import path from 'node:path'

const APP_DATA_DIRS = ['antigravity', 'antigravity-cli']

export function validResetTime(raw) {
  if (!raw || typeof raw !== 'string') return null
  const ms = Date.parse(raw)
  if (!Number.isFinite(ms) || ms <= 0) return null
  return ms
}

export function parseAccountFromUserStatus(root) {
  const emailRaw = root?.userStatus?.email
  if (typeof emailRaw !== 'string') return null
  const email = emailRaw.trim().toLowerCase()
  if (!email || /\s/.test(email)) return null
  const parts = email.split('@')
  if (parts.length !== 2 || !parts[0] || !parts[1]) return null
  const key = createHash('sha256').update(email, 'utf8').digest('hex')
  return { key, name: parts[0] }
}

export function parsePlanFromLoadCodeAssist(root) {
  const res = root?.response
  if (!res || typeof res !== 'object') return null
  if (res.paidTier && typeof res.paidTier === 'object') {
    const id = String(res.paidTier.id || '').toLowerCase()
    const name = String(res.paidTier.name || '')
    if (id.includes('ultra') || /ultra/i.test(name)) return 'Ultra'
    if (id.includes('pro') || /pro/i.test(name)) return 'Pro'
    if (name) return name
  }
  if (res.currentTier && typeof res.currentTier === 'object') {
    const id = String(res.currentTier.id || '').toLowerCase()
    const name = String(res.currentTier.name || '')
    if (id.includes('free')) return 'Free'
    if (id.includes('standard')) return 'Standard'
    if (name) return name
  }
  return null
}

export function parseQuotaBuckets(root) {
  const groups = root?.response?.groups
  if (!Array.isArray(groups)) return []
  const buckets = []
  for (const g of groups) {
    const groupName = typeof g?.displayName === 'string' ? g.displayName : ''
    const groupDescription = typeof g?.description === 'string' && g.description ? g.description : null
    if (!Array.isArray(g?.buckets)) continue
    for (const b of g.buckets) {
      if (typeof b?.bucketId !== 'string') continue
      const remainingFraction = typeof b.remainingFraction === 'number' && Number.isFinite(b.remainingFraction)
        ? b.remainingFraction : 1.0
      buckets.push({
        id: b.bucketId,
        groupName,
        groupDescription,
        displayName: typeof b.displayName === 'string' ? b.displayName : b.bucketId,
        window: typeof b.window === 'string' ? b.window : 'weekly',
        remainingFraction,
        resetTime: validResetTime(b.resetTime),
      })
    }
  }
  return buckets
}

export function parseCLIQuotaBuckets(root) {
  const dataObj = root?.command?.data || root?.data || root
  const groups = dataObj?.groups
  if (!Array.isArray(groups)) return []
  const buckets = []
  for (const g of groups) {
    const groupName = typeof g?.name === 'string' ? g.name : (typeof g?.displayName === 'string' ? g.displayName : '')
    const groupDescription = typeof g?.description === 'string' && g.description ? g.description : null
    if (!Array.isArray(g?.buckets)) continue
    for (const b of g.buckets) {
      const id = typeof b?.id === 'string' ? b.id : (typeof b?.bucketId === 'string' ? b.bucketId : null)
      if (!id) continue
      const rawFrac = b.remaining_fraction ?? b.remainingFraction
      const remainingFraction = typeof rawFrac === 'number' && Number.isFinite(rawFrac) ? rawFrac : 1.0
      buckets.push({
        id,
        groupName,
        groupDescription,
        displayName: typeof b.name === 'string' ? b.name : (typeof b.displayName === 'string' ? b.displayName : id),
        window: typeof b.window === 'string' ? b.window : 'weekly',
        remainingFraction,
        resetTime: validResetTime(b.reset_time ?? b.resetTime),
      })
    }
  }
  return buckets
}

function isPrimaryGemini(b) {
  if ((b.groupName || '').toLowerCase() === 'gemini models') return true
  return b.id === 'gemini-5h' || b.id === 'gemini-weekly' || b.id === 'gemini-daily'
}

function scopeName(b) {
  const lower = (b.groupName || '').toLowerCase()
  if (b.id.startsWith('3p-') || (lower.includes('claude') && lower.includes('gpt'))) return 'Claude / GPT'
  if (b.groupName) return b.groupName.replace(/\s+models$/i, '').trim()
  if (b.id.includes('argon')) return 'Gemini 4 Argon'
  return b.displayName
}

function groupOrder(b) {
  if (isPrimaryGemini(b)) return 0
  if (b.id.startsWith('gemini-') || (b.groupName || '').toLowerCase().startsWith('gemini')) return 1
  if (b.id.startsWith('3p-') || (b.groupName || '').toLowerCase().includes('claude')) return 2
  return 3
}

function windowOrder(w) {
  const s = String(w || '').trim().toLowerCase()
  if (s === '5h') return 0
  if (s === 'daily') return 1
  if (s === 'weekly') return 2
  return 3
}

export function bucketsToLimitItems(buckets, now = Date.now(), preserveObserved = false) {
  const ordered = buckets.slice().sort((a, b) =>
    groupOrder(a) - groupOrder(b) || windowOrder(a.window) - windowOrder(b.window) || a.id.localeCompare(b.id))
  return ordered.map((b) => {
    const rawUsed = Math.max(0, Math.min(100, (1 - b.remainingFraction) * 100))
    const percent = Math.round(rawUsed * 10) / 10
    const expired = !preserveObserved && b.resetTime != null && b.resetTime <= now
    const win = String(b.window || '').trim().toLowerCase()
    const primary = isPrimaryGemini(b)
    const scope = primary ? null : scopeName(b)
    let kind = primary ? `window_${win}` : 'window_scoped'
    if (win === '5h') kind = primary ? 'session' : 'session_scoped'
    else if (win === 'daily') kind = primary ? 'daily_all' : 'daily_scoped'
    else if (win === 'weekly') kind = primary ? 'weekly_all' : 'weekly_scoped'
    const prefix = scope || 'Gemini'
    const title = win === '5h' ? `${prefix} · 5 hours`
      : win === 'daily' ? `${prefix} · daily`
      : win === 'weekly' ? `${prefix} · this week`
      : `${prefix} · ${b.displayName}`
    const item = { kind, title, percent: expired ? 0 : percent }
    if (scope) item.scope = scope
    if (!expired && b.resetTime != null) item.resets_at = b.resetTime
    return item
  })
}

function isPidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false
  try {
    process.kill(pid, 0)
    return true
  } catch (err) {
    return err?.code === 'EPERM'
  }
}

export function findActiveHub(geminiHome = path.join(os.homedir(), '.gemini')) {
  const candidates = []
  for (const name of APP_DATA_DIRS) {
    const dir = path.join(geminiHome, name, 'daemon')
    if (!existsSync(dir)) continue
    let files = []
    try { files = readdirSync(dir) } catch { continue }
    for (const f of files) {
      if (!f.startsWith('hub_') || !f.endsWith('.json')) continue
      const full = path.join(dir, f)
      try {
        const st = statSync(full)
        candidates.push({ full, mtime: st.mtimeMs })
      } catch {}
    }
  }
  candidates.sort((a, b) => b.mtime - a.mtime)
  for (const c of candidates) {
    try {
      const root = JSON.parse(readFileSync(c.full, 'utf8'))
      if (typeof root.pid === 'number' && typeof root.httpsPort === 'number' && typeof root.csrfToken === 'string') {
        if (isPidAlive(root.pid)) {
          return {
            pid: root.pid,
            httpsPort: root.httpsPort,
            httpPort: typeof root.httpPort === 'number' ? root.httpPort : root.httpsPort,
            csrfToken: root.csrfToken,
          }
        }
      }
    } catch {}
  }
  return null
}

function callHubRPC(hub, method, body = '{}') {
  return new Promise((resolve) => {
    const req = https.request({
      hostname: '127.0.0.1',
      port: hub.httpsPort,
      path: `/exa.language_server_pb.LanguageServerService/${method}`,
      method: 'POST',
      rejectUnauthorized: false,
      timeout: 4000,
      headers: {
        'Content-Type': 'application/json',
        'x-codeium-csrf-token': hub.csrfToken,
        'Content-Length': Buffer.byteLength(body),
      },
    }, (res) => {
      if (res.statusCode !== 200) { res.resume(); return resolve(null) }
      const chunks = []
      res.on('data', (d) => chunks.push(d))
      res.on('end', () => {
        try { resolve(JSON.parse(Buffer.concat(chunks).toString('utf8'))) } catch { resolve(null) }
      })
    })
    req.on('error', () => resolve(null))
    req.on('timeout', () => { req.destroy(); resolve(null) })
    req.write(body)
    req.end()
  })
}

function fetchCLIQuotaBuckets(timeoutMs = 12_000) {
  return new Promise((resolve) => {
    const bin = process.platform === 'win32' ? 'agy.cmd' : 'agy'
    execFile(bin, ['usage', '--json'], { timeout: timeoutMs, windowsHide: true }, (err, stdout) => {
      if (err || !stdout) return resolve([])
      try {
        resolve(parseCLIQuotaBuckets(JSON.parse(stdout)))
      } catch {
        resolve([])
      }
    })
  })
}

export function mergeCachedAccount(next, previous = []) {
  const key = next.account?.key || null
  const existing = previous.find((p) => (p.account?.key || null) === key)
  if (existing && existing.observedAt > next.observedAt) return previous
  if (!key && previous.some((p) => p.account)) return previous
  return [next, ...previous.filter((p) => p.account && p.account.key !== key)]
    .sort((a, b) => b.observedAt - a.observedAt)
}

export function loadGeminiCache(cacheFile) {
  if (!existsSync(cacheFile)) return { accounts: [], cliLimits: null }
  try {
    const data = JSON.parse(readFileSync(cacheFile, 'utf8'))
    return {
      accounts: Array.isArray(data.accounts) ? data.accounts : [],
      cliLimits: data.cliLimits || null,
    }
  } catch {
    return { accounts: [], cliLimits: null }
  }
}

export function saveGeminiCache(cacheFile, state) {
  try {
    mkdirSync(path.dirname(cacheFile), { recursive: true })
    writeFileSync(cacheFile, JSON.stringify(state, null, 2))
  } catch {}
}

export async function fetchGeminiQuota({ geminiHome = path.join(os.homedir(), '.gemini'), cacheFile, allowCLI = true } = {}) {
  const cached = cacheFile ? loadGeminiCache(cacheFile) : { accounts: [], cliLimits: null }
  const hub = findActiveHub(geminiHome)
  const now = Date.now()

  if (hub) {
    const before = parseAccountFromUserStatus(await callHubRPC(hub, 'GetUserStatus'))
    const [quotaRoot, tierRoot] = await Promise.all([
      callHubRPC(hub, 'RetrieveUserQuotaSummary'),
      callHubRPC(hub, 'GetLoadCodeAssist'),
    ])
    const after = parseAccountFromUserStatus(await callHubRPC(hub, 'GetUserStatus'))
    if ((before?.key || null) === (after?.key || null)) {
      const buckets = quotaRoot ? parseQuotaBuckets(quotaRoot) : []
      if (buckets.length) {
        const current = {
          plan: tierRoot ? parsePlanFromLoadCodeAssist(tierRoot) : null,
          buckets,
          observedAt: now,
          account: after || null,
        }
        const accounts = mergeCachedAccount(current, cached.accounts)
        const result = { accounts, activeKey: after?.key || null, cliLimits: cached.cliLimits }
        if (cacheFile) saveGeminiCache(cacheFile, { accounts, cliLimits: cached.cliLimits })
        return result
      }
    }
  }

  let cliLimits = cached.cliLimits
  if (allowCLI) {
    const cliBuckets = await fetchCLIQuotaBuckets()
    if (cliBuckets.length) {
      cliLimits = { plan: null, buckets: cliBuckets, observedAt: now, account: null }
      if (cacheFile) saveGeminiCache(cacheFile, { accounts: cached.accounts, cliLimits })
    }
  }
  return { accounts: cached.accounts, activeKey: null, cliLimits }
}
