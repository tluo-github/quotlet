import CryptoKit
import Darwin
import Foundation

// agyx 的基础设施：路径、配置、子进程、钥匙串（通过 /usr/bin/security）、文件锁。

struct AgyxError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func printErr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

// MARK: - 路径

enum Paths {
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// agyx 自己的目录：profiles.json、config.json、额度缓存、锁。可用 AGYX_HOME 覆盖（测试用）。
    static var configDir: URL {
        if let dir = ProcessInfo.processInfo.environment["AGYX_HOME"], !dir.isEmpty {
            return URL(fileURLWithPath: dir)
        }
        return home.appendingPathComponent(".config/agyx")
    }

    static var profilesFile: URL { configDir.appendingPathComponent("profiles.json") }
    static var configFile: URL { configDir.appendingPathComponent("config.json") }
    static var usageCacheFile: URL { configDir.appendingPathComponent("usage-cache.json") }
    static var lockFile: URL { configDir.appendingPathComponent("keychain.lock") }
    static var leaseFile: URL { configDir.appendingPathComponent("keychain.lease") }
    static var watchLog: URL { configDir.appendingPathComponent("watch.log") }
    static var agyLogDir: URL { home.appendingPathComponent(".gemini/antigravity-cli/log") }

    static func ensureConfigDir() throws {
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }
}

// MARK: - 配置（代理）

struct AgyxConfig: Codable, Equatable {
    static let defaultProxy = "http://127.0.0.1:7890"

    /// 代理地址；空字符串表示关闭（不改动继承的环境变量）。
    var proxy: String = AgyxConfig.defaultProxy

    static func load() -> AgyxConfig {
        guard let data = try? Data(contentsOf: Paths.configFile),
              let config = try? JSONDecoder().decode(AgyxConfig.self, from: data) else { return AgyxConfig() }
        return config
    }

    func save() throws {
        try Paths.ensureConfigDir()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Paths.configFile, options: .atomic)
    }

    /// 生效的代理：环境变量 AGYX_PROXY 优先（设为空字符串即关闭），否则读配置。
    static func effectiveProxy(env: [String: String] = ProcessInfo.processInfo.environment,
                               config: AgyxConfig = .load()) -> String {
        if let override = env["AGYX_PROXY"] { return override.trimmingCharacters(in: .whitespaces) }
        return config.proxy.trimmingCharacters(in: .whitespaces)
    }

    static func isValidProxy(_ value: String) -> Bool {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              ["http", "https", "socks5", "socks5h"].contains(scheme), url.host != nil else { return false }
        return true
    }

    /// 给 agy 子进程用的环境：按代理设置注入 http(s)/all_proxy，并保证本机地址不走代理。
    static func environment(base: [String: String] = ProcessInfo.processInfo.environment,
                            proxy: String) -> [String: String] {
        var env = base
        guard !proxy.isEmpty else { return env }
        for key in ["http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"] {
            env[key] = proxy
        }
        var noProxy = (env["NO_PROXY"] ?? env["no_proxy"] ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for host in ["localhost", "127.0.0.1", "::1"] where !noProxy.contains(host) { noProxy.append(host) }
        env["NO_PROXY"] = noProxy.joined(separator: ",")
        env["no_proxy"] = env["NO_PROXY"]
        return env
    }
}

// MARK: - 子进程

struct ProcResult {
    var status: Int32
    var stdout: Data
    var stderr: Data
    var timedOut = false
    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
}

@discardableResult
func runProcess(_ path: String, _ args: [String], stdin: Data? = nil,
                env: [String: String]? = nil, timeout: TimeInterval = 30) -> ProcResult {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = args
    if let env { proc.environment = env }
    let outPipe = Pipe(), errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    let inPipe = stdin.map { _ in Pipe() }
    proc.standardInput = inPipe ?? FileHandle.nullDevice
    do { try proc.run() } catch {
        return ProcResult(status: -1, stdout: Data(), stderr: Data("\(error)".utf8))
    }
    if let inPipe, let stdin {
        inPipe.fileHandleForWriting.write(stdin)
        try? inPipe.fileHandleForWriting.close()
    }
    var out = Data(), err = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async { out = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    group.enter()
    DispatchQueue.global().async { err = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    let done = DispatchSemaphore(value: 0)
    proc.terminationHandler = { _ in done.signal() }
    var timedOut = false
    if done.wait(timeout: .now() + timeout) == .timedOut {
        timedOut = true
        proc.terminate()
        _ = done.wait(timeout: .now() + 1)
    }
    _ = group.wait(timeout: .now() + 2)
    return ProcResult(status: proc.terminationStatus, stdout: out, stderr: err, timedOut: timedOut)
}

// MARK: - agy 的钥匙串 token

/// agy 存在钥匙串（service=gemini, account=antigravity）里的值：
/// `go-keyring-base64:` + base64(JSON {token: {access_token, refresh_token, expiry, ...}, auth_method, writer_id})。
struct AgyToken: Equatable {
    let raw: String
    let refreshToken: String
    let expiry: Date?

    init?(raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "go-keyring-base64:"
        let jsonData: Data?
        if trimmed.hasPrefix(prefix) {
            jsonData = Data(base64Encoded: String(trimmed.dropFirst(prefix.count)))
        } else {
            jsonData = Data(trimmed.utf8)
        }
        guard let jsonData,
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let token = root["token"] as? [String: Any],
              let refresh = token["refresh_token"] as? String, !refresh.isEmpty else { return nil }
        self.raw = trimmed
        self.refreshToken = refresh
        self.expiry = (token["expiry"] as? String).flatMap(AgyToken.parseDate)
    }

    /// 用 refresh_token 的哈希识别账号：agy 续期只换 access_token，refresh_token 不变。
    var fingerprint: String { AgyToken.fingerprint(of: refreshToken) }

    static func fingerprint(of refreshToken: String) -> String {
        SHA256.hash(data: Data(refreshToken.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func parseDate(_ text: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text)
    }
}

// MARK: - 钥匙串（与 agy 自己一样通过 /usr/bin/security 读写，ACL 一致，不会弹授权框）

enum Keychain {
    static let agyService = "gemini"
    static let agyAccount = "antigravity"
    /// agyx 保存各账号 token 的条目：service=agyx, account=<账号名>
    static let storeService = "agyx"
    private static let tool = "/usr/bin/security"

    static func read(service: String, account: String) -> String? {
        let r = runProcess(tool, ["find-generic-password", "-s", service, "-a", account, "-w"], timeout: 10)
        guard r.status == 0 else { return nil }
        let value = r.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// 通过 `security -i` 的标准输入写入，token 不会出现在进程参数里。
    static func write(service: String, account: String, value: String) throws {
        guard isSafe(service), isSafe(account), isSafe(value) else {
            throw AgyxError("钥匙串写入内容含有不支持的字符")
        }
        let command = "add-generic-password -U -s '\(service)' -a '\(account)' -w '\(value)'\n"
        let r = runProcess(tool, ["-i"], stdin: Data(command.utf8), timeout: 10)
        guard r.status == 0, read(service: service, account: account) == value else {
            throw AgyxError("写入钥匙串失败（\(service)/\(account)）：\(String(decoding: r.stderr, as: UTF8.self))")
        }
    }

    static func delete(service: String, account: String) {
        runProcess(tool, ["delete-generic-password", "-s", service, "-a", account], timeout: 10)
    }

    static func isSafe(_ text: String) -> Bool {
        !text.isEmpty && !text.contains { $0 == "'" || $0.isNewline }
    }

    static func currentAgyToken() -> AgyToken? {
        read(service: agyService, account: agyAccount).flatMap(AgyToken.init(raw:))
    }

    static func writeAgyToken(_ raw: String) throws {
        try write(service: agyService, account: agyAccount, value: raw)
    }

    static func deleteAgyToken() { delete(service: agyService, account: agyAccount) }
}

// MARK: - 钥匙串锁

/// 所有改写 agy 钥匙串条目的操作都持有同一把 flock。
/// `agyx agy --profile` 写完钥匙串就 exec agy，无法继续持锁，因此再留一段"租约"：
/// agy 启动约 0.2 秒读取钥匙串，租约期内其他 agyx 不会改写钥匙串。
enum KeychainLock {
    static let launchLease: TimeInterval = 3

    static func withLock<T>(_ body: () throws -> T) throws -> T {
        try Paths.ensureConfigDir()
        let fd = open(Paths.lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AgyxError("无法打开锁文件 \(Paths.lockFile.path)") }
        defer { close(fd) }
        var warned = false
        let started = Date()
        while true {
            flock(fd, LOCK_EX)
            let until = leaseUntil()
            if until <= Date() { break }
            flock(fd, LOCK_UN)
            if !warned, Date().timeIntervalSince(started) > 0.5 {
                printErr("agyx: 等待另一个 agyx 操作完成…")
                warned = true
            }
            usleep(100_000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    /// 在持锁期间调用：从现在起 seconds 秒内其他 agyx 不得改写钥匙串。
    static func setLease(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds).timeIntervalSince1970
        try? Data(String(until).utf8).write(to: Paths.leaseFile, options: .atomic)
    }

    private static func leaseUntil() -> Date {
        guard let text = try? String(contentsOf: Paths.leaseFile, encoding: .utf8),
              let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return .distantPast }
        return Date(timeIntervalSince1970: value)
    }
}

// MARK: - 查找真正的 agy

enum AgyBinary {
    static func find(env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let fm = FileManager.default
        if let override = env["AGYX_AGY"], !override.isEmpty {
            return fm.isExecutableFile(atPath: override) ? override : nil
        }
        let selfPath = (Bundle.main.executablePath as NSString?)?.resolvingSymlinksInPath
        var dirs = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += [Paths.home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
        for dir in dirs {
            let candidate = (dir as NSString).appendingPathComponent("agy")
            guard fm.isExecutableFile(atPath: candidate) else { continue }
            if let selfPath, (candidate as NSString).resolvingSymlinksInPath == selfPath { continue }
            return candidate
        }
        return nil
    }

    static func require() throws -> String {
        guard let path = find() else { throw AgyxError("找不到 agy，可用环境变量 AGYX_AGY 指定路径") }
        return path
    }
}

// MARK: - agy 日志解析

enum AgyLog {
    /// 从 agy 日志中取出最后一次认证成功的邮箱（`applyAuthResult: email=...`）。
    static func authenticatedEmail(in text: String) -> String? {
        var found: String?
        for marker in ["applyAuthResult: email=", "authenticated successfully as "] {
            var searchRange = text.startIndex..<text.endIndex
            while let range = text.range(of: marker, range: searchRange) {
                let tail = text[range.upperBound...]
                let end = tail.firstIndex { $0 == "," || $0.isWhitespace } ?? tail.endIndex
                let email = String(tail[..<end]).lowercased()
                if email.contains("@") { found = email }
                searchRange = end..<text.endIndex
            }
            if found != nil { return found }
        }
        return found
    }

    /// 交互式（浏览器）登录完成的邮箱：`consumerOAuth: authenticated successfully as ...`。
    static func interactiveLoginEmail(in text: String) -> String? {
        guard text.contains("interactive auth completed") || text.contains("consumerOAuth: authenticated successfully") else {
            return nil
        }
        var found: String?
        let marker = "consumerOAuth: authenticated successfully as "
        var searchRange = text.startIndex..<text.endIndex
        while let range = text.range(of: marker, range: searchRange) {
            let tail = text[range.upperBound...]
            let end = tail.firstIndex { $0 == "," || $0.isWhitespace } ?? tail.endIndex
            found = String(tail[..<end]).lowercased()
            searchRange = end..<text.endIndex
        }
        return found
    }
}
