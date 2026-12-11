import Foundation

/// AgentDesk（desk-cli）与 clix（https://github.com/tluo-github/clix）：
/// 可选的多账号额度中间层。优先使用 `~/.agent-desk/bin/desk-cli`，找不到再找 `clix`，都没有则保持原有行为。
/// 输出里必须带 clix_version 才认，防止误用别的同名程序。
enum Clix {
    enum Tool: String { case claude, codex, agy }

    enum ProviderKind: Equatable {
        case deskCLI
        case clix
    }

    struct ResolvedExecutable: Equatable {
        let kind: ProviderKind
        let path: String
    }

    struct UsageRead {
        var data: Data?
        var deferred = false
    }

    /// 约定 A 根字段：区分旧版 clix 与 AgentDesk 的 `desk-cli`（schema 2）。
    struct ReportMetadata: Equatable {
        var usageSchema: Int?
        var isDeskCLI: Bool
    }

    /// 约定 A 账号级限频 / 冷却状态。
    struct AccountThrottle: Equatable {
        var lastSuccessAt: Date? = nil
        var stale: Bool = false
        var cooldownUntil: Date? = nil
        var nextFetchAfter: Date? = nil

        func statusHint(observedAt: Date?, now: Date) -> String? {
            Clix.statusHint(stale: stale, cooldownUntil: cooldownUntil,
                            lastSuccessAt: lastSuccessAt, observedAt: observedAt, now: now)
        }
    }

    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// 解析精确到秒的 ISO8601 时间（兼容带或不带小数秒）。
    static func parseISODate(_ raw: Any?) -> Date? {
        guard let str = raw as? String, !str.isEmpty else { return nil }
        return iso.date(from: str) ?? isoFractional.date(from: str)
    }

    /// 优先查找 `~/.agent-desk/bin/desk-cli`，找不到再查 PATH / 常见目录里的 `clix`。
    static func resolveExecutable(
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        searchDirectories: [String] = CLICapabilityProber.defaultSearchDirectories(),
        fileManager: FileManager = .default
    ) -> ResolvedExecutable? {
        if let deskCLI = deskCLIPath(home: home, fileManager: fileManager) {
            return ResolvedExecutable(kind: .deskCLI, path: deskCLI)
        }
        if let clixPath = CLICapabilityProber.findExecutable(named: "clix",
                                                             searchDirectories: searchDirectories,
                                                             fileManager: fileManager) {
            return ResolvedExecutable(kind: .clix, path: clixPath)
        }
        return nil
    }

    static func executable() -> String? { resolveExecutable()?.path }

    /// 当前机器是否装有 AgentDesk 的 `desk-cli`。
    static var hasDeskCLI: Bool { deskCLIPath(home: FileManager.default.homeDirectoryForCurrentUser.path, fileManager: .default) != nil }

    private static func deskCLIPath(home: String, fileManager: FileManager) -> String? {
        let path = (home as NSString).appendingPathComponent(".agent-desk/bin/desk-cli")
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
              fileManager.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    /// 构造 `usage` 子命令参数：`desk-cli` 手动刷新传 `--max-age 60`（防 429），旧 `clix` 保持 `--max-age 15`。
    static func usageArguments(tool: Tool, force: Bool, kind: ProviderKind) -> [String] {
        var args = ["usage", tool.rawValue, "--json"]
        if force {
            args.append(contentsOf: ["--max-age", kind == .deskCLI ? "60" : "15"])
        }
        return args
    }

    /// 运行 `desk-cli` 或 `clix` 的 `usage <tool> --json`。
    static func usage(_ tool: Tool, force: Bool, timeout: TimeInterval) async -> UsageRead {
        guard let resolved = resolveExecutable() else { return UsageRead() }
        let cache = resolved.kind == .deskCLI ? deskCache(tool) : nil
        return await readUsage(tool, force: force, kind: resolved.kind, cache: cache, defersRefresh: { emails in
            let provider: Source = tool == .agy ? .gemini : (tool == .claude ? .claude : .codex)
            return await SharedCloud.shared.defersQuotaRefresh(provider, emails: emails)
        }, run: { arguments in
            await GeminiAPI.runCLICommand(executable: resolved.path, arguments: arguments, timeout: timeout)
        })
    }

    static func readUsage(_ tool: Tool, force: Bool, kind: ProviderKind, cache: Data?,
                          defersRefresh: ([String]) async -> Bool, run: ([String]) async -> Data?) async -> UsageRead {
        if kind == .deskCLI, let cache, let items = section(tool, in: cache)?["accounts"] as? [[String: Any]] {
            let emails = items.compactMap { SharedQuotaResolver.normalizedEmail($0["email"] as? String) }
            // desk-cli 按工具查询全部档案，没有单账号刷新开关。保护其中一个账号时，整个工具只读缓存。
            if !emails.isEmpty, await defersRefresh(emails) { return UsageRead(data: cache, deferred: true) }
        }
        guard !Task.isCancelled else { return UsageRead() }
        let arguments = usageArguments(tool: tool, force: force, kind: kind)
        return UsageRead(data: await run(arguments))
    }

    /// 直接读 AgentDesk 原子写入的报告。即使缓存过期，读取文件也不会联网或碰钥匙串。
    static func deskCache(_ tool: Tool, accountsRoot: URL? = nil) -> Data? {
        let override = ProcessInfo.processInfo.environment["DESK_ACCOUNTS_HOME"]
        let root = accountsRoot ?? override.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agent-desk/accounts")
        let file = root.appendingPathComponent("usage-\(tool.rawValue).json")
        guard let data = try? Data(contentsOf: file),
              let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              report["accounts"] is [[String: Any]] else { return nil }
        return try? JSONSerialization.data(withJSONObject: ["clix_version": 1, "desk_cli": true, tool.rawValue: report])
    }

    /// 取出汇总输出的根元信息（`usage_schema` / `desk_cli`）。必须带 `clix_version` 才认。
    static func parseMetadata(from data: Data) -> ReportMetadata? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["clix_version"] != nil else { return nil }
        let schema = (root["usage_schema"] as? NSNumber)?.intValue
        let isDeskCLI = (root["desk_cli"] as? Bool) ?? false
        return ReportMetadata(usageSchema: schema, isDeskCLI: isDeskCLI)
    }

    /// 取出汇总输出里某个工具的部分：{"clix_version":1, "claude":{…}, "codex":{…}, "agy":{…}}。
    static func section(_ tool: Tool, in data: Data) -> [String: Any]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["clix_version"] != nil else { return nil }
        return root[tool.rawValue] as? [String: Any]
    }

    static func parseThrottle(from item: [String: Any]) -> AccountThrottle {
        AccountThrottle(
            lastSuccessAt: parseISODate(item["last_success_at"]),
            stale: (item["stale"] as? Bool) ?? false,
            cooldownUntil: parseISODate(item["cooldown_until"]),
            nextFetchAfter: parseISODate(item["next_fetch_after"])
        )
    }

    /// 面向界面的轻提示文案：冷却期间提示暂停刷新到几点，旧数据时提示沿用上次时间。
    static func statusHint(stale: Bool, cooldownUntil: Date?, lastSuccessAt: Date?, observedAt: Date?, now: Date) -> String? {
        if let until = cooldownUntil, until > now {
            let untilText = Fmt.time(until)
            return L("额度暂停刷新到 \(untilText)",
                     "Quota refresh paused until \(untilText)",
                     ja: "使用枠の更新は \(untilText) まで一時停止中",
                     ko: "\(untilText)까지 한도 새로고침 일시 중지")
        }
        if stale {
            if let t = lastSuccessAt ?? observedAt {
                let timeText = Fmt.sessionTime(t, now: now)
                return L("沿用 \(timeText) 的旧数据",
                         "Showing cached data from \(timeText)",
                         ja: "\(timeText) 時点のキャッシュを表示中",
                         ko: "\(timeText) 기준 캐시 표시 중")
            }
            return L("当前显示旧数据",
                     "Showing cached data",
                     ja: "キャッシュデータを表示中",
                     ko: "캐시된 데이터 표시 중")
        }
        return nil
    }

    // MARK: Claude 档案

    struct ClaudeAccount: Equatable {
        static let defaultProfile = "default"

        var profile: String
        var email: String?
        var plan: String?
        var observedAt: Date?
        var limits: [LimitItem]
        var error: String?
        var snapshot: UsageSnapshot? = nil
        var rawUsageData: Data? = nil
        var lastSuccessAt: Date? = nil
        var stale: Bool = false
        var cooldownUntil: Date? = nil
        var nextFetchAfter: Date? = nil

        var isDefault: Bool { profile == Self.defaultProfile }

        var throttle: AccountThrottle {
            AccountThrottle(lastSuccessAt: lastSuccessAt, stale: stale,
                            cooldownUntil: cooldownUntil, nextFetchAfter: nextFetchAfter)
        }

        func statusHint(now: Date) -> String? {
            throttle.statusHint(observedAt: observedAt, now: now)
        }

        static func == (a: ClaudeAccount, b: ClaudeAccount) -> Bool {
            a.profile == b.profile && a.email == b.email && a.plan == b.plan && a.observedAt == b.observedAt
                && a.error == b.error && a.limits.map(\.percent) == b.limits.map(\.percent)
                && a.lastSuccessAt == b.lastSuccessAt && a.stale == b.stale
                && a.cooldownUntil == b.cooldownUntil && a.nextFetchAfter == b.nextFetchAfter
        }
    }

    /// 解析 `desk-cli / clix usage claude --json`：每个档案的 usage 是 /api/oauth/usage 的原样返回，按 Quotlet 自己的规则解析。
    static func parseClaude(from data: Data) -> [ClaudeAccount]? {
        guard let section = section(.claude, in: data),
              let items = section["accounts"] as? [[String: Any]] else { return nil }
        return items.compactMap { item in
            guard let profile = item["profile"] as? String else { return nil }
            let plan = item["plan"] as? String
            let usageDict = item["usage"] as? [String: Any]
            let snapshot = usageDict.map { UsageAPI.parse($0, plan: plan) }
            let rawUsageData = usageDict.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            let throttle = parseThrottle(from: item)
            return ClaudeAccount(profile: profile,
                                 email: item["email"] as? String,
                                 plan: plan,
                                 observedAt: parseISODate(item["observed_at"]),
                                 limits: snapshot?.limits ?? [],
                                 error: item["error"] as? String,
                                 snapshot: snapshot,
                                 rawUsageData: rawUsageData,
                                 lastSuccessAt: throttle.lastSuccessAt,
                                 stale: throttle.stale,
                                 cooldownUntil: throttle.cooldownUntil,
                                 nextFetchAfter: throttle.nextFetchAfter)
        }
    }

    /// 需要单独成行的额外档案：和主账号（default）同一邮箱的不算，几个档案邮箱相同时只留名字排在前面的。
    /// 同一个账号登录到多个档案时额度本来就共用，分成几行只会显示出刷新时间不同的数字。
    static func distinctExtraAccounts(_ accounts: [ClaudeAccount]) -> [ClaudeAccount] {
        distinctExtras(accounts, isDefault: \.isDefault, profile: \.profile, email: \.email)
    }

    // MARK: Codex 档案

    struct CodexAccount: Equatable {
        static let defaultProfile = "default"

        var profile: String
        var email: String?
        var plan: String?
        var observedAt: Date?
        var codexLimits: CodexLimits?
        var error: String?
        var lastSuccessAt: Date? = nil
        var stale: Bool = false
        var cooldownUntil: Date? = nil
        var nextFetchAfter: Date? = nil

        var isDefault: Bool { profile == Self.defaultProfile }

        var throttle: AccountThrottle {
            AccountThrottle(lastSuccessAt: lastSuccessAt, stale: stale,
                            cooldownUntil: cooldownUntil, nextFetchAfter: nextFetchAfter)
        }

        func statusHint(now: Date) -> String? {
            throttle.statusHint(observedAt: observedAt, now: now)
        }

        func limits(now: Date) -> [LimitItem] {
            codexLimits?.limitItems(now: now) ?? []
        }
    }

    /// 把 `chatgpt.com/backend-api/wham/usage` 的原样返回转成 CodexLimits（与本地 rollout 日志结构一致）。
    static func parseCodexLimits(from usage: [String: Any], plan: String?, observedAt: Date) -> CodexLimits? {
        guard let rl = usage["rate_limit"] as? [String: Any] else { return nil }
        func window(_ key: String) -> CodexLimits.Window? {
            guard let w = rl[key] as? [String: Any],
                  let used = (w["used_percent"] as? NSNumber)?.doubleValue else { return nil }
            let seconds = (w["limit_window_seconds"] as? NSNumber)?.intValue ?? 0
            let reset = (w["reset_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            return .init(percent: used, minutes: seconds / 60, resetsAt: reset)
        }
        let lim = CodexLimits(plan: (usage["plan_type"] as? String) ?? plan,
                              primary: window("primary_window"),
                              secondary: window("secondary_window"),
                              observedAt: observedAt)
        return (lim.primary != nil || lim.secondary != nil) ? lim : nil
    }

    /// 解析 `desk-cli / clix usage codex --json`。
    static func parseCodex(from data: Data) -> [CodexAccount]? {
        guard let section = section(.codex, in: data),
              let items = section["accounts"] as? [[String: Any]] else { return nil }
        return items.compactMap { item in
            guard let profile = item["profile"] as? String else { return nil }
            let plan = item["plan"] as? String
            let observedAt = parseISODate(item["observed_at"])
            let throttle = parseThrottle(from: item)
            let effectiveObserved = throttle.lastSuccessAt ?? observedAt
            let limits = (item["usage"] as? [String: Any]).flatMap {
                parseCodexLimits(from: $0, plan: plan, observedAt: effectiveObserved ?? Date())
            }
            return CodexAccount(profile: profile,
                                email: item["email"] as? String,
                                plan: plan,
                                observedAt: observedAt,
                                codexLimits: limits,
                                error: item["error"] as? String,
                                lastSuccessAt: throttle.lastSuccessAt,
                                stale: throttle.stale,
                                cooldownUntil: throttle.cooldownUntil,
                                nextFetchAfter: throttle.nextFetchAfter)
        }
    }

    static func distinctExtraCodexAccounts(_ accounts: [CodexAccount]) -> [CodexAccount] {
        distinctExtras(accounts, isDefault: \.isDefault, profile: \.profile, email: \.email)
    }

    private static func distinctExtras<T>(_ accounts: [T],
                                          isDefault: (T) -> Bool,
                                          profile: (T) -> String,
                                          email: (T) -> String?) -> [T] {
        func key(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespaces).lowercased(), !value.isEmpty else { return nil }
            return value
        }
        var seen = Set<String>()
        if let main = accounts.first(where: isDefault).flatMap({ key(email($0)) }) { seen.insert(main) }
        return accounts.filter { !isDefault($0) }
            .sorted { profile($0) < profile($1) }
            .filter { account in
                guard let addr = key(email(account)) else { return true }  // 还没登录的档案照常显示
                return seen.insert(addr).inserted
            }
    }
}
