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
}
