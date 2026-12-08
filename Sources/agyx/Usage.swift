import Foundation

// 汇总多个账号的额度：在钥匙串锁内依次把每个账号的 token 写进 agy 的钥匙串条目，
// 启动 `agy --log-file <临时> usage --json`，等它认证完成（日志出现 applyAuthResult）再换下一个账号。
// 各个 agy 进程并行完成网络请求，钥匙串只被占用几秒，最后恢复原值。

final class RunningUsage {
    let profile: Profile?
    let logURL: URL
    private let proc = Process()
    private let outPipe = Pipe()
    private var output = Data()
    private let readGroup = DispatchGroup()
    private let exited = DispatchSemaphore(value: 0)
    private(set) var launchError: String?

    init(agy: String, env: [String: String], profile: Profile?) {
        self.profile = profile
        logURL = FileManager.default.temporaryDirectory.appendingPathComponent("agyx-usage-\(UUID().uuidString).log")
        proc.executableURL = URL(fileURLWithPath: agy)
        proc.arguments = ["--log-file", logURL.path, "usage", "--json"]
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        proc.terminationHandler = { [exited] _ in exited.signal() }
        do {
            try proc.run()
            readGroup.enter()
            DispatchQueue.global().async { [self] in
                output = outPipe.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }
        } catch {
            launchError = "启动 agy 失败：\(error)"
            exited.signal()
        }
    }

    private var logText: String { (try? String(contentsOf: logURL, encoding: .utf8)) ?? "" }

    /// 等到 agy 已用钥匙串里的 token 完成认证（或进程已退出），之后才能改写钥匙串。
    func waitForAuth(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if launchError != nil || !proc.isRunning { return }
            if logText.contains("applyAuthResult:") { return }
            usleep(100_000)
        }
    }

    func finish(timeout: TimeInterval) -> UsageResult {
        defer { try? FileManager.default.removeItem(at: logURL) }
        if let launchError { return UsageResult(email: nil, usage: nil, error: launchError) }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            _ = exited.wait(timeout: .now() + 1)
            return UsageResult(email: AgyLog.authenticatedEmail(in: logText), usage: nil, error: "agy usage 超时")
        }
        _ = readGroup.wait(timeout: .now() + 2)
        let email = AgyLog.authenticatedEmail(in: logText)
        let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any]
        guard proc.terminationStatus == 0, let object else {
            let text = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return UsageResult(email: email, usage: nil,
                               error: text.isEmpty ? "agy usage 退出码 \(proc.terminationStatus)" : String(text.prefix(300)))
        }
        return UsageResult(email: email, usage: object, error: nil)
    }
}

struct UsageResult {
    var email: String?
    var usage: [String: Any]?
    var error: String?
}

struct AccountUsage {
    var profile: String
    var email: String?
    var observedAt: Date?
    var usage: [String: Any]?
    var error: String?

    func json() -> [String: Any] {
        [
            "profile": profile,
            "email": email as Any? ?? NSNull(),
            "observed_at": observedAt.map(UsageReport.iso.string(from:)) as Any? ?? NSNull(),
            "usage": usage as Any? ?? NSNull(),
            "error": error as Any? ?? NSNull()
        ]
    }

    init(profile: String, email: String?, observedAt: Date?, usage: [String: Any]?, error: String?) {
        self.profile = profile
        self.email = email
        self.observedAt = observedAt
        self.usage = usage
        self.error = error
    }

    init?(json: [String: Any]) {
        guard let profile = json["profile"] as? String else { return nil }
        self.init(profile: profile,
                  email: json["email"] as? String,
                  observedAt: (json["observed_at"] as? String).flatMap(UsageReport.iso.date(from:)),
                  usage: json["usage"] as? [String: Any],
                  error: json["error"] as? String)
    }
}

struct UsageReport {
    static let version = 1
    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    var generatedAt: Date
    var keychainProfile: String?
    var accounts: [AccountUsage]

    func json() -> [String: Any] {
        [
            "agyx_version": UsageReport.version,
            "generated_at": UsageReport.iso.string(from: generatedAt),
            "keychain_profile": keychainProfile as Any? ?? NSNull(),
            "accounts": accounts.map { $0.json() }
        ]
    }

    init(generatedAt: Date, keychainProfile: String?, accounts: [AccountUsage]) {
        self.generatedAt = generatedAt
        self.keychainProfile = keychainProfile
        self.accounts = accounts
    }

    init?(json: [String: Any]) {
        guard let generated = (json["generated_at"] as? String).flatMap(UsageReport.iso.date(from:)),
              let accounts = json["accounts"] as? [[String: Any]] else { return nil }
        self.init(generatedAt: generated, keychainProfile: json["keychain_profile"] as? String,
                  accounts: accounts.compactMap(AccountUsage.init(json:)))
    }

    static func loadCache() -> UsageReport? {
        guard let data = try? Data(contentsOf: Paths.usageCacheFile),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return UsageReport(json: object)
    }

    func saveCache() {
        guard let data = try? JSONSerialization.data(withJSONObject: json(), options: [.sortedKeys]) else { return }
        try? data.write(to: Paths.usageCacheFile, options: .atomic)
    }

    /// 本次失败的账号沿用上次成功的数据（保留旧的 observed_at，并带上本次错误）。
    static func merge(fresh: [AccountUsage], previous: UsageReport?) -> [AccountUsage] {
        fresh.map { item in
            guard item.usage == nil,
                  let old = previous?.accounts.first(where: { $0.profile == item.profile && $0.usage != nil }) else { return item }
            var merged = old
            merged.error = item.error
            if merged.email == nil { merged.email = item.email }
            return merged
        }
    }
}

enum UsageCollector {
    /// 额度汇总专用锁：防止 Quotlet 和终端同时跑两遍。
    static func withUsageLock<T>(_ body: () throws -> T) throws -> T {
        try Paths.ensureConfigDir()
        let fd = open(Paths.configDir.appendingPathComponent("usage.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AgyxError("无法打开 usage 锁文件") }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    static func collect(store: inout ProfileStore, agy: String, env: [String: String]) throws -> UsageReport {
        var runs: [(Profile, RunningUsage?)] = []
        var missing: [AccountUsage] = []
        var keychainProfile: String?

        try KeychainLock.withLock {
            let original = Keychain.read(service: Keychain.agyService, account: Keychain.agyAccount)
            if let token = original.flatMap(AgyToken.init(raw:)) {
                ProfileVault.syncBack(current: token, store: &store)
                keychainProfile = store.profile(fingerprint: token.fingerprint)?.name
            }
            defer {
                if let original { try? Keychain.writeAgyToken(original) } else { Keychain.deleteAgyToken() }
            }
            for profile in store.profiles {
                guard let saved = ProfileVault.token(for: profile.name) else {
                    missing.append(AccountUsage(profile: profile.name, email: profile.email, observedAt: nil,
                                                usage: nil, error: "钥匙串里缺少这个账号的 token，请重新 agyx save"))
                    continue
                }
                do {
                    try Keychain.writeAgyToken(saved.raw)
                } catch {
                    missing.append(AccountUsage(profile: profile.name, email: profile.email, observedAt: nil,
                                                usage: nil, error: "\(error)"))
                    continue
                }
                let run = RunningUsage(agy: agy, env: env, profile: profile)
                run.waitForAuth(timeout: 20)
                // agy 若刚续期并写回钥匙串，同步回保存的副本
                if let current = Keychain.currentAgyToken(), current.fingerprint == profile.fingerprint,
                   current.raw != saved.raw {
                    ProfileVault.syncBack(current: current, store: &store)
                }
                runs.append((profile, run))
            }
        }

        var accounts: [AccountUsage] = []
        for (profile, run) in runs {
            guard let run else { continue }
            let result = run.finish(timeout: 40)
            var item = AccountUsage(profile: profile.name, email: result.email ?? profile.email,
                                    observedAt: result.usage == nil ? nil : Date(),
                                    usage: result.usage, error: result.error)
            if let got = result.email {
                if let expected = profile.email, expected != got {
                    // 期间可能有其他 agy 窗口续期写回钥匙串，读到了别的账号：丢弃本次数据
                    item = AccountUsage(profile: profile.name, email: expected, observedAt: nil, usage: nil,
                                        error: "读到的账号是 \(got)，与档案 \(expected) 不符，已忽略本次结果")
                } else if profile.email == nil, var p = store.profile(named: profile.name) {
                    p.email = got
                    store.upsert(p)
                    try? store.save()
                }
            }
            accounts.append(item)
        }
        accounts += missing
        let order = store.profiles.map(\.name)
        accounts.sort { (order.firstIndex(of: $0.profile) ?? .max) < (order.firstIndex(of: $1.profile) ?? .max) }
        return UsageReport(generatedAt: Date(), keychainProfile: keychainProfile, accounts: accounts)
    }

    /// 只读当前钥匙串里的账号（不改写钥匙串）：用于 save 时识别邮箱。调用方需持有钥匙串锁。
    static func probeCurrent(agy: String, env: [String: String]) -> UsageResult {
        let run = RunningUsage(agy: agy, env: env, profile: nil)
        return run.finish(timeout: 40)
    }
}
