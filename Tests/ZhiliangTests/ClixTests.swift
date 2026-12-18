import XCTest
@testable import Zhiliang

final class ClixTests: XCTestCase {
    func testParsesClaudeProfiles() throws {
        let usage: [String: Any] = ["limits": [
            ["kind": "session", "percent": 12.0, "resets_at": "2026-12-09T10:00:00Z"],
            ["kind": "weekly_all", "percent": 40.0]
        ]]
        let root: [String: Any] = [
            "clix_version": 1,
            "generated_at": "2026-12-09T03:30:00Z",
            "claude": ["generated_at": "2026-12-09T03:30:00Z", "accounts": [
                ["profile": "default", "email": "alexanderwhite@example.com", "plan": "max",
                 "observed_at": "2026-12-09T03:30:00Z", "usage": usage, "error": NSNull()],
                ["profile": "work", "email": "bettychen2024@example.com", "plan": "pro",
                 "observed_at": "2026-12-09T03:00:00Z", "usage": usage, "error": "登录凭据已过期"],
                ["profile": "new", "email": NSNull(), "plan": NSNull(), "observed_at": NSNull(),
                 "usage": NSNull(), "error": "没有找到登录凭据"]
            ]]
        ]
        let accounts = try XCTUnwrap(Clix.parseClaude(from: JSONSerialization.data(withJSONObject: root)))
        XCTAssertEqual(accounts.map(\.profile), ["default", "work", "new"])
        XCTAssertTrue(accounts[0].isDefault)
        XCTAssertEqual(accounts[0].limits.map(\.kind), ["session", "weekly_all"])
        XCTAssertEqual(accounts[1].limits.first?.percent, 12)
        XCTAssertEqual(accounts[1].error, "登录凭据已过期", "失败但有上次数据的档案保留数据和错误")
        XCTAssertEqual(accounts[1].observedAt, ISO8601DateFormatter().date(from: "2026-12-09T03:00:00Z"))
        XCTAssertTrue(accounts[2].limits.isEmpty)
        XCTAssertNil(accounts[2].observedAt)

        XCTAssertNil(Clix.parseClaude(from: Data(#"{"claude":{"accounts":[]}}"#.utf8)), "必须带 clix_version")
        XCTAssertNil(Clix.parseClaude(from: Data("hello".utf8)))
    }

    func testHidesProfilesOfTheSameAccount() {
        func account(_ profile: String, _ email: String?) -> Clix.ClaudeAccount {
            Clix.ClaudeAccount(profile: profile, email: email, plan: "pro", observedAt: nil, limits: [], error: nil)
        }
        let accounts = [account("default", "alexanderwhite@example.com"),
                        account("zz-copy", "bettychen2024@example.com"),
                        account("same", "AlexanderWhite@Example.com"),
                        account("work", "bettychen2024@example.com"),
                        account("new", nil)]
        XCTAssertEqual(Clix.distinctExtraAccounts(accounts).map(\.profile), ["new", "work"],
                       "和主账号同邮箱的不显示；同邮箱的档案只留名字靠前的；未登录的照常显示")
        XCTAssertTrue(Clix.distinctExtraAccounts([account("default", "alexanderwhite@example.com"),
                                                  account("luotao", "alexanderwhite@example.com")]).isEmpty,
                      "额外档案都是主账号时按单账号显示")
    }

    func testParsesCodexProfilesAndNormalizesExpiredWindows() throws {
        let resetPrimary: TimeInterval = 1_796_799_204
        let resetSecondary: TimeInterval = 1_796_957_877
        let usage: [String: Any] = [
            "plan_type": "plus",
            "rate_limit": [
                "primary_window": [
                    "used_percent": 12,
                    "limit_window_seconds": 18_000,
                    "reset_at": resetPrimary
                ],
                "secondary_window": [
                    "used_percent": 66,
                    "limit_window_seconds": 604_800,
                    "reset_at": resetSecondary
                ]
            ]
        ]
        let root: [String: Any] = [
            "clix_version": 1,
            "generated_at": "2026-12-09T03:30:00Z",
            "codex": ["generated_at": "2026-12-09T03:30:00Z", "accounts": [
                ["profile": "default", "email": "main@example.com", "plan": "plus",
                 "observed_at": "2026-12-09T03:30:00Z", "usage": usage, "error": NSNull()],
                ["profile": "work", "email": "work@example.com", "plan": "pro",
                 "observed_at": "2026-12-09T03:00:00Z", "usage": usage, "error": "登录凭据已过期"],
                ["profile": "apikey", "email": NSNull(), "plan": NSNull(), "observed_at": NSNull(),
                 "usage": NSNull(), "error": "当前是 API Key 登录，仅 ChatGPT 订阅账号有额度信息"]
            ]]
        ]
        let accounts = try XCTUnwrap(Clix.parseCodex(from: JSONSerialization.data(withJSONObject: root)))
        XCTAssertEqual(accounts.map(\.profile), ["default", "work", "apikey"])
        XCTAssertTrue(accounts[0].isDefault)

        let beforeReset = Date(timeIntervalSince1970: resetPrimary - 60)
        let items = accounts[0].limits(now: beforeReset)
        XCTAssertEqual(items.map(\.kind), ["session", "weekly_all"])
        XCTAssertEqual(items.map(\.percent), [12, 66])
        XCTAssertEqual(accounts[0].codexLimits?.planTitle, "Plus")

        // 5 小时窗口过期后自动归 0，周额度保持不变
        let afterPrimaryReset = Date(timeIntervalSince1970: resetPrimary + 60)
        let normalized = accounts[0].limits(now: afterPrimaryReset)
        XCTAssertEqual(normalized.map(\.percent), [0, 66])
        XCTAssertNil(normalized[0].resetsAt)
        XCTAssertNotNil(normalized[1].resetsAt)

        XCTAssertEqual(accounts[1].error, "登录凭据已过期")
        XCTAssertEqual(accounts[1].limits(now: beforeReset).first?.percent, 12)
        XCTAssertTrue(accounts[2].limits(now: beforeReset).isEmpty)
        XCTAssertNil(accounts[2].observedAt)

        XCTAssertNil(Clix.parseCodex(from: Data(#"{"codex":{"accounts":[]}}"#.utf8)), "必须带 clix_version")
        XCTAssertNil(Clix.parseCodex(from: Data("hello".utf8)))
    }

    func testParsesCodexFreePlanDailyWindow() throws {
        let resetPrimary: TimeInterval = 1_796_799_204
        let resetSecondary: TimeInterval = 1_796_957_877
        let usage: [String: Any] = [
            "plan_type": "free",
            "rate_limit": [
                "primary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 86_400,
                    "reset_at": resetPrimary
                ],
                "secondary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 604_800,
                    "reset_at": resetSecondary
                ]
            ]
        ]
        let root: [String: Any] = [
            "clix_version": 1,
            "codex": ["accounts": [
                ["profile": "default", "email": "free@example.com", "plan": "free",
                 "observed_at": "2026-12-18T01:46:00Z", "usage": usage, "error": NSNull()]
            ]]
        ]
        let accounts = try XCTUnwrap(Clix.parseCodex(from: JSONSerialization.data(withJSONObject: root)))
        let beforeReset = Date(timeIntervalSince1970: resetPrimary - 60)
        let items = accounts[0].limits(now: beforeReset)
        XCTAssertEqual(accounts[0].codexLimits?.planTitle, "Free")
        XCTAssertEqual(items.map(\.kind), ["daily_all", "weekly_all"])
        XCTAssertEqual(items.map(\.percent), [0, 0])
        XCTAssertEqual(items.first?.shortLabel, "今日")
        XCTAssertEqual(items.first?.windowLength, 86_400)
        XCTAssertEqual(items.first?.title, "Codex · 今日")
    }

    func testHidesCodexProfilesOfTheSameAccount() {
        func account(_ profile: String, _ email: String?) -> Clix.CodexAccount {
            Clix.CodexAccount(profile: profile, email: email, plan: "plus", observedAt: nil, codexLimits: nil, error: nil)
        }
        let accounts = [account("default", "main@example.com"),
                        account("zz-copy", "work@example.com"),
                        account("same", "MAIN@Example.com"),
                        account("work", "work@example.com"),
                        account("new", nil)]
        XCTAssertEqual(Clix.distinctExtraCodexAccounts(accounts).map(\.profile), ["new", "work"])
        XCTAssertTrue(Clix.distinctExtraCodexAccounts([account("default", "main@example.com"),
                                                       account("alias", "main@example.com")]).isEmpty)
    }

    func testResolvesHaiyinBeforeClixAndUsesMaxAge60ForHaiyin() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zhiliang-clix-resolve-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let binDir = tmp.appendingPathComponent("bin", isDirectory: true)
        let haiyinBinDir = tmp.appendingPathComponent(".haiyin/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: haiyinBinDir, withIntermediateDirectories: true)

        func makeExecutable(_ url: URL) throws {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        // 1. 两个都没有 -> nil
        XCTAssertNil(Clix.resolveExecutable(home: tmp.path, searchDirectories: [binDir.path]))

        // 2. 只有 clix -> .clix，手动刷新保持 --max-age 15
        let clixURL = binDir.appendingPathComponent("clix")
        try makeExecutable(clixURL)
        let resolvedClix = Clix.resolveExecutable(home: tmp.path, searchDirectories: [binDir.path])
        XCTAssertEqual(resolvedClix, Clix.ResolvedExecutable(kind: .clix, path: clixURL.path))
        XCTAssertEqual(Clix.usageArguments(tool: .claude, force: true, kind: .clix),
                       ["usage", "claude", "--json", "--max-age", "15"])
        XCTAssertEqual(Clix.usageArguments(tool: .claude, force: false, kind: .clix),
                       ["usage", "claude", "--json"])

        // 3. PATH 里的 haiyin 优先于 clix
        let pathURL = binDir.appendingPathComponent("haiyin")
        try makeExecutable(pathURL)
        XCTAssertEqual(Clix.resolveExecutable(home: tmp.path, searchDirectories: [binDir.path]),
                       Clix.ResolvedExecutable(kind: .haiyin, path: pathURL.path))

        // 4. 固定目录优先于 PATH，手动刷新传 --max-age 60
        let haiyinURL = haiyinBinDir.appendingPathComponent("haiyin")
        try makeExecutable(haiyinURL)
        let resolvedHaiyin = Clix.resolveExecutable(home: tmp.path, searchDirectories: [binDir.path])
        XCTAssertEqual(resolvedHaiyin, Clix.ResolvedExecutable(kind: .haiyin, path: haiyinURL.path))
        XCTAssertEqual(Clix.usageArguments(tool: .claude, force: true, kind: .haiyin),
                       ["usage", "claude", "--json", "--max-age", "60"])
        XCTAssertEqual(Clix.usageArguments(tool: .codex, force: true, kind: .haiyin),
                       ["usage", "codex", "--json", "--max-age", "60"])
        XCTAssertEqual(Clix.usageArguments(tool: .agy, force: false, kind: .haiyin),
                       ["usage", "agy", "--json"])
    }

    func testParsesContractASchema2FieldsForClaudeCodexAndAgy() throws {
        let claudeUsage: [String: Any] = [
            "limits": [
                ["kind": "session", "percent": 38.0, "resets_at": "2026-12-11T15:00:00Z"],
                ["kind": "weekly_all", "percent": 62.0, "resets_at": "2026-12-15T09:00:00Z"]
            ]
        ]
        let codexUsage: [String: Any] = [
            "plan_type": "plus",
            "rate_limit": [
                "primary_window": [
                    "used_percent": 25,
                    "limit_window_seconds": 18_000,
                    "reset_at": 1_797_001_200
                ]
            ]
        ]
        let agyUsage: [String: Any] = [
            "status": "SUCCESS",
            "command": ["name": "usage", "data": ["groups": [[
                "name": "Gemini Models",
                "buckets": [
                    ["id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h",
                     "remaining_fraction": 0.75, "reset_time": "2026-12-11T16:00:00Z"]
                ]
            ]]]]
        ]
        let root: [String: Any] = [
            "clix_version": 1,
            "usage_schema": 2,
            "haiyin": true,
            "generated_at": "2026-12-11T12:00:00+08:00",
            "claude": [
                "generated_at": "2026-12-11T12:00:00+08:00",
                "accounts": [
                    [
                        "profile": "default",
                        "email": "main@example.com",
                        "plan": "max",
                        "observed_at": "2026-12-11T11:55:00+08:00",
                        "last_success_at": "2026-12-11T11:55:00+08:00",
                        "stale": true,
                        "cooldown_until": "2026-12-11T12:10:00+08:00",
                        "next_fetch_after": "2026-12-11T12:10:00+08:00",
                        "usage": claudeUsage,
                        "error": "HTTP 429"
                    ]
                ]
            ],
            "codex": [
                "generated_at": "2026-12-11T12:00:00+08:00",
                "accounts": [
                    [
                        "profile": "default",
                        "email": "codex@example.com",
                        "plan": "plus",
                        "observed_at": "2026-12-11T11:58:00+08:00",
                        "last_success_at": "2026-12-11T11:58:00+08:00",
                        "stale": false,
                        "cooldown_until": NSNull(),
                        "next_fetch_after": "2026-12-11T11:59:00+08:00",
                        "usage": codexUsage,
                        "error": NSNull()
                    ]
                ]
            ],
            "agy": [
                "generated_at": "2026-12-11T12:00:00+08:00",
                "keychain_profile": "default",
                "accounts": [
                    [
                        "profile": "default",
                        "email": "gem@example.com",
                        "observed_at": "2026-12-11T11:50:00+08:00",
                        "last_success_at": "2026-12-11T11:50:00+08:00",
                        "stale": true,
                        "cooldown_until": "2026-12-11T12:05:00+08:00",
                        "next_fetch_after": "2026-12-11T12:05:00+08:00",
                        "usage": agyUsage,
                        "error": "HTTP 429"
                    ]
                ]
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: root)

        let meta = try XCTUnwrap(Clix.parseMetadata(from: data))
        XCTAssertEqual(meta.usageSchema, 2)
        XCTAssertTrue(meta.isHaiyin)

        let claude = try XCTUnwrap(Clix.parseClaude(from: data))
        XCTAssertEqual(claude.count, 1)
        XCTAssertEqual(claude[0].lastSuccessAt, Clix.parseISODate("2026-12-11T11:55:00+08:00"))
        XCTAssertTrue(claude[0].stale)
        XCTAssertEqual(claude[0].cooldownUntil, Clix.parseISODate("2026-12-11T12:10:00+08:00"))
        XCTAssertEqual(claude[0].nextFetchAfter, Clix.parseISODate("2026-12-11T12:10:00+08:00"))
        XCTAssertNotNil(claude[0].snapshot)
        XCTAssertNotNil(claude[0].rawUsageData)

        let codex = try XCTUnwrap(Clix.parseCodex(from: data))
        XCTAssertEqual(codex.count, 1)
        XCTAssertFalse(codex[0].stale)
        XCTAssertNil(codex[0].cooldownUntil)
        XCTAssertEqual(codex[0].lastSuccessAt, Clix.parseISODate("2026-12-11T11:58:00+08:00"))
        XCTAssertEqual(codex[0].nextFetchAfter, Clix.parseISODate("2026-12-11T11:59:00+08:00"))

        let agy = try XCTUnwrap(GeminiAPI.parseClixAgyReport(from: data))
        XCTAssertEqual(agy.accounts.count, 1)
        let agyAcc = try XCTUnwrap(agy.accounts[0].account)
        XCTAssertEqual(agyAcc.email, "gem@example.com")
        XCTAssertEqual(agy.profileByKey[agyAcc.key], "default")
        let agyThrottle = try XCTUnwrap(agy.throttleByKey[agyAcc.key])
        XCTAssertTrue(agyThrottle.stale)
        XCTAssertEqual(agyThrottle.cooldownUntil, Clix.parseISODate("2026-12-11T12:05:00+08:00"))

        // 冷却期内的轻提示文案
        let now = try XCTUnwrap(Clix.parseISODate("2026-12-11T12:00:00+08:00"))
        let prevLang = UserDefaults.standard.object(forKey: "language")
        UserDefaults.standard.set("zh", forKey: "language")
        defer {
            if let prevLang { UserDefaults.standard.set(prevLang, forKey: "language") }
            else { UserDefaults.standard.removeObject(forKey: "language") }
        }
        let cooldownHint = try XCTUnwrap(claude[0].statusHint(now: now))
        XCTAssertTrue(cooldownHint.contains("额度暂停刷新到"))
        XCTAssertNil(codex[0].statusHint(now: now))

        // 冷却过后但仍标 stale 时退回旧数据提示
        let afterCooldown = try XCTUnwrap(Clix.parseISODate("2026-12-11T12:15:00+08:00"))
        let staleHint = try XCTUnwrap(claude[0].statusHint(now: afterCooldown))
        XCTAssertTrue(staleHint.contains("旧数据"))
    }
}
