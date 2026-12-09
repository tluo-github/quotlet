import Foundation

/// clix（https://github.com/tluo-github/clix）：可选的多账号中间层，让编程 CLI 的多个账号同时使用。
/// 装了它时，Quotlet 通过 `clix usage <工具> --json` 拿到所有档案的额度；没装则一切照旧。
/// 输出里必须带 clix_version 才认，防止误用别的同名程序。
enum Clix {
    enum Tool: String { case claude, codex, agy }

    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func executable() -> String? { CLICapabilityProber.findExecutable(named: "clix") }

    /// 运行 `clix usage <tool> --json`。clix 自带缓存（默认 90 秒）；手动刷新时要求 15 秒内的数据。
    static func usage(_ tool: Tool, force: Bool, timeout: TimeInterval) async -> Data? {
        guard let executable = executable() else { return nil }
        let arguments = ["usage", tool.rawValue, "--json"] + (force ? ["--max-age", "15"] : [])
        return await GeminiAPI.runCLICommand(executable: executable, arguments: arguments, timeout: timeout)
    }

    /// 取出汇总输出里某个工具的部分：{"clix_version":1, "claude":{…}, "codex":{…}, "agy":{…}}。
    static func section(_ tool: Tool, in data: Data) -> [String: Any]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["clix_version"] != nil else { return nil }
        return root[tool.rawValue] as? [String: Any]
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

        var isDefault: Bool { profile == Self.defaultProfile }

        static func == (a: ClaudeAccount, b: ClaudeAccount) -> Bool {
            a.profile == b.profile && a.email == b.email && a.plan == b.plan && a.observedAt == b.observedAt
                && a.error == b.error && a.limits.map(\.percent) == b.limits.map(\.percent)
        }
    }

    /// 解析 `clix usage claude --json`：每个档案的 usage 是 /api/oauth/usage 的原样返回，按 Quotlet 自己的规则解析。
    static func parseClaude(from data: Data) -> [ClaudeAccount]? {
        guard let section = section(.claude, in: data),
              let items = section["accounts"] as? [[String: Any]] else { return nil }
        return items.compactMap { item in
            guard let profile = item["profile"] as? String else { return nil }
            let plan = item["plan"] as? String
            let limits = (item["usage"] as? [String: Any]).map { UsageAPI.parse($0, plan: plan).limits } ?? []
            return ClaudeAccount(profile: profile, email: item["email"] as? String, plan: plan,
                                 observedAt: (item["observed_at"] as? String).flatMap(iso.date(from:)),
                                 limits: limits, error: item["error"] as? String)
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

        var isDefault: Bool { profile == Self.defaultProfile }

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

    /// 解析 `clix usage codex --json`。
    static func parseCodex(from data: Data) -> [CodexAccount]? {
        guard let section = section(.codex, in: data),
              let items = section["accounts"] as? [[String: Any]] else { return nil }
        return items.compactMap { item in
            guard let profile = item["profile"] as? String else { return nil }
            let plan = item["plan"] as? String
            let observedAt = (item["observed_at"] as? String).flatMap(iso.date(from:))
            let limits = (item["usage"] as? [String: Any]).flatMap {
                parseCodexLimits(from: $0, plan: plan, observedAt: observedAt ?? Date())
            }
            return CodexAccount(profile: profile, email: item["email"] as? String, plan: plan,
                                observedAt: observedAt, codexLimits: limits, error: item["error"] as? String)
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
