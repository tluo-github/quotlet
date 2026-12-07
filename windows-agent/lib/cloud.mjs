import { createHash, randomBytes, randomUUID } from 'node:crypto'
import { execFileSync, spawn } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import http from 'node:http'
import os from 'node:os'
import path from 'node:path'
import readline from 'node:readline/promises'
import { bucketsToLimitItems } from './gemini.mjs'
import { buildDailyRows, computeThroughput } from './logs.mjs'

export const DEFAULT_CLOUD_BASE = process.env.QUOTLET_CLOUD_URL || 'https://app.quotlet.com'
export const AGENT_VERSION = '0.1.0-win'

export function dataDir() {
  if (process.env.QUOTLET_DATA_DIR) return process.env.QUOTLET_DATA_DIR
  if (process.platform === 'win32' && process.env.LOCALAPPDATA) {
    return path.join(process.env.LOCALAPPDATA, 'Quotlet')
  }
  return path.join(os.homedir(), '.quotlet-agent')
}

export function credentialsPath() {
  return path.join(dataDir(), 'credentials.json')
}

export function geminiCachePath() {
  return path.join(dataDir(), 'gemini-cache.json')
}

export function loadCredentials() {
  if (process.env.QUOTLET_TOKEN) {
    return { token: process.env.QUOTLET_TOKEN.trim(), baseUrl: DEFAULT_CLOUD_BASE, user: null }
  }
  const file = credentialsPath()
  if (!existsSync(file)) return null
  try {
    const data = JSON.parse(readFileSync(file, 'utf8'))
    return data?.token ? data : null
  } catch {
    return null
  }
}

export function saveCredentials(creds) {
  const file = credentialsPath()
  mkdirSync(path.dirname(file), { recursive: true })
  writeFileSync(file, JSON.stringify(creds, null, 2), { mode: 0o600 })
}

export function clearCredentials() {
  const file = credentialsPath()
  if (existsSync(file)) rmSync(file, { force: true })
}

export function getMachineId() {
  if (process.platform === 'win32') {
    try {
      const out = execFileSync('reg', ['query', 'HKLM\\SOFTWARE\\Microsoft\\Cryptography', '/v', 'MachineGuid'], {
        encoding: 'utf8',
        windowsHide: true,
        timeout: 3000,
      })
      const m = out.match(/MachineGuid\s+REG_SZ\s+([0-9a-fA-F-]{8,64})/)
      if (m?.[1]) return `win:${m[1].toLowerCase()}`
    } catch {}
  }
  const idFile = path.join(dataDir(), 'machine-id')
  if (existsSync(idFile)) {
    const saved = readFileSync(idFile, 'utf8').trim()
    if (/^[\w:-]{8,128}$/.test(saved)) return saved
  }
  const generated = `win:${randomUUID()}`
  mkdirSync(dataDir(), { recursive: true })
  writeFileSync(idFile, generated, 'utf8')
  return generated
}

function base64url(buf) {
  return buf.toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '')
}

function openBrowser(url) {
  if (process.platform === 'win32') {
    spawn('cmd', ['/c', 'start', '', url], { detached: true, stdio: 'ignore', windowsHide: true }).unref()
  } else if (process.platform === 'darwin') {
    spawn('open', [url], { detached: true, stdio: 'ignore' }).unref()
  } else {
    spawn('xdg-open', [url], { detached: true, stdio: 'ignore' }).unref()
  }
}

async function jsonRequest(baseUrl, method, apiPath, body, token) {
  const headers = { Accept: 'application/json' }
  if (token) headers.Authorization = `Bearer ${token}`
  let payload
  if (body !== undefined) {
    headers['Content-Type'] = 'application/json'
    payload = JSON.stringify(body)
  }
  const res = await fetch(`${baseUrl.replace(/\/$/, '')}${apiPath}`, { method, headers, body: payload })
  const text = await res.text()
  let data = null
  try { data = text ? JSON.parse(text) : null } catch {}
  if (!res.ok) {
    const err = new Error(data?.message || data?.error || `HTTP ${res.status}`)
    err.status = res.status
    throw err
  }
  return data
}

/** 浏览器 PKCE 本机回环一键登录（GitHub / 邮箱验证码通用） */
export async function loginWithBrowser(baseUrl = DEFAULT_CLOUD_BASE) {
  const verifier = base64url(randomBytes(32))
  const challenge = base64url(createHash('sha256').update(verifier).digest())
  const state = base64url(randomBytes(16))

  const { code, serverPort } = await new Promise((resolve, reject) => {
    const server = http.createServer((req, res) => {
      const url = new URL(req.url || '/', 'http://127.0.0.1')
      if (url.pathname !== '/callback') { res.writeHead(404); res.end(); return }
      const gotState = url.searchParams.get('state')
      const gotCode = url.searchParams.get('code')
      if (!gotCode || gotState !== state) {
        res.writeHead(400, { 'Content-Type': 'text/html; charset=utf-8' })
        res.end('<h2>Quotlet 登录参数无效，请返回终端重试。</h2>')
        return
      }
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' })
      res.end('<h2>Quotlet Windows 同步端登录成功！你可以关闭此页面。</h2>')
      const port = server.address().port
      server.close()
      resolve({ code: gotCode, serverPort: port })
    })
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address()
      const redirectUri = `http://127.0.0.1:${port}/callback`
      const loginUrl = `${baseUrl.replace(/\/$/, '')}/login?client=windows&state=${encodeURIComponent(state)}&code_challenge=${encodeURIComponent(challenge)}&redirect_uri=${encodeURIComponent(redirectUri)}`
      console.log(`正在打开浏览器登录 Quotlet Cloud...\n如未自动弹出，请手动访问：\n${loginUrl}\n`)
      openBrowser(loginUrl)
    })
    server.on('error', reject)
    setTimeout(() => { server.close(); reject(new Error('登录超时（5 分钟）')) }, 5 * 60_000).unref()
  })

  void serverPort
  const deviceName = os.hostname() || 'Windows'
  const exchanged = await jsonRequest(baseUrl, 'POST', '/api/auth/exchange', {
    code,
    code_verifier: verifier,
    device: { name: deviceName, machine_id: getMachineId() },
  })
  const creds = { token: exchanged.token, baseUrl, user: exchanged.user, deviceName }
  saveCredentials(creds)
  return creds
}

/** 终端邮箱验证码登录（无浏览器环境可用） */
export async function loginWithEmail(email, baseUrl = DEFAULT_CLOUD_BASE) {
  await jsonRequest(baseUrl, 'POST', '/api/auth/email/send', { email, lang: 'zh' })
  const rl = readline.createInterface({ input: process.stdin, output: process.stdout })
  try {
    const code = (await rl.question(`已发送 6 位验证码至 ${email}，请输入验证码: `)).trim()
    const deviceName = os.hostname() || 'Windows'
    const res = await jsonRequest(baseUrl, 'POST', '/api/auth/email/verify', {
      email,
      code,
      client: 'windows',
      lang: 'zh',
      device: { name: deviceName, machine_id: getMachineId() },
    })
    const creds = { token: res.token, baseUrl, user: res.user, deviceName }
    saveCredentials(creds)
    return creds
  } finally {
    rl.close()
  }
}

function stableSig(obj) {
  return JSON.stringify(obj, Object.keys(obj).sort())
}

export class CloudSyncClient {
  constructor({ token, baseUrl = DEFAULT_CLOUD_BASE, deviceName = os.hostname() || 'Windows', machineId = getMachineId(), requestFn } = {}) {
    this.token = token
    this.baseUrl = baseUrl
    this.deviceName = deviceName
    this.machineId = machineId
    this.requestFn = requestFn || ((m, p, b) => jsonRequest(this.baseUrl, m, p, b, this.token))
    this.sentUsage = new Map()
    this.sentSessions = new Map()
    this.sentDaily = null
    this.sentHeartbeatSig = null
    this.lastRequestAt = 0
    this.lastThroughputPushAt = 0
    this.lastThroughputActive = false
    this.supportsGeminiAccounts = true
    this.supportsThroughput = true
  }

  async syncAll({ logs, gemini, now = Date.now() }) {
    let sent = false

    // 1. Heartbeat
    const projects = [...new Set(logs.sessions.map((s) => s.project).filter((p) => p && p !== '?' && !p.includes('/') && !p.includes('\\')))].slice(0, 200)
    const hb = {
      app_version: AGENT_VERSION,
      device_name: this.deviceName,
      machine_id: this.machineId,
      gemini_account_key: gemini?.activeKey || null,
      projects,
    }
    const hbSig = stableSig(hb)
    if (this.sentHeartbeatSig !== hbSig || now - this.lastRequestAt >= 115_000) {
      const res = await this.requestFn('POST', '/api/ingest/heartbeat', hb)
      if (typeof res?.gemini_accounts === 'boolean') this.supportsGeminiAccounts = res.gemini_accounts
      if (typeof res?.throughput === 'boolean') this.supportsThroughput = res.throughput
      this.sentHeartbeatSig = hbSig
      this.lastRequestAt = now
      sent = true
    }

    // 2. Codex quota
    if (logs.codexLimits?.limits?.length) {
      const payload = {
        provider: 'codex',
        plan: logs.codexLimits.plan || undefined,
        limits: logs.codexLimits.limits,
        fetched_at: logs.codexLimits.observedAt,
      }
      const sig = JSON.stringify({ plan: payload.plan || '', limits: payload.limits, bucket: Math.floor(payload.fetched_at / 900_000) })
      if (this.sentUsage.get('codex') !== sig) {
        await this.requestFn('PUT', '/api/ingest/usage', payload)
        this.sentUsage.set('codex', sig)
        this.lastRequestAt = now
        sent = true
      }
    }

    // 3. Gemini multi-account quotas
    const geminiItems = []
    if (this.supportsGeminiAccounts && gemini?.accounts?.length) {
      geminiItems.push(...gemini.accounts)
    }
    if (gemini?.cliLimits && !geminiItems.some((g) => !g.account)) {
      geminiItems.push(gemini.cliLimits)
    }
    for (const g of geminiItems) {
      const limits = bucketsToLimitItems(g.buckets, g.observedAt)
      if (!limits.length) continue
      const payload = {
        provider: 'gemini',
        limits,
        fetched_at: g.observedAt,
      }
      if (g.plan) payload.plan = g.plan
      if (this.supportsGeminiAccounts && g.account) {
        payload.account_key = g.account.key
        payload.account_name = g.account.name
      }
      const key = `gemini:${payload.account_key || 'default'}`
      const sig = JSON.stringify({ plan: payload.plan || '', limits, bucket: Math.floor(g.observedAt / 900_000) })
      if (this.sentUsage.get(key) !== sig) {
        await this.requestFn('PUT', '/api/ingest/usage', payload)
        this.sentUsage.set(key, sig)
        this.lastRequestAt = now
        sent = true
      }
    }

    // 4. Sessions (delta)
    const changedSessions = []
    for (const s of logs.sessions) {
      const active = now - s.lastActivityAt < 180_000
      const payload = {
        id: s.id,
        source: s.source,
        project: s.project || '?',
        model: s.model || null,
        status: active ? 'running' : 'done',
        status_at: active ? now : s.lastActivityAt,
        started_at: s.startedAt,
        last_activity_at: s.lastActivityAt,
        tokens_in: s.tokens.input || 0,
        tokens_out: s.tokens.output || 0,
        tokens_cache_read: s.tokens.cacheRead || 0,
        tokens_cache_write: s.tokens.cacheWrite || 0,
        requests: s.requests || 0,
      }
      if (s.source === 'gemini' && s.isAntigravityCLI) payload.is_antigravity_cli = true
      if (s.title) payload.title = s.title
      const sig = JSON.stringify({ ...payload, status_at: 0 })
      if (this.sentSessions.get(s.id) !== sig) changedSessions.push({ id: s.id, sig, payload })
    }
    for (let i = 0; i < changedSessions.length; i += 100) {
      const batch = changedSessions.slice(i, i + 100)
      await this.requestFn('POST', '/api/ingest/sessions', { sessions: batch.map((b) => b.payload) })
      for (const b of batch) this.sentSessions.set(b.id, b.sig)
      this.lastRequestAt = now
      sent = true
    }

    // 5. Daily tokens (full on first sync, delta afterwards)
    const dailyRows = buildDailyRows(logs.messages)
    const full = this.sentDaily === null
    const changedDaily = full
      ? dailyRows
      : dailyRows.filter((r) => this.sentDaily.get(r.key) !== `${r.tokens_in}|${r.tokens_out}|${r.tokens_cache_read}|${r.tokens_cache_write}|${r.requests}`)
    if (full || changedDaily.length) {
      let first = true
      for (let i = 0; i < Math.max(changedDaily.length, 1); i += 1000) {
        const batch = changedDaily.slice(i, i + 1000).map(({ key: _k, ...rest }) => rest)
        await this.requestFn('PUT', '/api/ingest/daily', { full: full && first, rows: batch })
        first = false
      }
      const nextMap = full ? new Map() : new Map(this.sentDaily)
      for (const r of changedDaily) {
        nextMap.set(r.key, `${r.tokens_in}|${r.tokens_out}|${r.tokens_cache_read}|${r.tokens_cache_write}|${r.requests}`)
      }
      this.sentDaily = nextMap
      this.lastRequestAt = now
      sent = true
    }

    // 6. Live throughput
    if (await this.syncThroughput(logs, now)) sent = true
    return sent
  }

  async syncThroughput(logs, now = Date.now()) {
    if (!this.supportsThroughput) return false
    const tp = computeThroughput(logs.messages, logs.activities, now, 300)
    const active = tp.total_speed > 0 || tp.generating > 0 || tp.tools > 0
    if (!active && !this.lastThroughputActive) return false
    if (active && now - this.lastThroughputPushAt < 3500) return false
    await this.requestFn('PUT', '/api/ingest/throughput', tp)
    this.lastThroughputPushAt = now
    this.lastThroughputActive = active
    this.lastRequestAt = now
    return true
  }
}
