import Foundation
import XCTest
@testable import Quotlet

final class LiveQuotaTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    private func date(_ iso: String) throws -> Date {
        try XCTUnwrap(Clix.parseISODate(iso))
    }

    func testBuildsContractBSnapshotWithClaudeEstimateCodexAndAgyConversion() throws {
        let tOfficial1 = try date("2026-12-11T11:45:00+08:00")
        let tOfficial2 = try date("2026-12-11T11:55:00+08:00")
        let now = try date("2026-12-11T12:00:00+08:00")
        let fiveHourReset = try date("2026-12-11T15:00:00+08:00")
        let sevenDayReset = try date("2026-12-15T09:00:00+08:00")

        // 1. 构造经过校准的 ClaudeQuotaEstimator：2000 tokens 推进 2% -> 新增 3500 tokens 推进 3.5%（38% -> 41.5%）
        let snap1 = UsageSnapshot(
            limits: [
                LimitItem(id: "s", kind: "session", title: "5h", percent: 36, severity: nil, resetsAt: fiveHourReset),
                LimitItem(id: "w", kind: "weekly_all", title: "week", percent: 62, severity: nil, resetsAt: sevenDayReset),
            ],
            breakdown: [], breakdownStart: nil, extra: nil, plan: "max"
        )
        let snap2 = UsageSnapshot(
            limits: [
                LimitItem(id: "s", kind: "session", title: "5h", percent: 38, severity: nil, resetsAt: fiveHourReset),
                LimitItem(id: "w", kind: "weekly_all", title: "week", percent: 62, severity: nil, resetsAt: sevenDayReset),
            ],
            breakdown: [], breakdownStart: nil, extra: nil, plan: "max"
        )
        let msgCal = MessageUsage(
            ts: try date("2026-12-11T11:50:00+08:00"),
            model: "claude-opus-4-6",
            tokens: TokenCount(input: 1000, output: 1000, cacheRead: 0, cacheWrite: 0),
            project: "quotlet",
            source: .claude,
            duration: nil,
            isFinal: true,
            sessionId: "s1"
        )
        let msgNew = MessageUsage(
            ts: try date("2026-12-11T11:58:00+08:00"),
            model: "claude-opus-4-6",
            tokens: TokenCount(input: 2000, output: 1500, cacheRead: 0, cacheWrite: 0),
            project: "quotlet",
            source: .claude,
            duration: nil,
            isFinal: true,
            sessionId: "s1"
        )
        var estimator = ClaudeQuotaEstimator()
        estimator.observe(snap1, at: tOfficial1, messages: [])
        estimator.observe(snap2, at: tOfficial2, messages: [msgCal])
        let displayedClaude = estimator.display(snap2, messages: [msgCal, msgNew], now: now)

        let claudeAccounts: [Clix.ClaudeAccount] = [
            Clix.ClaudeAccount(profile: "default", email: "Someone@Example.com", plan: "max",
                               observedAt: tOfficial2, limits: snap2.limits, error: nil,
                               snapshot: snap2, lastSuccessAt: tOfficial2),
            Clix.ClaudeAccount(profile: "work", email: "work@example.com", plan: "pro",
                               observedAt: tOfficial2,
                               limits: [LimitItem(id: "s2", kind: "session", title: "5h", percent: 15, severity: nil, resetsAt: fiveHourReset)],
                               error: nil, lastSuccessAt: tOfficial2),
        ]

        // 2. Codex 主账号
        let codexMain = CodexLimits(
            plan: "plus",
            primary: .init(percent: 24, minutes: 300, resetsAt: fiveHourReset),
            secondary: .init(percent: 51, minutes: 10080, resetsAt: sevenDayReset),
            observedAt: tOfficial2
        )
        let codexAccounts: [Clix.CodexAccount] = [
            Clix.CodexAccount(profile: "default", email: "codex@example.com", plan: "plus",
                              observedAt: tOfficial2, codexLimits: codexMain, error: nil)
        ]

        // 3. agy（Gemini）：原始是 remainingFraction（剩余 0.65 -> 已用 35%；第三方 Claude/GPT 桶应过滤）
        let gemAccount = try XCTUnwrap(GeminiAccount(email: "GeminiUser@gmail.com"))
        let gemLimits = GeminiLimits(
            plan: "Ultra",
            buckets: [
                .init(id: "gemini-5h", groupName: "Gemini Models", displayName: "Five Hour",
                      window: "5h", remainingFraction: 0.65, resetTime: fiveHourReset),
                .init(id: "gemini-weekly", groupName: "Gemini Models", displayName: "Weekly",
                      window: "weekly", remainingFraction: 0.20, resetTime: sevenDayReset),
                .init(id: "3p-5h", groupName: "Claude and GPT models", displayName: "3P",
                      window: "5h", remainingFraction: 0.10, resetTime: fiveHourReset),
            ],
            observedAt: tOfficial2,
            account: gemAccount
        )
        let geminiQuota = GeminiQuotaRead(
            accounts: [gemLimits],
            activeKey: gemAccount.key,
            profileByKey: [gemAccount.key: "alex"]
        )

        let accounts = LiveQuotaBuilder.buildAccounts(
            claudeDisplayed: displayedClaude,
            claudeOfficial: snap2,
            claudeOfficialAt: tOfficial2,
            claudeClixAccounts: claudeAccounts,
            codexMainLimits: codexMain,
            codexClixAccounts: codexAccounts,
            geminiQuota: geminiQuota,
            now: now,
            timeZone: tz
        )

        let snapshot = LiveQuotaBuilder.makeSnapshot(
            accounts: accounts,
            generatedAt: now,
            version: "0.13.0",
            timeZone: tz
        )
        let encoded = try LiveQuotaBuilder.encode(snapshot)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])

        XCTAssertEqual(json["schema"] as? Int, 1)
        XCTAssertEqual(json["generated_at"] as? String, "2026-12-11T12:00:00+08:00")
        XCTAssertEqual(json["quotlet_version"] as? String, "0.13.0")

        let decoded = try JSONDecoder().decode(LiveQuotaSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.accounts.count, 4)

        // Claude 主账号：five_hour 估算为 41.5%（官方 38%），seven_day 未估算 62%
        let claudeMain = try XCTUnwrap(decoded.accounts.first { $0.tool == "claude" && $0.profile == "default" })
        XCTAssertEqual(claudeMain.email, "someone@example.com")
        XCTAssertEqual(claudeMain.plan, "max")
        XCTAssertEqual(claudeMain.windows.count, 2)

        let w5h = try XCTUnwrap(claudeMain.windows.first { $0.id == "five_hour" })
        XCTAssertEqual(w5h.usedPercent, 41.5, accuracy: 0.01)
        XCTAssertTrue(w5h.estimated)
        XCTAssertEqual(w5h.officialUsedPercent, 38.0, accuracy: 0.01)
        XCTAssertEqual(w5h.officialAt, "2026-12-11T11:55:00+08:00")
        XCTAssertEqual(w5h.resetsAt, "2026-12-11T15:00:00+08:00")

        let w7d = try XCTUnwrap(claudeMain.windows.first { $0.id == "seven_day" })
        XCTAssertEqual(w7d.usedPercent, 62.0, accuracy: 0.01)
        XCTAssertFalse(w7d.estimated)
        XCTAssertEqual(w7d.officialUsedPercent, 62.0, accuracy: 0.01)

        // Claude 额外账号
        let claudeWork = try XCTUnwrap(decoded.accounts.first { $0.tool == "claude" && $0.profile == "work" })
        XCTAssertEqual(claudeWork.email, "work@example.com")
        XCTAssertEqual(claudeWork.windows.first?.usedPercent, 15.0)
        XCTAssertEqual(claudeWork.windows.first?.estimated, false)

        // Codex
        let codexAcc = try XCTUnwrap(decoded.accounts.first { $0.tool == "codex" })
        XCTAssertEqual(codexAcc.email, "codex@example.com")
        XCTAssertEqual(codexAcc.windows.map(\.id), ["five_hour", "seven_day"])
        XCTAssertEqual(codexAcc.windows[0].usedPercent, 24.0)
        XCTAssertEqual(codexAcc.windows[1].usedPercent, 51.0)

        // agy：remaining 0.65 -> used 35.0，remaining 0.20 -> used 80.0，且过滤 3p 桶
        let agyAcc = try XCTUnwrap(decoded.accounts.first { $0.tool == "agy" })
        XCTAssertEqual(agyAcc.email, "geminiuser@gmail.com")
        XCTAssertEqual(agyAcc.profile, "alex")
        XCTAssertEqual(agyAcc.plan, "Ultra")
        XCTAssertEqual(agyAcc.windows.map(\.id), ["five_hour", "seven_day"])
        XCTAssertEqual(agyAcc.windows[0].usedPercent, 35.0, accuracy: 0.01)
        XCTAssertEqual(agyAcc.windows[1].usedPercent, 80.0, accuracy: 0.01)
    }

    @MainActor
    func testExporterWritesAtomicallyDeduplicatesUnchangedAndThrottlesAt10Seconds() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotlet-live-quota-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fileURL = tmp.appendingPathComponent("live-quota.json")

        let exporter = LiveQuotaExporter(
            fileURL: fileURL,
            minInterval: 10,
            versionProvider: { "0.13.0" },
            timeZone: tz,
            scheduleFlushEnabled: false,
            readOnlyProvider: { false }
        )

        let t0 = try date("2026-12-11T12:00:00+08:00")
        let accountA = LiveQuotaSnapshot.Account(
            tool: "claude", email: "a@example.com", profile: "default", plan: "max",
            windows: [.init(id: "five_hour", usedPercent: 40, resetsAt: nil,
                            estimated: false, officialUsedPercent: 40, officialAt: nil)]
        )
        let accountB = LiveQuotaSnapshot.Account(
            tool: "claude", email: "a@example.com", profile: "default", plan: "max",
            windows: [.init(id: "five_hour", usedPercent: 41.5, resetsAt: nil,
                            estimated: true, officialUsedPercent: 40, officialAt: nil)]
        )

        // 空数据且未写过 -> 不写空文件
        XCTAssertFalse(exporter.update(accounts: [], now: t0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        // 首次有效数据 -> 立即原子写入
        XCTAssertTrue(exporter.update(accounts: [accountA], now: t0))
        let firstData = try Data(contentsOf: fileURL)
        let firstSnap = try JSONDecoder().decode(LiveQuotaSnapshot.self, from: firstData)
        XCTAssertEqual(firstSnap.accounts, [accountA])
        XCTAssertEqual(firstSnap.generatedAt, "2026-12-11T12:00:00+08:00")

        // 15 秒后内容完全没变 -> 不重写
        XCTAssertFalse(exporter.update(accounts: [accountA], now: t0.addingTimeInterval(15)))
        XCTAssertEqual(try Data(contentsOf: fileURL), firstData)

        // 仅过 5 秒内容变了 -> 受 10 秒节流限制不立即写
        XCTAssertFalse(exporter.update(accounts: [accountB], now: t0.addingTimeInterval(5)))
        XCTAssertEqual(try Data(contentsOf: fileURL), firstData)

        // 满 10 秒后内容有变化 -> 立即写出最新快照
        XCTAssertTrue(exporter.update(accounts: [accountB], now: t0.addingTimeInterval(10)))
        let secondData = try Data(contentsOf: fileURL)
        let secondSnap = try JSONDecoder().decode(LiveQuotaSnapshot.self, from: secondData)
        XCTAssertEqual(secondSnap.accounts, [accountB])
        XCTAssertEqual(secondSnap.generatedAt, "2026-12-11T12:00:10+08:00")
    }

    func testAgyIdentityPrefersDeskCLIDataAndFallsBackToLocalService() throws {
        let tClix = try date("2026-12-11T12:05:00+08:00")
        let tNewerCache = try date("2026-12-11T12:08:00+08:00")
        let now = try date("2026-12-11T12:10:00+08:00")
        let reset5h = try date("2026-12-11T16:45:00+08:00")
        let reset7d = try date("2026-12-15T10:46:00+08:00")

        // 1. 构造 desk-cli usage agy --json：
        //    - zhuli 有大写邮箱与完整 usage（时间较旧：12:05）
        //    - luotao 有大写邮箱与 profile，但本次 usage 为空（仍应保留 email/profile 映射）
        let zhuliUsage: [String: Any] = [
            "status": "SUCCESS",
            "command": [
                "name": "usage",
                "data": [
                    "groups": [[
                        "name": "Gemini Models",
                        "buckets": [
                            ["id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h",
                             "remaining_fraction": 0.80, "reset_time": "2026-12-11T08:45:00Z"],
                            ["id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly",
                             "remaining_fraction": 0.50, "reset_time": "2026-12-15T02:46:00Z"],
                        ]
                    ]]
                ]
            ]
        ]
        let report: [String: Any] = [
            "clix_version": 1,
            "desk_cli": true,
            "usage_schema": 2,
            "agy": [
                "keychain_profile": "zhuli",
                "accounts": [
                    [
                        "profile": "zhuli",
                        "email": "JuliaZhu1517@Gmail.com",
                        "observed_at": "2026-12-11T04:05:00Z",
                        "last_success_at": "2026-12-11T04:05:00Z",
                        "usage": zhuliUsage,
                        "error": NSNull(),
                    ],
                    [
                        "profile": "luotao",
                        "email": "TluoLoveBruce@Gmail.com",
                        "observed_at": NSNull(),
                        "usage": NSNull(),
                        "error": "暂时不可用",
                    ],
                ]
            ]
        ]
        let clixRead = try XCTUnwrap(GeminiAPI.parseClixAgyReport(from: JSONSerialization.data(withJSONObject: report)))
        let zhuliCanonical = try XCTUnwrap(GeminiAccount(email: "juliazhu1517@gmail.com"))
        let luotaoCanonical = try XCTUnwrap(GeminiAccount(email: "tluolovebruce@gmail.com"))
        XCTAssertEqual(clixRead.emailByKey[zhuliCanonical.key], "juliazhu1517@gmail.com")
        XCTAssertEqual(clixRead.profileByKey[zhuliCanonical.key], "zhuli")
        XCTAssertEqual(clixRead.emailByKey[luotaoCanonical.key], "tluolovebruce@gmail.com")
        XCTAssertEqual(clixRead.profileByKey[luotaoCanonical.key], "luotao")

        // 2. 模拟老版本磁盘缓存：zhuli 与 luotao 都没有 accountEmail，且 zhuli 的缓存时间(12:08)比 desk-cli(12:05)更新
        let cachedZhuli = GeminiLimits(
            plan: "Pro",
            buckets: [
                .init(id: "gemini-5h", groupName: "Gemini Models", displayName: "5h",
                      window: "5h", remainingFraction: 0.85, resetTime: reset5h),
            ],
            observedAt: tNewerCache,
            account: GeminiAccount(key: zhuliCanonical.key, name: zhuliCanonical.name, email: nil)
        )
        let cachedLuotao = GeminiLimits(
            plan: "Pro",
            buckets: [
                .init(id: "gemini-weekly", groupName: "Gemini Models", displayName: "Weekly",
                      window: "weekly", remainingFraction: 0.02, resetTime: reset7d),
            ],
            observedAt: tClix,
            account: GeminiAccount(key: luotaoCanonical.key, name: luotaoCanonical.name, email: nil)
        )
        // 账号 3：不在 desk-cli 里，仅来自 Gemini 本机服务（GetUserStatus 返回含大写邮箱）
        let localOnlyAccount = try XCTUnwrap(GeminiAccount(userStatus: ["userStatus": ["email": "LocalOnly.User@Gmail.com"]]))
        let localOnlyLimits = GeminiLimits(
            plan: "Ultra",
            buckets: [
                .init(id: "gemini-5h", groupName: "Gemini Models", displayName: "5h",
                      window: "5h", remainingFraction: 0.90, resetTime: reset5h),
            ],
            observedAt: tNewerCache,
            account: localOnlyAccount
        )

        // 3. 合并较旧的 desk-cli 读数进入较新缓存：保留 12:08 的额度(15% 已用)，同时补全 email
        var mergedAccounts = [cachedZhuli, cachedLuotao, localOnlyLimits]
        for clixLimits in clixRead.accounts {
            mergedAccounts = GeminiCache.replacing(clixLimits, in: mergedAccounts)
        }
        let enriched = GeminiAPI.enrichAccountEmails(
            mergedAccounts,
            clixEmailByKey: clixRead.emailByKey,
            localAccounts: [localOnlyAccount]
        )
        XCTAssertTrue(enriched.changed)

        let quotaRead = GeminiQuotaRead(
            accounts: enriched.accounts,
            activeKey: zhuliCanonical.key,
            profileByKey: clixRead.profileByKey,
            emailByKey: clixRead.emailByKey
        )

        // 4. 构造 live-quota.json 并解码验证
        let built = LiveQuotaBuilder.buildAccounts(
            claudeDisplayed: nil,
            claudeOfficial: nil,
            claudeOfficialAt: nil,
            claudeClixAccounts: [],
            codexMainLimits: nil,
            codexClixAccounts: [],
            geminiQuota: quotaRead,
            now: now,
            timeZone: tz
        )
        let encoded = try LiveQuotaBuilder.encode(
            LiveQuotaBuilder.makeSnapshot(accounts: built, generatedAt: now, version: "0.13.0", timeZone: tz)
        )
        let decoded = try JSONDecoder().decode(LiveQuotaSnapshot.self, from: encoded)
        let agyAccounts = decoded.accounts.filter { $0.tool == "agy" }
        XCTAssertEqual(agyAccounts.count, 3)

        // zhuli：优先用 desk-cli 的小写 email 和 profile，且保留更新的 12:08 额度（15% 已用）
        let zhuli = try XCTUnwrap(agyAccounts.first { $0.email == "juliazhu1517@gmail.com" })
        XCTAssertEqual(zhuli.profile, "zhuli")
        XCTAssertEqual(zhuli.plan, "Pro")
        XCTAssertEqual(zhuli.windows.first?.usedPercent ?? -1, 15.0, accuracy: 0.01)

        // luotao：desk-cli 无 usage 但有 email/profile，仍正确补全
        let luotao = try XCTUnwrap(agyAccounts.first { $0.email == "tluolovebruce@gmail.com" })
        XCTAssertEqual(luotao.profile, "luotao")
        XCTAssertEqual(luotao.windows.first?.usedPercent ?? -1, 98.0, accuracy: 0.01)

        // localOnly：desk-cli 里对不上，回退使用 Gemini 本机服务的小写 email，profile 为 nil
        let localOnly = try XCTUnwrap(agyAccounts.first { $0.email == "localonly.user@gmail.com" })
        XCTAssertNil(localOnly.profile)
        XCTAssertEqual(localOnly.plan, "Ultra")
        XCTAssertEqual(localOnly.windows.first?.usedPercent ?? -1, 10.0, accuracy: 0.01)

        // 5. 验证 GeminiCache 持久化与恢复 profileByKey / emailByKey，重启首帧不丢身份信息
        let cacheDict = GeminiCache.encodeBundle(
            enriched.accounts,
            cliLimits: nil,
            profileByKey: quotaRead.profileByKey,
            emailByKey: quotaRead.emailByKey
        )
        let restored = GeminiCache.decodeBundle(cacheDict)
        XCTAssertEqual(restored.profileByKey[zhuliCanonical.key], "zhuli")
        XCTAssertEqual(restored.profileByKey[luotaoCanonical.key], "luotao")
        XCTAssertEqual(restored.emailByKey[zhuliCanonical.key], "juliazhu1517@gmail.com")
        XCTAssertEqual(restored.emailByKey[luotaoCanonical.key], "tluolovebruce@gmail.com")
        XCTAssertEqual(restored.accounts.first { $0.account?.key == zhuliCanonical.key }?.account?.email,
                       "juliazhu1517@gmail.com")
    }
}
