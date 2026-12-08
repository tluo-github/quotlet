// 动态 36 格刻度交通工具速度仪表（与 Mac 端 SpeedOrb 视觉一致）

export function speedTier(speed, active) {
  if (speed <= 0) {
    return active
      ? { id: 'starting', label: '启动中', en: 'Starting' }
      : { id: 'idle', label: '待机巡航', en: 'Idle' }
  }
  if (speed < 30) return { id: 'walk', label: '步行', en: 'Walking' }
  if (speed < 80) return { id: 'bike', label: '自行车', en: 'Cycling' }
  if (speed < 180) return { id: 'car', label: '跑车', en: 'Cruising' }
  if (speed < 350) return { id: 'train', label: '高铁', en: 'Express' }
  return { id: 'plane', label: '巡航客机', en: 'Jet speed' }
}

export function vehicleSvgPath(tierId) {
  switch (tierId) {
    case 'walk':
      return '<circle cx="12" cy="5" r="1.7"/><path d="M12 8.5l-2 4.5 2.5 2.5 1 4.5M10 13l-2.5 5M12 9.5l3 2.5"/>'
    case 'bike':
      return '<circle cx="6.5" cy="15.5" r="3"/><circle cx="17.5" cy="15.5" r="3"/><path d="M6.5 15.5L10 9h4.5l3 6.5M10 9l2.5 6.5h5M9 7h2.5"/>'
    case 'car':
      return '<path d="M3.5 14.5h17l-1.5-4.5-3.5-2h-5.5l-3.5 2-3 4.5z"/><circle cx="7.5" cy="15.5" r="1.8"/><circle cx="16.5" cy="15.5" r="1.8"/>'
    case 'train':
      return '<rect x="4" y="6.5" width="16" height="9" rx="3"/><path d="M4 12h16M8 15.5l-2 3M16 15.5l2 3"/><circle cx="8.5" cy="9.5" r="1"/><circle cx="15.5" cy="9.5" r="1"/>'
    case 'plane':
      return '<path d="M3 13l7-2 5-6h2l-2 6 5 1v2l-5 1 2 4h-2l-5-4-7-2z"/>'
    case 'starting':
      return '<circle cx="7" cy="12" r="1.4"/><circle cx="12" cy="12" r="1.4"/><circle cx="17" cy="12" r="1.4"/>'
    default: // idle moon
      return '<path d="M16.5 14.5A6.5 6.5 0 019.5 7.5a6.5 6.5 0 107 7z"/>'
  }
}

export function renderSpeedOrbSvg(speed, active, tick = 0, diameter = 42) {
  const fill = Math.min(1, Math.max(0, speed / 400))
  const tier = speedTier(speed, active)
  const ticks = []
  for (let i = 0; i < 36; i++) {
    const deg = -140 + i * 8
    const lit = i / 36 < fill
    ticks.push(
      `<rect x="20.3" y="2.2" width="1.4" height="3.2" rx="0.7" fill="${lit ? 'var(--throughput)' : 'var(--track)'}" transform="rotate(${deg} 21 21)" />`,
    )
  }
  const dx = speed > 0 ? (tick % 2 === 0 ? 0.9 : -0.9) : 0
  const strokeColor = speed > 0 ? 'var(--throughput)' : 'var(--text2)'
  return `<svg width="${diameter}" height="${diameter}" viewBox="0 0 42 42" aria-hidden="true">
    <circle cx="21" cy="21" r="20" fill="var(--surface)" stroke="var(--hairline)" stroke-width="1" />
    ${ticks.join('')}
    <g transform="translate(${10 + dx}, 10) scale(0.92)" fill="none" stroke="${strokeColor}" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round">
      ${vehicleSvgPath(tier.id)}
    </g>
    <circle cx="21" cy="34.5" r="1.6" fill="${active ? 'var(--live)' : 'var(--marker)'}" />
  </svg>`
}

export function renderMiniVehicleSvg(speed, active) {
  const tier = speedTier(speed, active)
  return `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="var(--throughput)" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${vehicleSvgPath(tier.id)}</svg>`
}

export function renderThroughputAreaSvg(points, rangeSeconds) {
  const sliceCount = Math.max(2, Math.floor(rangeSeconds / 2) + 1)
  const pts = (points || []).slice(-sliceCount)
  const W = 286
  const H = 68
  const padL = 2
  const padR = 26
  const padT = 6
  const padB = 14
  const plotW = W - padL - padR
  const plotH = H - padT - padB
  const peak = Math.max(10, ...pts.map((p) => (p.measured || 0) + (p.estimated || 0))) * 1.15

  if (pts.length < 2) {
    return `<svg width="100%" height="${H}" viewBox="0 0 ${W} ${H}"></svg>`
  }
  const xAt = (i) => padL + (i / (pts.length - 1)) * plotW
  const yAt = (v) => padT + plotH - Math.min(1, Math.max(0, v / peak)) * plotH

  const totalCoords = pts.map((p, i) => [xAt(i), yAt((p.measured || 0) + (p.estimated || 0))])
  const measCoords = pts.map((p, i) => [xAt(i), yAt(p.measured || 0)])
  const areaPath = `M${totalCoords[0][0]},${padT + plotH} `
    + totalCoords.map(([x, y]) => `L${x.toFixed(1)},${y.toFixed(1)}`).join(' ')
    + ` L${totalCoords[totalCoords.length - 1][0]},${padT + plotH} Z`
  const linePath = 'M' + measCoords.map(([x, y]) => `${x.toFixed(1)},${y.toFixed(1)}`).join(' L')
  const estPath = 'M' + totalCoords.map(([x, y]) => `${x.toFixed(1)},${y.toFixed(1)}`).join(' L')
  const hasEst = pts.some((p) => (p.estimated || 0) > 0)

  const midY = padT + plotH / 2
  const topVal = Math.round(peak)
  const midVal = Math.round(peak / 2)
  const fmtClock = (ms) => {
    const d = new Date(ms)
    return `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`
  }
  return `<svg width="100%" height="${H}" viewBox="0 0 ${W} ${H}">
    <defs>
      <linearGradient id="tpGrad" x1="0" y1="0" x2="0" y2="1">
        <stop offset="0%" stop-color="var(--throughput)" stop-opacity="0.22" />
        <stop offset="100%" stop-color="var(--throughput)" stop-opacity="0.01" />
      </linearGradient>
    </defs>
    <line x1="${padL}" y1="${padT}" x2="${padL + plotW}" y2="${padT}" stroke="var(--hairline)" />
    <line x1="${padL}" y1="${midY}" x2="${padL + plotW}" y2="${midY}" stroke="var(--hairline)" />
    <line x1="${padL}" y1="${padT + plotH}" x2="${padL + plotW}" y2="${padT + plotH}" stroke="var(--hairline)" />
    <path d="${areaPath}" fill="url(#tpGrad)" />
    <path d="${linePath}" fill="none" stroke="var(--throughput)" stroke-width="1.5" />
    ${hasEst ? `<path d="${estPath}" fill="none" stroke="var(--throughput)" stroke-width="1.3" stroke-dasharray="3 3" />` : ''}
    <text x="${W - 2}" y="${padT + 4}" text-anchor="end" font-size="8.5" fill="var(--text2)">${topVal}</text>
    <text x="${W - 2}" y="${midY + 3}" text-anchor="end" font-size="8.5" fill="var(--text2)">${midVal}</text>
    <text x="${padL}" y="${H - 2}" font-size="8.5" fill="var(--text2)">${fmtClock(pts[0].ts)}</text>
    <text x="${padL + plotW}" y="${H - 2}" text-anchor="end" font-size="8.5" fill="var(--text2)">${fmtClock(pts[pts.length - 1].ts)}</text>
  </svg>`
}
