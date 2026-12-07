import assert from 'node:assert/strict'
import { test } from 'node:test'
import { CloudSyncClient } from '../lib/cloud.mjs'
import {
  bucketsToLimitItems,
  mergeCachedAccount,
  parseAccountFromUserStatus,
  parseCLIQuotaBuckets,
  parsePlanFromLoadCodeAssist,
  parseQuotaBuckets,
} from '../lib/gemini.mjs'
import {
  buildDailyRows,
  computeThroughput,
  parseClaudeFile,
  parseCodexFile,
  parseGeminiTranscript,
} from '../lib/logs.mjs'

test('Gemini 用户身份、套餐与多账号配额解析和 Mac 端保持一致', () => {
  const acc = parseAccountFromUserStatus({ userStatus: { email: '  Win.User@Gmail.com ' } })
  assert.equal(acc.name, 'win.user')
  assert.equal(acc.key.length, 64)
  assert.equal(parseAccountFromUserStatus({ userStatus: { email: 'invalid' } }), null)

  assert.equal(parsePlanFromLoadCodeAssist({ response: { paidTier: { id: 'g1-pro-tier', name: 'Google AI Pro' } } }), 'Pro')
  assert.equal(parsePlanFromLoadCodeAssist({ response: { paidTier: { id: 'g1-ultra', name: 'Ultra' } } }), 'Ultra')

  const now = Date.parse('2026-12-07T10:00:00Z')
  const buckets = parseQuotaBuckets({
    response: {
      groups: [
        {
          displayName: 'Claude and GPT models',
          buckets: [{ bucketId: '3p-5h', displayName: '5h', window: '5h', remainingFraction: 0.4, resetTime: '2026-12-07T14:00:00Z' }],
        },
        {
          displayName: 'Gemini Models',
          buckets: [
            { bucketId: 'gemini-weekly', displayName: 'Weekly', window: 'weekly', remainingFraction: 0.739, resetTime: '2026-12-13T10:00:00Z' },
            { bucketId: 'gemini-5h', displayName: '5h', window: '5h', remainingFraction: 0.004, resetTime: '2026-12-07T12:00:00Z' },
          ],
        },
      ],
    },
  })
  const items = bucketsToLimitItems(buckets, now)
  assert.equal(items.length, 3)
  assert.equal(items[0].kind, 'session')
  assert.equal(items[0].percent, 99.6)
  assert.equal(items[1].kind, 'weekly_all')
  assert.equal(items[1].percent, 26.1)
  assert.equal(items[2].kind, 'session_scoped')
  assert.equal(items[2].scope, 'Claude / GPT')
  assert.equal(items[2].percent, 60)

  // agy usage --json 回退解析 & 过滤 epoch 1970 重置时间
  const cliBuckets = parseCLIQuotaBuckets({
    command: {
      data: {
        groups: [{
          name: 'Gemini Models',
          buckets: [{ id: 'gemini-5h', name: '5h', window: '5h', remaining_fraction: 0.85, reset_time: '1970-01-01T00:00:00Z' }],
        }],
      },
    },
  })
  assert.equal(cliBuckets.length, 1)
  assert.equal(cliBuckets[0].resetTime, null)

  // 多账号缓存保留独立账号且拒绝旧时间戳回退
  const a1 = { account: { key: 'a'.repeat(64), name: 'acct1' }, observedAt: 2000, buckets: cliBuckets }
  const a2 = { account: { key: 'b'.repeat(64), name: 'acct2' }, observedAt: 3000, buckets: cliBuckets }
  const merged = mergeCachedAccount(a2, mergeCachedAccount(a1, []))
  assert.equal(merged.length, 2)
  assert.equal(merged[0].account.name, 'acct2')
})

test('Claude / Codex / Gemini 日志解析、实时 tok/s 与云端全量/增量上报', async () => {
  const baseMs = Date.parse('2026-12-07T10:00:00Z')
  const claudeLog = [
    JSON.stringify({ timestamp: '2026-12-07T09:59:55Z', sessionId: 's-claude-1', cwd: 'C:\\Code\\quotlet', type: 'user', message: { content: 'Fix bug' } }),
    JSON.stringify({
      timestamp: '2026-12-07T09:59:59Z', sessionId: 's-claude-1', cwd: 'C:\\Code\\quotlet', type: 'assistant',
      message: { id: 'msg-1', model: 'claude-opus-5-5', stop_reason: 'end_turn', usage: { input_tokens: 100, output_tokens: 400, cache_read_input_tokens: 1000, cache_creation_input_tokens: 0 } },
    }),
  ].join('\n')
  const claude = parseClaudeFile(claudeLog, 'fallback', baseMs)
  assert.equal(claude.session.project, 'quotlet')
  assert.equal(claude.messages.length, 1)
  assert.equal(claude.messages[0].duration, 4)

  const codexLog = [
    JSON.stringify({ timestamp: '2026-12-07T09:59:50Z', type: 'session_meta', payload: { id: 'cx1', cwd: 'D:\\work\\demo' } }),
    JSON.stringify({ timestamp: '2026-12-07T09:59:50Z', type: 'turn_context', payload: { model: 'gpt-6.2-sol' } }),
    JSON.stringify({ timestamp: '2026-12-07T09:59:54Z', type: 'event_msg', payload: { type: 'task_started' } }),
    JSON.stringify({
      timestamp: '2026-12-07T09:59:59Z', type: 'event_msg',
      payload: {
        type: 'token_count',
        rate_limits: { plan_type: 'plus', primary: { used_percent: 12.5, resets_at: 1796650000 }, secondary: { used_percent: 40 } },
        info: { total_token_usage: { output_tokens: 500 }, last_token_usage: { input_tokens: 200, cached_input_tokens: 50, output_tokens: 500 } },
      },
    }),
  ].join('\n')
  const codex = parseCodexFile(codexLog, 'fallback', baseMs)
  assert.equal(codex.session.project, 'demo')
  assert.equal(codex.codexLimits.plan, 'Plus')
  assert.equal(codex.codexLimits.limits[0].percent, 12.5)

  const gemLog = [
    JSON.stringify({ timestamp: '2026-12-07T09:59:56Z', cwd: 'C:\\Code\\quotlet', role: 'user', content: 'Check quota' }),
    JSON.stringify({ timestamp: '2026-12-07T09:59:58Z', model: 'gemini-4-neon-high', usage: { inputTokens: 80, outputTokens: 200, cacheReadTokens: 300 } }),
  ].join('\n')
  const gem = parseGeminiTranscript(gemLog, 'conv-1', baseMs, false)
  assert.equal(gem.session.project, 'quotlet')
  assert.equal(gem.messages[0].tokens.output, 200)

  const allMessages = [...claude.messages, ...codex.messages, ...gem.messages].sort((a, b) => a.ts - b.ts)
  const tp = computeThroughput(allMessages, [], baseMs, 30)
  // 09:59:59 时刻：Claude (400/4=100) + Codex (500/5=100) = 200 tok/s
  assert.equal(tp.total_speed, 200)
  assert.equal(tp.by_source.claude, 100)
  assert.equal(tp.by_source.codex, 100)
  assert.ok(tp.samples.length > 0)

  const daily = buildDailyRows(allMessages)
  assert.equal(daily.length, 3)

  const calls = []
  const client = new CloudSyncClient({
    token: 'tok',
    deviceName: 'Win-Workstation',
    machineId: 'win:test-guid-1234',
    requestFn: async (method, path, body) => {
      calls.push({ method, path, body })
      if (path === '/api/ingest/heartbeat') return { ok: true, gemini_accounts: true, throughput: true }
      return { ok: true }
    },
  })
  const geminiState = {
    activeKey: 'c'.repeat(64),
    accounts: [{
      account: { key: 'c'.repeat(64), name: 'win.google' },
      plan: 'Pro',
      observedAt: baseMs,
      buckets: [{ id: 'gemini-5h', groupName: 'Gemini Models', displayName: '5h', window: '5h', remainingFraction: 0.7, resetTime: baseMs + 3600_000 }],
    }],
    cliLimits: null,
  }
  await client.syncAll({
    logs: { sessions: [claude.session, codex.session, gem.session], messages: allMessages, activities: [], codexLimits: codex.codexLimits },
    gemini: geminiState,
    now: baseMs,
  })
  assert.ok(calls.some((c) => c.path === '/api/ingest/heartbeat' && c.body.gemini_account_key === 'c'.repeat(64)))
  assert.ok(calls.some((c) => c.path === '/api/ingest/usage' && c.body.provider === 'gemini' && c.body.account_name === 'win.google'))
  assert.ok(calls.some((c) => c.path === '/api/ingest/usage' && c.body.provider === 'codex'))
  assert.ok(calls.some((c) => c.path === '/api/ingest/sessions' && c.body.sessions.length === 3))
  assert.ok(calls.some((c) => c.path === '/api/ingest/daily' && c.body.full === true && c.body.rows.length === 3))
  assert.ok(calls.some((c) => c.path === '/api/ingest/throughput' && c.body.total_speed === 200))
})
