import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs'
import os from 'node:os'
import path from 'node:path'

const MAX_SCAN_DAYS = 30
const SPEED_WINDOW_MS = 20 * 60 * 1000

export function localDayString(ms) {
  const d = new Date(ms)
  const y = d.getFullYear()
  const m = String(d.getMonth() + 1).padStart(2, '0')
  const day = String(d.getDate()).padStart(2, '0')
  return `${y}-${m}-${day}`
}

function projectNameFromPath(cwd) {
  if (!cwd || typeof cwd !== 'string') return '?'
  const trimmed = cwd.replace(/[\\/]+$/, '')
  const base = path.win32.basename(trimmed) || path.posix.basename(trimmed) || '?'
  return base.slice(0, 120)
}

function walkFiles(dir, predicate, cutoffMs, out = [], depth = 0) {
  if (depth > 6 || !existsSync(dir)) return out
  let entries = []
  try { entries = readdirSync(dir, { withFileTypes: true }) } catch { return out }
  for (const ent of entries) {
    const full = path.join(dir, ent.name)
    if (ent.isDirectory()) {
      walkFiles(full, predicate, cutoffMs, out, depth + 1)
    } else if (ent.isFile() && predicate(ent.name, full)) {
      try {
        const st = statSync(full)
        if (st.mtimeMs >= cutoffMs) out.push({ full, mtimeMs: st.mtimeMs, size: st.size })
      } catch {}
    }
  }
  return out
}

function parseISO(v) {
  if (typeof v === 'number' && Number.isFinite(v)) return v > 1e12 ? v : v * 1000
  if (typeof v !== 'string') return null
  const ms = Date.parse(v)
  return Number.isFinite(ms) ? ms : null
}

/** 解析单个 Claude Code JSONL 会话文件 */
export function parseClaudeFile(content, fallbackId, fileMtimeMs) {
  const lines = content.split(/\r?\n/)
  let sessionId = fallbackId
  let project = '?'
  let title = null
  let model = null
  let startedAt = null
  let lastAt = null
  let lastUserAt = null
  let livePhase = 'idle'
  let liveSince = 0
  let liveUpdatedAt = 0
  const byMsgId = new Map()
  const rawMessages = []

  for (const line of lines) {
    if (!line || line[0] !== '{') continue
    let obj
    try { obj = JSON.parse(line) } catch { continue }
    const ts = parseISO(obj.timestamp) || fileMtimeMs
    if (startedAt == null || ts < startedAt) startedAt = ts
    if (lastAt == null || ts > lastAt) lastAt = ts
    if (typeof obj.sessionId === 'string' && obj.sessionId) sessionId = obj.sessionId
    if (typeof obj.cwd === 'string' && obj.cwd && project === '?') project = projectNameFromPath(obj.cwd)

    if (obj.type === 'user') {
      lastUserAt = ts
      livePhase = 'generating'
      liveSince = ts
      liveUpdatedAt = ts
      if (!title) {
        const c = obj.message?.content
        const text = typeof c === 'string' ? c : (Array.isArray(c) ? c.find((x) => x?.type === 'text')?.text : null)
        if (typeof text === 'string' && text.trim() && !text.startsWith('<')) title = text.trim().slice(0, 120)
      }
      continue
    }

    if (obj.type === 'assistant' && obj.message && typeof obj.message === 'object') {
      const m = obj.message
      const usage = m.usage
      const msgModel = typeof m.model === 'string' ? m.model : model
      if (msgModel) model = msgModel
      const hasToolUse = Array.isArray(m.content) && m.content.some((x) => x?.type === 'tool_use')
      livePhase = hasToolUse ? 'tools' : (m.stop_reason ? 'idle' : 'generating')
      liveUpdatedAt = ts
      if (!usage || typeof usage !== 'object') continue
      const tokens = {
        input: Number(usage.input_tokens) || 0,
        output: Number(usage.output_tokens) || 0,
        cacheRead: Number(usage.cache_read_input_tokens) || 0,
        cacheWrite: Number(usage.cache_creation_input_tokens) || 0,
      }
      const duration = lastUserAt && ts > lastUserAt ? (ts - lastUserAt) / 1000 : null
      const rec = {
        id: typeof m.id === 'string' ? m.id : null,
        ts,
        project,
        model: msgModel || 'claude',
        tokens,
        source: 'claude',
        sessionId,
        duration: duration && duration >= 0.2 && duration <= 900 ? duration : null,
        isFinal: Boolean(m.stop_reason),
      }
      if (rec.id) {
        const prev = byMsgId.get(rec.id)
        if (!prev || rec.tokens.output >= prev.tokens.output) byMsgId.set(rec.id, rec)
      } else {
        rawMessages.push(rec)
      }
    }
  }

  const messages = [...byMsgId.values(), ...rawMessages]
  if (!messages.length && !title) return null
  const totals = sumTokens(messages)
  return {
    session: {
      id: sessionId.replace(/[^\w-]/g, '-').slice(0, 64),
      source: 'claude',
      project,
      title,
      model,
      startedAt: startedAt || fileMtimeMs,
      lastActivityAt: lastAt || fileMtimeMs,
      tokens: totals,
      requests: messages.length,
    },
    messages,
    activity: liveUpdatedAt ? { id: sessionId, source: 'claude', model: model || '', phase: livePhase, since: liveSince || liveUpdatedAt, updatedAt: liveUpdatedAt } : null,
  }
}

/** 解析单个 Codex JSONL 会话文件（同时提取 Codex 5h/周额度快照） */
export function parseCodexFile(content, fallbackId, fileMtimeMs) {
  const lines = content.split(/\r?\n/)
  let sessionId = fallbackId
  let project = '?'
  let title = null
  let model = null
  let startedAt = null
  let lastAt = null
  let turnStart = null
  let lastTotalOut = 0
  let livePhase = 'idle'
  let liveSince = 0
  let liveUpdatedAt = 0
  let codexLimits = null
  const messages = []

  for (const line of lines) {
    if (!line || line[0] !== '{') continue
    let obj
    try { obj = JSON.parse(line) } catch { continue }
    const ts = parseISO(obj.timestamp) || fileMtimeMs
    if (startedAt == null || ts < startedAt) startedAt = ts
    if (lastAt == null || ts > lastAt) lastAt = ts

    const p = obj.payload || {}
    if (obj.type === 'session_meta') {
      if (typeof p.id === 'string' && p.id) sessionId = p.id
      if (typeof p.cwd === 'string' && p.cwd) project = projectNameFromPath(p.cwd)
    } else if (obj.type === 'turn_context') {
      if (typeof p.model === 'string' && p.model) model = p.model
      if (typeof p.cwd === 'string' && p.cwd && project === '?') project = projectNameFromPath(p.cwd)
    } else if (obj.type === 'event_msg') {
      if (p.type === 'task_started') {
        turnStart = ts
        livePhase = 'generating'
        liveSince = ts
        liveUpdatedAt = ts
      } else if (p.type === 'task_complete' || p.type === 'turn_aborted') {
        livePhase = 'idle'
        liveUpdatedAt = ts
      } else if (p.type === 'user_message' && !title && typeof p.message === 'string') {
        title = p.message.trim().slice(0, 120)
      } else if (p.type === 'token_count') {
        if (p.rate_limits && typeof p.rate_limits === 'object') {
          const parsedLimits = parseCodexRateLimits(p.rate_limits, ts)
          if (parsedLimits) codexLimits = parsedLimits
        }
        const info = p.info || {}
        const total = info.total_token_usage || {}
        const last = info.last_token_usage || {}
        const totalOut = Number(total.output_tokens) || 0
        if (totalOut > lastTotalOut || (lastTotalOut === 0 && (Number(last.output_tokens) || 0) > 0)) {
          const outDelta = totalOut > lastTotalOut ? totalOut - lastTotalOut : (Number(last.output_tokens) || 0)
          lastTotalOut = Math.max(lastTotalOut, totalOut)
          const input = Number(last.input_tokens) || 0
          const cacheRead = Number(last.cached_input_tokens) || 0
          const duration = turnStart && ts > turnStart ? (ts - turnStart) / 1000 : null
          messages.push({
            ts,
            project,
            model: model || 'codex',
            tokens: { input: Math.max(0, input - cacheRead), output: outDelta, cacheRead, cacheWrite: 0 },
            source: 'codex',
            sessionId: `codex-${sessionId}`.replace(/[^\w-]/g, '-').slice(0, 64),
            duration: duration && duration >= 0.2 && duration <= 900 ? duration : null,
            isFinal: true,
          })
          turnStart = null
          liveUpdatedAt = ts
        }
      }
    } else if (obj.type === 'response_item' && p.type === 'function_call') {
      livePhase = 'tools'
      liveUpdatedAt = ts
    }
  }

  if (!messages.length && !codexLimits) return null
  const safeId = `codex-${sessionId}`.replace(/[^\w-]/g, '-').slice(0, 64)
  return {
    session: messages.length ? {
      id: safeId,
      source: 'codex',
      project,
      title,
      model,
      startedAt: startedAt || fileMtimeMs,
      lastActivityAt: lastAt || fileMtimeMs,
      tokens: sumTokens(messages),
      requests: messages.length,
    } : null,
    messages,
    codexLimits,
    activity: liveUpdatedAt ? { id: safeId, source: 'codex', model: model || '', phase: livePhase, since: liveSince || liveUpdatedAt, updatedAt: liveUpdatedAt } : null,
  }
}

export function parseCodexRateLimits(rl, observedAt) {
  const limits = []
  const addWindow = (w, kind, title) => {
    if (!w || typeof w !== 'object' || typeof w.used_percent !== 'number') return
    const item = { kind, title, percent: Math.round(Math.max(0, Math.min(100, w.used_percent)) * 10) / 10 }
    if (typeof w.resets_at === 'number' && w.resets_at > 0) {
      item.resets_at = w.resets_at > 1e12 ? w.resets_at : w.resets_at * 1000
    }
    limits.push(item)
  }
  addWindow(rl.primary, 'session', 'Codex · 5 hours')
  addWindow(rl.secondary, 'weekly_all', 'Codex · this week')
  if (!limits.length) return null
  const planRaw = typeof rl.plan_type === 'string' ? rl.plan_type : ''
  const plan = planRaw ? planRaw[0].toUpperCase() + planRaw.slice(1).toLowerCase() : null
  return { observedAt, plan, limits }
}

/** 解析单个 Antigravity / Gemini transcript.jsonl */
export function parseGeminiTranscript(content, conversationId, fileMtimeMs, isCLI = false) {
  const lines = content.split(/\r?\n/)
  let project = '?'
  let title = null
  let model = null
  let startedAt = null
  let lastAt = null
  let lastStepAt = null
  let livePhase = 'idle'
  let liveSince = 0
  let liveUpdatedAt = 0
  const messages = []

  for (const line of lines) {
    if (!line || line[0] !== '{') continue
    let obj
    try { obj = JSON.parse(line) } catch { continue }
    const ts = parseISO(obj.timestamp ?? obj.ts ?? obj.createdAt) || fileMtimeMs
    if (startedAt == null || ts < startedAt) startedAt = ts
    if (lastAt == null || ts > lastAt) lastAt = ts
    if (typeof obj.cwd === 'string' && project === '?') project = projectNameFromPath(obj.cwd)
    if (typeof obj.workspace === 'string' && project === '?') project = projectNameFromPath(obj.workspace)

    const role = obj.role || obj.type || ''
    if (role === 'user' || obj.userInput) {
      lastStepAt = ts
      livePhase = 'generating'
      liveSince = ts
      liveUpdatedAt = ts
      const text = typeof obj.content === 'string' ? obj.content : (typeof obj.text === 'string' ? obj.text : null)
      if (!title && text && text.trim()) title = text.trim().slice(0, 120)
      continue
    }

    const usage = obj.usage || obj.usageMetadata || obj.tokenUsage
    const m = obj.model || obj.modelName || obj.metadata?.model
    if (typeof m === 'string' && m) model = m
    if (usage && typeof usage === 'object') {
      const input = Number(usage.inputTokens ?? usage.promptTokenCount ?? usage.input_tokens) || 0
      const output = Number(usage.outputTokens ?? usage.candidatesTokenCount ?? usage.output_tokens) || 0
      const cacheRead = Number(usage.cacheReadTokens ?? usage.cachedContentTokenCount ?? usage.cache_read_input_tokens) || 0
      const cacheWrite = Number(usage.cacheWriteTokens ?? usage.cache_creation_input_tokens) || 0
      if (input + output + cacheRead + cacheWrite > 0) {
        const duration = lastStepAt && ts > lastStepAt ? (ts - lastStepAt) / 1000 : null
        messages.push({
          ts,
          project,
          model: model || 'gemini',
          tokens: { input, output, cacheRead, cacheWrite },
          source: 'gemini',
          sessionId: `gemini-${conversationId}`.replace(/[^\w-]/g, '-').slice(0, 64),
          duration: duration && duration >= 0.2 && duration <= 900 ? duration : null,
          isFinal: true,
        })
        lastStepAt = null
        livePhase = 'idle'
        liveUpdatedAt = ts
      }
    }
  }

  if (!messages.length) return null
  const safeId = `gemini-${conversationId}`.replace(/[^\w-]/g, '-').slice(0, 64)
  return {
    session: {
      id: safeId,
      source: 'gemini',
      isAntigravityCLI: isCLI,
      project,
      title,
      model,
      startedAt: startedAt || fileMtimeMs,
      lastActivityAt: lastAt || fileMtimeMs,
      tokens: sumTokens(messages),
      requests: messages.length,
    },
    messages,
    activity: liveUpdatedAt ? { id: safeId, source: 'gemini', model: model || '', phase: livePhase, since: liveSince || liveUpdatedAt, updatedAt: liveUpdatedAt } : null,
  }
}

function sumTokens(messages) {
  const t = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }
  for (const m of messages) {
    t.input += m.tokens.input || 0
    t.output += m.tokens.output || 0
    t.cacheRead += m.tokens.cacheRead || 0
    t.cacheWrite += m.tokens.cacheWrite || 0
  }
  return t
}

/** 扫描本机 Claude / Codex / Antigravity 日志 */
export function scanLocalLogs({ homeDir = os.homedir(), now = Date.now(), days = MAX_SCAN_DAYS } = {}) {
  const cutoffMs = now - days * 86_400_000
  const sessions = []
  const messages = []
  const activities = []
  let codexLimits = null

  // 1. Claude Code: ~/.claude/projects/**/*.jsonl
  const claudeFiles = walkFiles(path.join(homeDir, '.claude', 'projects'), (n) => n.endsWith('.jsonl'), cutoffMs)
  for (const f of claudeFiles) {
    try {
      const parsed = parseClaudeFile(readFileSync(f.full, 'utf8'), path.basename(f.full, '.jsonl'), f.mtimeMs)
      if (!parsed) continue
      sessions.push(parsed.session)
      messages.push(...parsed.messages)
      if (parsed.activity) activities.push(parsed.activity)
    } catch {}
  }

  // 2. Codex: ~/.codex/sessions/**/*.jsonl
  const codexFiles = walkFiles(path.join(homeDir, '.codex', 'sessions'), (n) => n.endsWith('.jsonl'), cutoffMs)
  for (const f of codexFiles) {
    try {
      const parsed = parseCodexFile(readFileSync(f.full, 'utf8'), path.basename(f.full, '.jsonl'), f.mtimeMs)
      if (!parsed) continue
      if (parsed.session) sessions.push(parsed.session)
      messages.push(...parsed.messages)
      if (parsed.activity) activities.push(parsed.activity)
      if (parsed.codexLimits && (!codexLimits || parsed.codexLimits.observedAt > codexLimits.observedAt)) {
        codexLimits = parsed.codexLimits
      }
    } catch {}
  }

  // 3. Antigravity IDE & CLI: ~/.gemini/{antigravity,antigravity-cli}/brain/<id>/.system_generated/logs/transcript.jsonl
  for (const dirName of ['antigravity', 'antigravity-cli']) {
    const brainRoot = path.join(homeDir, '.gemini', dirName, 'brain')
    const gemFiles = walkFiles(brainRoot, (n) => n === 'transcript.jsonl', cutoffMs)
    for (const f of gemFiles) {
      try {
        const rel = path.relative(brainRoot, f.full)
        const convId = rel.split(path.sep)[0] || path.basename(path.dirname(f.full))
        const parsed = parseGeminiTranscript(readFileSync(f.full, 'utf8'), convId, f.mtimeMs, dirName === 'antigravity-cli')
        if (!parsed) continue
        sessions.push(parsed.session)
        messages.push(...parsed.messages)
        if (parsed.activity) activities.push(parsed.activity)
      } catch {}
    }
  }

  sessions.sort((a, b) => b.lastActivityAt - a.lastActivityAt)
  messages.sort((a, b) => a.ts - b.ts)
  return { sessions, messages, activities, codexLimits }
}

/** 按天 + 项目 + 模型 + 会话汇总，与 Mac CloudSync.dailyRows 完全一致 */
export function buildDailyRows(messages) {
  const by = new Map()
  for (const m of messages) {
    const day = localDayString(m.ts)
    const sessionId = m.sessionId || ''
    const key = `${day}|${m.project}|${m.model}|${m.source}|${sessionId}`
    let row = by.get(key)
    if (!row) {
      row = {
        key,
        day,
        source: m.source,
        session_id: sessionId,
        project: m.project || '?',
        model: m.model || '?',
        tokens_in: 0,
        tokens_out: 0,
        tokens_cache_read: 0,
        tokens_cache_write: 0,
        requests: 0,
      }
      by.set(key, row)
    }
    row.tokens_in += m.tokens.input || 0
    row.tokens_out += m.tokens.output || 0
    row.tokens_cache_read += m.tokens.cacheRead || 0
    row.tokens_cache_write += m.tokens.cacheWrite || 0
    row.requests += 1
  }
  return [...by.values()]
}

/** 计算当前实时生成速度（tok/s）与近 5 分钟 2 秒分桶采样 */
export function computeThroughput(messages, activities, now = Date.now(), windowSeconds = 300) {
  const cutoff = now - SPEED_WINDOW_MS
  const intervals = []
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i]
    if (m.ts < cutoff) break
    if (m.ts > now || !m.isFinal || !m.duration || m.duration < 0.2 || m.duration > 900 || !(m.tokens?.output > 0)) continue
    intervals.push({
      start: m.ts - m.duration * 1000,
      end: m.ts,
      speed: m.tokens.output / m.duration,
      source: m.source,
      model: m.model,
    })
  }

  const freshActivities = (activities || []).filter((a) =>
    a.phase !== 'idle' && now - a.updatedAt >= 0 && now - a.updatedAt < 120_000 && now - a.since < 900_000)

  const estimateFor = (act) => {
    if (act.phase !== 'generating') return 0
    const recent = intervals
      .filter((iv) => iv.source === act.source && iv.model === act.model && iv.end <= act.since)
      .sort((a, b) => b.end - a.end)
      .slice(0, 5)
    const dur = recent.reduce((s, iv) => s + (iv.end - iv.start) / 1000, 0)
    if (dur <= 0) return 0
    return recent.reduce((s, iv) => s + iv.speed * ((iv.end - iv.start) / 1000), 0) / dur
  }

  const generating = freshActivities.filter((a) => a.phase === 'generating').length
  const tools = freshActivities.filter((a) => a.phase === 'tools').length
  const recentFinished = intervals.filter((iv) => now - iv.end >= 0 && now - iv.end < 5000).sort((a, b) => b.end - a.end)[0]
  const displayTime = generating > 0 ? now : (recentFinished ? recentFinished.end : now)

  const bySource = {}
  let totalSpeed = 0
  for (const src of ['claude', 'codex', 'gemini']) {
    const measured = intervals.filter((iv) => iv.source === src && iv.start < displayTime && iv.end >= displayTime)
      .reduce((s, iv) => s + iv.speed, 0)
    const est = freshActivities.filter((a) => a.source === src && a.phase === 'generating')
      .reduce((s, a) => s + estimateFor(a), 0)
    const val = Math.round((measured + est) * 10) / 10
    if (val > 0) {
      bySource[src] = val
      totalSpeed += val
    }
  }
  totalSpeed = Math.round(totalSpeed * 10) / 10

  // 2 秒分桶曲线采样，最多 150 个非零点
  const startSec = Math.floor((now - windowSeconds * 1000) / 1000)
  const endSec = Math.floor(now / 1000)
  const samples = []
  for (let sec = startSec; sec <= endSec; sec += 2) {
    const bStart = (sec - 2) * 1000
    const bEnd = sec * 1000
    let measured = 0
    let estimated = 0
    for (const iv of intervals) {
      const overlap = Math.min(bEnd, iv.end) - Math.max(bStart, iv.start)
      if (overlap > 0) measured += iv.speed * (overlap / 2000)
    }
    for (const act of freshActivities) {
      if (act.phase !== 'generating') continue
      const est = estimateFor(act)
      if (est <= 0) continue
      const overlap = Math.min(bEnd, now) - Math.max(bStart, act.since)
      if (overlap > 0) estimated += est * (overlap / 2000)
    }
    if (measured > 0.05 || estimated > 0.05) {
      samples.push([bEnd, Math.round(measured * 10) / 10, Math.round(estimated * 10) / 10])
    }
  }

  return {
    updated_at: now,
    total_speed: totalSpeed,
    generating,
    tools,
    by_source: bySource,
    samples: samples.slice(-150),
  }
}
