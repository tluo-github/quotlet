import XCTest
@testable import Zhiliang

final class SharedUsageTests: XCTestCase {
    private func quota(_ device: String, _ provider: String, at seconds: Double, percent: Double = 40,
                       resetsAt: Double? = nil, account: String? = nil, cooldownUntil: String? = nil,
                       hasLimits: Bool = true) -> SharedQuota {
        var json: [String: Any] = [
            "device_id": device, "device_name": "Mac " + device, "provider": provider,
            "account_key": account ?? "default", "plan": "Pro", "fetched_at": seconds * 1000,
            "limits": [["kind": "session", "title": "5h", "percent": percent, "resets_at": (resetsAt ?? seconds + 3600) * 1000]],
        ]
        if let cooldownUntil { json["cooldown_until"] = cooldownUntil }
        if !hasLimits { json["limits"] = [] as [String] }
        return try! JSONDecoder().decode(SharedQuota.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testDeskRefreshUsesCacheUntilOtherMacSnapshotReachesFiveMinutes() async throws {
        let email = "claude@example.com"
        let key = SharedQuotaResolver.accountKey(for: email)
        let observed = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = [quota("me", "claude", at: 1_800_000_200, account: key),
                    quota("other", "claude", at: 1_800_000_000, account: key)]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let deskReport = Data("""
        {"generated_at":"2027-01-15T08:00:00Z","accounts":[
          {"profile":"default","email":"Claude@Example.COM"},
          {"profile":"work","email":"other@example.com"}
        ]}
        """.utf8)
        try deskReport.write(to: directory.appendingPathComponent("usage-claude.json"))
        let cache = try XCTUnwrap(Clix.haiyinCache(.claude, accountsRoot: directory))

        for (age, force) in [(299.0, false), (299.0, true), (300.0, false), (301.0, true)] {
            var calls: [[String]] = []
            let result = await Clix.readUsage(.claude, force: force, kind: .haiyin, cache: cache, defersRefresh: { emails in
                XCTAssertEqual(emails, [email, "other@example.com"])
                return SharedQuotaResolver.defersRefresh(rows, provider: .claude, emails: emails, deviceID: "me",
                                                         macIDs: ["me", "other"], now: observed.addingTimeInterval(age))
            }, run: { arguments in
                calls.append(arguments)
                return Data("已运行".utf8)
            })
            XCTAssertEqual(result.deferred, age < 300)
            if age < 300 {
                XCTAssertEqual(result.data, cache)
                XCTAssertTrue(calls.isEmpty)
            } else {
                XCTAssertEqual(calls, [force ? ["usage", "claude", "--json", "--max-age", "60"] : ["usage", "claude", "--json"]])
            }
        }
    }

    func testCooldownStopsDeskRefreshUntilDeadlineEvenWithoutQuotaValues() async {
        let observed = Date(timeIntervalSince1970: 1_800_000_000)
        let until = observed.addingTimeInterval(900)
        let rows = [quota("other", "codex", at: observed.timeIntervalSince1970, account: "WORK@EXAMPLE.COM",
                          cooldownUntil: Clix.iso.string(from: until), hasLimits: false)]
        let cache = Data("""
        {"clix_version":1,"codex":{"accounts":[{"profile":"default","email":"work@example.com"}]}}
        """.utf8)
        for now in [until.addingTimeInterval(-1), until] {
            var launches = 0
            let read = await Clix.readUsage(.codex, force: true, kind: .haiyin, cache: cache, defersRefresh: { emails in
                SharedQuotaResolver.defersRefresh(rows, provider: .codex, emails: emails, deviceID: "me",
                                                  macIDs: ["me", "other"], now: now)
            }, run: { _ in
                launches += 1
                return nil
            })
            XCTAssertEqual(read.deferred, now < until)
            XCTAssertEqual(launches, now < until ? 0 : 1)
        }
    }

    func testUnrelatedOrUnidentifiedSnapshotsNeverDeferRefresh() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let at = now.timeIntervalSince1970
        let email = "one@example.com"
        let rows = [quota("me", "claude", at: at, account: email),
                    quota("windows", "claude", at: at, account: email),
                    quota("other", "codex", at: at, account: email),
                    quota("other", "claude", at: at, account: "two@example.com"),
                    quota("other", "claude", at: at),
                    quota("other", "claude", at: at + 300, account: email)]
        XCTAssertFalse(SharedQuotaResolver.defersRefresh(rows, provider: .claude, emails: [email], deviceID: "me",
                                                         macIDs: ["me", "other"], now: now))
        XCTAssertNil(rows[4].cooldownUntil)
    }

    func testLegacyClixAndMissingHaiyinCacheKeepExistingCommandArguments() async {
        let cache = Data("""
        {"clix_version":1,"agy":{"accounts":[{"profile":"work","email":"one@example.com"}]}}
        """.utf8)
        let cases: [(Clix.ProviderKind, Data?, String)] = [(.clix, cache, "15"), (.haiyin, nil, "60")]
        for (kind, data, age) in cases {
            let read = await Clix.readUsage(.agy, force: true, kind: kind, cache: data, defersRefresh: { _ in
                XCTFail("应直接执行原命令")
                return true
            }, run: { arguments in
                XCTAssertEqual(arguments, ["usage", "agy", "--json", "--max-age", age])
                return cache
            })
            XCTAssertFalse(read.deferred)
            XCTAssertEqual(read.data, cache)
        }
    }

    func testNamedSnapshotDisplayUsesNewerReadingForSameEmail() {
        let now = Date(timeIntervalSince1970: 1800)
        let rows = [quota("me", "claude", at: 1700, account: "work@example.com"),
                    quota("other", "claude", at: 1500, percent: 12, account: "WORK@EXAMPLE.COM"),
                    quota("other", "claude", at: 1600, account: "different@example.com")]
        let cloud = SharedQuotaResolver.newestForEmail(rows, provider: .claude, email: "work@example.com",
                                                        localObservedAt: Date(timeIntervalSince1970: 1400),
                                                        excludingDevice: "me", now: now)
        XCTAssertEqual(cloud?.limitItems(now: now).first?.percent, 12)
        XCTAssertNil(SharedQuotaResolver.newestForEmail(rows, provider: .claude, email: "work@example.com",
                                                       localObservedAt: Date(timeIntervalSince1970: 1550),
                                                       excludingDevice: "me", now: now))
    }

    @MainActor
    func testDeskObservationUploadsNewTimestampEvenWhenQuotaIsUnchanged() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = quota("me", "claude", at: now.timeIntervalSince1970).snapshot(now: now)
        let key = SharedQuotaResolver.accountKey(for: "claude@example.com")
        let (first, firstSignature) = CloudSync.usagePayload(snapshot, at: now, provider: "claude", accountKey: key,
                                                             includeObservedAt: true)
        let (_, sameSignature) = CloudSync.usagePayload(snapshot, at: now, provider: "claude", accountKey: key,
                                                        includeObservedAt: true)
        let (_, laterSignature) = CloudSync.usagePayload(snapshot, at: now.addingTimeInterval(60), provider: "claude",
                                                         accountKey: key, includeObservedAt: true)
        XCTAssertEqual(first["account_key"] as? String, key)
        XCTAssertEqual(first["fetched_at"] as? Int64, 1_800_000_000_000)
        XCTAssertEqual(firstSignature, sameSignature)
        XCTAssertNotEqual(firstSignature, laterSignature)
    }

    func testResolverUsesNewestOtherMacOnlyWhenNewerThanLocal() {
        let rows = [quota("a", "gemini", at: 1000), quota("b", "gemini", at: 2000), quota("me", "gemini", at: 3000),
                    quota("c", "gemini", at: 9000, account: "work")]
        // 本机没有 Gemini 额度（只装了 CLI）：用其他 Mac 中最新的一份，跳过本机自己上报的旧行与其他账号
        XCTAssertEqual(SharedQuotaResolver.newest(rows, provider: "gemini", localObservedAt: nil, excludingDevice: "me")?.device_id, "b")
        // 本机数据更新：用本机
        XCTAssertNil(SharedQuotaResolver.newest(rows, provider: "gemini", localObservedAt: Date(timeIntervalSince1970: 2500), excludingDevice: "me"))
        XCTAssertNil(SharedQuotaResolver.newest(rows, provider: "codex", localObservedAt: nil, excludingDevice: "me"))
    }

    func testResolverRejectsStaleSameWindowRemoteSnapshotWithNewerTimestamp() {
        let now = Date(timeIntervalSince1970: 1200)
        let resetSeconds: Double = 5000
        let localLimits = [
            LimitItem(id: "local-s", kind: "session", title: "5h", percent: 97, severity: nil,
                      resetsAt: Date(timeIntervalSince1970: resetSeconds))
        ]
        // 另一台旧客户端空闲重绘在 t=1200 上传了同窗口的 74%，不能覆盖本机 t=1000 采集到的 97%
        let staleRemote = [quota("other", "claude", at: 1200, percent: 74, resetsAt: resetSeconds)]
        XCTAssertNil(SharedQuotaResolver.newest(staleRemote, provider: "claude",
                                                localObservedAt: Date(timeIntervalSince1970: 1000),
                                                excludingDevice: "me", localLimits: localLimits, now: now))

        // 另一台 Mac 真正继续使用到了 98%，正常采纳
        let progressedRemote = [quota("other", "claude", at: 1200, percent: 98, resetsAt: resetSeconds)]
        XCTAssertEqual(SharedQuotaResolver.newest(progressedRemote, provider: "claude",
                                                  localObservedAt: Date(timeIntervalSince1970: 1000),
                                                  excludingDevice: "me", localLimits: localLimits, now: now)?.device_id, "other")

        // 进入下一个新重置窗口（如 2%），正常采纳
        let nextCycleNow = Date(timeIntervalSince1970: 5100)
        let nextCycleRemote = [quota("other", "claude", at: 5100, percent: 2, resetsAt: resetSeconds + 18_000)]
        XCTAssertEqual(SharedQuotaResolver.newest(nextCycleRemote, provider: "claude",
                                                  localObservedAt: Date(timeIntervalSince1970: 1000),
                                                  excludingDevice: "me", localLimits: localLimits, now: nextCycleNow)?.device_id, "other")
    }

    func testExpiredSharedWindowShowsZero() {
        let q = quota("a", "codex", at: 1000, percent: 80, resetsAt: 1500)
        let item = q.limitItems(now: Date(timeIntervalSince1970: 2000)).first
        XCTAssertEqual(item?.percent, 0)
        XCTAssertNil(item?.resetsAt)
        XCTAssertEqual(q.limitItems(now: Date(timeIntervalSince1970: 1200)).first?.percent, 80)
    }

    func testLegacySharedCodexWindowKindsAreNormalized() throws {
        let json: [String: Any] = [
            "device_id": "other", "device_name": "Mac", "provider": "codex",
            "account_key": "default", "plan": "Free", "fetched_at": 1000 * 1000,
            "limits": [
                ["kind": "window_1440", "title": "Codex · 5 小时", "percent": 0.0, "resets_at": 2000 * 1000],
                ["kind": "window_10080", "title": "Codex · 本周", "percent": 0.0, "resets_at": 3000 * 1000],
            ],
        ]
        let q = try JSONDecoder().decode(SharedQuota.self, from: JSONSerialization.data(withJSONObject: json))
        let now = Date(timeIntervalSince1970: 1500)
        let items = q.limitItems(now: now)
        XCTAssertEqual(items.map(\.kind), ["daily_all", "weekly_all"])
        XCTAssertEqual(items.first?.title, "今日")
        XCTAssertEqual(items.first?.windowLength, 86_400)
        XCTAssertEqual(LimitItem.primary(in: items)?.kind, "daily_all")
    }

    func testOverviewDecodesAllDeviceRows() throws {
        let json = """
        {"now":1,"usage":[{"device_id":"a","provider":"gemini","account_key":"default","device_name":"Mac A","plan":null,
          "limits":[{"kind":"session","percent":12.5}],"fetched_at":1000,"cooldown_until":5000}],
         "shared_usage":[],"today":{"day":"2026-11-22","tokens_in":1,"tokens_out":2,"tokens_cache_read":3,"tokens_cache_write":4,"requests":5,"total":10},
         "devices":[{"id":"a","name":"Mac A","online":true,"remote_enabled":false},{"id":"b","name":"Mac B","online":false}],"sessions":[]}
        """
        let o = try JSONDecoder().decode(SharedOverview.self, from: Data(json.utf8))
        XCTAssertEqual(o.usage.first?.limits.first?.percent, 12.5)
        XCTAssertEqual(o.usage.first?.cooldownUntil, Date(timeIntervalSince1970: 5))
        XCTAssertEqual(o.today?.tokens.total, 10)
        XCTAssertEqual(o.devices.count, 2)
    }

    @MainActor
    func testDailyRowsKeepSessionsSeparate() {
        let ts = Date(timeIntervalSince1970: 1_795_300_000)
        func msg(_ sid: String, _ out: Int) -> MessageUsage {
            var m = MessageUsage(ts: ts, model: "gemini-3-pro", tokens: TokenCount(input: 1, output: out, cacheRead: 0, cacheWrite: 0))
            m.project = "Antigravity CLI"; m.source = .gemini; m.sessionId = sid
            return m
        }
        let rows = CloudSync.dailyRows(LocalSnapshot(sessions: [], messages: [msg("gemini-a", 10), msg("gemini-a", 5), msg("gemini-b", 7)]))
        XCTAssertEqual(rows.count, 2)
        let a = rows.first { ($0.payload["session_id"] as? String) == "gemini-a" }
        XCTAssertEqual(a?.payload["tokens_out"] as? Int, 15)
        XCTAssertEqual(a?.payload["requests"] as? Int, 2)
    }

    func testOverviewDecodesWindowsDeviceAndLiveThroughput() throws {
        let json = """
        {
          "usage": [
            {"device_id":"win-1","device_name":"Windows PC","provider":"gemini","account_key":"\(String(repeating: "c", count: 64))","account_name":"win.acct","plan":"Pro","fetched_at":1796640000000,"limits":[{"kind":"session","percent":25}]}
          ],
          "today": {"day":"2026-12-07","tokens_in":100,"tokens_out":50,"requests":3},
          "devices": [
            {"id":"mac-1","kind":"mac","name":"MacBook","online":true},
            {"id":"win-1","kind":"windows","name":"Windows PC","online":true}
          ],
          "throughput": [
            {"device_id":"win-1","device_name":"Windows PC","device_kind":"windows","updated_at":1796640000000,"total_speed":180,"generating":1,"tools":0,"by_source":{"gemini":180},"samples":[[1796639998000,150,30]]}
          ]
        }
        """
        let overview = try JSONDecoder().decode(SharedOverview.self, from: Data(json.utf8))
        XCTAssertEqual(overview.devices.count, 2)
        XCTAssertEqual(overview.devices[1].kind, "windows")
        XCTAssertEqual(overview.throughput?.count, 1)
        XCTAssertEqual(overview.throughput?.first?.total_speed, 180)
        XCTAssertEqual(overview.throughput?.first?.sourceSpeed(.gemini), 180)
    }
}
