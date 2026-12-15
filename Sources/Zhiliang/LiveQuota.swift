import Foundation

// MARK: - 约定 B：知量实时额度文件
//
// 路径：~/Library/Application Support/Quotlet/live-quota.json（保留旧目录名与 quotlet_version 字段名以兼容海印）
// 写出方：知量（整文件原子写入，内容有变化才写、最多 10 秒一次）
// 读取方：海印等本机工具（只读；generated_at 超过 2 分钟视为过期）

struct LiveQuotaSnapshot: Codable, Equatable {
    static let currentSchema = 1

    struct Window: Codable, Equatable {
        let id: String
        let usedPercent: Double
        let resetsAt: String?
        let estimated: Bool
        let officialUsedPercent: Double
        let officialAt: String?

        enum CodingKeys: String, CodingKey {
            case id
            case usedPercent = "used_percent"
            case resetsAt = "resets_at"
            case estimated
            case officialUsedPercent = "official_used_percent"
            case officialAt = "official_at"
        }
    }

    struct Account: Codable, Equatable {
        let tool: String          // "claude" / "codex" / "agy"
        let email: String?
        let profile: String?
        let plan: String?
        let windows: [Window]
    }

    let schema: Int
    let generatedAt: String
    let quotletVersion: String
    let accounts: [Account]

    enum CodingKeys: String, CodingKey {
        case schema
        case generatedAt = "generated_at"
        case quotletVersion = "quotlet_version"
        case accounts
    }
}

enum LiveQuotaBuilder {
    static var defaultAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// 把内部 LimitItem.kind / scope 映射成约定 B 的稳定窗口 id（five_hour / seven_day / ...）。
    static func windowID(for item: LimitItem) -> String {
        switch item.kind {
        case "session": return "five_hour"
        case "weekly_all": return "seven_day"
        case "daily_all": return "daily"
        case "session_scoped": return scopedID(prefix: "five_hour", scope: item.scope)
        case "weekly_scoped": return scopedID(prefix: "seven_day", scope: item.scope)
        case "daily_scoped": return scopedID(prefix: "daily", scope: item.scope)
        default: return item.kind
        }
    }

    private static func scopedID(prefix: String, scope: String?) -> String {
        guard let scope else { return "\(prefix)_scoped" }
        let slug = scope.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return slug.isEmpty ? "\(prefix)_scoped" : "\(prefix)_\(slug)"
    }

    private static func roundPercent(_ value: Double) -> Double {
        let clamped = max(0, min(100, value.isFinite ? value : 0))
        return (clamped * 10).rounded() / 10
    }

    static func isoFormatter(timeZone: TimeZone = .autoupdatingCurrent) -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = timeZone
        return f
    }

    private static func normalizedEmail(_ raw: String?) -> String? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s.lowercased()
    }

    private static func normalizedProfile(_ raw: String?) -> String? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    /// 解析 agy 账号写入 live-quota.json 时的 email（小写）与 profile：
    /// 优先用 haiyin / clix 的 agy 数据，对不上时再回退用 Gemini 本机服务里的账号邮箱。
    static func resolveAgyIdentity(
        account: GeminiAccount,
        in quota: GeminiQuotaRead
    ) -> (email: String?, profile: String?) {
        var clixEmail = normalizedEmail(quota.emailByKey[account.key])
        var clixProfile = normalizedProfile(quota.profileByKey[account.key])
        if (clixEmail == nil || clixProfile == nil),
           let localEmail = normalizedEmail(account.email),
           let derivedKey = GeminiAccount(email: localEmail)?.key,
           derivedKey != account.key {
            if clixEmail == nil { clixEmail = normalizedEmail(quota.emailByKey[derivedKey]) }
            if clixProfile == nil { clixProfile = normalizedProfile(quota.profileByKey[derivedKey]) }
        }
        let finalEmail = clixEmail ?? normalizedEmail(account.email)
        return (finalEmail, clixProfile)
    }

    /// 构造约定 B 的账号列表（不含 generated_at，用于变化对比与落盘）。
    static func buildAccounts(
        claudeDisplayed: UsageSnapshot?,
        claudeOfficial: UsageSnapshot?,
        claudeOfficialAt: Date?,
        claudeClixAccounts: [Clix.ClaudeAccount],
        codexMainLimits: CodexLimits?,
        codexClixAccounts: [Clix.CodexAccount],
        geminiQuota: GeminiQuotaRead?,
        now: Date,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> [LiveQuotaSnapshot.Account] {
        let iso = isoFormatter(timeZone: timeZone)
        var result: [LiveQuotaSnapshot.Account] = []

        // 1. Claude（主账号优先用带实时估算的快照 + 官方对照；额外账号用各自已归一化快照）
        let claudeDefault = claudeClixAccounts.first(where: \.isDefault)
        let mainOfficialNormalized: UsageSnapshot? = {
            if let claudeOfficial { return Store.normalizingExpiredLimits(claudeOfficial, now: now) }
            if let snap = claudeDefault?.snapshot { return Store.normalizingExpiredLimits(snap, now: now) }
            return nil
        }()
        let mainDisplayedLimits: [LimitItem] = {
            if let claudeDisplayed { return claudeDisplayed.limits }
            return mainOfficialNormalized?.limits ?? []
        }()
        if !mainDisplayedLimits.isEmpty {
            let officialAt = claudeOfficialAt ?? claudeDefault?.lastSuccessAt ?? claudeDefault?.observedAt
            let windows = buildWindows(displayed: mainDisplayedLimits,
                                       official: mainOfficialNormalized?.limits,
                                       officialAt: officialAt,
                                       iso: iso)
            if !windows.isEmpty {
                result.append(.init(
                    tool: "claude",
                    email: normalizedEmail(claudeDefault?.email),
                    profile: claudeDefault?.profile ?? Clix.ClaudeAccount.defaultProfile,
                    plan: claudeDisplayed?.plan ?? claudeOfficial?.plan ?? claudeDefault?.plan,
                    windows: windows
                ))
            }
        }
        for extra in Clix.distinctExtraAccounts(claudeClixAccounts) {
            let baseSnap = extra.snapshot ?? UsageSnapshot(limits: extra.limits, breakdown: [],
                                                           breakdownStart: nil, extra: nil, plan: extra.plan)
            let normalized = Store.normalizingExpiredLimits(baseSnap, now: now)
            let officialAt = extra.lastSuccessAt ?? extra.observedAt
            let windows = buildWindows(displayed: normalized.limits,
                                       official: normalized.limits,
                                       officialAt: officialAt,
                                       iso: iso)
            guard !windows.isEmpty else { continue }
            result.append(.init(
                tool: "claude",
                email: normalizedEmail(extra.email),
                profile: extra.profile,
                plan: extra.plan,
                windows: windows
            ))
        }

        // 2. Codex（主账号优先用本地日志与 haiyin/clix 融合后的最新值；其余为额外档案）
        let codexDefault = codexClixAccounts.first(where: \.isDefault)
        if let mainCodex = codexMainLimits ?? codexDefault?.codexLimits {
            let items = mainCodex.limitItems(now: now)
            let windows = buildWindows(displayed: items,
                                       official: items,
                                       officialAt: mainCodex.observedAt,
                                       iso: iso)
            if !windows.isEmpty {
                result.append(.init(
                    tool: "codex",
                    email: normalizedEmail(codexDefault?.email),
                    profile: codexDefault?.profile ?? Clix.CodexAccount.defaultProfile,
                    plan: mainCodex.plan ?? codexDefault?.plan,
                    windows: windows
                ))
            }
        }
        for extra in Clix.distinctExtraCodexAccounts(codexClixAccounts) {
            let items = extra.limits(now: now)
            let officialAt = extra.codexLimits?.observedAt ?? extra.lastSuccessAt ?? extra.observedAt
            let windows = buildWindows(displayed: items,
                                       official: items,
                                       officialAt: officialAt,
                                       iso: iso)
            guard !windows.isEmpty else { continue }
            result.append(.init(
                tool: "codex",
                email: normalizedEmail(extra.email),
                profile: extra.profile,
                plan: extra.codexLimits?.plan ?? extra.plan,
                windows: windows
            ))
        }

        // 3. agy（Gemini：LimitItem 已将 remainingFraction 换算为已用百分比；跳过第三方 Claude/GPT 桶）
        if let geminiQuota {
            var seenKeys = Set<String>()
            let sortedGemini = geminiQuota.accounts
                .compactMap { limits -> (limits: GeminiLimits, account: GeminiAccount, email: String?, profile: String?)? in
                    guard let account = limits.account else { return nil }
                    let identity = resolveAgyIdentity(account: account, in: geminiQuota)
                    return (limits, account, identity.email, identity.profile)
                }
                .sorted { a, b in
                    let pa = a.profile ?? ""
                    let pb = b.profile ?? ""
                    if (pa == "default") != (pb == "default") { return pa == "default" }
                    let ea = a.email ?? a.account.key
                    let eb = b.email ?? b.account.key
                    return ea < eb
                }
            for entry in sortedGemini {
                guard seenKeys.insert(entry.account.key).inserted else { continue }
                let items = entry.limits.limitItems(now: now).filter { $0.scope != "Claude / GPT" }
                let windows = buildWindows(displayed: items,
                                           official: items,
                                           officialAt: entry.limits.observedAt,
                                           iso: iso)
                guard !windows.isEmpty else { continue }
                result.append(.init(
                    tool: "agy",
                    email: entry.email,
                    profile: entry.profile,
                    plan: entry.limits.plan,
                    windows: windows
                ))
            }
        }

        return result
    }

    private static func buildWindows(
        displayed: [LimitItem],
        official: [LimitItem]?,
        officialAt: Date?,
        iso: ISO8601DateFormatter
    ) -> [LiveQuotaSnapshot.Window] {
        var officialByID: [String: LimitItem] = [:]
        for item in official ?? [] {
            let wid = windowID(for: item)
            if officialByID[wid] == nil { officialByID[wid] = item }
        }
        let officialAtText = officialAt.map { iso.string(from: $0) }
        var seen = Set<String>()
        var out: [LiveQuotaSnapshot.Window] = []
        for item in displayed {
            let wid = windowID(for: item)
            guard seen.insert(wid).inserted else { continue }
            let used = roundPercent(item.percent)
            let officialPercent = roundPercent(officialByID[wid]?.percent ?? item.percent)
            out.append(.init(
                id: wid,
                usedPercent: used,
                resetsAt: item.resetsAt.map { iso.string(from: $0) },
                estimated: item.isEstimated,
                officialUsedPercent: officialPercent,
                officialAt: officialAtText
            ))
        }
        return out
    }

    static func makeSnapshot(
        accounts: [LiveQuotaSnapshot.Account],
        generatedAt: Date,
        version: String = defaultAppVersion,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> LiveQuotaSnapshot {
        LiveQuotaSnapshot(
            schema: LiveQuotaSnapshot.currentSchema,
            generatedAt: isoFormatter(timeZone: timeZone).string(from: generatedAt),
            quotletVersion: version,
            accounts: accounts
        )
    }

    static func encode(_ snapshot: LiveQuotaSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(snapshot)
    }
}

/// 管理 `live-quota.json` 的原子写出、变化去重与 10 秒节流。
@MainActor
final class LiveQuotaExporter {
    static let shared = LiveQuotaExporter()

    nonisolated static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Quotlet", isDirectory: true)
            .appendingPathComponent("live-quota.json")
    }

    let fileURL: URL
    let minInterval: TimeInterval
    let versionProvider: () -> String
    let timeZone: TimeZone
    private let scheduleFlushEnabled: Bool
    private let readOnlyProvider: () -> Bool

    private var lastWrittenAccounts: [LiveQuotaSnapshot.Account]?
    private var lastWriteAt: Date?
    private var pendingAccounts: [LiveQuotaSnapshot.Account]?
    private var pendingTask: Task<Void, Never>?

    init(
        fileURL: URL = LiveQuotaExporter.defaultFileURL,
        minInterval: TimeInterval = 10,
        versionProvider: @escaping () -> String = { LiveQuotaBuilder.defaultAppVersion },
        timeZone: TimeZone = .autoupdatingCurrent,
        scheduleFlushEnabled: Bool = true,
        readOnlyProvider: @escaping () -> Bool = { Snapshot.directory != nil || Demo.enabled }
    ) {
        self.fileURL = fileURL
        self.minInterval = minInterval
        self.versionProvider = versionProvider
        self.timeZone = timeZone
        self.scheduleFlushEnabled = scheduleFlushEnabled
        self.readOnlyProvider = readOnlyProvider
    }

    /// 提交最新的账号额度列表；内容有变化且距离上次写入已满 `minInterval` 才立即原子写盘。
    /// 返回本次调用是否实际执行了写盘。
    @discardableResult
    func update(accounts: [LiveQuotaSnapshot.Account], now: Date = Date()) -> Bool {
        guard !readOnlyProvider() else { return false }
        // 尚无任何有效账号数据且从未写过文件时不产生空文件
        if accounts.isEmpty && lastWrittenAccounts == nil { return false }
        if accounts == lastWrittenAccounts {
            pendingAccounts = nil
            pendingTask?.cancel()
            pendingTask = nil
            return false
        }
        if let lastWriteAt {
            let elapsed = now.timeIntervalSince(lastWriteAt)
            if elapsed < minInterval {
                pendingAccounts = accounts
                if scheduleFlushEnabled, pendingTask == nil {
                    let delay = max(0.05, minInterval - elapsed)
                    pendingTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        guard !Task.isCancelled, let self, let pending = self.pendingAccounts else { return }
                        self.pendingTask = nil
                        self.pendingAccounts = nil
                        self.update(accounts: pending, now: Date())
                    }
                }
                return false
            }
        }
        return writeNow(accounts: accounts, now: now)
    }

    private func writeNow(accounts: [LiveQuotaSnapshot.Account], now: Date) -> Bool {
        pendingTask?.cancel()
        pendingTask = nil
        pendingAccounts = nil
        let snapshot = LiveQuotaBuilder.makeSnapshot(
            accounts: accounts,
            generatedAt: now,
            version: versionProvider(),
            timeZone: timeZone
        )
        do {
            let data = try LiveQuotaBuilder.encode(snapshot)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            lastWrittenAccounts = accounts
            lastWriteAt = now
            return true
        } catch {
            return false
        }
    }
}
