// 与 Mac 端 Pricing.swift 与 Web analytics.js 100% 一致的 2026-12 官方 API 定价（USD / 1M tokens）

export const VENDOR_META = {
  anthropic: { id: 'anthropic', name: 'Anthropic', color: 'var(--data)' },
  openai: { id: 'openai', name: 'OpenAI', color: 'var(--codex)' },
  google: { id: 'google', name: 'Google', color: 'var(--gemini)' },
}

export function vendorOf(model, source) {
  const m = String(model || '').toLowerCase()
  if (m.startsWith('claude') || m.includes('opus') || m.includes('sonnet') || m.includes('haiku')) return 'anthropic'
  if (m.startsWith('gpt') || m.startsWith('codex') || m.startsWith('o1') || m.startsWith('o3') || m.startsWith('o4')) return 'openai'
  if (m.startsWith('gemini') || m.startsWith('gemma')) return 'google'
  if (source === 'codex') return 'openai'
  if (source === 'gemini') return 'google'
  return 'anthropic'
}

export function modelPrice(model) {
  const m = String(model || '').toLowerCase()
  if (!m) return null
  // Anthropic
  if (m.includes('opus')) return { in: 5, out: 25, cr: 0.5, cw: 6.25 }
  if (m.includes('sonnet')) return { in: 3, out: 15, cr: 0.3, cw: 3.75 }
  if (m.includes('haiku')) return { in: 1, out: 5, cr: 0.1, cw: 1.25 }
  // OpenAI
  if (m.includes('gpt-6.2-astra')) return { in: 8, out: 40, cr: 0.4, cw: 10 }
  if (m.includes('gpt-6.2-sol') || m.includes('gpt-6.1-sol')) return { in: 2, out: 10, cr: 0.1, cw: 2.5 }
  if (m.includes('gpt-5.4-nano')) return { in: 0.2, out: 1.25, cr: 0.02, cw: 0 }
  if (m.includes('gpt-5.4-mini')) return { in: 0.75, out: 4.5, cr: 0.075, cw: 0 }
  if (m.includes('gpt-5.4-pro')) return { in: 30, out: 180, cr: 0, cw: 0 }
  if (m.includes('gpt-5.4')) return { in: 2.5, out: 15, cr: 0.25, cw: 0 }
  if (m.includes('gpt-5.3-codex') || m.includes('gpt-5.2')) return { in: 1.75, out: 14, cr: 0.175, cw: 0 }
  if (m.includes('gpt-5.1') || m.includes('gpt-5')) return { in: 1.25, out: 10, cr: 0.125, cw: 0 }
  if (m.includes('gpt-4.1-nano')) return { in: 0.1, out: 0.4, cr: 0.025, cw: 0 }
  if (m.includes('gpt-4.1-mini')) return { in: 0.4, out: 1.6, cr: 0.1, cw: 0 }
  if (m.includes('gpt-4.1')) return { in: 2, out: 8, cr: 0.5, cw: 0 }
  if (m.includes('gpt-4o-mini')) return { in: 0.15, out: 0.6, cr: 0.075, cw: 0 }
  if (m.includes('gpt-4o')) return { in: 2.5, out: 10, cr: 1.25, cw: 0 }
  if (m.includes('o4-mini')) return { in: 1.1, out: 4.4, cr: 0.275, cw: 0 }
  if (m.includes('o3-pro')) return { in: 20, out: 80, cr: 0, cw: 0 }
  if (m.includes('o3')) return { in: 2, out: 8, cr: 0.5, cw: 0 }
  // Google
  if (m.includes('gemini-4-carbon') || m.includes('gemini-4-argon')) return { in: 4, out: 20, cr: 0.2, cw: 0 }
  if (m.includes('gemini-4-neon')) return { in: 3, out: 15, cr: 0.15, cw: 0 }
  if (m.includes('gemini-4-hydrogen')) return { in: 1.5, out: 7.5, cr: 0.075, cw: 0 }
  if (m.includes('gemini-3.5-pro') || m.includes('gemini-2.5-pro')) return { in: 1.25, out: 10, cr: 0.125, cw: 0 }
  if (m.includes('gemini-2.5-flash-lite')) return { in: 0.1, out: 0.4, cr: 0.01, cw: 0 }
  if (m.includes('gemini-2.5-flash') || m.includes('gemini-2.0-flash')) return { in: 0.3, out: 2.5, cr: 0.03, cw: 0 }
  return null
}

export function estimateCost(model, tokens) {
  const p = modelPrice(model)
  if (!p) return null
  return (
    ((tokens.input || 0) * p.in +
      (tokens.output || 0) * p.out +
      (tokens.cache_read || 0) * p.cr +
      (tokens.cache_write || 0) * p.cw) / 1e6
  )
}

export function formatMoney(usd) {
  if (usd >= 100) return `US$${Math.round(usd).toLocaleString()}`
  return `US$${usd.toFixed(2)}`
}

export function aggregateByVendor(rows) {
  const by = new Map()
  for (const r of rows || []) {
    const vid = vendorOf(r.model, r.source)
    let entry = by.get(vid)
    if (!entry) {
      entry = {
        ...VENDOR_META[vid],
        total: 0,
        input: 0,
        output: 0,
        cache: 0,
        requests: 0,
        cost: 0,
        unpriced: 0,
      }
      by.set(vid, entry)
    }
    const t = r.tokens || {}
    const inp = t.input || 0
    const out = t.output || 0
    const cache = (t.cache_read || 0) + (t.cache_write || 0)
    entry.input += inp
    entry.output += out
    entry.cache += cache
    entry.total += inp + out + cache
    entry.requests += r.requests || 0
    const c = estimateCost(r.model, t)
    if (c == null) entry.unpriced += r.requests || 1
    else entry.cost += c
  }
  return [...by.values()].sort((a, b) => b.total - a.total)
}
