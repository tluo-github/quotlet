import Combine
import CryptoKit
import Foundation

// 多台 Mac 共享额度与今日用量：
// - 每台 Mac 照常只上报本机读到的数据（CloudSync），云端快照用于显示和协调刷新，不再回传。
// - 同一服务账号的 5 小时 / 每周额度是同一份数据，取各台 Mac 中采集时间最新的一份，不能相加。
// - 例如只装了 Antigravity CLI 的 Mac 读不到 Gemini 额度，就显示另一台装了 Antigravity 的 Mac 上报的额度。

/// 云端只读快照，与本机扫描结果分开。
struct SharedQuota: Decodable, Identifiable {
    let device_id: String
    let device_name: String?
    let provider: String
    let account_key: String?
    let account_name: String?
    let plan: String?
    let fetched_at: Double
    let limits: [SharedLimit]
    private let cooldown_until: Cooldown?

    var id: String { provider + ":" + (account_key ?? "default") }
    var observedAt: Date { Date(timeIntervalSince1970: fetched_at / 1000) }
    var cooldownUntil: Date? { cooldown_until?.date }

    private struct Cooldown: Decodable {
        let date: Date?

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let milliseconds = try? value.decode(Double.self) {
                date = Date(timeIntervalSince1970: milliseconds / 1000)
            } else {
                date = Clix.parseISODate(try? value.decode(String.self))
            }
        }
    }

    /// 与本机 Codex 逻辑一致：已过重置时间的窗口按 0% 显示。
    func limitItems(now: Date, preserveObserved: Bool = false) -> [LimitItem] {
        limits.enumerated().map { index, l in
            let reset = l.resets_at.map { Date(timeIntervalSince1970: $0 / 1000) }
            let expired = !preserveObserved && (reset.map { $0 <= now } ?? false)
            let kind = LimitItem.normalizedKind(l.kind)
            // 旧版 Codex 上报过 window_1440 等原始类型，标题也误写成「5 小时」，这里按真实窗口重算。
            let title = l.kind.hasPrefix("window_")
                ? LimitItem.shortLabel(kind: kind, scope: l.scope)
                : (l.title ?? kind)
            return LimitItem(id: "shared-\(id)-\(index)", kind: kind, title: title,
                             percent: expired ? 0 : l.percent, severity: expired ? nil : l.severity,
                             resetsAt: expired ? nil : reset, scope: l.scope)
        }
    }

    func snapshot(now: Date) -> UsageSnapshot {
        UsageSnapshot(limits: limitItems(now: now), breakdown: [], breakdownStart: nil, extra: nil, plan: plan)
    }
}

struct SharedLimit: Decodable {
    let kind: String
    let title: String?
    let percent: Double
    let severity: String?
    let resets_at: Double?
    let scope: String?
}

struct SharedToday: Decodable {
    let day: String
    let tokens_in: Int?
    let tokens_out: Int?
    let tokens_cache_read: Int?
    let tokens_cache_write: Int?
    let requests: Int?
    var tokens: TokenCount {
        TokenCount(input: tokens_in ?? 0, output: tokens_out ?? 0, cacheRead: tokens_cache_read ?? 0, cacheWrite: tokens_cache_write ?? 0)
    }
}

struct SharedDevice: Decodable, Identifiable {
    let id: String
    let kind: String?
    let name: String
    let online: Bool?
}

struct SharedThroughput: Decodable, Identifiable {
    let device_id: String
    let device_name: String?
    let device_kind: String?
    let updated_at: Double
    let total_speed: Double
    let generating: Int?
    let tools: Int?
    let by_source: [String: Double]?
    let samples: [[Double]]?

    var id: String { device_id }
    var updatedAt: Date { Date(timeIntervalSince1970: updated_at / 1000) }
    var displayName: String { device_name ?? (device_kind == "windows" ? "Windows" : "Mac") }

    func isLive(at now: Date) -> Bool {
        let age = now.timeIntervalSince(updatedAt)
        return age >= -15 && age <= 25
    }

    func sourceSpeed(_ source: Source) -> Double {
        by_source?[source.rawValue] ?? 0
    }
}

struct SharedThroughputResponse: Decodable {
    let throughput: [SharedThroughput]
}

struct SharedOverview: Decodable {
    /// 每台桌面端每个来源一行；用全部行而不是 shared_usage，这样本机那行最新时仍能拿到其他设备的数据
    let usage: [SharedQuota]
    let today: SharedToday?
    let devices: [SharedDevice]
    let throughput: [SharedThroughput]?
}

enum SharedQuotaResolver {
    static func normalizedEmail(_ raw: String?) -> String? {
        guard let email = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              !email.contains(where: \.isWhitespace) else { return nil }
        return email
    }

    static func accountKey(for email: String) -> String {
        SHA256.hash(data: Data(email.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func accountKeys(for emails: [String]) -> Set<String> {
        Set(emails.compactMap(normalizedEmail).flatMap { [$0, accountKey(for: $0)] })
    }

    static func defersRefresh(_ rows: [SharedQuota], provider: Source, emails: [String],
                              deviceID: String, macIDs: Set<String>, now: Date) -> Bool {
        let keys = accountKeys(for: emails)
        return rows.contains { row in
            guard row.provider == provider.rawValue, row.device_id != deviceID, macIDs.contains(row.device_id),
                  let key = row.account_key?.lowercased(), keys.contains(key) else { return false }
            if let until = row.cooldownUntil, until > now { return true }
            let age = now.timeIntervalSince(row.observedAt)
            return !row.limits.isEmpty && age >= 0 && age < 5 * 60
        }
    }

    static func newestForEmail(_ rows: [SharedQuota], provider: Source, email: String,
                               localObservedAt: Date?, excludingDevice: String?, now: Date) -> SharedQuota? {
        let keys = accountKeys(for: [email])
        return rows.filter { row in
            guard row.provider == provider.rawValue, row.device_id != excludingDevice, !row.limits.isEmpty,
                  let key = row.account_key?.lowercased(), keys.contains(key) else { return false }
            return row.observedAt <= now && row.observedAt > (localObservedAt ?? .distantPast)
        }.max { $0.fetched_at < $1.fetched_at }
    }

    /// 返回比本机更新的其他 Mac 快照；本机更新、没有其他 Mac 数据、或远端数据在同一周期内反而落后于本机时返回 nil（用本机数据）。
    static func newest(_ rows: [SharedQuota], provider: String, account: String = "default",
                       localObservedAt: Date?, excludingDevice: String?,
                       localLimits: [LimitItem] = [], now: Date = Date()) -> SharedQuota? {
        let others = rows.filter {
            $0.provider == provider && ($0.account_key ?? "default") == account && !$0.limits.isEmpty
                && $0.device_id != excludingDevice
        }
        guard !others.isEmpty else { return nil }
        // 过滤掉被其他设备更新进度超越的滞后行（防止某台旧版 Mac 空闲重绘上传了同周期更低百分比但时间戳更新的快照）
        let nonRegressed = others.filter { row in
            let rowItems = row.limitItems(now: now)
            return !others.contains { other in
                other.device_id != row.device_id && isStale(candidate: rowItems, comparedTo: other.limitItems(now: now), now: now)
            }
        }
        guard let candidate = (nonRegressed.isEmpty ? others : nonRegressed).max(by: { $0.fetched_at < $1.fetched_at }) else {
            return nil
        }
        if !localLimits.isEmpty, isStale(candidate: candidate.limitItems(now: now), comparedTo: localLimits, now: now) {
            return nil
        }
        if let localObservedAt, candidate.observedAt.timeIntervalSince(localObservedAt) <= 0.001 { return nil }
        return candidate
    }

    /// 判断 candidate 相对于 reference 是否属于滞后的旧读数（更早的重置周期，或同一未过期周期内百分比更低且没有任何窗口领先）。
    static func isStale(candidate: [LimitItem], comparedTo reference: [LimitItem], now: Date) -> Bool {
        let tolerance = ClaudeStatusLineWindow.sameWindowTolerance
        var sawRegression = false
        var sawProgression = false

        for ref in reference where ref.kind == "session" || ref.kind == "daily_all" || ref.kind == "weekly_all" {
            let refExpired = ref.resetsAt.map { $0 <= now } ?? false
            guard !refExpired else { continue }
            guard let cand = candidate.first(where: { $0.kind == ref.kind && $0.scope == ref.scope }) else { continue }

            if let refReset = ref.resetsAt, let candReset = cand.resetsAt {
                let delta = candReset.timeIntervalSince(refReset)
                if delta < -tolerance {
                    sawRegression = true
                } else if delta > tolerance {
                    sawProgression = true
                } else if cand.percent < ref.percent {
                    sawRegression = true
                } else if cand.percent > ref.percent {
                    sawProgression = true
                }
            } else if ref.resetsAt != nil && cand.resetsAt == nil && cand.percent < ref.percent {
                sawRegression = true
            } else if cand.percent > ref.percent {
                sawProgression = true
            }
        }
        return sawRegression && !sawProgression
    }
}

/// 登录后每 2 分钟拉一次 /api/overview（面板打开时也会刷新）。
@MainActor
final class SharedCloud: ObservableObject {
    static let shared = SharedCloud()

    @Published private(set) var quotas: [SharedQuota] = []
    @Published private(set) var today: SharedToday?
    @Published private(set) var devices: [SharedDevice] = []
    @Published private(set) var throughputs: [SharedThroughput] = []
    @Published private(set) var macCount = 0

    private var timer: Timer?
    private var overviewTask: Task<Void, Never>?
    private var overviewToken: String?
    private var fetchingThroughput = false
    private var lastFetch = Date.distantPast
    private var lastOverviewRequest = Date.distantPast
    private var lastThroughputFetch = Date.distantPast
    private var userWatch: AnyCancellable?
    private static let interval: TimeInterval = 120
    private static let throughputInterval: TimeInterval = 4

    private init() {
        userWatch = Cloud.shared.$user.map { $0?.id }.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                self?.overviewTask?.cancel()
                self?.overviewTask = nil
                self?.overviewToken = nil
                self?.quotas = []
                self?.today = nil
                self?.devices = []
                self?.throughputs = []
                self?.macCount = 0
                self?.lastFetch = .distantPast
                self?.lastOverviewRequest = .distantPast
                self?.lastThroughputFetch = .distantPast
                self?.refresh()
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    /// 跨设备合并只在多台桌面设备（Mac / Windows）时有意义
    var hasOtherMacs: Bool { macCount > 1 }
    var hasWindows: Bool { devices.contains { $0.kind == "windows" } }

    var remoteThroughputs: [SharedThroughput] {
        guard CloudSync.shared.isActive else { return [] }
        let selfId = Cloud.shared.deviceId
        return throughputs.filter { $0.device_id != selfId }
    }

    var geminiAccountKeys: Set<String> {
        guard CloudSync.shared.isActive else { return [] }
        return Set(quotas.compactMap { quota in
            guard quota.provider == "gemini",
                  !quota.limits.isEmpty,
                  quota.device_id != Cloud.shared.deviceId,
                  let key = quota.account_key,
                  key != "default" else { return nil }
            return key
        })
    }

    func quota(_ provider: Source, account: String = "default", localObservedAt: Date?, localLimits: [LimitItem] = [], now: Date = Date()) -> SharedQuota? {
        guard CloudSync.shared.isActive else { return nil }
        return SharedQuotaResolver.newest(quotas, provider: provider.rawValue, account: account,
                                          localObservedAt: localObservedAt, excludingDevice: Cloud.shared.deviceId,
                                          localLimits: localLimits, now: now)
    }

    func quota(_ provider: Source, email: String, localObservedAt: Date?, now: Date) -> SharedQuota? {
        guard CloudSync.shared.isActive, tokenMatchesOverview else { return nil }
        return SharedQuotaResolver.newestForEmail(quotas, provider: provider, email: email,
                                                   localObservedAt: localObservedAt, excludingDevice: Cloud.shared.deviceId, now: now)
    }

    func defersQuotaRefresh(_ provider: Source, emails: [String]) async -> Bool {
        guard CloudSync.shared.isActive, let token = Cloud.shared.token, !emails.isEmpty else { return false }
        if shouldDeferFromOverview(provider, emails: emails) { return true }
        // 准备去问官方时查一次最新概览，几家工具同时刷新时共用同一个请求。
        if Date().timeIntervalSince(lastOverviewRequest) >= 5 { requestOverview(token: token) }
        await overviewTask?.value
        return shouldDeferFromOverview(provider, emails: emails)
    }

    private func shouldDeferFromOverview(_ provider: Source, emails: [String]) -> Bool {
        guard CloudSync.shared.isActive, tokenMatchesOverview, let deviceID = Cloud.shared.deviceId else { return false }
        let macIDs = Set(devices.filter { $0.kind == nil || $0.kind == "mac" }.map(\.id))
        return SharedQuotaResolver.defersRefresh(quotas, provider: provider, emails: emails,
                                                 deviceID: deviceID, macIDs: macIDs, now: Date())
    }

    private var tokenMatchesOverview: Bool {
        guard let overviewToken else { return false }
        return Cloud.shared.token == overviewToken
    }

    /// 只有今天的日期与本机一致时才用（跨过午夜后等下一次拉取）
    func todayTotal(now: Date) -> SharedToday? {
        guard CloudSync.shared.isActive, hasOtherMacs, let today, today.day == Self.dayString(now) else { return nil }
        return today
    }

    func refresh(force: Bool = false) {
        guard CloudSync.shared.isActive, let token = Cloud.shared.token else { return }
        if !force && Date().timeIntervalSince(lastFetch) < Self.interval - 5 { return }
        lastFetch = Date()
        ProjectRulesStore.shared.syncFromCloud()
        requestOverview(token: token)
    }

    private func requestOverview(token: String) {
        guard overviewTask == nil else { return }
        lastOverviewRequest = Date()
        let day = Self.dayString(Date())
        overviewTask = Task {
            defer { if !Task.isCancelled { overviewTask = nil } }
            guard let (data, status) = try? await Cloud.request("GET", "/api/overview?day=\(day)", token: token),
                  !Task.isCancelled, Cloud.shared.token == token,
                  status == 200,
                  let o = try? JSONDecoder().decode(SharedOverview.self, from: data) else { return }
            overviewToken = token
            quotas = o.usage
            today = o.today
            devices = o.devices
            if let tp = o.throughput { throughputs = tp }
            macCount = o.devices.count
        }
    }

    /// 多机实时速度轻量轮询（默认 4 秒节流，仅在展开速度模块或面板活跃时触发）。
    func refreshThroughput(force: Bool = false) {
        guard CloudSync.shared.isActive, hasOtherMacs, let token = Cloud.shared.token, !fetchingThroughput else { return }
        if !force && Date().timeIntervalSince(lastThroughputFetch) < Self.throughputInterval - 0.3 { return }
        fetchingThroughput = true
        lastThroughputFetch = Date()
        Task {
            defer { fetchingThroughput = false }
            guard let (data, status) = try? await Cloud.request("GET", "/api/throughput", token: token),
                  status == 200,
                  let res = try? JSONDecoder().decode(SharedThroughputResponse.self, from: data) else { return }
            throughputs = res.throughput
        }
    }

    static func dayString(_ d: Date) -> String {
        let c = Fmt.calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
