import Combine
import AppKit
import Foundation
import ServiceManagement

struct AccountQuota: Identifiable {
    let id: String
    let name: String
    let plan: String?
    let observedAt: Date
    let limits: [LimitItem]
    let isCurrent: Bool
    /// 本机实时刷新中（例如 IDE 与 CLI 同时登录了不同账号时，另一端也在实时更新、不应标记过期）。
    var isLive: Bool = false
    /// 有 agy 进程正在用这个账号，或桌面端 Antigravity 当前登录（显示绿点）
    var isRunning: Bool = false
    /// 非 nil 表示该账号额度来自其他 Mac / Windows 上报的云端快照
    var sharedDeviceName: String? = nil
    /// 没有额度数据时显示的说明（例如 clix 的 Claude 档案还没登录、凭据过期）
    var note: String? = nil
    /// 有额度数据但处于冷却/旧数据时的轻提示（如「额度暂停刷新到 12:30」）
    var statusHint: String? = nil
}

@MainActor
final class Store: ObservableObject {
    @Published private(set) var usage: UsageSnapshot?
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var errorMessage: String?
    @Published private(set) var needsCredentialAuthorization = false
    @Published private(set) var isLoading = false
    /// 上次失败是网络不通或被地区拒绝（403），界面上提示去设置代理
    @Published private(set) var needsProxyHint = false
    /// 上次失败是不是被限流（429）。限流时不能每分钟重试，否则限流会一直持续。
    private var rateLimited = false
    /// 由 `haiyin` 返回的主账号冷却截止时间与旧数据标记（约定 A）
    @Published private(set) var claudeCooldownUntil: Date?
    private var claudeNextFetchAfter: Date?
    private var claudeIsStale = false
    private var claudeLastSuccessAt: Date?

    @Published private(set) var local: LocalSnapshot?
    @Published private(set) var isScanning = false

    /// 免钥匙串读取 Claude 额度（通过 Claude Code 官方 statusLine 接收实时 rate_limits）
    @Published private(set) var claudeStatusLineEnabled: Bool = false
    /// 是否已启用任意一种 Claude 额度来源（免钥匙串 statusLine 或 钥匙串 API）
    var hasClaudeQuotaSource: Bool { claudeStatusLineEnabled || usageAPIEnabled }

    /// 默认只读本机日志。只有用户主动开启后，才可读取 Claude 登录凭证并查询额度接口。
    @Published var usageAPIEnabled: Bool {
        didSet {
            guard usageAPIEnabled != oldValue else { return }
            quotaEstimator = ClaudeQuotaEstimator()
            UserDefaults.standard.set(usageAPIEnabled, forKey: UsageAPI.enabledKey)
            apiGeneration += 1
            usageTask?.cancel()
            connectionTask?.cancel()
            isLoading = false
            isTesting = false
            errorMessage = nil
            needsCredentialAuthorization = false
            needsProxyHint = false
            rateLimited = false
            claudeCooldownUntil = nil
            claudeNextFetchAfter = nil
            claudeIsStale = false
            claudeLastSuccessAt = nil
            connectionTest = nil
            if usageAPIEnabled {
                if let (cached, date) = UsageCache.load() {
                    usage = cached
                    lastUpdated = date
                    quotaEstimator.observe(cached, at: date, messages: [])
                }
                else { lastUpdated = nil }
                refreshUsage()
            } else if claudeStatusLineEnabled, let snap = ClaudeStatusLineManager.shared.latest {
                applyStatusLineSnapshot(snap, force: true)
            } else {
                usage = nil
                Notifier.shared.cancelResetReminders(provider: "Claude")
                lastUpdated = local == nil ? nil : Date()
            }
            if !usageAPIEnabled { claudeClixAccounts = [] }
        }
    }

    /// clix 的 Claude 档案额度（含主账号 default）。只在开启额度接口后读取，和主账号一样需要用户授权读凭证。
    @Published private(set) var claudeClixAccounts: [Clix.ClaudeAccount] = []
    private var isFetchingClaudeClix = false
    /// clix 的 Codex 档案额度（含主账号 default）。独立于本地日志扫描，不阻塞刷新。
    @Published private(set) var codexClixAccounts: [Clix.CodexAccount] = []
    private var isFetchingCodexClix = false
    private var lastCodexClixFetchAt = Date.distantPast
    private var apiGeneration = 0
    private var usageTask: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    private var quotaEstimator = ClaudeQuotaEstimator()

    func displayedClaudeUsage(now: Date) -> UsageSnapshot? {
        if let shared = sharedClaude { return shared.snapshot(now: now) }
        return localClaudeUsage(now: now)
    }

    /// 本机 Claude 额度的采集时间（接口或 statusLine）；没有本机额度时为 nil
    private var localClaudeObservedAt: Date? {
        if usageAPIEnabled, usage != nil { return lastUpdated }
        if claudeStatusLineEnabled { return ClaudeStatusLineManager.shared.latest?.observedAt ?? lastUpdated }
        return nil
    }

    private func localClaudeRawLimits(now: Date) -> [LimitItem] {
        if !usageAPIEnabled, claudeStatusLineEnabled, let snap = ClaudeStatusLineManager.shared.latest {
            return snap.toUsageSnapshot(now: now).limits
        }
        return usage?.limits ?? []
    }

    /// 其他 Mac 上报的、比本机更新的额度（同一账号的额度是同一份数据）
    var sharedClaude: SharedQuota? {
        let now = Date()
        let main = claudeClixAccounts.first(where: \.isDefault) ?? claudeClixAccounts.first
        if usageAPIEnabled, Clix.hasHaiyin, let email = SharedQuotaResolver.normalizedEmail(main?.email) {
            return SharedCloud.shared.quota(.claude, email: email, localObservedAt: localClaudeObservedAt, now: now)
        }
        return SharedCloud.shared.quota(.claude, localObservedAt: localClaudeObservedAt, localLimits: localClaudeRawLimits(now: now), now: now)
    }
    var sharedCodex: SharedQuota? {
        let now = Date()
        if Clix.hasHaiyin, let email = SharedQuotaResolver.normalizedEmail(codexClixAccounts.first(where: \.isDefault)?.email) {
            return SharedCloud.shared.quota(.codex, email: email, localObservedAt: localCodexLimits?.observedAt, now: now)
        }
        return SharedCloud.shared.quota(.codex, localObservedAt: localCodexLimits?.observedAt, localLimits: localCodexLimits?.limitItems(now: now) ?? [], now: now)
    }
    var sharedGemini: SharedQuota? {
        let now = Date()
        let account = local?.geminiQuota.activeKey ?? local?.geminiLimits?.account?.key ?? "default"
        if Clix.hasHaiyin, let email = local?.geminiQuota.emailByKey[account] {
            return SharedCloud.shared.quota(.gemini, email: email, localObservedAt: local?.geminiLimits?.observedAt, now: now)
        }
        return SharedCloud.shared.quota(.gemini, account: account, localObservedAt: local?.geminiLimits?.observedAt,
                                        localLimits: local?.geminiLimits?.limitItems(now: now) ?? [], now: now)
    }
    /// 本机或其他 Mac 有 Claude 额度可显示
    var hasClaudeQuotaDisplay: Bool { hasClaudeQuotaSource || sharedClaude != nil }

    /// 已过重置时间的窗口按 0% 显示，与免钥匙串、Codex、Gemini 和云端共享快照保持一致。
    nonisolated static func normalizingExpiredLimits(_ snapshot: UsageSnapshot, now: Date) -> UsageSnapshot {
        let limits = snapshot.limits.map { item -> LimitItem in
            guard let reset = item.resetsAt, reset <= now else { return item }
            return LimitItem(id: item.id, kind: item.kind, title: item.title,
                             percent: 0, severity: nil, resetsAt: nil,
                             scope: item.scope, detail: item.detail)
        }
        return UsageSnapshot(limits: limits, breakdown: snapshot.breakdown,
                             breakdownStart: snapshot.breakdownStart, extra: snapshot.extra, plan: snapshot.plan)
    }

    private func localClaudeUsage(now: Date) -> UsageSnapshot? {
        if !usageAPIEnabled, claudeStatusLineEnabled, let snap = ClaudeStatusLineManager.shared.latest {
            let base = snap.toUsageSnapshot(now: now)
            return quotaEstimator.display(base, messages: local?.messages ?? [], now: now)
        }
        guard let usage else { return nil }
        let normalized = Self.normalizingExpiredLimits(usage, now: now)
        return quotaEstimator.display(normalized, messages: local?.messages ?? [], now: now)
    }

    /// 将 statusLine 的 5 小时 / 每周额度单调合并进已有快照，保留 API 提供的套餐名、分模型限额与明细。
    static func mergeStatusLineUsage(_ statusLine: UsageSnapshot, into existing: UsageSnapshot?, now: Date) -> (snapshot: UsageSnapshot, progressed: Bool) {
        guard let existing else {
            return (statusLine, !statusLine.limits.isEmpty)
        }
        var progressed = false
        var updatedKinds = Set<String>()
        var mergedLimits: [LimitItem] = existing.limits.map { oldItem in
            guard oldItem.kind == "session" || oldItem.kind == "weekly_all",
                  let incItem = statusLine.limits.first(where: { $0.kind == oldItem.kind }) else {
                return oldItem
            }
            updatedKinds.insert(oldItem.kind)
            let oldWin = ClaudeStatusLineWindow(usedPercentage: oldItem.percent, resetsAt: oldItem.resetsAt)
            let incWin = ClaudeStatusLineWindow(usedPercentage: incItem.percent, resetsAt: incItem.resetsAt)
            let res = ClaudeStatusLineWindow.merge(existing: oldWin, incoming: incWin, now: now)
            if res.acceptedIncoming, let win = res.window {
                progressed = true
                return LimitItem(id: oldItem.id, kind: oldItem.kind, title: incItem.title,
                                 percent: win.usedPercentage, severity: incItem.severity ?? oldItem.severity,
                                 resetsAt: win.resetsAt, scope: oldItem.scope, detail: oldItem.detail)
            }
            // 语言切换时保留数值但同步最新标题
            if oldItem.title != incItem.title {
                return LimitItem(id: oldItem.id, kind: oldItem.kind, title: incItem.title,
                                 percent: oldItem.percent, severity: oldItem.severity,
                                 resetsAt: oldItem.resetsAt, scope: oldItem.scope, detail: oldItem.detail)
            }
            return oldItem
        }
        for incItem in statusLine.limits where !updatedKinds.contains(incItem.kind) {
            mergedLimits.append(incItem)
            progressed = true
        }
        let merged = UsageSnapshot(
            limits: mergedLimits,
            breakdown: existing.breakdown,
            breakdownStart: existing.breakdownStart,
            extra: existing.extra,
            plan: existing.plan ?? statusLine.plan
        )
        return (merged, progressed)
    }

    func setClaudeStatusLineEnabled(_ on: Bool) {
        ClaudeStatusLineManager.shared.setEnabled(on)
        claudeStatusLineEnabled = ClaudeStatusLineManager.shared.enabled
        if claudeStatusLineEnabled {
            if let snap = ClaudeStatusLineManager.shared.latest {
                applyStatusLineSnapshot(snap, force: !usageAPIEnabled)
            }
        } else if !usageAPIEnabled {
            usage = nil
            quotaEstimator = ClaudeQuotaEstimator()
            Notifier.shared.cancelResetReminders(provider: "Claude")
            lastUpdated = local == nil ? nil : Date()
        }
    }

    private func applyStatusLineSnapshot(_ snap: ClaudeStatusLineSnapshot, force: Bool = false) {
        guard claudeStatusLineEnabled else { return }
        let now = Date()
        let converted = snap.toUsageSnapshot(now: now)
        guard !converted.limits.isEmpty else { return }

        let base = (!force && usageAPIEnabled) ? usage : (force ? nil : usage)
        let (merged, progressed) = Self.mergeStatusLineUsage(converted, into: base, now: now)
        guard force || progressed || usage == nil else { return }

        usage = merged
        lastUpdated = lastUpdated.map { max($0, snap.observedAt) } ?? snap.observedAt
        if !usageAPIEnabled {
            errorMessage = nil
            needsCredentialAuthorization = false
            needsProxyHint = false
        }
        quotaEstimator.observe(merged, at: snap.observedAt, messages: local?.messages ?? [])
        Notifier.shared.evaluate(merged)
        // statusLine 没有账号邮箱。有海印时由带账号的官方读数负责上报。
        if !usageAPIEnabled || !Clix.hasHaiyin { CloudSync.shared.usageUpdated(merged, at: snap.observedAt) }
        HistoryStore.shared.record(provider: "claude", items: merged.limits, at: snap.observedAt)
        exportLiveQuota(now: now)
    }

    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    // 代理设置（存在 UserDefaults，Network 发请求时读取）
    @Published var proxyEnabled: Bool {
        didSet { UserDefaults.standard.set(proxyEnabled, forKey: Network.Key.enabled); connectionTest = nil }
    }
    @Published var proxyHost: String {
        didSet { UserDefaults.standard.set(proxyHost, forKey: Network.Key.host); connectionTest = nil }
    }
    @Published var proxyPort: Int {
        didSet { UserDefaults.standard.set(proxyPort, forKey: Network.Key.port); connectionTest = nil }
    }
    /// 外观："" = 跟随系统，"light" / "dark"。设在 NSApp 上，面板窗口跟着变。
    @Published var appearance: String {
        didSet {
            UserDefaults.standard.set(appearance, forKey: "appearance")
            Self.applyAppearance(appearance)
        }
    }

    static func applyAppearance(_ value: String) {
        switch value {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    /// 界面语言："" = 跟随系统，否则 zh / zh-Hant / en / ja / ko
    @Published var language: String {
        didSet {
            if language.isEmpty { UserDefaults.standard.removeObject(forKey: "language") }
            else { UserDefaults.standard.set(language, forKey: "language") }
            // 额度标题是解析时按语言生成的：先用缓存按新语言重新解析，再去网络刷新
            if usageAPIEnabled, let (cached, _) = UsageCache.load() {
                if claudeStatusLineEnabled, let snap = ClaudeStatusLineManager.shared.latest {
                    let now = Date()
                    usage = Self.mergeStatusLineUsage(snap.toUsageSnapshot(now: now), into: cached, now: now).snapshot
                } else {
                    usage = cached
                }
            } else if claudeStatusLineEnabled, let snap = ClaudeStatusLineManager.shared.latest {
                usage = snap.toUsageSnapshot(now: Date())
            }
            refreshUsage()
        }
    }
    @Published var notifyLow: Bool {
        didSet { UserDefaults.standard.set(notifyLow, forKey: Notifier.Key.low); notificationsChanged() }
    }
    @Published var notifyThreshold: Int {
        didSet { UserDefaults.standard.set(notifyThreshold, forKey: Notifier.Key.threshold); notificationsChanged() }
    }
    @Published var notifyFull: Bool {
        didSet { UserDefaults.standard.set(notifyFull, forKey: Notifier.Key.full); notificationsChanged() }
    }
    @Published var notifyReset: Bool {
        didSet { UserDefaults.standard.set(notifyReset, forKey: Notifier.Key.reset); notificationsChanged() }
    }
    /// 测试通知的结果：nil = 还没测，true = 已发送，false = 没有权限
    @Published private(set) var notificationTest: Bool?
    @Published private(set) var connectionTest: (ok: Bool, text: String)?
    @Published private(set) var isTesting = false

    /// 额度接口刷新间隔（分钟），设置里可选。Anthropic 没公开这个接口的频率限制，
    /// 实测短时间请求几十次会被限流，默认 5 分钟。
    static let refreshChoices = [1, 2, 5, 10, 15, 30]
    @Published var refreshMinutes: Int {
        didSet { UserDefaults.standard.set(refreshMinutes, forKey: "refreshMinutes") }
    }
    private var apiInterval: TimeInterval { TimeInterval(refreshMinutes * 60) }
    /// 被限流后至少等这么久再试
    private let rateLimitBackoff: TimeInterval = 300
    private let retryInterval: TimeInterval = 60
    /// 文件监听之外的每分钟兜底扫描，兼顾跨日统计和文件事件丢失。
    private let scanInterval: TimeInterval = 60

    private let scanner = SessionScanner()
    private var logWatcher: SessionLogWatcher?
    private var pendingLocalRefresh = false
    /// 独立于本地日志扫描的 Gemini 额度拉取状态，避免 `clix usage agy`（最长 75 秒）阻塞实时日志和速度刷新。
    private var isFetchingGeminiQuota = false
    private var pendingGeminiQuotaRefresh = false
    private var pendingGeminiQuotaForce = false
    private(set) var rawLocal: LocalSnapshot?
    /// 本机日志读最近多少天（会话列表、今天、按小时的图用；更早的历史看 HistoryStore 的每日汇总）
    static let scanDays = 31

    /// 主账号的本机 Codex 额度：
    /// - 多档案时优先用 clix 读到的 default（~/.codex/sessions 被多个档案共享，本地日志里最新的可能是别的档案）；
    /// - 单账号时取本地日志和 clix default 两者中更新时间更新的一份。
    private var localCodexLimits: CodexLimits? {
        let logLimits = local?.codexLimits
        let clixDefault = codexClixAccounts.first(where: \.isDefault)?.codexLimits
        if !Clix.distinctExtraCodexAccounts(codexClixAccounts).isEmpty {
            return clixDefault ?? logLimits
        }
        switch (logLimits, clixDefault) {
        case let (a?, b?): return b.observedAt >= a.observedAt ? b : a
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    /// Codex 的额度（没装或没用过 Codex 时为空）
    func codexLimits(now: Date) -> [LimitItem] {
        if let shared = sharedCodex { return shared.limitItems(now: now) }
        return localCodexLimits?.limitItems(now: now) ?? []
    }
    var codexPlan: String? { sharedCodex.map { $0.plan } ?? localCodexLimits?.planTitle }
    /// Gemini 的额度（没装或没用过 Antigravity 时为空）
    func geminiLimits(now: Date) -> [LimitItem] {
        if let shared = sharedGemini { return shared.limitItems(now: now) }
        return local?.geminiLimits?.limitItems(now: now) ?? []
    }
    var geminiPlan: String? { sharedGemini.map { $0.plan } ?? local?.geminiLimits?.planTitle }
    func geminiAccountQuotas(now: Date) -> [AccountQuota] {
        let quota = local?.geminiQuota ?? GeminiQuotaRead()
        let localAccounts = quota.accounts.filter { $0.account != nil }
        let remoteKeys = SharedCloud.shared.geminiAccountKeys
        // 桌面端 hub 未运行但 `agy usage --json` 拿到更新的实时额度时：
        // - 单账号且无其他机器账号时直接返回空，让主面板按当前实时额度展示
        // - 多账号（含跨设备远端账号）场景把 CLI 实时额度置顶为当前登录项，并保留其余本机与远端账号
        if quota.activeKey == nil, let cli = quota.cliLimits {
            let latestAccountAt = localAccounts.first?.observedAt ?? .distantPast
            if cli.observedAt >= latestAccountAt {
                var extraKeys = Set(localAccounts.compactMap { $0.account?.key })
                extraKeys.formUnion(remoteKeys)
                if extraKeys.count <= 1 && remoteKeys.isEmpty { return [] }
                let cliRow = AccountQuota(id: "agy-cli", name: "Antigravity CLI", plan: cli.planTitle,
                                                observedAt: cli.observedAt, limits: cli.limitItems(now: now),
                                                isCurrent: true, isLive: true)
                let otherRows = resolveGeminiAccountRows(keys: extraKeys, localAccounts: localAccounts,
                                                         activeKey: nil, liveKeys: quota.liveKeys,
                                                         runningKeys: quota.runningKeys,
                                                         throttleByKey: quota.throttleByKey, now: now)
                return [cliRow] + otherRows
            }
        }
        var keys = Set(localAccounts.compactMap { $0.account?.key })
        if let activeKey = quota.activeKey { keys.insert(activeKey) }
        keys.formUnion(quota.liveKeys)
        // 始终合并其他机器（另一台 Mac / Windows）上报的 Google 账号，任意设备都能看到全部账号额度
        keys.formUnion(remoteKeys)
        return resolveGeminiAccountRows(keys: keys, localAccounts: localAccounts,
                                        activeKey: quota.activeKey, liveKeys: quota.liveKeys,
                                        runningKeys: quota.runningKeys,
                                        throttleByKey: quota.throttleByKey, now: now)
    }

    private func resolveGeminiAccountRows(keys: Set<String>, localAccounts: [GeminiLimits],
                                          activeKey: String?, liveKeys: Set<String>,
                                          runningKeys: Set<String> = [],
                                          throttleByKey: [String: Clix.AccountThrottle] = [:],
                                          now: Date) -> [AccountQuota] {
        keys.compactMap { key -> AccountQuota? in
            let cached = localAccounts.first { $0.account?.key == key }
            let current = key == activeKey
            let live = current || liveKeys.contains(key)
            let hint = throttleByKey[key]?.statusHint(observedAt: cached?.observedAt, now: now)
            let shared: SharedQuota?
            if Clix.hasHaiyin, let email = cached?.account?.email {
                shared = SharedCloud.shared.quota(.gemini, email: email, localObservedAt: cached?.observedAt, now: now)
            } else {
                shared = SharedCloud.shared.quota(.gemini, account: key, localObservedAt: cached?.observedAt,
                                                  localLimits: cached?.limitItems(now: now) ?? [], now: now)
            }
            if let shared, let name = cached?.account?.name ?? shared.account_name ?? Optional(String(key.prefix(8))) {
                return AccountQuota(id: key, name: accountDisplayName(name), plan: shared.plan, observedAt: shared.observedAt,
                                          limits: shared.limitItems(now: now, preserveObserved: !live),
                                          isCurrent: current, isLive: live,
                                          isRunning: runningKeys.contains(key),
                                          sharedDeviceName: shared.device_name ?? "Mac")
            }
            guard let cached, let name = cached.account?.name else { return nil }
            return AccountQuota(id: key, name: accountDisplayName(name), plan: cached.planTitle, observedAt: cached.observedAt,
                                      limits: cached.limitItems(now: now, preserveObserved: !live),
                                      isCurrent: current, isLive: live, isRunning: runningKeys.contains(key),
                                      statusHint: hint)
        }.sorted {
            if $0.isCurrent != $1.isCurrent { return $0.isCurrent }
            if $0.isLive != $1.isLive { return $0.isLive }
            if $0.observedAt != $1.observedAt { return $0.observedAt > $1.observedAt }
            return $0.id < $1.id
        }
    }

    private var timers: [Timer] = []
    private var sharedWatch: AnyCancellable?

    init() {
        Network.registerDefaults()
        Notifier.registerDefaults()
        UserDefaults.standard.register(defaults: ["refreshMinutes": 10])
        let d = UserDefaults.standard
        usageAPIEnabled = UsageAPI.isEnabled()
        claudeStatusLineEnabled = ClaudeStatusLineManager.shared.enabled
        refreshMinutes = Self.refreshChoices.contains(d.integer(forKey: "refreshMinutes")) ? d.integer(forKey: "refreshMinutes") : 10
        notifyLow = d.bool(forKey: Notifier.Key.low)
        notifyFull = d.bool(forKey: Notifier.Key.full)
        notifyThreshold = Int(Notifier.lowThreshold)
        notifyReset = d.bool(forKey: Notifier.Key.reset)
        proxyEnabled = d.bool(forKey: Network.Key.enabled)
        proxyHost = d.string(forKey: Network.Key.host) ?? "127.0.0.1"
        proxyPort = d.integer(forKey: Network.Key.port)
        language = d.string(forKey: "language") ?? ""
        appearance = d.string(forKey: "appearance") ?? ""
        menuBarStyle = d.string(forKey: "menuBarStyle") ?? "full"
        showFullAccountNames = d.bool(forKey: "showFullAccountNames")
        menuBarSource = d.string(forKey: "menuBarSource").flatMap(Source.init(rawValue:)) ?? .claude
        let initialAppearance = appearance
        DispatchQueue.main.async { Self.applyAppearance(initialAppearance) }

        // 先显示上次缓存的数据，再去网络刷新；若同时开了免钥匙串 statusLine，再把更新的本机快照合并进来
        if usageAPIEnabled, let (cached, date) = UsageCache.load() {
            usage = cached
            lastUpdated = date
            quotaEstimator.observe(cached, at: date, messages: [])
            if claudeStatusLineEnabled, let snap = ClaudeStatusLineManager.shared.latest {
                applyStatusLineSnapshot(snap)
            }
            if !Clix.hasHaiyin, let current = usage, let updatedAt = lastUpdated {
                CloudSync.shared.usageUpdated(current, at: updatedAt)
            }
        } else if claudeStatusLineEnabled, let snap = ClaudeStatusLineManager.shared.latest {
            applyStatusLineSnapshot(snap, force: true)
        }

        ClaudeStatusLineManager.shared.onSnapshot = { [weak self] snap in
            self?.applyStatusLineSnapshot(snap)
        }

        sharedWatch = SharedCloud.shared.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }

        Notifier.shared.setup { [weak self] in self?.evaluateNotifications() }
        _ = HookManager.shared
        _ = RemoteCommandManager.shared
        LocalAPIServer.shared.start(store: self)
        refreshAll()
        // 开发用：-openHistory YES 启动后直接打开用量历史窗口（截图检查用）
        if UserDefaults.standard.bool(forKey: "openHistory") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                HistoryWindowController.shared.show(store: self)
            }
        }
        if Showcase.enabled {
            Task { @MainActor in Showcase.show(store: self) }
        }
        if let dir = Snapshot.directory {
            Task { await Snapshot.run(store: self, dir: dir) }
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        logWatcher = SessionLogWatcher(paths: [
            home.appendingPathComponent(".claude/projects"),
            CodexLogs.home.appendingPathComponent("sessions"),
            CodexLogs.home.appendingPathComponent("archived_sessions"),
            CodexLogs.home.appendingPathComponent("session_index.jsonl"),
            CodexLogs.home.appendingPathComponent("external_agent_session_imports.json"),
        ] + GeminiLogs.watchedPaths + OpenCodeLogs.watchedPaths) { [weak self] in self?.refreshLocal() }
        if !Showcase.enabled && !Demo.enabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { LegacyApp.check() }
        }
        timers.append(Timer.scheduledTimer(withTimeInterval: retryInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: scanInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshLocal() }
        })
    }

    /// 状态栏样式："full" = 5h 41% 周 62%，"compact" = 41% 62%
    @Published var menuBarStyle: String {
        didSet { UserDefaults.standard.set(menuBarStyle, forKey: "menuBarStyle") }
    }

    /// 是否显示完整的 Google 账号名；默认缩略（ale•••te），截图和共享屏幕时不暴露账号
    @Published var showFullAccountNames: Bool {
        didSet { UserDefaults.standard.set(showFullAccountNames, forKey: "showFullAccountNames") }
    }

    private func accountDisplayName(_ name: String) -> String {
        showFullAccountNames ? name : GeminiAccount.maskedName(name)
    }

    @Published var menuBarSource: Source {
        didSet { UserDefaults.standard.set(menuBarSource.rawValue, forKey: "menuBarSource") }
    }

    private var menuBarLimits: (session: LimitItem?, weekly: LimitItem?) {
        switch menuBarSource {
        case .claude:
            let displayed = displayedClaudeUsage(now: Date())
            return (displayed?.session, displayed?.weekly)
        case .codex:
            let limits = codexLimits(now: Date())
            return (LimitItem.primary(in: limits), limits.first { $0.kind == "weekly_all" })
        case .gemini:
            let limits = geminiLimits(now: Date())
            return (LimitItem.primary(in: limits), limits.first { $0.kind == "weekly_all" } ?? limits.first)
        case .opencode:
            return (nil, nil)
        }
    }

    var menuBarShowsWarning: Bool { menuBarSource == .claude && usage == nil && errorMessage != nil && sharedClaude == nil }

    var menuBarText: String {
        if menuBarSource == .claude, !hasClaudeQuotaDisplay {
            guard let local else { return "—" }
            let start = Fmt.calendar.startOfDay(for: Date())
            let total = local.messages.lazy.filter { $0.source == .claude && $0.ts >= start }.reduce(0) { $0 + $1.tokens.total }
            return L("今日 \(Fmt.tokens(total))", "Today \(Fmt.tokens(total))", ja: "今日 \(Fmt.tokens(total))", ko: "오늘 \(Fmt.tokens(total))")
        }
        let limits = menuBarLimits
        guard limits.session != nil || limits.weekly != nil else { return "—" }
        // Free 套餐等只有周额度时，不显示多余的「5h —」
        if limits.session == nil, let weekly = limits.weekly?.percentText {
            if menuBarStyle == "compact" { return weekly }
            return L("周 \(weekly)", "Wk \(weekly)", ja: "週 \(weekly)", ko: "주 \(weekly)")
        }
        let session = limits.session?.percentText ?? "—"
        let weekly = limits.weekly?.percentText ?? "—"
        if menuBarStyle == "compact" { return "\(session) \(weekly)" }
        if limits.session?.kind.hasPrefix("daily") == true {
            return L("今日 \(session) 周 \(weekly)", "Daily \(session) Wk \(weekly)",
                     ja: "本日 \(session) 週 \(weekly)", ko: "일간 \(session) 주 \(weekly)")
        }
        return L("5h \(session) 周 \(weekly)", "5h \(session) Wk \(weekly)",
                 ja: "5h \(session) 週 \(weekly)", ko: "5h \(session) 주 \(weekly)")
    }

    var menuBarSymbol: String {
        if menuBarSource == .claude, !hasClaudeQuotaDisplay { return "chart.bar" }
        if menuBarShowsWarning { return "exclamationmark.triangle" }
        let limits = menuBarLimits
        let p = max(limits.session?.percent ?? 0, limits.weekly?.percent ?? 0)
        switch p {
        case 90...: return "gauge.with.dots.needle.100percent"
        case 60...: return "gauge.with.dots.needle.67percent"
        case 30...: return "gauge.with.dots.needle.50percent"
        default: return "gauge.with.dots.needle.33percent"
        }
    }

    /// 每分钟检查一次：上次出错（限流除外）就立即重试，否则到了设定的间隔再刷新。
    private var lastAttempt = Date.distantPast
    private func tick() {
        guard usageAPIEnabled else { return }
        let now = Date()
        if let until = claudeCooldownUntil, until > now { return }
        let sinceAttempt = now.timeIntervalSince(lastAttempt)
        if rateLimited {
            if claudeCooldownUntil != nil {
                refreshUsage()
            } else if sinceAttempt >= max(apiInterval, rateLimitBackoff) - 1 {
                refreshUsage()
            }
            return
        }
        if let nextAfter = claudeNextFetchAfter, nextAfter > now { return }
        let age = lastUpdated.map { now.timeIntervalSince($0) } ?? .infinity
        if errorMessage != nil || age >= apiInterval - 1 { refreshUsage() }
    }

    func refreshAll() {
        ClaudeStatusLineManager.shared.reloadFromDisk(notify: true)
        refreshUsage(force: true)
        if !Clix.hasHaiyin {
            refreshClaudeClix(force: true)
        }
        refreshCodexClix(force: true)
        refreshLocal(forceGeminiQuota: true)
    }

    func authorizeClaudeQuota() {
        guard needsCredentialAuthorization else { return }
        refreshUsage(allowInteraction: true)
    }

    /// 打开面板时调用：距上次刷新超过 2 分钟、且没被限流才重新请求接口，避免频繁打开面板时请求过多。
    func refreshIfStale() {
        let now = Date()
        let inCooldown = claudeCooldownUntil.map { $0 > now } ?? false
        let beforeNextFetch = claudeNextFetchAfter.map { $0 > now } ?? false
        let stale = lastUpdated.map { now.timeIntervalSince($0) > 120 } ?? true
        if stale && !rateLimited && !inCooldown && !beforeNextFetch { refreshUsage() }
        refreshLocal()
        SharedCloud.shared.refresh()
    }

    /// 单账号场景下 Claude / Codex / Gemini 的冷却或旧数据轻提示。
    func claudeStatusHint(now: Date) -> String? {
        guard sharedClaude == nil else { return nil }
        return Clix.statusHint(stale: claudeIsStale, cooldownUntil: claudeCooldownUntil,
                               lastSuccessAt: claudeLastSuccessAt, observedAt: lastUpdated, now: now)
    }

    func codexStatusHint(now: Date) -> String? {
        guard sharedCodex == nil else { return nil }
        return codexClixAccounts.first(where: \.isDefault)?.statusHint(now: now)
    }

    func geminiStatusHint(now: Date) -> String? {
        guard sharedGemini == nil, let quota = local?.geminiQuota else { return nil }
        let key = quota.activeKey ?? quota.primary?.account?.key
        guard let key, let throttle = quota.throttleByKey[key] else { return nil }
        let observed = quota.accounts.first { $0.account?.key == key }?.observedAt
        return throttle.statusHint(observedAt: observed, now: now)
    }

    /// 装了 clix / haiyin 时读取它的 Codex 档案额度；独立于本地日志扫描，慢或失败都不影响主账号。
    private func refreshCodexClix(force: Bool = false) {
        guard !UserDefaults.standard.bool(forKey: "offline"), !isFetchingCodexClix else { return }
        guard force || Date().timeIntervalSince(lastCodexClixFetchAt) >= 60 else { return }
        guard let executable = Clix.resolveExecutable() else {
            if !codexClixAccounts.isEmpty { codexClixAccounts = [] }
            CloudSync.shared.codexDeskUsageUpdated(nil)
            return
        }
        isFetchingCodexClix = true
        lastCodexClixFetchAt = Date()
        Task {
            defer { isFetchingCodexClix = false }
            let read = await Clix.usage(.codex, force: force, timeout: 40)
            guard let accounts = read.data.flatMap(Clix.parseCodex(from:)) else { return }
            if accounts != codexClixAccounts { codexClixAccounts = accounts }
            let main = accounts.first(where: \.isDefault)
            CloudSync.shared.codexDeskUsageUpdated(executable.kind == .haiyin ? main : nil)
            if let def = main?.codexLimits {
                let now = Date()
                HistoryStore.shared.record(provider: "codex", items: def.limitItems(now: now), at: def.observedAt)
                Notifier.shared.evaluate(provider: "Codex", limits: def.limitItems(now: now))
            }
            exportLiveQuota(now: Date())
        }
    }

    /// Codex 有 clix 档案时的多账号行：主账号在前，其余档案按名字排。
    /// 没有额外档案（或额外档案都是主账号同一个账号）时返回空，面板照旧按单账号显示。
    func codexAccountQuotas(now: Date) -> [AccountQuota] {
        let extras = Clix.distinctExtraCodexAccounts(codexClixAccounts)
        guard !extras.isEmpty else { return [] }
        func planTitle(_ plan: String?) -> String? {
            guard let p = plan, !p.isEmpty else { return nil }
            return p.prefix(1).uppercased() + p.dropFirst().lowercased()
        }
        let mainLimits = codexLimits(now: now)
        let mainDefault = codexClixAccounts.first(where: \.isDefault)
        let shared = sharedCodex
        let mainObserved = shared?.observedAt ?? localCodexLimits?.observedAt ?? now
        let mainLive = shared != nil || (localCodexLimits.map { now.timeIntervalSince($0.observedAt) < 15 * 60 } ?? false)
        let mainHint = shared == nil ? mainDefault?.statusHint(now: now) : nil
        let mainNote: String? = mainLimits.isEmpty
            ? (mainHint ?? mainDefault?.error ?? L("暂无额度数据", "No quota data yet", ja: "使用枠データなし", ko: "한도 데이터 없음"))
            : nil
        var rows = [AccountQuota(id: "codex-default",
                                 name: L("主账号", "Main", ja: "メイン", ko: "기본 계정"),
                                 plan: codexPlan ?? planTitle(mainDefault?.plan),
                                 observedAt: mainObserved,
                                 limits: mainLimits, isCurrent: false, isLive: mainLive,
                                 sharedDeviceName: shared.map { $0.device_name ?? "Mac" }, note: mainNote, statusHint: mainHint)]
        for account in extras {
            let observedAt = account.lastSuccessAt ?? account.observedAt ?? .distantPast
            if Clix.hasHaiyin, let email = account.email,
               let remote = SharedCloud.shared.quota(.codex, email: email, localObservedAt: observedAt, now: now) {
                rows.append(AccountQuota(id: "codex-\(account.profile)", name: account.profile,
                                         plan: remote.plan, observedAt: remote.observedAt, limits: remote.limitItems(now: now),
                                         isCurrent: false, isLive: true, sharedDeviceName: remote.device_name ?? "Mac"))
                continue
            }
            let live = !account.stale && now.timeIntervalSince(observedAt) < 15 * 60
            let limits = account.limits(now: now)
            let hint = account.statusHint(now: now)
            let note: String? = limits.isEmpty
                ? (hint ?? account.error ?? L("暂无额度数据", "No quota data yet", ja: "使用枠データなし", ko: "한도 데이터 없음"))
                : nil
            rows.append(AccountQuota(id: "codex-\(account.profile)", name: account.profile,
                                     plan: planTitle(account.plan), observedAt: observedAt,
                                     limits: limits, isCurrent: false, isLive: live,
                                     note: note, statusHint: hint))
        }
        return rows
    }

    /// 装了 clix（非 haiyin）时读取它的 Claude 额外档案额度；独立于主账号请求，clix 慢或失败都不影响主账号。
    private func refreshClaudeClix(force: Bool = false) {
        guard usageAPIEnabled, !UserDefaults.standard.bool(forKey: "offline"), !isFetchingClaudeClix else { return }
        guard !Clix.hasHaiyin else { return }
        guard Clix.executable() != nil else {
            if !claudeClixAccounts.isEmpty { claudeClixAccounts = [] }
            return
        }
        isFetchingClaudeClix = true
        Task {
            defer { isFetchingClaudeClix = false }
            let read = await Clix.usage(.claude, force: force, timeout: 40)
            guard usageAPIEnabled else { return }
            let accounts = read.data.flatMap(Clix.parseClaude(from:)) ?? []
            if accounts != claudeClixAccounts { claudeClixAccounts = accounts }
            exportLiveQuota(now: Date())
        }
    }

    /// Claude 有 clix / haiyin 档案时的多账号行：主账号在前，其余档案按名字排。
    /// 没有额外档案（或额外档案都是主账号同一个账号）时返回空，面板照旧按单账号显示。
    func claudeAccountQuotas(now: Date) -> [AccountQuota] {
        let extras = Clix.distinctExtraAccounts(claudeClixAccounts)
        guard !extras.isEmpty else { return [] }
        func planTitle(_ plan: String?) -> String? { plan.map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() } }
        let main = displayedClaudeUsage(now: now)
        let mainHint = claudeStatusHint(now: now)
        let mainLimits = main?.limits ?? []
        let mainNote: String? = mainLimits.isEmpty ? (mainHint ?? errorMessage) : nil
        let shared = sharedClaude
        var rows = [AccountQuota(id: "claude-default",
                                 name: L("主账号", "Main", ja: "メイン", ko: "기본 계정"),
                                 plan: planTitle(main?.plan), observedAt: shared?.observedAt ?? lastUpdated ?? now,
                                 limits: mainLimits, isCurrent: false, isLive: shared != nil || !claudeIsStale,
                                 sharedDeviceName: shared.map { $0.device_name ?? "Mac" },
                                 note: mainNote, statusHint: mainHint)]
        for account in extras {
            let observedAt = account.lastSuccessAt ?? account.observedAt ?? .distantPast
            if Clix.hasHaiyin, let email = account.email,
               let remote = SharedCloud.shared.quota(.claude, email: email, localObservedAt: observedAt, now: now) {
                rows.append(AccountQuota(id: "claude-\(account.profile)", name: account.profile,
                                         plan: planTitle(remote.plan), observedAt: remote.observedAt, limits: remote.limitItems(now: now),
                                         isCurrent: false, isLive: true, sharedDeviceName: remote.device_name ?? "Mac"))
                continue
            }
            // 15 分钟内成功读到的算实时；更早的显示数据时间（例如凭据过期，沿用上次的数据）
            let live = !account.stale && now.timeIntervalSince(observedAt) < 15 * 60
            let hint = account.statusHint(now: now)
            let note: String? = account.limits.isEmpty
                ? (hint ?? account.error ?? L("暂无额度数据", "No quota data yet", ja: "使用枠データなし", ko: "한도 데이터 없음"))
                : nil
            rows.append(AccountQuota(id: "claude-\(account.profile)", name: account.profile,
                                     plan: planTitle(account.plan), observedAt: observedAt,
                                     limits: account.limits, isCurrent: false, isLive: live,
                                     note: note, statusHint: hint))
        }
        return rows
    }

    private func refreshUsage(allowInteraction: Bool = false, force: Bool = false) {
        guard usageAPIEnabled else { return }
        // -offline YES：截图 / 录屏时只用本地缓存，不请求接口
        if UserDefaults.standard.bool(forKey: "offline") { return }

        // 有 haiyin 时 Claude 额度一律从它拿（包括主账号），不再直接调 UsageAPI.fetch 联网
        if Clix.hasHaiyin {
            refreshClaudeViaHaiyin(force: force)
            return
        }

        refreshClaudeClix()
        guard !isLoading else { return }
        isLoading = true
        lastAttempt = Date()
        let generation = apiGeneration
        usageTask = Task {
            defer { if generation == apiGeneration { isLoading = false } }
            do {
                let apiSnap = try await UsageAPI.fetch(allowInteraction: allowInteraction)
                let observedAt = Date()
                let sample = await scanner.scan(days: Self.scanDays)
                guard !Task.isCancelled, usageAPIEnabled, generation == apiGeneration else { return }
                let fresh: UsageSnapshot
                if claudeStatusLineEnabled, let sl = ClaudeStatusLineManager.shared.latest {
                    fresh = Self.mergeStatusLineUsage(sl.toUsageSnapshot(now: observedAt), into: apiSnap, now: observedAt).snapshot
                } else {
                    fresh = apiSnap
                }
                quotaEstimator.observe(fresh, at: observedAt, messages: sample.messages)
                usage = fresh
                lastUpdated = observedAt
                errorMessage = nil
                needsCredentialAuthorization = false
                rateLimited = false
                needsProxyHint = false
                claudeCooldownUntil = nil
                claudeNextFetchAfter = nil
                claudeIsStale = false
                claudeLastSuccessAt = observedAt
                Notifier.shared.evaluate(fresh)
                CloudSync.shared.usageUpdated(fresh, at: observedAt)
                HistoryStore.shared.record(provider: "claude", items: fresh.limits)
                exportLiveQuota(now: observedAt)
            } catch {
                guard !Task.isCancelled, usageAPIEnabled, generation == apiGeneration else { return }
                errorMessage = error.localizedDescription
                if case UsageError.authorizationRequired = error { needsCredentialAuthorization = true }
                else { needsCredentialAuthorization = false }
                if case UsageError.http(429) = error { rateLimited = true } else { rateLimited = false }
                switch error {
                case UsageError.network, UsageError.forbidden: needsProxyHint = true
                default: needsProxyHint = false
                }
            }
        }
    }

    /// 通过海印的 `haiyin usage claude --json` 获取全部 Claude 档案额度（含主账号），不直接访问 Anthropic。
    private func refreshClaudeViaHaiyin(force: Bool) {
        guard !isLoading else { return }
        isLoading = true
        lastAttempt = Date()
        let generation = apiGeneration
        usageTask = Task {
            defer { if generation == apiGeneration { isLoading = false } }
            let read = await Clix.usage(.claude, force: force, timeout: 40)
            guard !Task.isCancelled, usageAPIEnabled, generation == apiGeneration else { return }
            guard let accounts = read.data.flatMap(Clix.parseClaude(from:)) else {
                if usage == nil {
                    errorMessage = L("从 haiyin 获取 Claude 额度失败，稍后自动重试。",
                                     "Failed to read Claude quota from haiyin; will retry shortly.",
                                     ja: "haiyin から Claude の使用枠を取得できませんでした。しばらくして再試行します。",
                                     ko: "haiyin에서 Claude 한도를 읽지 못했습니다. 잠시 후 다시 시도합니다.")
                }
                return
            }
            let now = Date()
            let previouslyApplied = claudeLastSuccessAt
            let previousMain = claudeClixAccounts.first(where: \.isDefault) ?? claudeClixAccounts.first
            if accounts != claudeClixAccounts { claudeClixAccounts = accounts }
            guard let main = accounts.first(where: \.isDefault) ?? accounts.first else {
                exportLiveQuota(now: now)
                return
            }
            claudeIsStale = main.stale
            claudeCooldownUntil = main.cooldownUntil
            claudeNextFetchAfter = main.nextFetchAfter
            claudeLastSuccessAt = main.lastSuccessAt ?? main.observedAt
            rateLimited = main.cooldownUntil.map { $0 > now } ?? false
            needsCredentialAuthorization = false
            needsProxyHint = false

            if let apiSnap = main.snapshot, !apiSnap.limits.isEmpty {
                let observedAt = main.lastSuccessAt ?? main.observedAt ?? now
                if read.deferred, usage != nil, previousMain?.email == main.email,
                   let previouslyApplied, observedAt <= previouslyApplied {
                    exportLiveQuota(now: now)
                    return
                }
                if let rawData = main.rawUsageData { UsageCache.save(rawData, plan: main.plan, observedAt: observedAt) }
                let sample = await scanner.scan(days: Self.scanDays)
                guard !Task.isCancelled, usageAPIEnabled, generation == apiGeneration else { return }
                let fresh: UsageSnapshot
                if claudeStatusLineEnabled, let sl = ClaudeStatusLineManager.shared.latest {
                    fresh = Self.mergeStatusLineUsage(sl.toUsageSnapshot(now: observedAt), into: apiSnap, now: observedAt).snapshot
                } else {
                    fresh = apiSnap
                }
                quotaEstimator.observe(fresh, at: observedAt, messages: sample.messages)
                usage = fresh
                lastUpdated = observedAt
                let hasHint = main.statusHint(now: now) != nil
                errorMessage = hasHint ? nil : main.error
                Notifier.shared.evaluate(fresh)
                if let email = SharedQuotaResolver.normalizedEmail(main.email), main.lastSuccessAt != nil || main.observedAt != nil {
                    CloudSync.shared.usageUpdated(apiSnap, at: observedAt, accountKey: SharedQuotaResolver.accountKey(for: email))
                } else {
                    CloudSync.shared.usageUpdated(fresh, at: observedAt)
                }
                HistoryStore.shared.record(provider: "claude", items: fresh.limits, at: observedAt)
            } else {
                let hint = main.statusHint(now: now)
                if usage == nil {
                    errorMessage = hint ?? main.error
                } else {
                    errorMessage = hint != nil ? nil : main.error
                }
            }
            exportLiveQuota(now: Date())
        }
    }

    /// 写出约定 B 的实时额度文件（~/Library/Application Support/Quotlet/live-quota.json）。
    private func exportLiveQuota(now: Date = Date()) {
        let displayedClaude = localClaudeUsage(now: now)
        let accounts = LiveQuotaBuilder.buildAccounts(
            claudeDisplayed: displayedClaude,
            claudeOfficial: usage,
            claudeOfficialAt: localClaudeObservedAt,
            claudeClixAccounts: claudeClixAccounts,
            codexMainLimits: localCodexLimits,
            codexClixAccounts: codexClixAccounts,
            geminiQuota: rawLocal?.geminiQuota,
            now: now
        )
        LiveQuotaExporter.shared.update(accounts: accounts, now: now)
    }

    func refreshLocal(forceGeminiQuota: Bool = false) {
        guard !isScanning else {
            pendingLocalRefresh = true
            if forceGeminiQuota { refreshGeminiQuota(force: true) }
            return
        }
        isScanning = true
        Task {
            let snap = await scanner.scan(days: Self.scanDays)
            rawLocal = snap
            local = Demo.enabled ? Demo.anonymize(snap) : snap
            isScanning = false
            if let displayed = displayedClaudeUsage(now: Date()) { Notifier.shared.evaluate(displayed) }
            if !hasClaudeQuotaSource { lastUpdated = Date() }
            HistoryStore.shared.merge(local ?? snap, scannedDays: Self.scanDays)   // 演示模式用匿名后的项目名
            if let c = snap.codexLimits { HistoryStore.shared.record(provider: "codex", items: c.limitItems(now: Date()), at: c.observedAt) }
            if let c = snap.codexLimits {
                Notifier.shared.evaluate(provider: "Codex", limits: c.limitItems(now: Date()))
            }
            CloudSync.shared.localUpdated(snap)   // 演示模式下 CloudSync 自己不上报
            RemoteCommandManager.shared.localUpdated(snap)
            exportLiveQuota(now: Date())
            refreshCodexClix(force: forceGeminiQuota)
            refreshGeminiQuota(force: forceGeminiQuota,
                               latestIDEActivity: snap.geminiLatestIDEActivity,
                               latestCLIActivity: snap.geminiLatestCLIActivity)
            if pendingLocalRefresh {
                pendingLocalRefresh = false
                refreshLocal()
            }
        }
    }

    private func refreshGeminiQuota(force: Bool, latestIDEActivity: Date? = nil, latestCLIActivity: Date? = nil) {
        if isFetchingGeminiQuota {
            pendingGeminiQuotaRefresh = true
            if force { pendingGeminiQuotaForce = true }
            return
        }
        isFetchingGeminiQuota = true
        Task {
            let ideAt = latestIDEActivity ?? rawLocal?.geminiLatestIDEActivity
            let cliAt = latestCLIActivity ?? rawLocal?.geminiLatestCLIActivity
            let quota = await GeminiAPI.fetchQuota(force: force,
                                                   latestIDEActivity: ideAt,
                                                   latestCLIActivity: cliAt)
            isFetchingGeminiQuota = false
            applyGeminiQuota(quota)
            if pendingGeminiQuotaRefresh {
                let nextForce = pendingGeminiQuotaForce
                pendingGeminiQuotaRefresh = false
                pendingGeminiQuotaForce = false
                refreshGeminiQuota(force: nextForce)
            }
        }
    }

    private func applyGeminiQuota(_ quota: GeminiQuotaRead) {
        if var snap = rawLocal {
            snap.geminiQuota = quota
            snap.geminiLimits = quota.primary
            rawLocal = snap
            local = Demo.enabled ? Demo.anonymize(snap) : snap
            CloudSync.shared.localUpdated(snap)
        }
        let liveGemini = quota.accounts.filter {
            guard let key = $0.account?.key else { return false }
            return key == quota.activeKey || quota.liveKeys.contains(key)
        }
        if !liveGemini.isEmpty {
            for g in liveGemini {
                HistoryStore.shared.record(provider: "gemini", items: g.limitItems(now: g.observedAt),
                                           at: g.observedAt, accountKey: g.account?.key)
            }
        } else if let g = quota.primary {
            HistoryStore.shared.record(provider: "gemini", items: g.limitItems(now: g.observedAt),
                                       at: g.observedAt, accountKey: g.account?.key)
        }
        if let g = quota.primary, g.account == nil || g.account?.key == quota.activeKey {
            Notifier.shared.evaluate(provider: "Gemini", limits: g.limitItems(now: Date()), account: g.account)
        }
        exportLiveQuota(now: Date())
    }

    /// 用当前代理设置请求一次额度接口（不回退直连），成功的话顺便更新数据。
    /// 装有 `haiyin` 时改由 `haiyin` 查询，不再直接访问 Anthropic 接口。
    func testConnection() {
        guard usageAPIEnabled, !isTesting else { return }
        isTesting = true
        connectionTest = nil
        let viaProxy = proxyEnabled
        let generation = apiGeneration
        connectionTask = Task {
            defer { if generation == apiGeneration { isTesting = false } }
            let start = Date()
            if Clix.hasHaiyin {
                let read = await Clix.usage(.claude, force: true, timeout: 40)
                guard !Task.isCancelled, usageAPIEnabled, generation == apiGeneration else { return }
                if read.deferred {
                    if let accounts = read.data.flatMap(Clix.parseClaude(from:)), accounts != claudeClixAccounts {
                        claudeClixAccounts = accounts
                    }
                    connectionTest = (false, L("其他 Mac 已提供额度或仍在冷却，本机暂缓连接测试。",
                                               "Another Mac has reported quota or is cooling down. The local connection test was deferred.",
                                               ja: "別の Mac から使用枠が報告されたか、待機期間中のため、接続テストを延期しました。",
                                               ko: "다른 Mac에서 한도를 보고했거나 대기 중이라 연결 테스트를 보류했습니다."))
                    return
                }
                guard let accounts = read.data.flatMap(Clix.parseClaude(from:)),
                      let main = accounts.first(where: \.isDefault) ?? accounts.first else {
                    connectionTest = (false, L("通过 haiyin 获取 Claude 额度失败。",
                                               "Failed to fetch Claude quota via haiyin.",
                                               ja: "haiyin 経由での Claude 使用枠取得に失敗しました。",
                                               ko: "haiyin로 Claude 한도를 가져오지 못했습니다."))
                    return
                }
                let now = Date()
                if accounts != claudeClixAccounts { claudeClixAccounts = accounts }
                claudeIsStale = main.stale
                claudeCooldownUntil = main.cooldownUntil
                claudeNextFetchAfter = main.nextFetchAfter
                claudeLastSuccessAt = main.lastSuccessAt ?? main.observedAt
                rateLimited = main.cooldownUntil.map { $0 > now } ?? false
                let ms = Int(now.timeIntervalSince(start) * 1000)
                if let apiSnap = main.snapshot, !apiSnap.limits.isEmpty {
                    let observedAt = main.lastSuccessAt ?? main.observedAt ?? now
                    let sample = await scanner.scan(days: Self.scanDays)
                    guard !Task.isCancelled, usageAPIEnabled, generation == apiGeneration else { return }
                    let fresh: UsageSnapshot
                    if claudeStatusLineEnabled, let sl = ClaudeStatusLineManager.shared.latest {
                        fresh = Self.mergeStatusLineUsage(sl.toUsageSnapshot(now: observedAt), into: apiSnap, now: observedAt).snapshot
                    } else {
                        fresh = apiSnap
                    }
                    quotaEstimator.observe(fresh, at: observedAt, messages: sample.messages)
                    usage = fresh
                    lastUpdated = observedAt
                    errorMessage = nil
                    needsCredentialAuthorization = false
                    exportLiveQuota(now: now)
                    if let hint = main.statusHint(now: now) {
                        connectionTest = (true, "\(hint)（haiyin · \(ms) ms）")
                    } else {
                        connectionTest = (true, L("通过 haiyin 获取成功，用时 \(ms) 毫秒",
                                                  "Fetched via haiyin in \(ms) ms",
                                                  ja: "haiyin で取得しました（\(ms) ms）",
                                                  ko: "haiyin로 가져옴 (\(ms) ms)"))
                    }
                } else {
                    connectionTest = (false, main.statusHint(now: now) ?? main.error ?? L("暂无额度数据", "No quota data yet", ja: "使用枠データなし", ko: "한도 데이터 없음"))
                }
                return
            }
            do {
                let apiSnap = try await UsageAPI.fetch(allowFallback: false)
                let observedAt = Date()
                let sample = await scanner.scan(days: Self.scanDays)
                guard !Task.isCancelled, usageAPIEnabled, generation == apiGeneration else { return }
                let fresh: UsageSnapshot
                if claudeStatusLineEnabled, let sl = ClaudeStatusLineManager.shared.latest {
                    fresh = Self.mergeStatusLineUsage(sl.toUsageSnapshot(now: observedAt), into: apiSnap, now: observedAt).snapshot
                } else {
                    fresh = apiSnap
                }
                quotaEstimator.observe(fresh, at: observedAt, messages: sample.messages)
                usage = fresh
                lastUpdated = observedAt
                errorMessage = nil
                needsCredentialAuthorization = false
                exportLiveQuota(now: observedAt)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                connectionTest = (true, viaProxy ? L("通过代理连接成功，用时 \(ms) 毫秒", "Connected via proxy in \(ms) ms", ja: "プロキシ経由で接続しました（\(ms) ms）", ko: "프록시로 연결됨 (\(ms) ms)")
                                                   : L("直连成功，用时 \(ms) 毫秒", "Connected directly in \(ms) ms", ja: "直接接続しました（\(ms) ms）", ko: "직접 연결됨 (\(ms) ms)"))
            } catch {
                guard !Task.isCancelled, usageAPIEnabled, generation == apiGeneration else { return }
                if case UsageError.authorizationRequired = error { needsCredentialAuthorization = true }
                connectionTest = (false, error.localizedDescription)
            }
        }
    }

    private func notificationsChanged() {
        notificationTest = nil
        if notifyLow || notifyFull || notifyReset {
            Notifier.shared.requestAuthorization { [weak self] granted in
                guard let self, granted else { return }
                self.evaluateNotifications()
            }
            return
        }
        evaluateNotifications()
    }

    private func evaluateNotifications() {
        let now = Date()
        if let u = displayedClaudeUsage(now: now) { Notifier.shared.evaluate(u, now: now) }
        if let c = localCodexLimits { Notifier.shared.evaluate(provider: "Codex", limits: c.limitItems(now: now), now: now) }
        if let local, let g = local.geminiLimits, g.account == nil || g.account?.key == local.geminiQuota.activeKey {
            Notifier.shared.evaluate(provider: "Gemini", limits: g.limitItems(now: now), now: now, account: g.account)
        }
    }

    func sendTestNotification() {
        Notifier.shared.sendTest { [weak self] ok in
            self?.notificationTest = ok
            // 成功的提示 3 秒后恢复成按钮
            if ok {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    if self?.notificationTest == true { self?.notificationTest = nil }
                }
            }
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            errorMessage = L("设置开机启动失败：", "Couldn't change launch at login: ", ja: "ログイン時の起動を変更できませんでした：", ko: "로그인 시 실행을 변경하지 못했습니다: ") + error.localizedDescription
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}
