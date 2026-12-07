#!/usr/bin/env node
import { clearCredentials, CloudSyncClient, DEFAULT_CLOUD_BASE, geminiCachePath, loadCredentials, loginWithBrowser, loginWithEmail } from './lib/cloud.mjs'
import { bucketsToLimitItems, fetchGeminiQuota } from './lib/gemini.mjs'
import { computeThroughput, scanLocalLogs } from './lib/logs.mjs'

const args = process.argv.slice(2)
const cmd = args[0] || 'run'

function flagValue(name) {
  const idx = args.indexOf(name)
  return idx >= 0 && idx + 1 < args.length ? args[idx + 1] : null
}

function tsLabel() {
  return new Date().toTimeString().slice(0, 8)
}

async function cmdLogin() {
  const baseUrl = flagValue('--url') || DEFAULT_CLOUD_BASE
  const email = flagValue('--email')
  const creds = email ? await loginWithEmail(email, baseUrl) : await loginWithBrowser(baseUrl)
  console.log(`登录成功：${creds.user?.email || creds.user?.name || 'Quotlet User'}（设备：${creds.deviceName}）`)
}

async function cmdLogout() {
  clearCredentials()
  console.log('已退出登录并清理本地凭据。')
}

async function cmdStatus() {
  const creds = loadCredentials()
  console.log(`账号状态：${creds ? `已登录（${creds.user?.email || creds.user?.name || 'Token'} @ ${creds.baseUrl}）` : '未登录（请运行 node quotlet-sync.mjs login）'}`)
  const [logs, gemini] = await Promise.all([
    Promise.resolve(scanLocalLogs()),
    fetchGeminiQuota({ cacheFile: geminiCachePath() }),
  ])
  const tp = computeThroughput(logs.messages, logs.activities)
  console.log(`本机会话：${logs.sessions.length} 条（近 30 天） · 实时速度：${tp.total_speed} tok/s`)
  if (logs.codexLimits?.limits?.length) {
    console.log(`Codex 额度：${logs.codexLimits.limits.map((l) => `${l.kind}=${l.percent}%`).join(', ')}`)
  }
  if (gemini.accounts.length) {
    for (const acc of gemini.accounts) {
      const items = bucketsToLimitItems(acc.buckets)
      const session = items.find((i) => i.kind === 'session')
      const weekly = items.find((i) => i.kind === 'weekly_all')
      const mark = acc.account?.key === gemini.activeKey ? '●' : ' '
      console.log(`Gemini ${mark} ${acc.account?.name || 'unknown'} (${acc.plan || '—'}): 5h=${session?.percent ?? '—'}%, week=${weekly?.percent ?? '—'}%`)
    }
  } else if (gemini.cliLimits) {
    const items = bucketsToLimitItems(gemini.cliLimits.buckets)
    const session = items.find((i) => i.kind === 'session')
    console.log(`Gemini (agy CLI): 5h=${session?.percent ?? '—'}%`)
  } else {
    console.log('Gemini 额度：未检测到运行中的 Antigravity 或本地缓存')
  }
}

async function cmdOnce() {
  const creds = loadCredentials()
  if (!creds) {
    console.error('尚未登录，请先运行：node quotlet-sync.mjs login')
    process.exit(1)
  }
  const client = new CloudSyncClient(creds)
  const [logs, gemini] = await Promise.all([
    Promise.resolve(scanLocalLogs()),
    fetchGeminiQuota({ cacheFile: geminiCachePath() }),
  ])
  await client.syncAll({ logs, gemini })
  const tp = computeThroughput(logs.messages, logs.activities)
  console.log(`[${tsLabel()}] 同步完成：${logs.sessions.length} 个会话，${gemini.accounts.length} 个 Gemini 账号，实时速度 ${tp.total_speed} tok/s`)
}

async function cmdRun() {
  let creds = loadCredentials()
  if (!creds) {
    console.log('尚未登录 Quotlet Cloud，先启动一键登录流程...')
    creds = await loginWithBrowser(flagValue('--url') || DEFAULT_CLOUD_BASE)
    console.log(`登录成功：${creds.user?.email || creds.user?.name || 'Quotlet User'}`)
  }
  const client = new CloudSyncClient(creds)
  let lastFullScan = 0
  let busy = false

  const tick = async () => {
    if (busy) return
    busy = true
    try {
      const now = Date.now()
      const doFull = now - lastFullScan >= 30_000
      if (doFull) {
        const [logs, gemini] = await Promise.all([
          Promise.resolve(scanLocalLogs({ now })),
          fetchGeminiQuota({ cacheFile: geminiCachePath() }),
        ])
        await client.syncAll({ logs, gemini, now })
        lastFullScan = now
      } else {
        // 4 秒快轮询：只扫描近 1 天日志提取实时生成速度，活跃时秒级同步给 Mac 和网页端
        const fastLogs = scanLocalLogs({ now, days: 1 })
        await client.syncThroughput(fastLogs, now)
      }
    } catch (err) {
      if (err?.status === 401) {
        console.error(`[${tsLabel()}] 登录已失效，请重新运行 node quotlet-sync.mjs login`)
        process.exit(1)
      }
      console.error(`[${tsLabel()}] 同步异常（稍后自动重试）: ${err?.message || err}`)
    } finally {
      busy = false
    }
  }

  console.log(`[${tsLabel()}] Quotlet Windows 同步端已启动（设备：${creds.deviceName || 'Windows'} → ${creds.baseUrl}）`)
  console.log('按 Ctrl+C 停止；可用 install-startup.ps1 配置开机后台静默自启。')
  await tick()
  setInterval(tick, 4000)
}

switch (cmd) {
  case 'login': await cmdLogin(); break
  case 'logout': await cmdLogout(); break
  case 'status': await cmdStatus(); break
  case 'once': await cmdOnce(); break
  case 'run': await cmdRun(); break
  default:
    console.log('用法: node quotlet-sync.mjs <login|run|once|status|logout> [--email user@example.com] [--url https://app.quotlet.com]')
}
