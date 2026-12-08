import XCTest
@testable import agyx

final class AgyxTests: XCTestCase {
    private func keyringValue(refresh: String, access: String = "ya29.a", expiry: String = "2026-12-08T03:44:37.820293Z") -> String {
        let json = #"{"token":{"access_token":"\#(access)","token_type":"Bearer","refresh_token":"\#(refresh)","expiry":"\#(expiry)"},"auth_method":"consumer","writer_id":"w"}"#
        return "go-keyring-base64:" + Data(json.utf8).base64EncodedString()
    }

    func testParsesGoKeyringTokenAndFingerprintIgnoresAccessToken() throws {
        let a = try XCTUnwrap(AgyToken(raw: keyringValue(refresh: "1//refresh-a", access: "old")))
        let a2 = try XCTUnwrap(AgyToken(raw: keyringValue(refresh: "1//refresh-a", access: "new", expiry: "2026-12-08T05:00:00Z")))
        let b = try XCTUnwrap(AgyToken(raw: keyringValue(refresh: "1//refresh-b")))
        XCTAssertEqual(a.refreshToken, "1//refresh-a")
        XCTAssertEqual(a.fingerprint, a2.fingerprint)
        XCTAssertNotEqual(a.fingerprint, b.fingerprint)
        XCTAssertNotEqual(a.raw, a2.raw)
        XCTAssertGreaterThan(try XCTUnwrap(a2.expiry), try XCTUnwrap(a.expiry))
        XCTAssertNil(AgyToken(raw: "go-keyring-base64:!!!"))
        XCTAssertNil(AgyToken(raw: "go-keyring-base64:" + Data(#"{"token":{}}"#.utf8).base64EncodedString()))
    }

    func testExtractsAuthenticatedEmailFromAgyLog() {
        let log = """
        I1208 10:47:33.989307     324 keyring.go:64] keyringAuth: loaded token, expiry=2026-12-08 03:44:37 +0000 UTC expired=false
        I1208 10:47:35.830411     323 server_oauth.go:221] applyAuthResult: email=BettyChen2024@gmail.com, authMethod=consumer, quotaProject=
        """
        XCTAssertEqual(AgyLog.authenticatedEmail(in: log), "bettychen2024@gmail.com")
        XCTAssertNil(AgyLog.interactiveLoginEmail(in: log), "从钥匙串恢复的登录不算浏览器登录")

        let interactive = """
        I1207 18:17:02.404368   77222 browser.go:167] consumerOAuth: authenticated successfully as alexanderwhite@gmail.com
        I1207 18:17:02.404394   77222 auth.go:174] ChainedAuth: interactive auth completed via consumer
        I1207 18:17:02.404413   77222 server_oauth.go:221] applyAuthResult: email=alexanderwhite@gmail.com, authMethod=consumer
        """
        XCTAssertEqual(AgyLog.interactiveLoginEmail(in: interactive), "alexanderwhite@gmail.com")
        XCTAssertNil(AgyLog.authenticatedEmail(in: "You are not logged into Antigravity."))
    }

    func testParsesProfileFlagAnywhereBeforeDoubleDash() throws {
        var parsed = try Agyx.parseLaunchArgs(["--profile=betty", "-c"])
        XCTAssertEqual(parsed.profile, "betty")
        XCTAssertEqual(parsed.rest, ["-c"])
        parsed = try Agyx.parseLaunchArgs(["-p", "hi", "--profile", "alex"])
        XCTAssertEqual(parsed.profile, "alex")
        XCTAssertEqual(parsed.rest, ["-p", "hi"])
        parsed = try Agyx.parseLaunchArgs(["--", "--profile=x"])
        XCTAssertNil(parsed.profile)
        XCTAssertEqual(parsed.rest, ["--", "--profile=x"])
        XCTAssertThrowsError(try Agyx.parseLaunchArgs(["--profile"]))
        XCTAssertThrowsError(try Agyx.parseLaunchArgs(["--profile="]))
    }

    func testProfileNamesAndSuggestions() {
        XCTAssertTrue(ProfileStore.isValidName("betty"))
        XCTAssertTrue(ProfileStore.isValidName("work.2_a-b"))
        XCTAssertFalse(ProfileStore.isValidName(""))
        XCTAssertFalse(ProfileStore.isValidName("-x"))
        XCTAssertFalse(ProfileStore.isValidName("a b"))
        XCTAssertFalse(ProfileStore.isValidName("账号"))
        XCTAssertFalse(ProfileStore.isValidName("a'b"))

        var store = ProfileStore()
        XCTAssertEqual(store.suggestedName(for: "betty.chen@gmail.com"), "betty.chen")
        store.upsert(Profile(name: "betty.chen", email: "betty.chen@gmail.com", fingerprint: "f", savedAt: Date(), updatedAt: Date()))
        XCTAssertEqual(store.suggestedName(for: "betty.chen@example.com"), "betty.chen-2")
        XCTAssertEqual(store.suggestedName(for: nil), "account")
        XCTAssertEqual(store.profile(email: "BETTY.CHEN@gmail.com")?.name, "betty.chen")
    }

    func testProxyEnvironmentAndValidation() {
        let env = AgyxConfig.environment(base: ["NO_PROXY": "example.com", "HOME": "/h"], proxy: "http://127.0.0.1:7890")
        XCTAssertEqual(env["https_proxy"], "http://127.0.0.1:7890")
        XCTAssertEqual(env["ALL_PROXY"], "http://127.0.0.1:7890")
        XCTAssertEqual(env["NO_PROXY"], "example.com,localhost,127.0.0.1,::1")
        XCTAssertEqual(env["HOME"], "/h")
        let off = AgyxConfig.environment(base: ["https_proxy": "http://keep:1"], proxy: "")
        XCTAssertEqual(off["https_proxy"], "http://keep:1")

        XCTAssertEqual(AgyxConfig.effectiveProxy(env: [:], config: AgyxConfig()), "http://127.0.0.1:7890")
        XCTAssertEqual(AgyxConfig.effectiveProxy(env: ["AGYX_PROXY": ""], config: AgyxConfig()), "")
        XCTAssertEqual(AgyxConfig.effectiveProxy(env: [:], config: AgyxConfig(proxy: "socks5://h:1080")), "socks5://h:1080")
        XCTAssertTrue(AgyxConfig.isValidProxy("http://127.0.0.1:7890"))
        XCTAssertTrue(AgyxConfig.isValidProxy("socks5://localhost:1080"))
        XCTAssertFalse(AgyxConfig.isValidProxy("127.0.0.1:7890"))
        XCTAssertFalse(AgyxConfig.isValidProxy("ftp://x:1"))
    }

    func testUsageReportRoundTripAndMergeKeepsLastGoodData() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let usage: [String: Any] = ["status": "SUCCESS", "command": ["data": ["groups": []]]]
        let previous = UsageReport(generatedAt: t0, keychainProfile: "betty", accounts: [
            AccountUsage(profile: "betty", email: "j@x.com", observedAt: t0, usage: usage, error: nil),
            AccountUsage(profile: "alex", email: "b@x.com", observedAt: t0, usage: usage, error: nil)
        ])
        let decoded = try XCTUnwrap(UsageReport(json: previous.json()))
        XCTAssertEqual(decoded.keychainProfile, "betty")
        XCTAssertEqual(decoded.accounts.map(\.profile), ["betty", "alex"])
        XCTAssertEqual(decoded.accounts[0].observedAt, t0)

        let t1 = t0.addingTimeInterval(60)
        let merged = UsageReport.merge(fresh: [
            AccountUsage(profile: "betty", email: "j@x.com", observedAt: t1, usage: usage, error: nil),
            AccountUsage(profile: "alex", email: nil, observedAt: nil, usage: nil, error: "超时"),
            AccountUsage(profile: "carol", email: nil, observedAt: nil, usage: nil, error: "缺少 token")
        ], previous: decoded)
        XCTAssertEqual(merged[0].observedAt, t1)
        XCTAssertEqual(merged[1].observedAt, t0, "失败的账号沿用上次成功的数据")
        XCTAssertNotNil(merged[1].usage)
        XCTAssertEqual(merged[1].error, "超时")
        XCTAssertNil(merged[2].usage)
    }

    func testKeychainValueSafety() {
        XCTAssertTrue(Keychain.isSafe(keyringValue(refresh: "1//abc")))
        XCTAssertFalse(Keychain.isSafe("a'b"))
        XCTAssertFalse(Keychain.isSafe("a\nb"))
        XCTAssertFalse(Keychain.isSafe(""))
    }
}
