import assert from 'node:assert/strict'
import { test } from 'node:test'
import { aggregateByVendor, estimateCost, formatMoney, vendorOf } from '../ui/pricing.js'
import { countdownParts, fmtTokens, modelDisplayName, setLang } from '../ui/format.js'
import { renderSpeedOrbSvg, speedTier } from '../ui/speed-orb.js'
import { renderStatsTab, renderUsageTab } from '../ui/app.js'

test('AI 厂商归属与 2026-12 官方 API 定价（含 GPT-6.2/6.1 与 Gemini 4）一致', () => {
  assert.equal(vendorOf('claude-opus-5-5', 'gemini'), 'anthropic')
  assert.equal(vendorOf('gpt-6.2-sol', 'codex'), 'openai')
  assert.equal(vendorOf('gemini-4-neon-high', 'gemini'), 'google')

  const neon = estimateCost('gemini-4-neon-high', { input: 200_000, output: 100_000, cache_read: 500_000, cache_write: 0 })
  assert.equal(formatMoney(neon), 'US$2.17')

  const sol = estimateCost('gpt-6.2-sol', { input: 500_000, output: 100_000, cache_read: 400_000, cache_write: 0 })
  assert.equal(formatMoney(sol), 'US$2.04')

  const vendors = aggregateByVendor([
    { source: 'claude', model: 'claude-opus-5-5', tokens: { input: 500_000, output: 100_000, cache_read: 1_000_000, cache_write: 200_000 }, requests: 10 },
    { source: 'codex', model: 'gpt-6.2-sol', tokens: { input: 500_000, output: 100_000, cache_read: 400_000, cache_write: 0 }, requests: 5 },
    { source: 'gemini', model: 'gemini-4-neon-high', tokens: { input: 200_000, output: 100_000, cache_read: 500_000, cache_write: 0 }, requests: 2 },
  ])
  assert.equal(vendors.length, 3)
  assert.equal(vendors[0].name, 'Anthropic')
})

test('SpeedOrb 交通工具档位、倒计时精准拆段与多 Google 账号渲染', () => {
  assert.equal(speedTier(0, false).id, 'idle')
  assert.equal(speedTier(15, false).id, 'walk')
  assert.equal(speedTier(60, false).id, 'bike')
  assert.equal(speedTier(120, false).id, 'car')
  assert.equal(speedTier(260, false).id, 'train')
  assert.equal(speedTier(420, false).id, 'plane')
  assert.match(renderSpeedOrbSvg(260, true, 1, 44), /<svg/)

  setLang('zh')
  const now = Date.parse('2026-12-07T10:00:00Z')
  const parts = countdownParts(now + 27 * 60_000, now)
  assert.deepEqual(parts, { prefix: '还有 ', duration: '27分钟', suffix: '' })
  assert.equal(fmtTokens(1_240_000_000), '1.24B')
  assert.equal(modelDisplayName('gemini-4-neon-high'), 'Gemini 4 Neon (High)')

  const html = renderUsageTab({
    now,
    claude: { plan: 'Pro', limits: [{ kind: 'session', percent: 25, resets_at: now + 27 * 60_000 }], shared_from: 'MacBook Pro' },
    codex: { plan: 'Plus', limits: [{ kind: 'session', percent: 0 }] },
    gemini_plan: 'Pro',
    gemini_accounts: [
      { id: 'a', name: 'win.google', plan: 'Pro', observed_at: now, is_current: true, limits: [{ kind: 'session', percent: 12, resets_at: now + 3600_000 }] },
      { id: 'b', name: 'mac.google', plan: 'Pro', observed_at: now, is_current: false, shared_from: 'MacBook Pro', limits: [{ kind: 'session', percent: 99.6, resets_at: now + 3600_000 }, { kind: 'session_scoped', scope: 'Claude / GPT', percent: 50 }] },
    ],
    today: { tokens: { input: 1000, output: 500, cache_read: 0, cache_write: 0 }, requests: 3, by_model: [] },
    device_count: 3,
    throughput_local: { total_speed: 100, generating: 1, tools: 0, readings: [], points_300s: [], remote_devices: [] },
    throughput_combined: { total_speed: 280, generating: 2, tools: 0, readings: [], points_300s: [], remote_devices: [{ device_id: 'm1', device_name: 'MacBook Pro', speed: 180 }] },
  })
  assert.match(html, /win\.google/)
  assert.match(html, /mac\.google/)
  assert.match(html, /99\.6%/)
  assert.match(html, /27分钟/)
  assert.match(html, /280 tok\/s/)
  assert.doesNotMatch(html, /Claude \/ GPT/)

  const todayDay = (() => {
    const d = new Date(now)
    return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`
  })()
  const statsHtml = renderStatsTab({
    now,
    daily_rows: [
      { day: todayDay, project: 'zhiliang', model: 'gemini-4-neon-high', source: 'gemini', tokens: { input: 200_000, output: 100_000, cache_read: 500_000, cache_write: 0 }, requests: 2 },
    ],
    project_rules: [],
  })
  assert.match(statsHtml, /Google/)
  assert.match(statsHtml, /US\$2\.17/)
})
