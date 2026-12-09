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
}
