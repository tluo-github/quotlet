import CryptoKit
import Foundation
import SQLite3

// 读 Antigravity（Gemini）写在本机的状态与日志：
// 1. 额度与套餐：通过本地语言服务器（language_server）暴露的 ConnectRPC 接口查询，
//    探测 ~/.gemini/antigravity/daemon 与 ~/.gemini/antigravity-cli/daemon 的 hub_*.json。
// 2. 会话与 Token：同时扫描 Antigravity IDE（~/.gemini/antigravity/）与
//    Antigravity CLI（agy，~/.gemini/antigravity-cli/）下的
//    brain/<id>/.system_generated/logs/transcript.jsonl，
//    结合各自的 conversation_summaries.db 提取标题与工作区项目名。

// MARK: - 数据模型

struct GeminiAccount: Equatable {
    let key: String
    let name: String
    let email: String?

    init(key: String, name: String, email: String? = nil) {
        self.key = key
        self.name = name
        self.email = email
    }

    init?(email address: String) {
        let email = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              !email.contains(where: \.isWhitespace) else { return nil }
        let key = SHA256.hash(data: Data(email.utf8)).map { String(format: "%02x", $0) }.joined()
        self.init(key: key, name: String(parts[0]), email: email)
    }

    /// 等价判断保持按 key 与 name，避免旧缓存（无 email）与实时读取（含 email）被判为不同账号。
    static func == (lhs: GeminiAccount, rhs: GeminiAccount) -> Bool {
        lhs.key == rhs.key && lhs.name == rhs.name
    }

    /// 界面上缩略显示账号名，保护截图和共享屏幕时的账号信息：
    /// alexanderwhite → ale•••te，alice → a•••e，ab → a•。
    static func maskedName(_ name: String) -> String {
        let chars = Array(name)
        switch chars.count {
        case 0: return name
        case 1...2: return String(chars[0]) + "•"
        case 3...5: return String(chars[0]) + "•••" + String(chars[chars.count - 1])
        default: return String(chars.prefix(3)) + "•••" + String(chars.suffix(2))
        }
    }

    init?(userStatus root: [String: Any]?) {
        guard let status = root?["userStatus"] as? [String: Any],
              let address = status["email"] as? String else { return nil }
        self.init(email: address)
    }
}

struct GeminiQuotaRead {
    var accounts: [GeminiLimits] = []
    var activeKey: String? = nil
    /// 本机当前仍在实时更新的账号 key（IDE 与 CLI 分别登录不同账号时可同时包含两者）。
    var liveKeys: Set<String> = []
    /// 正在使用的账号：有 agy CLI 进程在运行，或桌面端 Antigravity 当前登录（每个都显示绿点）。
    var runningKeys: Set<String> = []
    /// 当无法识别 CLI 登录账号时，通过 `agy usage --json` 获取的匿名实时 CLI 额度回退。
    var cliLimits: GeminiLimits? = nil
    /// 由 `desk-cli / clix` 提供的账号档案名（按 account.key 索引），供 live-quota.json 参考。
    var profileByKey: [String: String] = [:]
    /// 由 `desk-cli / clix` 提供的账号邮箱（按 account.key 索引，已转小写），供 live-quota.json 优先使用。
    var emailByKey: [String: String] = [:]
    /// 由 `desk-cli` 提供的账号冷却 / 旧数据状态（按 account.key 索引），供界面轻提示使用。
    var throttleByKey: [String: Clix.AccountThrottle] = [:]

    var primary: GeminiLimits? {
        if let activeKey {
            return accounts.first { $0.account?.key == activeKey }
        }
        if let cliLimits {
            if let latest = accounts.first, latest.observedAt > cliLimits.observedAt {
                return latest
            }
            return cliLimits
        }
        return accounts.first
    }
}

struct GeminiLimits {
    struct Bucket: Hashable {
        let id: String
        let groupName: String
        let groupDescription: String?
        let displayName: String
        let window: String
        let remainingFraction: Double
        let resetTime: Date?

        init(id: String, groupName: String, groupDescription: String? = nil,
             displayName: String, window: String, remainingFraction: Double, resetTime: Date?) {
            self.id = id
            self.groupName = groupName
            self.groupDescription = groupDescription
            self.displayName = displayName
            self.window = window
            self.remainingFraction = remainingFraction
            self.resetTime = resetTime
        }
    }

    let plan: String?
    let buckets: [Bucket]
    let observedAt: Date
    var account: GeminiAccount? = nil

    /// 转换为统一的 LimitItem。
    /// Antigravity 返回的是 remainingFraction（剩余比例 0.0~1.0），
    /// Quotlet 界面展示的是已用百分比（0%~100%）。
    func limitItems(now: Date, preserveObserved: Bool = false) -> [LimitItem] {
        let ordered = buckets.sorted { a, b in
            let ga = Self.groupOrder(a)
            let gb = Self.groupOrder(b)
            if ga != gb { return ga < gb }
            let wa = Self.windowOrder(a.window)
            let wb = Self.windowOrder(b.window)
            if wa != wb { return wa < wb }
            return a.id < b.id
        }
        return ordered.map { b in
            let rawUsed = max(0, min(100, (1.0 - b.remainingFraction) * 100.0))
            // 四舍五入到 1 位小数，避免 0.9999 显示成 0.0%
            let usedPercent = (rawUsed * 10).rounded() / 10
            let expired = !preserveObserved && (b.resetTime.map { $0 <= now } ?? false)
            let win = b.window.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let primary = Self.isPrimaryGemini(b)
            let scope = primary ? nil : Self.scopeName(for: b)
            let kind = Self.limitKind(window: win, isPrimary: primary)
            let title = Self.limitTitle(window: win, scope: scope, fallback: b.displayName)
            return LimitItem(
                id: "gemini-\(b.id)",
                kind: kind,
                title: title,
                percent: expired ? 0 : usedPercent,
                severity: nil,
                resetsAt: expired ? nil : b.resetTime,
                scope: scope,
                detail: Self.localizedDetail(b.groupDescription)
            )
        }
    }

    private static func localizedDetail(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let prefix = "Models within this group: "
        if raw.hasPrefix(prefix) {
            let models = String(raw.dropFirst(prefix.count))
            return L("包含模型：\(models)", "Models: \(models)", ja: "対象モデル：\(models)", ko: "포함 모델: \(models)")
        }
        if raw.localizedCaseInsensitiveContains("Argon quota is separate") {
            return L("包含模型：Gemini 4 Argon、Orchestrator (Argon)（Pro 套餐独立计周额度）", raw,
                     ja: "対象モデル：Gemini 4 Argon, Orchestrator (Argon)（Pro プランでは独立した週間枠）",
                     ko: "포함 모델: Gemini 4 Argon, Orchestrator (Argon) (Pro 요금제 별도 주간 한도)")
        }
        return raw
    }

    var planTitle: String? {
        guard let p = plan, !p.isEmpty else { return nil }
        return p
    }

    private static func isPrimaryGemini(_ b: Bucket) -> Bool {
        if b.groupName.lowercased() == "gemini models" { return true }
        return b.id == "gemini-5h" || b.id == "gemini-weekly" || b.id == "gemini-daily"
    }

    private static func scopeName(for b: Bucket) -> String {
        let lowerGroup = b.groupName.lowercased()
        if b.id.hasPrefix("3p-") || (lowerGroup.contains("claude") && lowerGroup.contains("gpt")) {
            return "Claude / GPT"
        }
        if !b.groupName.isEmpty {
            return b.groupName
                .replacingOccurrences(of: " models", with: "", options: [.caseInsensitive, .anchored, .backwards])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if b.id.contains("argon") { return "Gemini 4 Argon" }
        return b.displayName
    }

    private static func groupOrder(_ b: Bucket) -> Int {
        if isPrimaryGemini(b) { return 0 }
        if b.id.hasPrefix("gemini-") || b.groupName.lowercased().hasPrefix("gemini") { return 1 }
        if b.id.hasPrefix("3p-") || b.groupName.lowercased().contains("claude") { return 2 }
        return 3
    }

    private static func windowOrder(_ window: String) -> Int {
        switch window.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "5h": return 0
        case "daily": return 1
        case "weekly": return 2
        default: return 3
        }
    }

    private static func limitKind(window: String, isPrimary: Bool) -> String {
        switch window {
        case "5h": return isPrimary ? "session" : "session_scoped"
        case "daily": return isPrimary ? "daily_all" : "daily_scoped"
        case "weekly": return isPrimary ? "weekly_all" : "weekly_scoped"
        default: return isPrimary ? "window_\(window)" : "window_scoped"
        }
    }

    private static func limitTitle(window: String, scope: String?, fallback: String) -> String {
        let prefix = scope ?? "Gemini"
        switch window {
        case "5h":
            return L("\(prefix) · 5 小时", "\(prefix) · 5 hours", ja: "\(prefix) · 5 時間", ko: "\(prefix) · 5시간")
        case "daily":
            return L("\(prefix) · 今日", "\(prefix) · daily", ja: "\(prefix) · 本日", ko: "\(prefix) · 일간")
        case "weekly":
            return L("\(prefix) · 本周", "\(prefix) · this week", ja: "\(prefix) · 今週", ko: "\(prefix) · 이번 주")
        default:
            return "\(prefix) · \(fallback)"
        }
    }

    /// 推断老缓存缺失的 groupName，保持向后兼容。
    static func inferredGroupName(bucketId: String) -> String {
        if bucketId == "gemini-5h" || bucketId == "gemini-weekly" || bucketId == "gemini-daily" {
            return "Gemini Models"
        }
        if bucketId.hasPrefix("3p-") { return "Claude and GPT models" }
        if bucketId.contains("argon") { return "Gemini 4 Argon" }
        return ""
    }

    /// 解析 GetLoadCodeAssist 返回的套餐名，输出与 Claude Pro / Codex Plus 一致的简洁标签。
    static func parsePlan(fromLoadCodeAssist root: [String: Any]) -> String? {
        guard let res = root["response"] as? [String: Any] else { return nil }
        if let paid = res["paidTier"] as? [String: Any] {
            let id = (paid["id"] as? String ?? "").lowercased()
            let name = paid["name"] as? String ?? ""
            if id.contains("ultra") || name.localizedCaseInsensitiveContains("ultra") { return "Ultra" }
            if id.contains("pro") || name.localizedCaseInsensitiveContains("pro") { return "Pro" }
            if !name.isEmpty { return name }
        }
        if let cur = res["currentTier"] as? [String: Any] {
            let id = (cur["id"] as? String ?? "").lowercased()
            let name = cur["name"] as? String ?? ""
            if id.contains("free") { return "Free" }
            if id.contains("standard") { return "Standard" }
            if !name.isEmpty { return name }
        }
        return nil
    }
}

// MARK: - 本地缓存

enum GeminiCache {
    struct CacheBundle {
        var accounts: [GeminiLimits] = []
        var cliLimits: GeminiLimits? = nil
        var profileByKey: [String: String] = [:]
        var emailByKey: [String: String] = [:]
    }

    static func normalizedEmail(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed.lowercased()
    }

    static func normalizedProfile(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static var url: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Quotabar")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("gemini-usage.json")
    }

    static func replacing(_ limits: GeminiLimits, in previous: [GeminiLimits]) -> [GeminiLimits] {
        let key = limits.account?.key
        if let existing = previous.first(where: { $0.account?.key == key }) {
            if existing.observedAt > limits.observedAt {
                // 保留更新的额度快照，但若旧缓存缺少 email 而新读数带有 email，补全账号邮箱。
                if let incomingEmail = normalizedEmail(limits.account?.email),
                   let existingAccount = existing.account,
                   normalizedEmail(existingAccount.email) == nil {
                    let enrichedAccount = GeminiAccount(key: existingAccount.key,
                                                        name: existingAccount.name,
                                                        email: incomingEmail)
                    let enriched = GeminiLimits(plan: existing.plan,
                                                buckets: existing.buckets,
                                                observedAt: existing.observedAt,
                                                account: enrichedAccount)
                    return previous.map { $0.account?.key == key ? enriched : $0 }
                }
                return previous
            }
            // 新快照覆盖旧快照时，若新读数未携带 email，保留旧缓存已记录的 email。
            if let incomingAccount = limits.account,
               normalizedEmail(incomingAccount.email) == nil,
               let existingEmail = normalizedEmail(existing.account?.email) {
                let preservedAccount = GeminiAccount(key: incomingAccount.key,
                                                     name: incomingAccount.name,
                                                     email: existingEmail)
                let preserved = GeminiLimits(plan: limits.plan,
                                             buckets: limits.buckets,
                                             observedAt: limits.observedAt,
                                             account: preservedAccount)
                return ([preserved] + previous.filter { $0.account != nil && $0.account?.key != key })
                    .sorted { $0.observedAt > $1.observedAt }
            }
        }
        // 未识别的旧缓存不能与已识别账号合并或覆盖。
        if key == nil, previous.contains(where: { $0.account != nil }) { return previous }
        return ([limits] + previous.filter { $0.account != nil && $0.account?.key != key })
            .sorted { $0.observedAt > $1.observedAt }
    }

    static func encodeBundle(_ accounts: [GeminiLimits],
                             cliLimits: GeminiLimits? = nil,
                             profileByKey: [String: String] = [:],
                             emailByKey: [String: String] = [:]) -> [String: Any] {
        var payload: [String: Any] = ["accounts": accounts.map(encode)]
        if let cliLimits { payload["cli"] = encode(cliLimits) }
        if !profileByKey.isEmpty { payload["profileByKey"] = profileByKey }
        if !emailByKey.isEmpty { payload["emailByKey"] = emailByKey }
        return payload
    }

    static func save(_ accounts: [GeminiLimits],
                     cliLimits: GeminiLimits? = nil,
                     profileByKey: [String: String] = [:],
                     emailByKey: [String: String] = [:]) {
        let payload = encodeBundle(accounts, cliLimits: cliLimits,
                                   profileByKey: profileByKey, emailByKey: emailByKey)
        let data = try? JSONSerialization.data(withJSONObject: payload)
        if let data { try? data.write(to: url, options: .atomic) }
    }

    private static func encode(_ limits: GeminiLimits) -> [String: Any] {
        var bucketsData: [[String: Any]] = []
        for b in limits.buckets {
            var item: [String: Any] = [
                "id": b.id,
                "groupName": b.groupName,
                "displayName": b.displayName,
                "window": b.window,
                "remainingFraction": b.remainingFraction
            ]
            if let desc = b.groupDescription { item["groupDescription"] = desc }
            if let r = b.resetTime {
                item["resetTime"] = SessionScanner.isoFrac.string(from: r)
            }
            bucketsData.append(item)
        }
        var dict: [String: Any] = [
            "observedAt": limits.observedAt.timeIntervalSince1970,
            "buckets": bucketsData
        ]
        if let plan = limits.plan { dict["plan"] = plan }
        if let account = limits.account {
            dict["accountKey"] = account.key
            dict["accountName"] = account.name
            if let email = normalizedEmail(account.email) { dict["accountEmail"] = email }
        }
        return dict
    }

    static func loadBundle() -> CacheBundle {
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return CacheBundle() }
        return decodeBundle(dict)
    }

    static func decodeBundle(_ dict: [String: Any]) -> CacheBundle {
        CacheBundle(
            accounts: decodeAccounts(dict),
            cliLimits: (dict["cli"] as? [String: Any]).flatMap(decode),
            profileByKey: decodeProfileByKey(dict),
            emailByKey: decodeEmailByKey(dict)
        )
    }

    static func decodeProfileByKey(_ dict: [String: Any]) -> [String: String] {
        guard let raw = dict["profileByKey"] as? [String: String] else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in raw {
            if !k.isEmpty, let profile = normalizedProfile(v) { out[k] = profile }
        }
        return out
    }

    static func decodeEmailByKey(_ dict: [String: Any]) -> [String: String] {
        guard let raw = dict["emailByKey"] as? [String: String] else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in raw {
            if !k.isEmpty, let email = normalizedEmail(v) { out[k] = email }
        }
        return out
    }

    static func load() -> [GeminiLimits] {
        loadBundle().accounts
    }

    static func loadCLI() -> GeminiLimits? {
        loadBundle().cliLimits
    }

    static func decodeAccounts(_ dict: [String: Any]) -> [GeminiLimits] {
        let accounts = (dict["accounts"] as? [[String: Any]] ?? [dict]).compactMap(decode)
        return accounts.sorted { $0.observedAt > $1.observedAt }
    }

    private static func decode(_ dict: [String: Any]) -> GeminiLimits? {
        guard let bucketsRaw = dict["buckets"] as? [[String: Any]] else { return nil }
        var buckets: [GeminiLimits.Bucket] = []
        for r in bucketsRaw {
            guard let id = r["id"] as? String,
                  let name = r["displayName"] as? String,
                  let window = r["window"] as? String,
                  let fraction = (r["remainingFraction"] as? NSNumber)?.doubleValue else { continue }
            let groupName = (r["groupName"] as? String) ?? GeminiLimits.inferredGroupName(bucketId: id)
            let groupDesc = r["groupDescription"] as? String
            let reset = GeminiAPI.validResetTime((r["resetTime"] as? String).flatMap { Fmt.parseISO($0) })
            buckets.append(.init(id: id, groupName: groupName, groupDescription: groupDesc,
                                 displayName: name, window: window,
                                 remainingFraction: fraction, resetTime: reset))
        }
        let plan = (dict["plan"] as? String).flatMap { $0.isEmpty || $0 == "Google" ? nil : $0 }
        let ts = (dict["observedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } ?? Date()
        let account: GeminiAccount?
        if let key = dict["accountKey"] as? String, let name = dict["accountName"] as? String {
            account = GeminiAccount(key: key, name: name, email: normalizedEmail(dict["accountEmail"] as? String))
        } else {
            account = nil
        }
        return GeminiLimits(plan: plan, buckets: buckets, observedAt: ts, account: account)
    }
}

// MARK: - 本地语言服务器连接与 RPC

final class LocalInsecureSessionDelegate: NSObject, URLSessionDelegate {
    static let shared = LocalInsecureSessionDelegate()
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

enum GeminiAPI {
    struct HubInfo {
        let pid: Int
        let httpsPort: Int
        let httpPort: Int
        let csrfToken: String
        let lsVersion: String
    }

    private static let lock = NSLock()
    private static var lastFetchAt = Date.distantPast
    private static var lastCLIFetchAt = Date.distantPast
    private static var lastRead: GeminiQuotaRead?
    private static var lastHubAccount: GeminiAccount?
    private static var hubAccountChangedAt: Date?
    private static var lastCLIAccount: GeminiAccount?
    private static var lastObservedCLILogAccount: GeminiAccount?
    private static var lastClixAgyFetchAt = Date.distantPast
    private static var lastClixAgyRead: ClixAgyRead?
    private static let minFetchInterval: TimeInterval = 15
    private static let minCLIFetchInterval: TimeInterval = 60
    /// clix 汇总的 agy 账号数据在这段时间内视为"实时"
    private static let clixAgyLiveWindow: TimeInterval = 10 * 60

    static func validResetTime(_ date: Date?) -> Date? {
        guard let date, date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }

    static func activeHub(in home: URL = GeminiLogs.home) -> HubInfo? {
        let files = GeminiLogs.appDataDirNames.flatMap { name in
            (try? FileManager.default.contentsOfDirectory(at: home.appendingPathComponent("\(name)/daemon"),
                                                         includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        }
        let jsonFiles = files.filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("hub_") }
        let sorted = jsonFiles.sorted {
            let d1 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date.distantPast
            let d2 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date.distantPast
            return d1 > d2
        }
        for file in sorted {
            guard let data = try? Data(contentsOf: file),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = root["pid"] as? Int,
                  let httpsPort = root["httpsPort"] as? Int,
                  let csrfToken = root["csrfToken"] as? String else { continue }
            if kill(pid_t(pid), 0) == 0 {
                return HubInfo(pid: pid, httpsPort: httpsPort,
                               httpPort: root["httpPort"] as? Int ?? httpsPort,
                               csrfToken: csrfToken,
                               lsVersion: root["lsVersion"] as? String ?? "")
            }
        }
        return nil
    }

    private static func callRPC(hub: HubInfo, method: String, body: String = "{}") async -> [String: Any]? {
        guard let url = URL(string: "https://127.0.0.1:\(hub.httpsPort)/exa.language_server_pb.LanguageServerService/\(method)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(hub.csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")
        req.httpBody = Data(body.utf8)
        req.timeoutInterval = 4

        let session = URLSession(configuration: .ephemeral, delegate: LocalInsecureSessionDelegate.shared, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            return nil
        }
    }

    /// 解析 RetrieveUserQuotaSummary 返回的 JSON 为 bucket 列表。
    static func parseQuotaBuckets(from root: [String: Any]) -> [GeminiLimits.Bucket] {
        guard let res = root["response"] as? [String: Any],
              let groups = res["groups"] as? [[String: Any]] else { return [] }
        var buckets: [GeminiLimits.Bucket] = []
        for g in groups {
            let groupName = g["displayName"] as? String ?? ""
            let groupDesc = (g["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            guard let bList = g["buckets"] as? [[String: Any]] else { continue }
            for b in bList {
                guard let bId = b["bucketId"] as? String else { continue }
                let name = b["displayName"] as? String ?? bId
                let win = b["window"] as? String ?? "weekly"
                let fraction = (b["remainingFraction"] as? NSNumber)?.doubleValue ?? 1.0
                let reset = validResetTime(Fmt.parseISO(b["resetTime"] as? String))
                buckets.append(.init(id: bId, groupName: groupName, groupDescription: groupDesc,
                                     displayName: name, window: win,
                                     remainingFraction: fraction, resetTime: reset))
            }
        }
        return buckets
    }

    /// 解析 `agy usage --json` 的输出为 bucket 列表（当桌面端 language_server 未运行时的官方 CLI 回退通道）。
    static func parseCLIQuotaBuckets(from data: Data) -> [GeminiLimits.Bucket] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return parseCLIQuotaBuckets(from: root)
    }

    static func parseCLIQuotaBuckets(from root: [String: Any]) -> [GeminiLimits.Bucket] {
        let dataObj = (root["command"] as? [String: Any])?["data"] as? [String: Any]
            ?? root["data"] as? [String: Any]
            ?? root
        guard let groups = dataObj["groups"] as? [[String: Any]] else { return [] }
        var buckets: [GeminiLimits.Bucket] = []
        for g in groups {
            let groupName = (g["name"] as? String) ?? (g["displayName"] as? String) ?? ""
            let groupDesc = (g["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            guard let bList = g["buckets"] as? [[String: Any]] else { continue }
            for b in bList {
                guard let bId = (b["id"] as? String) ?? (b["bucketId"] as? String) else { continue }
                let name = (b["name"] as? String) ?? (b["displayName"] as? String) ?? bId
                let win = b["window"] as? String ?? "weekly"
                let fraction = ((b["remaining_fraction"] ?? b["remainingFraction"]) as? NSNumber)?.doubleValue ?? 1.0
                let resetRaw = (b["reset_time"] as? String) ?? (b["resetTime"] as? String)
                let reset = validResetTime(Fmt.parseISO(resetRaw))
                buckets.append(.init(id: bId, groupName: groupName, groupDescription: groupDesc,
                                     displayName: name, window: win,
                                     remainingFraction: fraction, resetTime: reset))
            }
        }
        return buckets
    }

    /// 解析 agy CLI 日志中的登录账号与认证时间（例如 `applyAuthResult: email=...`）。
    static func parseCLILogAuth(from text: String, referenceDate: Date = Date(),
                                calendar: Calendar = .current) -> (account: GeminiAccount, at: Date?)? {
        var latest: (account: GeminiAccount, at: Date?)?
        let markers = ["applyAuthResult: email=", "authenticated successfully as "]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var emailRaw: Substring?
            for marker in markers {
                guard let range = rawLine.range(of: marker) else { continue }
                let tail = rawLine[range.upperBound...]
                let end = tail.firstIndex { $0 == "," || $0.isWhitespace } ?? tail.endIndex
                emailRaw = tail[..<end]
                break
            }
            guard let emailRaw, let account = GeminiAccount(email: String(emailRaw)) else { continue }
            let at = parseGlogTimestamp(line: rawLine, referenceDate: referenceDate, calendar: calendar)
            if let prev = latest, let at, let prevAt = prev.at {
                if at >= prevAt { latest = (account, at) }
            } else {
                latest = (account, at)
            }
        }
        return latest
    }

    private static func parseGlogTimestamp(line: Substring, referenceDate: Date, calendar: Calendar) -> Date? {
        // glog 格式：I1207 18:21:08.127299 ...
        guard line.count >= 14, let first = line.first,
              first == "I" || first == "W" || first == "E" || first == "F" else { return nil }
        let rest = line.dropFirst()
        guard let spaceIdx = rest.firstIndex(of: " ") else { return nil }
        let md = rest[..<spaceIdx]
        guard md.count == 4,
              let month = Int(md.prefix(2)), (1...12).contains(month),
              let day = Int(md.suffix(2)), (1...31).contains(day) else { return nil }
        let afterSpace = rest[rest.index(after: spaceIdx)...]
        let timeTokenEnd = afterSpace.firstIndex(where: \.isWhitespace) ?? afterSpace.endIndex
        let timeToken = afterSpace[..<timeTokenEnd]
        let timeAndFrac = timeToken.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let hms = timeAndFrac[0].split(separator: ":", omittingEmptySubsequences: false)
        guard hms.count == 3,
              let hour = Int(hms[0]), (0...23).contains(hour),
              let minute = Int(hms[1]), (0...59).contains(minute),
              let second = Int(hms[2]), (0...59).contains(second) else { return nil }
        var nanosecond = 0
        if timeAndFrac.count == 2 {
            let digits = String(timeAndFrac[1].prefix(9))
            if let val = Int(digits) {
                let scale = Int(pow(10.0, Double(max(0, 9 - digits.count))))
                nanosecond = val * scale
            }
        }
        let refYear = calendar.component(.year, from: referenceDate)
        var comps = DateComponents(year: refYear, month: month, day: day,
                                   hour: hour, minute: minute, second: second, nanosecond: nanosecond)
        guard var date = calendar.date(from: comps) else { return nil }
        if date.timeIntervalSince(referenceDate) > 86_400 {
            comps.year = refYear - 1
            date = calendar.date(from: comps) ?? date
        }
        return date
    }

    /// 读取 `~/.gemini/antigravity-cli/log/cli-*.log` 中最近一次成功的 OAuth 账号及时间。
    static func latestCLILogAuth(in home: URL = GeminiLogs.home) -> (account: GeminiAccount, at: Date)? {
        let logDir = home.appendingPathComponent("antigravity-cli/log")
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(at: logDir, includingPropertiesForKeys: keys) else {
            return nil
        }
        let candidates = entries
            .filter { $0.pathExtension == "log" && $0.lastPathComponent.hasPrefix("cli-") }
            .compactMap { url -> (url: URL, mtime: Date, size: Int)? in
                guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                      let mtime = vals.contentModificationDate else { return nil }
                return (url, mtime, vals.fileSize ?? 0)
            }
            .sorted { $0.mtime > $1.mtime }
            .prefix(8)

        var best: (account: GeminiAccount, at: Date)?
        for item in candidates {
            guard item.size > 0, item.size <= 4_000_000,
                  let text = try? String(contentsOf: item.url, encoding: .utf8),
                  let parsed = parseCLILogAuth(from: text, referenceDate: item.mtime) else { continue }
            let at = parsed.at ?? item.mtime
            if best == nil || at > best!.at {
                best = (parsed.account, at)
            }
        }
        return best
    }

    /// 解析 agy 日志开头的 `Starting language server process with pid N`（N 即 agy 进程本身的 pid）。
    static func parseCLILogPID(from text: String) -> Int32? {
        let marker = "Starting language server process with pid "
        guard let range = text.range(of: marker) else { return nil }
        let digits = text[range.upperBound...].prefix { $0.isNumber }
        return Int32(digits)
    }

    /// pid 对应的进程仍在运行、可执行文件名是 agy，且启动时间不晚于日志创建（排除 pid 被复用）。
    static func isRunningAgyProcess(pid: Int32, logCreatedAt: Date) -> Bool {
        guard pid > 0 else { return false }
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 else { return false }
        let path = String(cString: pathBuffer)
        guard (path as NSString).lastPathComponent == "agy" else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
            let startedAt = Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec))
            if startedAt > logCreatedAt.addingTimeInterval(120) { return false }
        }
        return true
    }

    /// 正在运行的 agy CLI 各自登录的账号：每个 agy 进程写一份 `log/cli-*.log`，
    /// 开头有它的 pid，认证成功后写入邮箱（窗口内 /logout 换号时取最后一次）。
    /// 运行中的 agy 每小时续期都会写日志，所以只看最近 3 小时修改过的日志。
    static func runningCLIAccounts(in home: URL = GeminiLogs.home, now: Date = Date(),
                                   isRunning: (Int32, Date) -> Bool = isRunningAgyProcess) -> [GeminiAccount] {
        let logDir = home.appendingPathComponent("antigravity-cli/log")
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey, .fileSizeKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(at: logDir, includingPropertiesForKeys: keys) else {
            return []
        }
        var accounts: [GeminiAccount] = []
        for url in entries where url.pathExtension == "log" && url.lastPathComponent.hasPrefix("cli-") {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  let mtime = values.contentModificationDate, now.timeIntervalSince(mtime) < 3 * 3600,
                  (values.fileSize ?? 0) <= 16_000_000,
                  let handle = try? FileHandle(forReadingFrom: url) else { continue }
            let head = String(decoding: handle.readData(ofLength: 4096), as: UTF8.self)
            try? handle.close()
            guard let pid = parseCLILogPID(from: head),
                  isRunning(pid, values.creationDate ?? mtime),
                  let text = try? String(contentsOf: url, encoding: .utf8),
                  let account = parseCLILogAuth(from: text, referenceDate: mtime)?.account,
                  !accounts.contains(account) else { continue }
            accounts.append(account)
        }
        return accounts
    }

    /// 当 IDE 与 CLI 同时登录了不同账号时，按最近活跃/认证时间决定哪个账号作为主显示账号。
    static func resolveActiveKey(hubAccount: GeminiAccount?, cliAccount: GeminiAccount?,
                                 ideActivityAt: Date?, cliActivityAt: Date?) -> String? {
        if let hub = hubAccount, let cli = cliAccount, hub != cli {
            if let cliAt = cliActivityAt, cliAt > (ideActivityAt ?? .distantPast) {
                return cli.key
            }
            return hub.key
        }
        return hubAccount?.key ?? cliAccount?.key
    }

    static func runCLICommand(executable: String, arguments: [String], timeout: TimeInterval) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments
                proc.environment = SubprocessProviderRunner.buildEnvironment()
                proc.standardInput = FileHandle.nullDevice
                let outPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                } catch {
                    continuation.resume(returning: nil)
                    return
                }

                // 后台先读 stdout，避免输出撑满管道造成死锁
                var outData = Data()
                let readGroup = DispatchGroup()
                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    readGroup.leave()
                }

                let sem = DispatchSemaphore(value: 0)
                proc.terminationHandler = { _ in sem.signal() }
                if sem.wait(timeout: .now() + timeout) == .timedOut {
                    proc.terminate()
                    _ = sem.wait(timeout: .now() + 0.5)
                    continuation.resume(returning: nil)
                    return
                }
                _ = readGroup.wait(timeout: .now() + 1)
                guard proc.terminationStatus == 0, !outData.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: outData)
            }
        }
    }

    private static func fetchCLIQuota(timeout: TimeInterval = 12) async -> (buckets: [GeminiLimits.Bucket], account: GeminiAccount?) {
        guard let executable = CLICapabilityProber.findExecutable(named: "agy") else { return ([], nil) }
        // 用独立临时日志文件捕获本次 `agy usage --json` 对应的真实 OAuth 账号，避免污染 ~/.gemini/antigravity-cli/log/。
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotlet-agy-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: logURL) }

        if let outData = await runCLICommand(executable: executable,
                                             arguments: ["--log-file", logURL.path, "usage", "--json"],
                                             timeout: timeout) {
            let buckets = parseCLIQuotaBuckets(from: outData)
            if !buckets.isEmpty {
                let account = (try? String(contentsOf: logURL, encoding: .utf8))
                    .flatMap { parseCLILogAuth(from: $0)?.account }
                return (buckets, account)
            }
        }
        // 兼容可能不支持 `--log-file` 的旧版 agy CLI
        if let outData = await runCLICommand(executable: executable, arguments: ["usage", "--json"], timeout: timeout) {
            return (parseCLIQuotaBuckets(from: outData), nil)
        }
        return ([], nil)
    }

    // MARK: clix（可选的多账号中间层）

    /// `desk-cli / clix usage agy --json` 的解析结果：每个 agy 档案的额度、档案名、邮箱、冷却状态，以及钥匙串当前账号。
    struct ClixAgyRead {
        var accounts: [GeminiLimits] = []
        var keychainAccount: GeminiAccount?
        var profileByKey: [String: String] = [:]
        var emailByKey: [String: String] = [:]
        var throttleByKey: [String: Clix.AccountThrottle] = [:]
    }

    /// 解析 clix / desk-cli 汇总输出里的 agy 部分：
    /// `{"clix_version":1, "agy":{"keychain_profile":…, "accounts":[{profile,email,observed_at,usage,error,last_success_at,stale,cooldown_until,next_fetch_after}]}}`，
    /// 其中 usage 是 `agy usage --json` 的原样输出。没有额度数据的账号（从未成功查询过）跳过额度，但仍记录其 email 与 profile 映射。
    static func parseClixAgyReport(from data: Data) -> ClixAgyRead? {
        guard let section = Clix.section(.agy, in: data),
              let items = section["accounts"] as? [[String: Any]] else { return nil }
        let keychainProfile = GeminiCache.normalizedProfile(section["keychain_profile"] as? String)
        var read = ClixAgyRead()
        for item in items {
            guard let email = item["email"] as? String, let account = GeminiAccount(email: email) else { continue }
            if let normalized = account.email {
                read.emailByKey[account.key] = normalized
            }
            if let profile = GeminiCache.normalizedProfile(item["profile"] as? String) {
                read.profileByKey[account.key] = profile
                if let keychainProfile, profile == keychainProfile {
                    read.keychainAccount = account
                }
            }
            let throttle = Clix.parseThrottle(from: item)
            if throttle.stale || throttle.cooldownUntil != nil || throttle.lastSuccessAt != nil || throttle.nextFetchAfter != nil {
                read.throttleByKey[account.key] = throttle
            }
            guard let usage = item["usage"] as? [String: Any],
                  let observedAt = throttle.lastSuccessAt ?? Clix.parseISODate(item["observed_at"]) else { continue }
            let buckets = parseCLIQuotaBuckets(from: usage)
            guard !buckets.isEmpty else { continue }
            read.accounts.append(GeminiLimits(plan: nil, buckets: buckets, observedAt: observedAt, account: account))
        }
        return read
    }

    /// 装了 clix 且有 agy 档案时，通过它一次拿到所有账号的额度；没装则返回 nil，走原有逻辑。
    private static func fetchClixAgyQuota(force: Bool) async -> ClixAgyRead? {
        guard Clix.executable() != nil else { return nil }
        if !force, let recent = lock.withLock({
            Date().timeIntervalSince(lastClixAgyFetchAt) < minCLIFetchInterval ? lastClixAgyRead : nil
        }) {
            return recent
        }
        lock.withLock { lastClixAgyFetchAt = Date() }
        guard let data = await Clix.usage(.agy, force: force, timeout: 75),
              let read = parseClixAgyReport(from: data),
              !read.accounts.isEmpty || read.keychainAccount != nil || !read.emailByKey.isEmpty || !read.profileByKey.isEmpty else {
            lock.withLock { lastClixAgyRead = nil }
            return nil
        }
        lock.withLock { lastClixAgyRead = read }
        return read
    }

    /// 返回内存中最近一次拉取的 Gemini 额度（首次启动尚未拉取时回退磁盘缓存），不发起 RPC 或子进程。
    static func cachedQuota() -> GeminiQuotaRead {
        lock.withLock {
            if let lastRead { return lastRead }
            let bundle = GeminiCache.loadBundle()
            return GeminiQuotaRead(accounts: bundle.accounts,
                                   cliLimits: bundle.cliLimits,
                                   profileByKey: bundle.profileByKey,
                                   emailByKey: bundle.emailByKey)
        }
    }

    /// 向本地 language_server 查询配额快照和套餐信息；桌面端未运行、或 agy CLI 登录了不同账号时也同步查询 `agy usage --json`。
    static func fetchQuota(force: Bool = false,
                           latestIDEActivity: Date? = nil,
                           latestCLIActivity: Date? = nil) async -> GeminiQuotaRead {
        let cliLogAuth = latestCLILogAuth()
        if !force {
            let cliLogSwitched = lock.withLock {
                cliLogAuth?.account != nil && cliLogAuth?.account != lastObservedCLILogAccount
            }
            if !cliLogSwitched, let recent = lock.withLock({
                Date().timeIntervalSince(lastFetchAt) < minFetchInterval ? lastRead : nil
            }) {
                return recent
            }
        }
        let startedAt = Date()
        lock.withLock {
            if let acc = cliLogAuth?.account {
                lastObservedCLILogAccount = acc
            }
        }

        var hubAccount: GeminiAccount? = nil
        var hubBuckets: [GeminiLimits.Bucket] = []
        var hubPlan: String? = nil
        var hubObservedAt: Date? = nil
        if let hub = activeHub() {
            // 避免在账号切换期间把旧登录的额度归到新账号。
            let before = GeminiAccount(userStatus: await callRPC(hub: hub, method: "GetUserStatus"))
            async let quotaRoot = callRPC(hub: hub, method: "RetrieveUserQuotaSummary")
            async let tierRoot = callRPC(hub: hub, method: "GetLoadCodeAssist")
            let (quota, tier) = await (quotaRoot, tierRoot)
            let after = GeminiAccount(userStatus: await callRPC(hub: hub, method: "GetUserStatus"))
            if before == after {
                let buckets = quota.map(parseQuotaBuckets) ?? []
                if !buckets.isEmpty {
                    hubAccount = after
                    hubBuckets = buckets
                    hubPlan = tier.flatMap(GeminiLimits.parsePlan)
                    hubObservedAt = Date()
                }
            }
        }

        // agy CLI 不写 daemon/hub_*.json：
        // 1. 桌面端关闭或 hub 不可用时走 `agy usage --json`；
        // 2. 桌面端正在运行但 agy CLI 登录了另一个 Google 账号时，也查询 `agy usage --json`（60 秒节流，手动刷新或切号立即可查）。
        let runningCLI = runningCLIAccounts()

        // 3. 装了 clix 时由它汇总所有 agy 档案；钥匙串里的账号也已被它覆盖时不再单独跑 `agy usage`。
        let clixAgy = await fetchClixAgyQuota(force: force)

        let hasHub = !hubBuckets.isEmpty
        let cliKnownDiffFromHub = hasHub && cliLogAuth?.account != nil && cliLogAuth?.account != hubAccount
        let cliNeedsProbeWithoutLog = hasHub && cliLogAuth == nil && latestCLIActivity != nil
        let wantsCLI = (!hasHub || cliKnownDiffFromHub || cliNeedsProbeWithoutLog) && clixAgy?.keychainAccount == nil

        var cliBuckets: [GeminiLimits.Bucket] = []
        var cliAccount: GeminiAccount? = nil
        var cliObservedAt: Date? = nil
        var didQueryCLI = false
        if wantsCLI {
            let shouldQueryCLI = force || lock.withLock {
                let switched = cliLogAuth?.account != nil && cliLogAuth?.account != lastCLIAccount
                if switched { return true }
                if Date().timeIntervalSince(lastCLIFetchAt) >= minCLIFetchInterval { return true }
                return !hasHub && lastRead?.cliLimits == nil && lastCLIAccount == nil
            }
            if shouldQueryCLI {
                didQueryCLI = true
                lock.withLock { lastCLIFetchAt = Date() }
                let fetched = await fetchCLIQuota()
                if !fetched.buckets.isEmpty {
                    cliBuckets = fetched.buckets
                    cliAccount = fetched.account
                    cliObservedAt = Date()
                }
            }
        }

        return finishRead(
            startedAt: startedAt,
            hubAccount: hubAccount,
            hubBuckets: hubBuckets,
            hubPlan: hubPlan,
            hubObservedAt: hubObservedAt,
            cliAccount: cliAccount,
            cliBuckets: cliBuckets,
            cliObservedAt: cliObservedAt,
            didQueryCLI: didQueryCLI,
            cliLogAuth: cliLogAuth,
            wantsCLI: wantsCLI,
            clixAgy: clixAgy,
            runningCLI: runningCLI,
            latestIDEActivity: latestIDEActivity,
            latestCLIActivity: latestCLIActivity
        )
    }

    /// 用已知的 desk-cli/clix 邮箱映射与本机服务账号补全 accounts 中缺失或未规范化的邮箱（优先 desk-cli/clix）。
    static func enrichAccountEmails(
        _ accounts: [GeminiLimits],
        clixEmailByKey: [String: String],
        localAccounts: [GeminiAccount]
    ) -> (accounts: [GeminiLimits], changed: Bool) {
        var knownByKey: [String: String] = [:]
        // 低优先级：Gemini 本机服务（hub / CLI 日志）
        for acc in localAccounts {
            if let email = GeminiCache.normalizedEmail(acc.email) {
                knownByKey[acc.key] = email
            }
        }
        // 高优先级：desk-cli / clix 的 agy 数据
        for (key, email) in clixEmailByKey {
            if let normalized = GeminiCache.normalizedEmail(email) {
                knownByKey[key] = normalized
            }
        }
        var updated = accounts
        var changed = false
        for i in updated.indices {
            guard let acc = updated[i].account else { continue }
            let resolved = knownByKey[acc.key] ?? GeminiCache.normalizedEmail(acc.email)
            if resolved != acc.email {
                updated[i].account = GeminiAccount(key: acc.key, name: acc.name, email: resolved)
                changed = true
            }
        }
        return (updated, changed)
    }

    private static func finishRead(startedAt: Date,
                                   hubAccount: GeminiAccount?,
                                   hubBuckets: [GeminiLimits.Bucket],
                                   hubPlan: String?,
                                   hubObservedAt: Date?,
                                   cliAccount: GeminiAccount?,
                                   cliBuckets: [GeminiLimits.Bucket],
                                   cliObservedAt: Date?,
                                   didQueryCLI: Bool,
                                   cliLogAuth: (account: GeminiAccount, at: Date)?,
                                   wantsCLI: Bool,
                                   clixAgy: ClixAgyRead? = nil,
                                   runningCLI: [GeminiAccount] = [],
                                   latestIDEActivity: Date?,
                                   latestCLIActivity: Date?) -> GeminiQuotaRead {
        lock.withLock {
            if startedAt < lastFetchAt, cliBuckets.isEmpty, clixAgy == nil, let lastRead { return lastRead }
            let diskBundle = lastRead == nil ? GeminiCache.loadBundle() : nil
            var accounts = lastRead?.accounts ?? diskBundle?.accounts ?? []
            var cliLimits = lastRead?.cliLimits ?? diskBundle?.cliLimits
            let previousProfiles = lastRead?.profileByKey ?? diskBundle?.profileByKey ?? [:]
            let previousEmails = lastRead?.emailByKey ?? diskBundle?.emailByKey ?? [:]
            var dirty = false

            var clixAgyLiveKeys: Set<String> = []
            for limits in clixAgy?.accounts ?? [] {
                guard let key = limits.account?.key else { continue }
                let previousPlan = accounts.first { $0.account?.key == key }?.plan
                let withPlan = GeminiLimits(plan: limits.plan ?? previousPlan, buckets: limits.buckets,
                                            observedAt: limits.observedAt, account: limits.account)
                let merged = GeminiCache.replacing(withPlan, in: accounts)
                if merged.map(\.observedAt) != accounts.map(\.observedAt)
                    || merged.count != accounts.count
                    || merged.map({ $0.account?.email }) != accounts.map({ $0.account?.email }) {
                    dirty = true
                }
                accounts = merged
                if Date().timeIntervalSince(limits.observedAt) < clixAgyLiveWindow { clixAgyLiveKeys.insert(key) }
            }

            if !hubBuckets.isEmpty {
                if let hubAccount, let prev = lastHubAccount, prev != hubAccount {
                    hubAccountChangedAt = hubObservedAt ?? Date()
                }
                if let hubAccount {
                    lastHubAccount = hubAccount
                }
                let previousPlan = accounts.first { $0.account?.key == hubAccount?.key }?.plan
                let limits = GeminiLimits(plan: hubPlan ?? previousPlan, buckets: hubBuckets,
                                          observedAt: hubObservedAt ?? Date(), account: hubAccount)
                accounts = GeminiCache.replacing(limits, in: accounts)
                dirty = true
            }

            if !cliBuckets.isEmpty {
                if let cliAccount {
                    lastCLIAccount = cliAccount
                    let previousPlan = accounts.first { $0.account?.key == cliAccount.key }?.plan
                    let limits = GeminiLimits(plan: previousPlan, buckets: cliBuckets,
                                              observedAt: cliObservedAt ?? Date(), account: cliAccount)
                    accounts = GeminiCache.replacing(limits, in: accounts)
                    cliLimits = nil
                    dirty = true
                } else {
                    lastCLIAccount = nil
                    let fallbackPlan = accounts.first?.plan ?? cliLimits?.plan
                    cliLimits = GeminiLimits(plan: fallbackPlan, buckets: cliBuckets,
                                             observedAt: cliObservedAt ?? Date(), account: nil)
                    dirty = true
                }
            } else if didQueryCLI {
                lastCLIAccount = nil
            } else if !wantsCLI, let hubAccount, cliLogAuth?.account == hubAccount {
                lastCLIAccount = hubAccount
            }

            let effectiveCLIAccount: GeminiAccount?
            if let cliAccount {
                effectiveCLIAccount = cliAccount
            } else if let keychainAccount = clixAgy?.keychainAccount,
                      accounts.contains(where: { $0.account?.key == keychainAccount.key }) {
                // 直接运行 agy 时使用的账号（钥匙串当前账号）
                effectiveCLIAccount = keychainAccount
            } else if wantsCLI, let cachedCLI = lastCLIAccount,
                      cliLogAuth == nil || cliLogAuth?.account == cachedCLI,
                      accounts.contains(where: { $0.account?.key == cachedCLI.key }) {
                effectiveCLIAccount = cachedCLI
            } else {
                effectiveCLIAccount = nil
            }

            var runningKeys = Set(runningCLI.map(\.key))
            if let key = hubAccount?.key { runningKeys.insert(key) }
            var liveKeys: Set<String> = clixAgyLiveKeys.union(runningKeys)
            if let key = hubAccount?.key { liveKeys.insert(key) }
            if let key = effectiveCLIAccount?.key { liveKeys.insert(key) }

            let effectiveIDEActivity = [latestIDEActivity, hubAccountChangedAt].compactMap { $0 }.max()
            let effectiveCLIActivity = [latestCLIActivity, cliLogAuth?.at].compactMap { $0 }.max()
            let activeKey = resolveActiveKey(hubAccount: hubAccount, cliAccount: effectiveCLIAccount,
                                             ideActivityAt: effectiveIDEActivity, cliActivityAt: effectiveCLIActivity)

            var profileByKey = previousProfiles
            var emailByKey = previousEmails
            var throttleByKey = lastRead?.throttleByKey ?? [:]
            if let clixAgy {
                profileByKey = clixAgy.profileByKey
                emailByKey = clixAgy.emailByKey
                // 本次 clix/desk-cli 返回了最新冷却状态时覆盖旧记录
                throttleByKey = clixAgy.throttleByKey
            }
            if profileByKey != previousProfiles || emailByKey != previousEmails {
                dirty = true
            }

            // 用 desk-cli/clix 优先、本机服务回退补全所有缓存账号的 email（小写）
            let localKnownAccounts = runningCLI + [cliLogAuth?.account, cliAccount, hubAccount].compactMap { $0 }
            let enriched = enrichAccountEmails(accounts, clixEmailByKey: emailByKey, localAccounts: localKnownAccounts)
            if enriched.changed {
                accounts = enriched.accounts
                dirty = true
            }

            if dirty {
                GeminiCache.save(accounts, cliLimits: cliLimits,
                                 profileByKey: profileByKey, emailByKey: emailByKey)
            }
            let read = GeminiQuotaRead(accounts: accounts, activeKey: activeKey,
                                       liveKeys: liveKeys, runningKeys: runningKeys, cliLimits: cliLimits,
                                       profileByKey: profileByKey, emailByKey: emailByKey, throttleByKey: throttleByKey)
            lastRead = read
            lastFetchAt = max(lastFetchAt, startedAt)
            return read
        }
    }
}

// MARK: - 日志与会话扫描

struct GeminiFile {
    var id = ""
    var isCLI = false
    var cwd: String?
    var start: Date?
    var lastActivityAt: Date?
    var model: String?
    var firstPrompt: String?
    var messages: [MessageUsage] = []
    var activity: LiveActivity?
}

enum GeminiLogs {
    /// Antigravity IDE 写入 ~/.gemini/antigravity，Antigravity CLI（agy）写入 ~/.gemini/antigravity-cli。
    static let appDataDirNames = ["antigravity", "antigravity-cli"]

    static var home: URL {
        if let h = ProcessInfo.processInfo.environment["GEMINI_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")
    }

    static var brainDir: URL { home.appendingPathComponent("antigravity/brain") }
    static var dbPath: URL { home.appendingPathComponent("antigravity/conversation_summaries.db") }

    static func brainDirs(in home: URL = Self.home) -> [(url: URL, isCLI: Bool)] {
        appDataDirNames.map { name in
            (home.appendingPathComponent("\(name)/brain"), name == "antigravity-cli")
        }
    }

    static func dbPaths(in home: URL = Self.home) -> [URL] {
        appDataDirNames.map { home.appendingPathComponent("\($0)/conversation_summaries.db") }
    }

    static var watchedPaths: [URL] {
        var paths: [URL] = []
        for name in appDataDirNames {
            let base = home.appendingPathComponent(name)
            paths.append(base.appendingPathComponent("brain"))
            paths.append(base.appendingPathComponent("conversation_summaries.db"))
            paths.append(base.appendingPathComponent("conversation_summaries.db-wal"))
            paths.append(base.appendingPathComponent("daemon"))
            if name == "antigravity-cli" {
                paths.append(base.appendingPathComponent("log"))
            }
        }
        return paths
    }

    /// 读取所有 Antigravity（IDE + CLI）的 conversation_summaries.db 获取会话标题和工作区路径
    static func conversationMetas(in home: URL = Self.home) -> [String: (title: String, project: String, cwd: String?)] {
        var out: [String: (title: String, project: String, cwd: String?)] = [:]
        for path in dbPaths(in: home) {
            let entries = readConversationMetas(from: path)
            for (cid, entry) in entries {
                if let existing = out[cid] {
                    let title = !entry.title.isEmpty ? entry.title : existing.title
                    let cwd = entry.cwd ?? existing.cwd
                    let project = entry.cwd != nil ? entry.project : existing.project
                    out[cid] = (title: title, project: project, cwd: cwd)
                } else {
                    out[cid] = entry
                }
            }
        }
        return out
    }

    private static func readConversationMetas(from dbPath: URL) -> [String: (title: String, project: String, cwd: String?)] {
        guard FileManager.default.fileExists(atPath: dbPath.path) else { return [:] }
        let encodedPath = dbPath.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? dbPath.path
        // 优先用 mode=ro 以读取未 checkpoint 的 WAL 写入；目录只读无法建 -shm 时再回退 immutable=1。
        for uri in ["file:\(encodedPath)?mode=ro", "file:\(encodedPath)?immutable=1"] {
            if let rows = queryConversationMetas(uri: uri) {
                return rows
            }
        }
        return [:]
    }

    private static func queryConversationMetas(uri: String) -> [String: (title: String, project: String, cwd: String?)]? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        var stmt: OpaquePointer?
        let sql = "SELECT conversation_id, title, workspace_uris FROM conversation_summaries"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        var out: [String: (title: String, project: String, cwd: String?)] = [:]
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cIdText = sqlite3_column_text(stmt, 0) else { continue }
            let cid = String(cString: cIdText)
            let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            var project = "Antigravity"
            var cwd: String?

            if let wsText = sqlite3_column_text(stmt, 2) {
                let wsRaw = String(cString: wsText)
                if let data = wsRaw.data(using: .utf8),
                   let uris = try? JSONSerialization.jsonObject(with: data) as? [String],
                   let first = uris.first {
                    let cleaned = first.hasPrefix("file://") ? String(first.dropFirst(7)) : first
                    let path = cleaned.removingPercentEncoding ?? cleaned
                    cwd = path
                    if path == home {
                        project = "~"
                    } else if !path.isEmpty {
                        project = (path as NSString).lastPathComponent
                    }
                }
            }
            out[cid] = (title: title, project: project, cwd: cwd)
        }
        return out
    }

    /// 查找在 cutoff 之后修改过的 transcript.jsonl（合并 IDE 与 CLI 目录，按会话 ID 去重取最新）
    static func files(modifiedAfter cutoff: Date, in home: URL = Self.home)
        -> [(url: URL, mtime: Date, size: Int, id: String, isCLI: Bool)] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]

        var byId: [String: (url: URL, mtime: Date, size: Int, id: String, isCLI: Bool)] = [:]
        for (dirRoot, isCLI) in brainDirs(in: home) {
            guard let convDirs = try? fm.contentsOfDirectory(at: dirRoot, includingPropertiesForKeys: keys) else { continue }
            for dir in convDirs {
                let logFile = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                guard let v = try? logFile.resourceValues(forKeys: Set(keys)),
                      let m = v.contentModificationDate, m >= cutoff else { continue }
                let id = dir.lastPathComponent
                let candidate = (url: logFile, mtime: m, size: v.fileSize ?? 0, id: id, isCLI: isCLI)
                if let existing = byId[id], existing.mtime >= m { continue }
                byId[id] = candidate
            }
        }
        return Array(byId.values)
    }

    /// 从 Antigravity 的 `<USER_REQUEST>...</USER_REQUEST>` 包装中提取真实用户输入，用作无标题时的回退标题。
    static func extractUserPrompt(_ raw: String) -> String {
        let openTag = "<USER_REQUEST>"
        let closeTag = "</USER_REQUEST>"
        if let openRange = raw.range(of: openTag) {
            let afterOpen = raw[openRange.upperBound...]
            let body = afterOpen.range(of: closeTag).map { afterOpen[..<$0.lowerBound] } ?? afterOpen
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func needle(_ s: String) -> [UInt8] { Array(s.utf8) }
    private static let nPlanner = needle(#""type":"PLANNER_RESPONSE""#)
    private static let nUserInput = needle(#""type":"USER_INPUT""#)
    private static let nGeneric = needle(#""type":"GENERIC""#)
    private static let nCreatedAt = needle(#""created_at":""#)

    private static func quickCreatedAt(_ p: UnsafeRawPointer, _ len: Int) -> Date? {
        guard let hit = nCreatedAt.withUnsafeBytes({ n in memmem(p, len, n.baseAddress, n.count) }) else { return nil }
        let start = UnsafeRawPointer(hit) + nCreatedAt.count
        let remain = len - (start - p)
        guard remain > 0 else { return nil }
        var n = 0
        while n < min(remain, 40), start.load(fromByteOffset: n, as: UInt8.self) != 0x22 { n += 1 }
        guard let str = String(bytes: UnsafeRawBufferPointer(start: start, count: n), encoding: .utf8) else { return nil }
        return SessionScanner.isoFrac.date(from: str) ?? SessionScanner.isoPlain.date(from: str)
    }

    /// 解析单个 transcript.jsonl 文件。
    /// transcript.jsonl 中 PLANNER_RESPONSE 的 created_at 为模型开始生成的时间；
    /// 当它触发工具调用（tool_calls）时，模型会按顺序流式输出每个工具调用并依次生成对应的 GENERIC 步骤，
    /// 因而本轮生成的结束时间取同批最后一条 GENERIC（最多匹配 tool_calls 数量）的 created_at；
    /// 若中途未出现任何 GENERIC 就跳到下一步骤，再回退用该步骤的 created_at 结算。
    static func parse(url: URL, id: String, isCLI: Bool = false) -> GeminiFile {
        var f = GeminiFile(id: id, isCLI: isCLI)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return f }

        // 上一条等待结算完成时间的 PLANNER_RESPONSE（下标, 开始时间, 预期工具数, 已见 GENERIC 数, 最晚 GENERIC 时间）
        var pendingPlanner: (index: Int, start: Date, expectedTools: Int, seenGenerics: Int, lastEnd: Date?)?
        var activity = LiveActivity(id: url.path, source: .gemini)

        func contains(_ p: UnsafeRawPointer, _ len: Int, _ n: [UInt8]) -> Bool {
            n.withUnsafeBytes { memmem(p, len, $0.baseAddress, $0.count) != nil }
        }
        func json(_ p: UnsafeRawPointer, _ len: Int) -> [String: Any]? {
            try? JSONSerialization.jsonObject(with: Data(bytes: p, count: len)) as? [String: Any]
        }

        func handle(_ p: UnsafeRawPointer, _ len: Int) {
            if contains(p, len, nPlanner) {
                guard let d = json(p, len),
                      let ts = SessionScanner.date(d["created_at"]) else { return }
                // 若上条是带工具调用的 PLANNER_RESPONSE 且尚未见到任何 GENERIC，用下一轮开始时间兜底结算
                if let prev = pendingPlanner, prev.expectedTools > 0, prev.seenGenerics == 0 {
                    if let dur = SessionScanner.sane(ts.timeIntervalSince(prev.start)) {
                        f.messages[prev.index].ts = ts
                        f.messages[prev.index].duration = dur
                    }
                }
                pendingPlanner = nil
                if f.start == nil { f.start = ts }
                f.lastActivityAt = ts
                let model = d["model"] as? String ?? f.model ?? "gemini"
                f.model = model
                activity.model = model
                let toolCount = (d["tool_calls"] as? [Any])?.count ?? 0
                activity.update(toolCount > 0 ? .tools : .idle, at: ts)
                func int(_ k: String) -> Int { (d[k] as? NSNumber)?.intValue ?? 0 }
                let input = int("input_tokens")
                let output = int("output_tokens")
                let cacheRead = int("cache_read_tokens")
                if input + output > 0 {
                    let tokens = TokenCount(input: input, output: output, cacheRead: cacheRead, cacheWrite: 0)
                    let idx = f.messages.count
                    f.messages.append(MessageUsage(ts: ts, model: model, tokens: tokens, source: .gemini, duration: nil))
                    if toolCount > 0 {
                        pendingPlanner = (idx, ts, toolCount, 0, nil)
                    }
                }
            } else if contains(p, len, nUserInput) {
                // 用户输入前的等待包含人工阅读时间，不计入上一条回复的生成耗时
                pendingPlanner = nil
                if let ts = quickCreatedAt(p, len) {
                    if f.start == nil { f.start = ts }
                    f.lastActivityAt = ts
                    activity.update(.generating, at: ts)
                }
                if f.firstPrompt == nil, let d = json(p, len), let msg = d["content"] as? String, !msg.isEmpty {
                    let cleaned = extractUserPrompt(msg)
                    if !cleaned.isEmpty { f.firstPrompt = cleaned }
                }
            } else {
                // GENERIC（工具执行）按流式生成顺序依次落盘：用同轮最后一条 GENERIC（最多匹配 expectedTools）的 created_at 结算耗时；
                // ERROR_MESSAGE / SYSTEM_MESSAGE 等仅在尚未收到任何 GENERIC 时作为兜底，避免后台任务完成通知等后续事件拉长耗时。
                if let ts = quickCreatedAt(p, len) {
                    f.lastActivityAt = ts
                    if contains(p, len, nGeneric) {
                        if var prev = pendingPlanner, prev.expectedTools > 0 {
                            prev.seenGenerics += 1
                            let end = prev.lastEnd.map { max($0, ts) } ?? ts
                            prev.lastEnd = end
                            if let dur = SessionScanner.sane(end.timeIntervalSince(prev.start)) {
                                f.messages[prev.index].ts = end
                                f.messages[prev.index].duration = dur
                            } else {
                                f.messages[prev.index].ts = prev.start
                                f.messages[prev.index].duration = nil
                            }
                            pendingPlanner = prev.seenGenerics < prev.expectedTools ? prev : nil
                        }
                        activity.update(.generating, at: ts)
                    } else if let prev = pendingPlanner, prev.expectedTools > 0, prev.seenGenerics == 0 {
                        if let dur = SessionScanner.sane(ts.timeIntervalSince(prev.start)) {
                            f.messages[prev.index].ts = ts
                            f.messages[prev.index].duration = dur
                        }
                        pendingPlanner = nil
                    }
                }
            }
        }

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let n = raw.count
            var off = 0
            while off < n {
                let p = base + off
                let rem = n - off
                let len: Int
                if let nl = memchr(p, 0x0A, rem) { len = UnsafeRawPointer(nl) - p } else { len = rem }
                if len > 0 { handle(p, len) }
                off += len + 1
            }
        }
        f.activity = activity
        return f
    }

    static func build(_ files: [GeminiFile], metas: [String: (title: String, project: String, cwd: String?)], cutoff: Date, limits: GeminiLimits?)
        -> (sessions: [SessionSummary], messages: [MessageUsage], limits: GeminiLimits?) {
        var sessions: [SessionSummary] = []
        var messages: [MessageUsage] = []

        for f in files {
            let msgs = f.messages.filter { $0.ts >= cutoff }
            // CLI 刚发出请求、失败或响应尚未包含 token 时，也要保留可见的会话。
            guard let start = f.start ?? msgs.first?.ts,
                  let end = f.lastActivityAt ?? msgs.last?.ts, end >= cutoff else { continue }
            let meta = metas[f.id]
            let project = meta?.project ?? (f.isCLI ? "Antigravity CLI" : "Antigravity")
            var tokens = TokenCount()
            var byModel: [String: Int] = [:]
            for m in msgs {
                tokens += m.tokens
                byModel[m.model, default: 0] += m.tokens.output + m.tokens.input
            }
            messages.append(contentsOf: msgs.map { var m = $0; m.project = project; m.sessionId = "gemini-" + f.id; return m })

            var title = (meta?.title.isEmpty == false ? meta?.title : nil) ?? f.firstPrompt ?? L("（无标题）", "(untitled)", ja: "（無題）", ko: "(제목 없음)")
            title = title.replacingOccurrences(of: "\n", with: " ")
            if title.count > 60 { title = String(title.prefix(60)) + "…" }

            let mainModel = byModel.max { $0.value < $1.value }?.key ?? f.model ?? "gemini"
            sessions.append(SessionSummary(
                id: "gemini-" + f.id,
                project: project,
                cwd: meta?.cwd ?? f.cwd,
                title: title,
                start: start,
                end: end,
                tokens: tokens,
                subagentTokens: 0,
                requests: msgs.count,
                mainModel: mainModel,
                source: .gemini,
                isAntigravityCLI: f.isCLI
            ))
        }
        return (sessions, messages, limits)
    }
}
