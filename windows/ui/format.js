const DICTS = {
  en: {
    '额度': 'Quotas', '会话': 'Sessions', '统计': 'Stats', '设置': 'Settings',
    '登录': 'Sign in', '退出登录': 'Sign out', '退出': 'Quit', '刷新': 'Refresh',
    '今天': 'Today', '全部来源': 'All providers', '输出': 'Output', '输入 · 含缓存': 'Input · incl. cache',
    '请求': 'Requests', '平均': 'Avg', '峰值': 'Peak', 'API 等值': 'API equiv.',
    '生成速度': 'Speed', '全部': 'All', '本机': 'Local', '1 分': '1m', '2 分': '2m', '5 分': '5m',
    '5 小时': '5h', '本周': 'Week', '今日': 'Daily', 'Claude / GPT 限额': 'Claude / GPT limits',
    '已到重置时间': 'Reset due', '等待同步额度': 'Waiting for quota sync',
    '按 AI 厂商': 'By AI vendor', '按项目': 'By project', '按模型': 'By model',
    '总 token': 'Total tokens', '未定价': 'Unpriced',
    '24 小时': '24h', '7 天': '7d', '30 天': '30d', '没有会话': 'No sessions in this range',
    '点击复制恢复命令': 'Click a session to copy resume command', '已复制命令': 'Copied resume command',
    '云同步': 'Cloud Sync', '开启云同步': 'Enable Cloud Sync', '浏览器一键登录': 'Sign in with Browser',
    '邮箱验证码登录': 'Email code sign-in', '发送验证码': 'Send code', '登录验证': 'Verify & Sign in',
    '开机自动启动': 'Launch at Windows startup', '外观': 'Appearance', '跟随系统': 'System', '浅色': 'Light', '深色': 'Dark',
    '语言': 'Language', '打开网页版': 'Open Web Dashboard', '当前登录': 'Active account',
    '来自本机日志，同一条回复只算一次。': 'From local logs; each reply is counted once.',
  },
  ja: {
    '额度': '使用枠', '会话': 'セッション', '统计': '統計', '设置': '設定',
    '登录': 'ログイン', '退出登录': 'ログアウト', '退出': '終了', '刷新': '更新',
    '今天': '今日', '全部来源': 'すべての提供元', '输出': '出力', '输入 · 含缓存': '入力 · キャッシュ込',
    '请求': 'リクエスト', '平均': '平均', '峰值': '最高', 'API 等值': 'API 換算',
    '生成速度': '生成速度', '全部': '全部', '本机': '本機', '1 分': '1 分', '2 分': '2 分', '5 分': '5 分',
    '5 小时': '5 時間', '本周': '今週', '今日': '本日', 'Claude / GPT 限额': 'Claude / GPT の使用枠',
    '已到重置时间': 'リセット時刻', '等待同步额度': '使用枠データを待っています',
    '按 AI 厂商': 'AI ベンダー別', '按项目': 'プロジェクト別', '按模型': 'モデル別',
    '总 token': '合計トークン', '未定价': '価格不明',
    '24 小时': '24 時間', '7 天': '7 日', '30 天': '30 日', '没有会话': 'セッションがありません',
    '点击复制恢复命令': 'クリックで再開コマンドをコピー', '已复制命令': 'コマンドをコピーしました',
    '云同步': 'クラウド同期', '开启云同步': 'クラウド同期を有効化', '浏览器一键登录': 'ブラウザでログイン',
    '邮箱验证码登录': 'メール認証コード', '发送验证码': 'コード送信', '登录验证': '認証してログイン',
    '开机自动启动': 'Windows 起動時に自動起動', '外观': '外観', '跟随系统': 'システム', '浅色': 'ライト', '深色': 'ダーク',
    '语言': '言語', '打开网页版': 'Web 版を開く', '当前登录': 'ログイン中',
    '来自本机日志，同一条回复只算一次。': 'ローカルログから集計。同じ返信は 1 回だけ数えます。',
  },
  ko: {
    '额度': '한도', '会话': '세션', '统计': '통계', '设置': '설정',
    '登录': '로그인', '退出登录': '로그아웃', '退出': '종료', '刷新': '새로 고침',
    '今天': '오늘', '全部来源': '모든 제공자', '输出': '출력', '输入 · 含缓存': '입력 · 캐시 포함',
    '请求': '요청', '平均': '평균', '峰值': '최고', 'API 等值': 'API 환산',
    '生成速度': '생성 속도', '全部': '전체', '本机': '로컬', '1 分': '1분', '2 分': '2분', '5 分': '5분',
    '5 小时': '5시간', '本周': '이번 주', '今日': '오늘', 'Claude / GPT 限额': 'Claude / GPT 한도',
    '已到重置时间': '재설정 시간', '等待同步额度': '한도 동기화 대기 중',
    '按 AI 厂商': 'AI 벤더별', '按项目': '프로젝트별', '按模型': '모델별',
    '总 token': '총 토큰', '未定价': '미정',
    '24 小时': '24시간', '7 天': '7일', '30 天': '30일', '没有会话': '세션이 없습니다',
    '点击复制恢复命令': '클릭하여 재개 명령 복사', '已复制命令': '명령을 복사했습니다',
    '云同步': '클라우드 동기화', '开启云同步': '클라우드 동기화 켜기', '浏览器一键登录': '브라우저로 로그인',
    '邮箱验证码登录': '이메일 코드 로그인', '发送验证码': '코드 보내기', '登录验证': '확인 및 로그인',
    '开机自动启动': 'Windows 시작 시 자동 실행', '外观': '외관', '跟随系统': '시스템', '浅色': '라이트', '深色': '다크',
    '语言': '언어', '打开网页版': '웹 대시보드 열기', '当前登录': '로그인 중',
    '来自本机日志，同一条回复只算一次。': '로컬 로그 기준이며 같은 응답은 한 번만 셉니다.',
  },
}

let currentLang = 'zh'
export function setLang(l) { currentLang = l || 'zh' }
export function getLang() { return currentLang }

export function tr(zh) {
  if (currentLang === 'zh' || currentLang === 'zh-Hant') return zh
  return DICTS[currentLang]?.[zh] || DICTS.en[zh] || zh
}

export function fmtTokens(n) {
  const v = Number(n) || 0
  if (v >= 1e9) return (v / 1e9).toFixed(2) + 'B'
  if (v >= 1e6) return (v / 1e6).toFixed(1) + 'M'
  if (v >= 1e3) return (v / 1e3).toFixed(1) + 'K'
  return String(Math.round(v))
}

export function fmtSpeed(n) {
  const v = Number(n) || 0
  if (v >= 100) return String(Math.round(v))
  if (v >= 10) return String(Math.round(v))
  return v > 0 ? v.toFixed(1) : '0'
}

export function fmtTime(ms) {
  const d = new Date(ms)
  return `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`
}

export function fmtDuration(ms) {
  const total = Math.max(0, Math.round(ms / 1000))
  const d = Math.floor(total / 86400)
  const h = Math.floor((total % 86400) / 3600)
  const m = Math.floor((total % 3600) / 60)
  if (currentLang === 'en') {
    if (d > 0) return h > 0 ? `${d}d ${h}h` : `${d}d`
    if (h > 0) return m > 0 ? `${h}h ${m}m` : `${h}h`
    return m > 0 ? `${m} min` : '<1 min'
  }
  if (currentLang === 'ja') {
    if (d > 0) return h > 0 ? `${d}日${h}時間` : `${d}日`
    if (h > 0) return m > 0 ? `${h}時間${m}分` : `${h}時間`
    return m > 0 ? `${m}分` : '1分未満'
  }
  if (currentLang === 'ko') {
    if (d > 0) return h > 0 ? `${d}일 ${h}시간` : `${d}일`
    if (h > 0) return m > 0 ? `${h}시간 ${m}분` : `${h}시간`
    return m > 0 ? `${m}분` : '1분 미만'
  }
  if (d > 0) return h > 0 ? `${d}天${h}小时` : `${d}天`
  if (h > 0) return m > 0 ? `${h}小时${m}分` : `${h}小时`
  return m > 0 ? `${m}分钟` : '不到1分钟'
}

export function countdownParts(resetMs, nowMs) {
  const diff = resetMs - nowMs
  if (!resetMs || diff <= 0) return null
  const dur = fmtDuration(diff)
  if (currentLang === 'en') return { prefix: '', duration: dur, suffix: ' left' }
  if (currentLang === 'ja') return { prefix: '残り ', duration: dur, suffix: '' }
  if (currentLang === 'ko') return { prefix: '', duration: dur, suffix: ' 남음' }
  return { prefix: '还有 ', duration: dur, suffix: '' }
}

export function modelDisplayName(id) {
  if (!id) return ''
  if (/^gpt/i.test(id)) return 'GPT' + id.slice(3)
  if (/^gemini-/i.test(id)) {
    const parts = id.split('-')
    let effort = null
    if (['low', 'medium', 'high'].includes((parts[parts.length - 1] || '').toLowerCase())) {
      const last = parts.pop()
      effort = last[0].toUpperCase() + last.slice(1).toLowerCase()
    }
    const base = parts.map((p) => (/^[a-z]/i.test(p) ? p[0].toUpperCase() + p.slice(1) : p)).join(' ')
    return effort ? `${base} (${effort})` : base
  }
  if (!id.startsWith('claude-')) return id
  const parts = id.split('-')
  if (parts[0] === 'claude') parts.shift()
  if (/^\d{8}$/.test(parts[parts.length - 1] || '')) parts.pop()
  if (!parts.length) return id
  const fam = parts[0][0].toUpperCase() + parts[0].slice(1)
  return parts.length > 1 ? `${fam} ${parts.slice(1).join('.')}` : fam
}

export function matchProjectRule(project, rules) {
  for (const r of rules || []) {
    const pat = String(r.pattern || '').trim()
    const target = String(r.target || '').trim()
    if (!pat || !target) continue
    const escaped = pat.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*')
    if (new RegExp(`^${escaped}$`, 'i').test(project)) return target
  }
  return project
}
