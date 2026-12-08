import Darwin
import Foundation

enum Agyx {
    static let version = "0.1.0"

    static let help = """
    agyx \(version) — 让多个 Google 账号同时使用 agy（Antigravity CLI）

    用法：
      agyx agy [--profile=名字] [agy 参数...]   启动 agy；带 --profile 时先切到该账号
      agyx run 名字 [agy 参数...]               同 agyx agy --profile=名字
      agyx save 名字 [--force]                  把钥匙串里当前登录的账号保存为"名字"
      agyx list                                 列出已保存的账号
      agyx rm 名字                              删除一个已保存的账号
      agyx usage [--json] [--refresh] [--max-age 秒]
                                                汇总所有账号的额度（默认缓存 90 秒）
      agyx proxy [set 地址 | off | default]     查看或设置 agy 使用的代理（默认 \(AgyxConfig.defaultProxy)）

    原理：agy 只在启动时读一次钥匙串里的 token，之后在内存里续期。
    agyx 在启动前把目标账号的 token 写进钥匙串，已经打开的窗口不受影响。
    第一次用某个名字时会清空钥匙串让 agy 打开浏览器登录，登录完成后自动保存为这个名字。
    """

    static func main(_ args: [String]) -> Int32 {
        var rest = Array(args.dropFirst())
        guard let command = rest.first else {
            print(help)
            return 0
        }
        rest.removeFirst()
        do {
            switch command {
            case "agy": return try launch(parseLaunchArgs(rest))
            case "run":
                guard let name = rest.first else { throw AgyxError("用法：agyx run 名字 [agy 参数...]") }
                var agyArgs = Array(rest.dropFirst())
                if agyArgs.first == "--" { agyArgs.removeFirst() }
                return try launch((name, agyArgs))
            case "save": return try save(rest)
            case "list", "ls": return try list()
            case "rm", "remove": return try remove(rest)
            case "usage": return try usage(rest)
            case "proxy": return try proxy(rest)
            case "_watch-save": return watchSave(rest)
            case "help", "-h", "--help": print(help); return 0
            case "version", "--version": print("agyx \(version)"); return 0
            default: throw AgyxError("未知命令：\(command)（agyx help 查看用法）")
            }
        } catch {
            printErr("agyx: \(error)")
            return 1
        }
    }

    static func agyEnvironment() -> [String: String] {
        AgyxConfig.environment(proxy: AgyxConfig.effectiveProxy())
    }

    // MARK: - 启动 agy

    /// 从 agy 参数中取出 --profile=名字 / --profile 名字（只认 `--` 之前的部分）。
    static func parseLaunchArgs(_ args: [String]) throws -> (profile: String?, rest: [String]) {
        var profile: String?
        var rest: [String] = []
        var i = 0
        var passthrough = false
        while i < args.count {
            let arg = args[i]
            if passthrough { rest.append(arg); i += 1; continue }
            if arg == "--" { passthrough = true; rest.append(arg); i += 1; continue }
            if arg.hasPrefix("--profile=") {
                profile = String(arg.dropFirst("--profile=".count))
            } else if arg == "--profile" {
                guard i + 1 < args.count else { throw AgyxError("--profile 后面需要账号名") }
                profile = args[i + 1]
                i += 1
            } else {
                rest.append(arg)
            }
            i += 1
        }
        if let p = profile, p.isEmpty { throw AgyxError("--profile 后面需要账号名") }
        return (profile, rest)
    }

    static func launch(_ parsed: (profile: String?, rest: [String])) throws -> Int32 {
        let agy = try AgyBinary.require()
        let env = agyEnvironment()
        guard let name = parsed.profile else { execAgy(agy, parsed.rest, env: env) }
        guard ProfileStore.isValidName(name) else {
            throw AgyxError("账号名只能用字母、数字、-、_、.，最长 32 个字符：\(name)")
        }
        var store = ProfileStore.load()

        if store.profile(named: name) != nil {
            guard let token = ProfileVault.token(for: name) else {
                throw AgyxError("找不到 \(name) 的 token（钥匙串条目 agyx/\(name) 不存在），请登录后执行 agyx save \(name)")
            }
            try KeychainLock.withLock {
                ProfileVault.syncBack(store: &store)
                // syncBack 可能刚更新了这个账号的副本，重新读取
                let latest = ProfileVault.token(for: name) ?? token
                try Keychain.writeAgyToken(latest.raw)
                KeychainLock.setLease(KeychainLock.launchLease)
            }
            execAgy(agy, parsed.rest, env: env)
        }

        // 新账号：清空钥匙串让 agy 走浏览器登录，后台等待登录完成后保存
        let launchedAt = Date()
        try KeychainLock.withLock {
            if let current = Keychain.currentAgyToken() {
                if store.profile(fingerprint: current.fingerprint) == nil {
                    // 当前登录还没保存过：先备份，避免清空后丢失
                    printErr("agyx: 钥匙串里当前的登录还没保存，先备份…")
                    let probe = UsageCollector.probeCurrent(agy: agy, env: env)
                    if let email = probe.email, store.profile(email: email) == nil {
                        let backupName = store.suggestedName(for: email)
                        try ProfileVault.save(name: backupName, token: current, email: email, store: &store)
                        printErr("agyx: 已把 \(email) 保存为 \(backupName)")
                    } else if probe.email == nil {
                        let backupName = store.suggestedName(for: nil)
                        try ProfileVault.save(name: backupName, token: current, email: nil, store: &store)
                        printErr("agyx: 无法识别邮箱，已保存为 \(backupName)")
                    }
                } else {
                    ProfileVault.syncBack(current: current, store: &store)
                }
            }
            Keychain.deleteAgyToken()
            KeychainLock.setLease(KeychainLock.launchLease)
        }
        spawnWatcher(name: name, launchedAt: launchedAt)
        printErr("agyx: \(name) 是新账号，请在浏览器里登录对应的 Google 账号；登录完成后会自动保存为 \(name)。")
        printErr("agyx: 如果没有自动保存，退出前可在另一个终端执行 agyx save \(name)")
        execAgy(agy, parsed.rest, env: env)
    }

    static func execAgy(_ path: String, _ args: [String], env: [String: String]) -> Never {
        let argv: [UnsafeMutablePointer<CChar>?] = (["agy"] + args).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        execve(path, argv, envp)
        printErr("agyx: 无法启动 \(path)：\(String(cString: strerror(errno)))")
        exit(127)
    }

    // MARK: - 后台等待新账号登录并保存

    static func spawnWatcher(name: String, launchedAt: Date) {
        guard let selfPath = Bundle.main.executablePath else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: selfPath)
        proc.arguments = ["_watch-save", name, String(launchedAt.timeIntervalSince1970)]
        proc.environment = ProcessInfo.processInfo.environment
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }

    static func watchLog(_ message: String) {
        let line = "\(UsageReport.iso.string(from: Date())) \(message)\n"
        if let handle = try? FileHandle(forWritingTo: Paths.watchLog) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: Paths.watchLog)
        }
    }

    /// agy 启动后在日志里写下浏览器登录成功的邮箱；只看本次启动之后创建的日志。
    static func interactiveLoginEmail(since launchedAt: Date) -> String? {
        let keys: Set<URLResourceKey> = [.creationDateKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: Paths.agyLogDir,
                                                                       includingPropertiesForKeys: Array(keys)) else { return nil }
        for file in files where file.lastPathComponent.hasPrefix("cli-") && file.pathExtension == "log" {
            guard let values = try? file.resourceValues(forKeys: keys),
                  let created = values.creationDate, created >= launchedAt.addingTimeInterval(-2),
                  let text = try? String(contentsOf: file, encoding: .utf8),
                  let email = AgyLog.interactiveLoginEmail(in: text) else { continue }
            return email
        }
        return nil
    }

    static func watchSave(_ args: [String]) -> Int32 {
        // 脱离终端的进程组：用户在 agy 里按 Ctrl-C 不会连带结束它
        setsid()
        signal(SIGHUP, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        guard args.count >= 2, let ts = Double(args[1]) else { return 2 }
        let name = args[0]
        let launchedAt = Date(timeIntervalSince1970: ts)
        let deadline = launchedAt.addingTimeInterval(15 * 60)
        guard let agy = AgyBinary.find() else { watchLog("\(name): 找不到 agy"); return 1 }
        let env = agyEnvironment()
        watchLog("\(name): 等待浏览器登录")

        while Date() < deadline {
            sleep(2)
            var store = ProfileStore.load()
            if store.profile(named: name) != nil { watchLog("\(name): 已存在，结束"); return 0 }
            guard let current = Keychain.currentAgyToken(),
                  store.profile(fingerprint: current.fingerprint) == nil else { continue }
            let loginEmail = interactiveLoginEmail(since: launchedAt)
            // 新 token 出现：在锁内确认它属于哪个邮箱，避免误存其他窗口续期写回的 token
            let saved: Bool = (try? KeychainLock.withLock { () -> Bool in
                guard let token = Keychain.currentAgyToken(), token == current else { return false }
                let probe = UsageCollector.probeCurrent(agy: agy, env: env)
                guard let email = probe.email else { return false }
                if let loginEmail, loginEmail != email { return false }
                if let other = store.profile(email: email) {
                    watchLog("\(name): \(email) 已保存为 \(other.name)，不重复保存")
                    return true
                }
                try ProfileVault.save(name: name, token: token, email: email, store: &store)
                watchLog("\(name): 已保存 \(email)")
                return true
            }) ?? false
            if saved { return 0 }
        }
        watchLog("\(name): 15 分钟内未检测到登录，放弃")
        return 1
    }

    // MARK: - save / list / rm

    static func save(_ args: [String]) throws -> Int32 {
        let force = args.contains("--force")
        guard let name = args.first(where: { !$0.hasPrefix("-") }) else { throw AgyxError("用法：agyx save 名字 [--force]") }
        guard ProfileStore.isValidName(name) else { throw AgyxError("账号名只能用字母、数字、-、_、.，最长 32 个字符") }
        let agy = try AgyBinary.require()
        var store = ProfileStore.load()
        if store.profile(named: name) != nil, !force {
            throw AgyxError("\(name) 已存在，覆盖请加 --force")
        }
        try KeychainLock.withLock {
            guard let token = Keychain.currentAgyToken() else {
                throw AgyxError("钥匙串里没有 agy 的登录信息，请先在 agy 里登录")
            }
            if let other = store.profile(fingerprint: token.fingerprint), other.name != name {
                throw AgyxError("这个登录已经保存为 \(other.name)\(other.email.map { "（\($0)）" } ?? "")")
            }
            printErr("agyx: 正在识别账号邮箱…")
            let probe = UsageCollector.probeCurrent(agy: agy, env: agyEnvironment())
            if let email = probe.email, let other = store.profile(email: email), other.name != name {
                throw AgyxError("\(email) 已经保存为 \(other.name)")
            }
            try ProfileVault.save(name: name, token: token, email: probe.email, store: &store)
            print("已保存 \(name)\(probe.email.map { "（\($0)）" } ?? "（未能识别邮箱）")")
        }
        return 0
    }

    static func list() throws -> Int32 {
        var store = ProfileStore.load()
        let current = Keychain.currentAgyToken()
        ProfileVault.syncBack(current: current, store: &store)
        if store.profiles.isEmpty {
            print("还没有保存任何账号。用 agyx agy --profile=名字 登录并保存第一个账号。")
        } else {
            let f = DateFormatter()
            f.dateFormat = "MM-dd HH:mm"
            let width = max(4, store.profiles.map(\.name.count).max() ?? 4)
            for p in store.profiles {
                let mark = p.fingerprint == current?.fingerprint ? "*" : " "
                let name = p.name.padding(toLength: width, withPad: " ", startingAt: 0)
                let email = (p.email ?? "（邮箱未知）").padding(toLength: 34, withPad: " ", startingAt: 0)
                print("\(mark) \(name)  \(email)  token 更新 \(f.string(from: p.updatedAt))")
            }
        }
        if let current {
            if let p = store.profile(fingerprint: current.fingerprint) {
                print("\n钥匙串当前：\(p.name)（直接运行 agy 时用这个号）")
            } else {
                print("\n钥匙串当前：未保存的登录（可用 agyx save 名字 保存）")
            }
        } else {
            print("\n钥匙串当前：未登录")
        }
        let proxy = AgyxConfig.effectiveProxy()
        print("代理：\(proxy.isEmpty ? "关闭" : proxy)")
        return 0
    }

    static func remove(_ args: [String]) throws -> Int32 {
        guard let name = args.first else { throw AgyxError("用法：agyx rm 名字") }
        var store = ProfileStore.load()
        guard store.profile(named: name) != nil else { throw AgyxError("没有名为 \(name) 的账号") }
        try ProfileVault.remove(name: name, store: &store)
        print("已删除 \(name)（agy 当前的钥匙串登录不受影响）")
        return 0
    }

    // MARK: - usage

    static func usage(_ args: [String]) throws -> Int32 {
        let asJSON = args.contains("--json")
        var maxAge: TimeInterval = 90
        if args.contains("--refresh") { maxAge = 0 }
        if let i = args.firstIndex(of: "--max-age"), i + 1 < args.count, let v = Double(args[i + 1]) { maxAge = v }

        let report: UsageReport = try UsageCollector.withUsageLock {
            var store = ProfileStore.load()
            let cached = UsageReport.loadCache()
            if let cached, Date().timeIntervalSince(cached.generatedAt) < maxAge,
               Set(cached.accounts.map(\.profile)) == Set(store.profiles.map(\.name)) {
                return cached
            }
            guard !store.profiles.isEmpty else {
                return UsageReport(generatedAt: Date(), keychainProfile: nil, accounts: [])
            }
            let agy = try AgyBinary.require()
            var fresh = try UsageCollector.collect(store: &store, agy: agy, env: agyEnvironment())
            fresh.accounts = UsageReport.merge(fresh: fresh.accounts, previous: cached)
            fresh.saveCache()
            return fresh
        }

        if asJSON {
            let data = try JSONSerialization.data(withJSONObject: report.json(), options: [.prettyPrinted, .sortedKeys])
            print(String(decoding: data, as: UTF8.self))
            return 0
        }
        if report.accounts.isEmpty {
            print("还没有保存任何账号。")
            return 0
        }
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        for a in report.accounts {
            let mark = a.profile == report.keychainProfile ? "*" : " "
            let when = a.observedAt.map { "（\(f.string(from: $0)) 更新）" } ?? ""
            print("\(mark) \(a.profile)  \(a.email ?? "")  \(when)")
            if let response = a.usage?["response"] as? String {
                for line in response.split(separator: "\n") {
                    let cols = line.split(separator: "\t").map(String.init)
                    guard cols.count >= 3 else { continue }
                    let reset = cols.count >= 4 && !cols[3].hasPrefix("1970") ? "  重置 \(cols[3])" : ""
                    print("    \(cols[0]) · \(cols[1])：\(cols[2])\(reset)")
                }
            }
            if let error = a.error { print("    ⚠︎ \(error)") }
        }
        return 0
    }

    // MARK: - proxy

    static func proxy(_ args: [String]) throws -> Int32 {
        var config = AgyxConfig.load()
        switch args.first {
        case nil:
            let effective = AgyxConfig.effectiveProxy(config: config)
            print("代理：\(effective.isEmpty ? "关闭" : effective)")
            if ProcessInfo.processInfo.environment["AGYX_PROXY"] != nil { print("（来自环境变量 AGYX_PROXY）") }
        case "set":
            guard args.count >= 2, AgyxConfig.isValidProxy(args[1]) else {
                throw AgyxError("用法：agyx proxy set http://主机:端口（支持 http/https/socks5）")
            }
            config.proxy = args[1]
            try config.save()
            print("代理已设为 \(args[1])")
        case "off":
            config.proxy = ""
            try config.save()
            print("代理已关闭（agy 将使用继承的环境变量）")
        case "default":
            config.proxy = AgyxConfig.defaultProxy
            try config.save()
            print("代理已恢复默认 \(AgyxConfig.defaultProxy)")
        default:
            throw AgyxError("用法：agyx proxy [set 地址 | off | default]")
        }
        return 0
    }
}
