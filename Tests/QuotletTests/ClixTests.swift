import XCTest
@testable import Quotlet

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
}
