import Foundation

// 账号档案：元数据（名字、邮箱、指纹）存在 ~/.config/agyx/profiles.json，
// token 本身存在钥匙串 service=agyx, account=<名字>，不落明文文件。

struct Profile: Codable, Equatable {
    var name: String
    var email: String?
    /// refresh_token 的哈希，用来认出钥匙串里当前是哪个账号
    var fingerprint: String
    var savedAt: Date
    var updatedAt: Date
}

struct ProfileStore: Codable, Equatable {
    var profiles: [Profile] = []

    static func load(from url: URL = Paths.profilesFile) -> ProfileStore {
        guard let data = try? Data(contentsOf: url) else { return ProfileStore() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(ProfileStore.self, from: data)) ?? ProfileStore()
    }

    func save(to url: URL = Paths.profilesFile) throws {
        try Paths.ensureConfigDir()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    func profile(named name: String) -> Profile? { profiles.first { $0.name == name } }
    func profile(fingerprint: String) -> Profile? { profiles.first { $0.fingerprint == fingerprint } }
    func profile(email: String) -> Profile? { profiles.first { $0.email == email.lowercased() } }

    mutating func upsert(_ profile: Profile) {
        if let i = profiles.firstIndex(where: { $0.name == profile.name }) {
            profiles[i] = profile
        } else {
            profiles.append(profile)
        }
    }

    mutating func remove(named name: String) { profiles.removeAll { $0.name == name } }

    static func isValidName(_ name: String) -> Bool {
        guard let first = name.first, first.isASCII, first.isLetter || first.isNumber,
              (1...32).contains(name.count) else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }
    }

    /// 由邮箱生成一个可用的档案名（用于自动备份未保存的登录）。
    func suggestedName(for email: String?) -> String {
        var base = email.map { String($0.split(separator: "@").first ?? "") } ?? ""
        base = String(base.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }.prefix(28))
        if base.isEmpty || !ProfileStore.isValidName(base) { base = "account" }
        var name = base, n = 2
        while profile(named: name) != nil { name = "\(base)-\(n)"; n += 1 }
        return name
    }
}

enum ProfileVault {
    static func token(for name: String) -> AgyToken? {
        Keychain.read(service: Keychain.storeService, account: name).flatMap(AgyToken.init(raw:))
    }

    /// 保存（或覆盖）一个档案的 token 和元数据。
    static func save(name: String, token: AgyToken, email: String?, store: inout ProfileStore) throws {
        try Keychain.write(service: Keychain.storeService, account: name, value: token.raw)
        let now = Date()
        let previous = store.profile(named: name)
        store.upsert(Profile(name: name, email: email?.lowercased() ?? previous?.email,
                             fingerprint: token.fingerprint,
                             savedAt: previous?.savedAt ?? now, updatedAt: now))
        try store.save()
    }

    static func remove(name: String, store: inout ProfileStore) throws {
        Keychain.delete(service: Keychain.storeService, account: name)
        store.remove(named: name)
        try store.save()
    }

    /// agy 续期后会把新 access_token 写回钥匙串：若钥匙串里是某个已保存账号（refresh_token 相同）
    /// 且更新，就同步回 agyx 的副本，保证保存的 token 一直新鲜。
    @discardableResult
    static func syncBack(current: AgyToken? = Keychain.currentAgyToken(), store: inout ProfileStore) -> String? {
        guard let current, let profile = store.profile(fingerprint: current.fingerprint) else { return nil }
        let saved = token(for: profile.name)
        guard saved?.raw != current.raw,
              (current.expiry ?? .distantPast) >= (saved?.expiry ?? .distantPast) else { return nil }
        try? save(name: profile.name, token: current, email: profile.email, store: &store)
        return profile.name
    }
}
