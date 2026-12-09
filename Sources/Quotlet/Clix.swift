import Foundation

/// clix（https://github.com/tluo-github/clix）：可选的多账号中间层，让编程 CLI 的多个账号同时使用。
/// 装了它时，Quotlet 通过 `clix usage <工具> --json` 拿到所有档案的额度；没装则一切照旧。
/// 输出里必须带 clix_version 才认，防止误用别的同名程序。
enum Clix {
    enum Tool: String { case claude, agy }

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

    /// 取出汇总输出里某个工具的部分：{"clix_version":1, "claude":{…}, "agy":{…}}。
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
    /// 同一个 Claude 账号登录到多个档案时额度本来就共用，分成几行只会显示出刷新时间不同的数字。
    static func distinctExtraAccounts(_ accounts: [ClaudeAccount]) -> [ClaudeAccount] {
        func key(_ email: String?) -> String? {
            guard let email = email?.trimmingCharacters(in: .whitespaces).lowercased(), !email.isEmpty else { return nil }
            return email
        }
        var seen = Set<String>()
        if let main = key(accounts.first(where: \.isDefault)?.email) { seen.insert(main) }
        return accounts.filter { !$0.isDefault }
            .sorted { $0.profile < $1.profile }
            .filter { account in
                guard let email = key(account.email) else { return true }  // 还没登录的档案照常显示
                return seen.insert(email).inserted
            }
    }
}
