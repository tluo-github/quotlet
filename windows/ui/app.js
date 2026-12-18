import {
  countdownParts,
  fmtDuration,
  fmtSpeed,
  fmtTime,
  fmtTokens,
  getLang,
  matchProjectRule,
  modelDisplayName,
  setLang,
  tr,
} from './format.js'
import { aggregateByVendor, estimateCost, formatMoney } from './pricing.js'
import { renderMiniVehicleSvg, renderSpeedOrbSvg, renderThroughputAreaSvg, speedTier } from './speed-orb.js'

const tauri = typeof window !== 'undefined' ? window.__TAURI__ : null
const invoke = (cmd, args) => (tauri?.core?.invoke ? tauri.core.invoke(cmd, args) : Promise.resolve(null))

const uiState = {
  tab: 'usage', // usage | sessions | stats | settings
  payload: null,
  tpExpanded: false,
  tpRange: 300,
  tpIncludeRemote: true,
  tpTick: 0,
  sessionRangeDays: 1,
  statsDays: 7,
  theme: readPref('theme', 'auto'),
  lang: readPref('lang', 'zh'),
  autostart: false,
  otpEmail: '',
  otpCode: '',
  otpSent: false,
  authBusy: false,
  authMsg: null,
  copiedToast: null,
}

function readPref(k, fallback) {
  try { return localStorage.getItem(`quotlet_${k}`) || fallback } catch { return fallback }
}
function writePref(k, v) {
  try { localStorage.setItem(`quotlet_${k}`, String(v)) } catch {}
}

function applyTheme() {
  if (typeof document === 'undefined') return
  if (uiState.theme === 'auto') delete document.documentElement.dataset.theme
  else document.documentElement.dataset.theme = uiState.theme
}

function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]))
}

function levelClass(percent, severity) {
  if (severity === 'critical' || percent >= 90) return 'crit'
  if (severity === 'warning' || percent >= 75) return 'warn'
  return ''
}

function windowLengthMs(kind) {
  if (!kind) return null
  if (kind.startsWith('session')) return 5 * 3600_000
  if (kind.startsWith('daily')) return 86400_000
  if (kind.startsWith('weekly')) return 7 * 86400_000
  return null
}

function renderBar(percent, resetsAt, kind, nowMs, barColorOverride = null) {
  const lv = levelClass(percent, null)
  const win = windowLengthMs(kind)
  let tickHtml = ''
  if (win && resetsAt) {
    const elapsed = Math.min(1, Math.max(0, 1 - (resetsAt - nowMs) / win))
    if (elapsed > 0.01 && elapsed < 0.99) {
      tickHtml = `<span class="bar-tick" style="left:${(elapsed * 100).toFixed(1)}%"></span>`
    }
  }
  const style = `width:${Math.min(100, Math.max(0, percent)).toFixed(1)}%${barColorOverride ? `;background:${barColorOverride}` : ''}`
  return `<div class="bar-track"><div class="bar-fill ${barColorOverride ? '' : lv}" style="${style}"></div>${tickHtml}</div>`
}

function renderMetaRow(session, weekly, nowMs) {
  let left = tr('5 小时')
  if (session?.resets_at) {
    const parts = countdownParts(session.resets_at, nowMs)
    if (parts) {
      left = `${esc(parts.prefix)}<span class="time-hl num">${esc(parts.duration)}</span>${esc(parts.suffix)} · ${fmtTime(session.resets_at)}`
    } else {
      left = tr('已到重置时间')
    }
  }
  let right = ''
  if (weekly) {
    const wlv = levelClass(weekly.percent, weekly.severity)
    const dur = weekly.resets_at && weekly.resets_at > nowMs ? ` · ${fmtDuration(weekly.resets_at - nowMs)}` : ''
    right = `<span>${tr('本周')} <span class="weekly-val num ${wlv}">${weekly.percent}%</span>${esc(dur)}</span>`
  }
  return `<div class="meta-row num"><span>${left}</span>${right}</div>`
}

function renderSingleProvider(name, iconFile, quota, nowMs) {
  if (!quota?.limits?.length) return ''
  const session = quota.limits.find((l) => l.kind === 'session')
  const weekly = quota.limits.find((l) => l.kind === 'weekly_all')
  const heroCls = !session ? '' : (session.percent === 0 ? 'zero' : levelClass(session.percent, session.severity))
  const cloudBadge = quota.shared_from ? `<span class="pg-cloud" title="${esc(quota.shared_from)}">☁</span>` : ''
  return `<div class="provider-group">
    <div class="pg-head">
      <img class="pg-icon" src="assets/${iconFile}" alt="" />
      <span class="pg-name">${esc(name)}</span>
      ${quota.plan ? `<span class="pg-plan">${esc(quota.plan)}</span>` : ''}
      ${cloudBadge}
      ${session ? `<span class="pg-hero num ${heroCls}">${session.percent}%</span>` : ''}
    </div>
    ${session ? renderBar(session.percent, session.resets_at, session.kind, nowMs) : ''}
    ${renderMetaRow(session, weekly, nowMs)}
  </div>`
}

function renderGeminiSection(p, nowMs) {
  const accounts = p.gemini_accounts || []
  if (!accounts.length && !(p.gemini_fallback_limits || []).length) return ''
  if (!accounts.length) {
    return renderSingleProvider('Gemini', 'gemini.png', {
      plan: p.gemini_plan,
      limits: p.gemini_fallback_limits,
    }, nowMs)
  }
  if (accounts.length === 1) {
    const a = accounts[0]
    const session = a.limits.find((l) => l.kind === 'session')
    const weekly = a.limits.find((l) => l.kind === 'weekly_all')
    const heroCls = !session ? '' : (session.percent === 0 ? 'zero' : levelClass(session.percent, session.severity))
    return `<div class="provider-group">
      <div class="pg-head">
        <img class="pg-icon" src="assets/gemini.png" alt="" />
        <span class="pg-name">Gemini</span>
        ${a.plan ? `<span class="pg-plan">${esc(a.plan)}</span>` : ''}
        <span class="pg-plan">· ${esc(a.name)}</span>
        ${a.shared_from ? `<span class="pg-cloud" title="${esc(a.shared_from)}">☁</span>` : ''}
        ${session ? `<span class="pg-hero num ${heroCls}">${session.percent}%</span>` : ''}
      </div>
      ${session ? renderBar(session.percent, session.resets_at, session.kind, nowMs) : ''}
      ${renderMetaRow(session, weekly, nowMs)}
    </div>`
  }

  const rows = accounts.map((a, idx) => {
    const session = a.limits.find((l) => l.kind === 'session')
    const weekly = a.limits.find((l) => l.kind === 'weekly_all')
    const heroCls = !session ? '' : (session.percent === 0 ? 'zero' : levelClass(session.percent, session.severity))
    return `${idx > 0 ? '<div class="hairline"></div>' : ''}
      <div class="acc-row">
        <div class="acc-head">
          <span class="acc-name" title="${esc(a.name)}">${esc(a.name)}</span>
          ${a.plan && a.plan !== p.gemini_plan ? `<span class="pg-plan">${esc(a.plan)}</span>` : ''}
          ${a.is_current ? `<span class="acc-dot" title="${tr('当前登录')}"></span>` : ''}
          ${!a.is_current && a.shared_from ? `<span class="pg-cloud" title="${esc(a.shared_from)} · ${fmtTime(a.observed_at)}">☁</span>` : ''}
          ${session ? `<span class="acc-hero num ${heroCls}">${session.percent}%</span>` : ''}
        </div>
        ${session ? renderBar(session.percent, session.resets_at, session.kind, nowMs) : ''}
        ${renderMetaRow(session, weekly, nowMs)}
      </div>`
  }).join('')

  return `<div class="provider-group">
    <div class="pg-head">
      <img class="pg-icon" src="assets/gemini.png" alt="" />
      <span class="pg-name">Gemini</span>
      ${p.gemini_plan ? `<span class="pg-plan">${esc(p.gemini_plan)}</span>` : ''}
    </div>
    ${rows}
  </div>`
}

function renderTodayAndSpeed(p) {
  const t = p.today || { tokens: { input: 0, output: 0, cache_read: 0, cache_write: 0 }, requests: 0, by_model: [] }
  const inpAll = (t.tokens.input || 0) + (t.tokens.cache_read || 0) + (t.tokens.cache_write || 0)
  let todayCost = 0
  let unpriced = 0
  for (const m of t.by_model || []) {
    const c = estimateCost(m.model, m.tokens)
    if (c == null) unpriced += m.requests || 1
    else todayCost += c
  }
  const costText = todayCost === 0 && unpriced > 0 ? '—' : `${unpriced > 0 ? '≥' : ''}${formatMoney(todayCost)}`

  const hasMulti = p.device_count > 1
  const tp = (uiState.tpIncludeRemote && hasMulti ? p.throughput_combined : p.throughput_local)
    || { total_speed: 0, generating: 0, tools: 0, readings: [], points_300s: [], remote_devices: [] }
  const active = tp.generating > 0
  const tier = speedTier(tp.total_speed, active)
  const tierText = getLang() === 'en' ? tier.en : tier.label
  const remoteNote = tp.remote_devices?.length ? ` · +${tp.remote_devices.length}` : ''
  const peak = Math.max(0, ...(tp.points_300s || []).map((pt) => (pt.measured || 0) + (pt.estimated || 0)))

  const srcDots = { claude: 'var(--data)', codex: 'var(--codex)', gemini: 'var(--gemini)' }
  const srcNames = { claude: 'Claude', codex: 'Codex', gemini: 'Gemini' }
  const srcHtml = (tp.readings || []).map((r) => `
    <span class="tp-src">
      <i class="tp-dot" style="background:${srcDots[r.source]}"></i>
      <span>${srcNames[r.source]}</span>
      <span class="muted num">${r.detected ? fmtSpeed(r.speed) : '—'}</span>
    </span>`).join('')

  let sharedRow = ''
  if (p.shared_today && p.device_count > 1) {
    const st = p.shared_today
    const shIn = (st.tokens_in || 0) + (st.tokens_cache_read || 0) + (st.tokens_cache_write || 0)
    sharedRow = `<div class="hairline"></div>
      <div class="cloud-today num">
        <span>☁ 全部 ${p.device_count} 台设备</span>
        <span>${tr('输出')} ${fmtTokens(st.tokens_out)} · 输入 ${fmtTokens(shIn)} · ${tr('请求')} ${st.requests}</span>
      </div>`
  }

  return `<div>
    <div class="today-head">
      <strong>${tr('今天')}</strong>
      <span class="muted" style="font-size:10.5px">${tr('全部来源')}</span>
    </div>
    <div class="today-grid">
      <div><div class="metric-lbl">${tr('输出')}</div><div class="metric-val num">${fmtTokens(t.tokens.output)}</div></div>
      <div><div class="metric-lbl">${tr('输入 · 含缓存')}</div><div class="metric-val num">${fmtTokens(inpAll)}</div></div>
      <div><div class="metric-lbl">${tr('请求')}</div><div class="metric-val num">${(t.requests || 0).toLocaleString()}</div></div>
    </div>
    <div class="today-sub num">
      <span>${tr('平均')} ${t.avg_speed != null ? fmtSpeed(t.avg_speed) + ' tok/s' : '—'}</span>
      <span>${t.peak_speed > 0 ? `${tr('峰值')} ${fmtSpeed(t.peak_speed)} tok/s` : ''}</span>
      <span>${tr('API 等值')} ${costText}</span>
    </div>
  </div>
  <div class="hairline"></div>
  <div>
    <button class="tp-btn" data-action="toggle-tp">
      <span style="font-weight:${tp.total_speed > 0 || uiState.tpExpanded ? 500 : 400}">${tr('生成速度')}</span>
      ${tp.remote_devices?.length ? `<span class="pg-cloud">☁</span>` : ''}
      <span class="spacer"></span>
      ${!uiState.tpExpanded && (tp.total_speed > 0 || active) ? renderMiniVehicleSvg(tp.total_speed, active) : ''}
      ${!uiState.tpExpanded ? `<span class="num" style="font-weight:${tp.total_speed > 0 ? 600 : 400};color:${tp.total_speed > 0 ? 'var(--text)' : 'var(--text2)'}">${fmtSpeed(tp.total_speed)} tok/s</span>` : ''}
      <span class="muted">${uiState.tpExpanded ? '▾' : '▸'}</span>
    </button>
    ${uiState.tpExpanded ? `<div class="tp-expanded">
      <div class="tp-top">
        ${renderSpeedOrbSvg(tp.total_speed, active, uiState.tpTick, 44)}
        <div class="tp-readout">
          <div class="num"><span class="tp-big">${fmtSpeed(tp.total_speed)}</span> <span class="muted" style="font-size:10.5px">tok/s</span></div>
          <div class="tp-tier">${esc(tierText + remoteNote)}</div>
        </div>
        <div class="tp-controls">
          <div class="chips">
            ${[60, 120, 300].map((s) => `<button class="chip ${uiState.tpRange === s ? 'on' : ''}" data-action="tp-range" data-val="${s}">${tr(s === 60 ? '1 分' : s === 120 ? '2 分' : '5 分')}</button>`).join('')}
          </div>
          ${hasMulti ? `<div class="chips">
            <button class="chip ${uiState.tpIncludeRemote ? 'on' : ''}" data-action="tp-scope" data-val="all">${tr('全部')}</button>
            <button class="chip ${!uiState.tpIncludeRemote ? 'on' : ''}" data-action="tp-scope" data-val="local">${tr('本机')}</button>
          </div>` : ''}
        </div>
      </div>
      <div class="meta-row num">
        <span>${tr('峰值')} ${fmtSpeed(peak)} tok/s</span>
        <span>${tp.generating > 0 ? `生成 ${tp.generating}` : (tp.total_speed > 0 ? '刚完成' : '待机')}</span>
      </div>
      ${renderThroughputAreaSvg(tp.points_300s, uiState.tpRange)}
      <div class="tp-sources">${srcHtml}</div>
    </div>` : ''}
  </div>
  ${sharedRow}`
}

export function renderUsageTab(p) {
  const nowMs = p.now || Date.now()
  const sections = [
    renderSingleProvider('Claude', 'claude.png', p.claude, nowMs),
    renderSingleProvider('Codex', 'codex.png', p.codex, nowMs),
    renderGeminiSection(p, nowMs),
  ].filter(Boolean)

  const quotaBlock = sections.length
    ? sections.join('<div class="hairline"></div>')
    : `<div class="muted" style="padding:18px 0;text-align:center">${tr('等待同步额度')}</div>`

  return `${p.last_error ? `<div class="banner">${esc(p.last_error)}</div>` : ''}
    ${quotaBlock}
    <div class="hairline"></div>
    ${renderTodayAndSpeed(p)}`
}

function renderSessionsTab(p) {
  const nowMs = p.now || Date.now()
  const cutoff = nowMs - uiState.sessionRangeDays * 86400_000
  const list = (p.sessions || []).filter((s) => s.last_activity_at >= cutoff)
  const maxTok = Math.max(1, ...list.map((s) => (s.tokens.input || 0) + (s.tokens.output || 0) + (s.tokens.cache_read || 0) + (s.tokens.cache_write || 0)))
  const srcColor = { claude: 'var(--data)', codex: 'var(--codex)', gemini: 'var(--gemini)' }

  const byDay = new Map()
  for (const s of list) {
    const d = new Date(s.last_activity_at)
    const key = `${d.getMonth() + 1}/${d.getDate()}`
    if (!byDay.has(key)) byDay.set(key, [])
    byDay.get(key).push(s)
  }

  const groupsHtml = [...byDay.entries()].map(([day, items]) => {
    const daySum = items.reduce((a, s) => a + (s.tokens.input + s.tokens.output + s.tokens.cache_read + s.tokens.cache_write), 0)
    return `<div>
      <div class="session-day num"><span>${esc(day)}</span><span class="muted">${fmtTokens(daySum)}</span></div>
      ${items.map((s) => {
        const tot = s.tokens.input + s.tokens.output + s.tokens.cache_read + s.tokens.cache_write
        const active = nowMs - s.last_activity_at < 180_000
        return `<div class="session-row" data-action="copy-session" data-source="${esc(s.source)}" data-id="${esc(s.id)}">
          <div class="session-top">
            ${active ? '<span class="acc-dot"></span>' : ''}
            <span class="session-title">${esc(s.title || s.project)}</span>
            <span class="num">${fmtTokens(tot)}</span>
          </div>
          <div class="session-meta">
            <span>${esc(s.project)}${s.model ? ' · ' + esc(modelDisplayName(s.model)) : ''}</span>
            <span class="num">${fmtTime(s.last_activity_at)}</span>
          </div>
          <div class="bar-track" style="height:2.5px"><div class="bar-fill" style="width:${(tot / maxTok) * 100}%;background:${srcColor[s.source] || 'var(--data)'}"></div></div>
        </div>`
      }).join('')}
    </div>`
  }).join('')

  return `<div class="chips">
      ${[[1, '24 小时'], [7, '7 天'], [30, '30 天']].map(([d, lbl]) =>
        `<button class="chip ${uiState.sessionRangeDays === d ? 'on' : ''}" data-action="sess-range" data-val="${d}">${tr(lbl)}</button>`).join('')}
    </div>
    ${uiState.copiedToast ? `<div class="muted" style="color:var(--live)">✓ ${esc(uiState.copiedToast)}</div>` : ''}
    ${list.length ? groupsHtml : `<div class="muted" style="padding:24px 0;text-align:center">${tr('没有会话')}</div>`}
    ${list.length ? `<div class="muted" style="font-size:10.5px">${tr('点击复制恢复命令')}</div>` : ''}`
}

export function renderStatsTab(p) {
  const now = new Date(p.now || Date.now())
  now.setHours(0, 0, 0, 0)
  const start = new Date(now)
  start.setDate(start.getDate() - (uiState.statsDays - 1))
  const dayKeys = []
  for (let i = 0; i < uiState.statsDays; i++) {
    const d = new Date(start)
    d.setDate(start.getDate() + i)
    const key = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`
    dayKeys.push({ key, label: `${d.getMonth() + 1}/${d.getDate()}`, total: 0 })
  }
  const minKey = dayKeys[0].key
  const rows = (p.daily_rows || []).filter((r) => r.day >= minKey)

  const byDay = new Map(dayKeys.map((d) => [d.key, d]))
  const byProj = new Map()
  const byModel = new Map()
  let totalAll = 0

  for (const r of rows) {
    const tot = (r.tokens.input || 0) + (r.tokens.output || 0) + (r.tokens.cache_read || 0) + (r.tokens.cache_write || 0)
    totalAll += tot
    if (byDay.has(r.day)) byDay.get(r.day).total += tot

    const pname = matchProjectRule(r.project, p.project_rules)
    let pe = byProj.get(pname)
    if (!pe) byProj.set(pname, pe = { name: pname, total: 0, bySource: { claude: 0, codex: 0, gemini: 0 } })
    pe.total += tot
    pe.bySource[r.source] = (pe.bySource[r.source] || 0) + tot

    const mk = `${r.source}:${r.model}`
    let me = byModel.get(mk)
    if (!me) byModel.set(mk, me = { model: r.model, source: r.source, total: 0 })
    me.total += tot
  }

  const maxDay = Math.max(1, ...dayKeys.map((d) => d.total))
  const labelEvery = Math.max(1, Math.ceil(dayKeys.length / 7))
  const barsHtml = `<div class="daily-bars">${dayKeys.map((d, i) => `
    <div class="daily-col" title="${d.key}: ${fmtTokens(d.total)}">
      <div class="daily-bar" style="height:${Math.max(2, (d.total / maxDay) * 56).toFixed(1)}px"></div>
      <span class="daily-lbl">${i % labelEvery === 0 || i === dayKeys.length - 1 ? d.label : ''}</span>
    </div>`).join('')}</div>`

  const vendors = aggregateByVendor(rows)
  const vendorSum = Math.max(1, vendors.reduce((a, v) => a + v.total, 0))
  const vendorHtml = vendors.length ? `<div>
    <div class="section-title">${tr('按 AI 厂商')}</div>
    ${vendors.map((v) => {
      const pct = Math.round((v.total / vendorSum) * 100)
      const costStr = v.cost === 0 && v.unpriced > 0 ? tr('未定价') : `${v.unpriced > 0 ? '≥' : ''}${formatMoney(v.cost)}`
      return `<div class="vendor-row">
        <div class="share-top">
          <i class="tp-dot" style="background:${v.color}"></i>
          <span class="share-name">${v.name}</span>
          <span class="num" style="font-weight:600">${fmtTokens(v.total)}</span>
          <span class="share-pct num">${pct}%</span>
        </div>
        <div class="bar-track" style="height:3.5px"><div class="bar-fill" style="width:${pct}%;background:${v.color}"></div></div>
        <div class="vendor-sub num">
          <span>入 ${fmtTokens(v.input)} · 出 ${fmtTokens(v.output)} · 缓 ${fmtTokens(v.cache)}</span>
          <span style="color:${v.cost > 0 ? 'var(--text)' : 'var(--text2)'};font-weight:${v.cost > 0 ? 500 : 400}">${costStr}</span>
        </div>
      </div>`
    }).join('')}
  </div>` : ''

  const projects = [...byProj.values()].sort((a, b) => b.total - a.total).slice(0, 5)
  const topProj = Math.max(1, projects[0]?.total || 1)
  const projHtml = projects.length ? `<div>
    <div class="section-title">${tr('按项目')}</div>
    ${projects.map((pr) => `<div class="share-row">
      <div class="share-top">
        <span class="share-name">${esc(pr.name)}</span>
        <span class="num">${fmtTokens(pr.total)}</span>
      </div>
      <div class="seg-bar">
        ${pr.bySource.claude > 0 ? `<span style="width:${(pr.bySource.claude / topProj) * 100}%;background:var(--data)"></span>` : ''}
        ${pr.bySource.codex > 0 ? `<span style="width:${(pr.bySource.codex / topProj) * 100}%;background:var(--codex)"></span>` : ''}
        ${pr.bySource.gemini > 0 ? `<span style="width:${(pr.bySource.gemini / topProj) * 100}%;background:var(--gemini)"></span>` : ''}
      </div>
    </div>`).join('')}
  </div>` : ''

  const models = [...byModel.values()].sort((a, b) => b.total - a.total).slice(0, 6)
  const srcColor = { claude: 'var(--data)', codex: 'var(--codex)', gemini: 'var(--gemini)' }
  const modelHtml = models.length ? `<div>
    <div class="section-title">${tr('按模型')}</div>
    ${models.map((m) => {
      const pct = Math.round((m.total / Math.max(1, totalAll)) * 100)
      return `<div class="share-row">
        <div class="share-top">
          <span class="share-name">${esc(modelDisplayName(m.model))}</span>
          <span class="num">${fmtTokens(m.total)}</span>
          <span class="share-pct num">${pct}%</span>
        </div>
        <div class="bar-track" style="height:3.5px"><div class="bar-fill" style="width:${pct}%;background:${srcColor[m.source] || 'var(--data)'}"></div></div>
      </div>`
    }).join('')}
  </div>` : ''

  return `<div class="chips">
      ${[[1, '今天'], [7, '7 天'], [30, '30 天']].map(([d, lbl]) =>
        `<button class="chip ${uiState.statsDays === d ? 'on' : ''}" data-action="stats-days" data-val="${d}">${tr(lbl)}</button>`).join('')}
    </div>
    <div>
      <div class="muted" style="font-size:11px">${tr('总 token')}</div>
      <div class="num" style="font-size:22px;font-weight:600">${fmtTokens(totalAll)}</div>
      ${barsHtml}
    </div>
    ${vendorHtml}
    ${projHtml}
    ${modelHtml}
    <div class="muted" style="font-size:10.5px">${tr('来自本机日志，同一条回复只算一次。')}</div>`
}

function renderSettingsTab(p) {
  const user = p.cloud_user
  return `<div class="settings-card">
      <div class="section-title" style="margin:0">Zhiliang Cloud</div>
      ${user ? `
        <div class="settings-row">
          <div>
            <div style="font-weight:600">${esc(user.name || user.email || 'Zhiliang')}</div>
            <div class="muted" style="font-size:10.5px">${esc(user.email || '')}</div>
          </div>
          <button class="btn secondary" data-action="logout">${tr('退出登录')}</button>
        </div>
        <label class="settings-row" style="cursor:pointer">
          <span>${tr('开启云同步')}</span>
          <input type="checkbox" ${p.cloud_sync_enabled ? 'checked' : ''} data-action="toggle-sync" />
        </label>
        <div class="settings-row">
          <span class="muted" style="font-size:10.5px">${p.last_sync_at ? `上次同步 ${fmtTime(p.last_sync_at)}` : '等待同步'}</span>
          <button class="btn secondary" data-action="open-web">${tr('打开网页版')}</button>
        </div>
      ` : `
        <button class="btn" data-action="login-browser" ${uiState.authBusy ? 'disabled' : ''}>${tr('浏览器一键登录')}</button>
        <div class="hairline"></div>
        <div class="muted" style="font-size:10.5px">${tr('邮箱验证码登录')}</div>
        <input class="input" type="email" placeholder="you@example.com" value="${esc(uiState.otpEmail)}" data-input="otp-email" />
        ${uiState.otpSent ? `<input class="input" type="text" placeholder="6 位验证码" value="${esc(uiState.otpCode)}" data-input="otp-code" />` : ''}
        <div style="display:flex;gap:6px">
          <button class="btn secondary" data-action="send-otp" ${uiState.authBusy ? 'disabled' : ''}>${tr('发送验证码')}</button>
          ${uiState.otpSent ? `<button class="btn" data-action="verify-otp" ${uiState.authBusy ? 'disabled' : ''}>${tr('登录验证')}</button>` : ''}
        </div>
      `}
      ${uiState.authMsg ? `<div class="muted" style="font-size:10.5px;color:var(--time)">${esc(uiState.authMsg)}</div>` : ''}
    </div>

    <div class="settings-card">
      <label class="settings-row" style="cursor:pointer">
        <span>${tr('开机自动启动')}</span>
        <input type="checkbox" ${uiState.autostart ? 'checked' : ''} data-action="toggle-autostart" />
      </label>
      <div class="settings-row">
        <span>${tr('外观')}</span>
        <div class="chips">
          ${[['auto', '跟随系统'], ['light', '浅色'], ['dark', '深色']].map(([k, lbl]) =>
            `<button class="chip ${uiState.theme === k ? 'on' : ''}" data-action="theme" data-val="${k}">${tr(lbl)}</button>`).join('')}
        </div>
      </div>
      <div class="settings-row">
        <span>${tr('语言')}</span>
        <div class="chips">
          ${[['zh', '中文'], ['en', 'EN'], ['ja', '日本語'], ['ko', '한국어']].map(([k, lbl]) =>
            `<button class="chip ${uiState.lang === k ? 'on' : ''}" data-action="lang" data-val="${k}">${lbl}</button>`).join('')}
        </div>
      </div>
    </div>

    <div class="muted" style="font-size:10.5px;text-align:center">Zhiliang for Windows v${esc(p.app_version || '0.14.3')}</div>`
}

function render() {
  if (typeof document === 'undefined') return
  const root = document.getElementById('app')
  if (!root) return
  const p = uiState.payload || {
    now: Date.now(), last_updated: Date.now(), app_version: '0.14.3',
    claude: { limits: [] }, codex: { limits: [] }, gemini_accounts: [], gemini_fallback_limits: [],
    today: { tokens: {}, requests: 0, by_model: [] }, sessions: [], daily_rows: [], device_count: 1,
  }
  const user = p.cloud_user
  const initial = (user?.name || user?.email || '?').trim()[0]?.toUpperCase() || '?'

  let bodyHtml = ''
  if (uiState.tab === 'usage') bodyHtml = renderUsageTab(p)
  else if (uiState.tab === 'sessions') bodyHtml = renderSessionsTab(p)
  else if (uiState.tab === 'stats') bodyHtml = renderStatsTab(p)
  else bodyHtml = renderSettingsTab(p)

  root.innerHTML = `
    <header class="header">
      <span class="brand-title"><img src="assets/icon.png" alt="" />知量 Zhiliang</span>
      <button class="account-btn ${user ? '' : 'signed-out'}" data-action="goto-settings">
        ${user ? `<span class="avatar">${esc(initial)}</span><span>${esc(user.name || user.email)}</span>` : `<span>${tr('登录')}</span>`}
      </button>
    </header>
    <nav class="tabbar">
      ${[['usage', '额度'], ['sessions', '会话'], ['stats', '统计'], ['settings', '设置']].map(([k, lbl]) =>
        `<button class="${uiState.tab === k ? 'on' : ''}" data-action="tab" data-val="${k}">${tr(lbl)}</button>`).join('')}
    </nav>
    <main class="scroll">${bodyHtml}</main>
    <div class="hairline"></div>
    <footer class="footer">
      <span class="num">${fmtTime(p.last_updated || Date.now())} 更新</span>
      <button class="footer-btn" data-action="refresh" title="${tr('刷新')}">↻</button>
      <span class="spacer"></span>
      <button class="footer-btn" data-action="goto-settings">${tr('设置')}</button>
      <button class="footer-btn" data-action="quit">${tr('退出')}</button>
    </footer>`
}

async function handleAction(el) {
  const act = el.dataset.action
  if (!act) return
  if (act === 'tab') { uiState.tab = el.dataset.val; render() }
  else if (act === 'goto-settings') { uiState.tab = 'settings'; render() }
  else if (act === 'toggle-tp') {
    uiState.tpExpanded = !uiState.tpExpanded
    render()
    if (uiState.tpExpanded) invoke('refresh_throughput').then((p) => { if (p) { uiState.payload = p; render() } })
  }
  else if (act === 'tp-range') { uiState.tpRange = Number(el.dataset.val); render() }
  else if (act === 'tp-scope') { uiState.tpIncludeRemote = el.dataset.val === 'all'; render() }
  else if (act === 'sess-range') { uiState.sessionRangeDays = Number(el.dataset.val); render() }
  else if (act === 'stats-days') { uiState.statsDays = Number(el.dataset.val); render() }
  else if (act === 'theme') { uiState.theme = el.dataset.val; writePref('theme', uiState.theme); applyTheme(); render() }
  else if (act === 'lang') { uiState.lang = el.dataset.val; setLang(uiState.lang); writePref('lang', uiState.lang); render() }
  else if (act === 'refresh') {
    const p = await invoke('refresh_now')
    if (p) { uiState.payload = p; render() }
  }
  else if (act === 'open-web') {
    await invoke('open_external', { url: uiState.payload?.cloud_base_url || 'https://app.quotlet.com' })
  }
  else if (act === 'quit') { await invoke('quit_app') }
  else if (act === 'login-browser') {
    uiState.authBusy = true; uiState.authMsg = '正在打开浏览器登录…'; render()
    try {
      const p = await invoke('login_browser')
      if (p) uiState.payload = p
      uiState.authMsg = '登录成功！'
      uiState.tab = 'usage'
    } catch (e) { uiState.authMsg = String(e) }
    uiState.authBusy = false; render()
  }
  else if (act === 'send-otp') {
    if (!uiState.otpEmail.trim()) { uiState.authMsg = '请输入邮箱地址'; render(); return }
    uiState.authBusy = true; uiState.authMsg = '正在发送验证码…'; render()
    try {
      await invoke('send_otp', { email: uiState.otpEmail.trim() })
      uiState.otpSent = true
      uiState.authMsg = '验证码已发送，请查收邮箱'
    } catch (e) { uiState.authMsg = String(e) }
    uiState.authBusy = false; render()
  }
  else if (act === 'verify-otp') {
    uiState.authBusy = true; uiState.authMsg = '正在验证…'; render()
    try {
      const p = await invoke('verify_otp', { email: uiState.otpEmail.trim(), code: uiState.otpCode.trim() })
      if (p) uiState.payload = p
      uiState.otpSent = false; uiState.otpCode = ''; uiState.authMsg = '登录成功！'; uiState.tab = 'usage'
    } catch (e) { uiState.authMsg = String(e) }
    uiState.authBusy = false; render()
  }
  else if (act === 'logout') {
    const p = await invoke('logout_cloud')
    if (p) uiState.payload = p
    uiState.authMsg = null; render()
  }
  else if (act === 'toggle-sync') {
    const p = await invoke('set_cloud_sync', { enabled: el.checked })
    if (p) { uiState.payload = p; render() }
  }
  else if (act === 'toggle-autostart') {
    try {
      if (el.checked) await invoke('plugin:autostart|enable')
      else await invoke('plugin:autostart|disable')
      uiState.autostart = el.checked
    } catch {}
    render()
  }
  else if (act === 'copy-session') {
    const src = el.dataset.source
    const id = el.dataset.id
    const cmd = src === 'codex' ? `codex resume ${id.replace(/^codex-/, '')}`
      : src === 'claude' ? `claude --resume ${id}` : id
    try { await navigator.clipboard.writeText(cmd) } catch {}
    uiState.copiedToast = `${tr('已复制命令')}: ${cmd}`
    render()
    setTimeout(() => { uiState.copiedToast = null; render() }, 2000)
  }
}

async function boot() {
  if (typeof document === 'undefined') return
  setLang(uiState.lang)
  applyTheme()
  const root = document.getElementById('app')
  root.addEventListener('click', (e) => {
    const target = e.target.closest('[data-action]')
    if (target && target.type !== 'checkbox') handleAction(target)
  })
  root.addEventListener('change', (e) => {
    const target = e.target.closest('[data-action]')
    if (target && target.type === 'checkbox') handleAction(target)
  })
  root.addEventListener('input', (e) => {
    const k = e.target.dataset?.input
    if (k === 'otp-email') uiState.otpEmail = e.target.value
    else if (k === 'otp-code') uiState.otpCode = e.target.value
  })

  try { uiState.autostart = Boolean(await invoke('plugin:autostart|is_enabled')) } catch {}
  const initial = await invoke('get_state')
  if (initial) uiState.payload = initial
  render()

  if (tauri?.event?.listen) {
    tauri.event.listen('zhiliang-state', (ev) => {
      if (ev?.payload) {
        uiState.payload = ev.payload
        render()
      }
    })
  }
  // 1 秒心跳驱动 SpeedOrb 微动效与展开时的 4 秒远端速度刷新
  setInterval(() => {
    if (!uiState.tpExpanded) return
    uiState.tpTick += 1
    render()
    if (uiState.tpTick % 4 === 0) {
      invoke('refresh_throughput').then((p) => { if (p) { uiState.payload = p; render() } })
    }
  }, 1000)
}

if (typeof window !== 'undefined' && typeof document !== 'undefined') {
  boot()
}
