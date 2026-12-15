import SQLite3
import XCTest
@testable import Zhiliang

final class GeminiTests: XCTestCase {
    func testGoogleAccountIdentityUsesNormalizedEmailAndDisplaysOnlyPrefix() throws {
        let account = try XCTUnwrap(GeminiAccount(userStatus: ["userStatus": ["email": " Demo.Primary@Gmail.com "]]))
        XCTAssertEqual(account.name, "demo.primary")
        XCTAssertEqual(account.key.count, 64)
        XCTAssertEqual(account, GeminiAccount(userStatus: ["userStatus": ["email": "demo.primary@gmail.com"]]))
        XCTAssertNotEqual(account.key, GeminiAccount(userStatus: ["userStatus": ["email": "demo.primary@example.com"]])?.key)
        XCTAssertNil(GeminiAccount(userStatus: ["userStatus": ["email": "unknown"]]))
    }

    func testAccountCacheRetainsBothSnapshotsAndNeverAssignsAnonymousReadingsToAnAccount() throws {
        let primary = GeminiAccount(key: "primary", name: "demo.primary")
        let secondary = GeminiAccount(key: "secondary", name: "demo.secondary")
        let now = Date(timeIntervalSince1970: 10_000)
        let legacy = try XCTUnwrap(GeminiCache.decodeAccounts(["plan": "Pro", "buckets": [], "observedAt": 9000]).first)
        XCTAssertNil(legacy.account)
        let first = GeminiLimits(plan: "Pro", buckets: [], observedAt: now, account: primary)
        let second = GeminiLimits(plan: "Pro", buckets: [], observedAt: now.addingTimeInterval(60), account: secondary)
        var stored = GeminiCache.replacing(first, in: [legacy])
        stored = GeminiCache.replacing(second, in: stored)
        let olderRead = GeminiLimits(plan: "Unknown", buckets: [], observedAt: legacy.observedAt, account: primary)
        stored = GeminiCache.replacing(olderRead, in: stored)
        stored = GeminiCache.replacing(legacy, in: stored)
        XCTAssertEqual(stored.compactMap(\.account), [secondary, primary])
        let switched = GeminiQuotaRead(accounts: stored, activeKey: primary.key)
        XCTAssertEqual(switched.primary?.account, primary)
        XCTAssertEqual(switched.primary?.plan, "Pro")
        XCTAssertNil(GeminiQuotaRead(accounts: stored, activeKey: "new-account").primary)
    }

    func testCLIOnlyInstallationAndSessionsWithoutIDEOrQuota() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-only-\(UUID().uuidString)")
        let bin = root.appendingPathComponent(".local/bin")
        let home = root.appendingPathComponent(".gemini")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let agy = bin.appendingPathComponent("agy")
        try Data("#!/bin/sh\n".utf8).write(to: agy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)
        let path = CLICapabilityProber.findExecutable(named: "agy", searchDirectories:
            CLICapabilityProber.defaultSearchDirectories(home: root.path, envPath: ""))
        XCTAssertEqual(path, agy.path)
        let installed = LocalSnapshot(sessions: [], messages: [], antigravityCLIPath: path)
        XCTAssertTrue(installed.hasAntigravityCLI)
        XCTAssertTrue(installed.hasGemini)
        XCTAssertNil(installed.geminiLimits)
        XCTAssertFalse(installed.only(.claude).hasAntigravityCLI)

        func write(_ id: String, _ text: String) throws {
            let dir = home.appendingPathComponent("antigravity-cli/brain/\(id)/.system_generated/logs")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try text.write(to: dir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
        }
        try write("complete", """
        {"type":"USER_INPUT","created_at":"2026-11-22T09:00:00Z","content":"CLI only"}
        {"type":"PLANNER_RESPONSE","created_at":"2026-11-22T09:00:05Z","model":"gemini-4-neon-high","input_tokens":1500,"output_tokens":120,"cache_read_tokens":200}
        """)
        try write("pending", """
        {"type":"USER_INPUT","created_at":"2026-11-22T09:01:00Z","content":"Waiting for a response"}
        """)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("antigravity").path))
        XCTAssertNil(GeminiAPI.activeHub(in: home))
        let files = GeminiLogs.files(modifiedAfter: .distantPast, in: home)
        XCTAssertEqual(files.count, 2)
        XCTAssertTrue(files.allSatisfy(\.isCLI))
        let parsed = files.map { GeminiLogs.parse(url: $0.url, id: $0.id, isCLI: $0.isCLI) }
        let built = GeminiLogs.build(parsed, metas: GeminiLogs.conversationMetas(in: home), cutoff: .distantPast, limits: nil)
        XCTAssertEqual(built.sessions.count, 2)
        XCTAssertEqual(built.messages.count, 1)
        XCTAssertEqual(built.messages.first?.tokens.total, 1820)
        XCTAssertTrue(built.sessions.allSatisfy { $0.sourceLabel == "Antigravity CLI" })
        let pending = try XCTUnwrap(built.sessions.first { $0.id == "gemini-pending" })
        XCTAssertEqual(pending.title, "Waiting for a response")
        XCTAssertEqual(pending.requests, 0)
        XCTAssertEqual(pending.tokens.total, 0)
        XCTAssertTrue(LocalSnapshot(sessions: built.sessions, messages: built.messages).hasAntigravityCLI)
        XCTAssertTrue(GeminiLogs.build(parsed, metas: [:], cutoff: Date(timeIntervalSince1970: 1_800_000_000), limits: nil).sessions.isEmpty)
    }

    func testDiscoversCLIHubWithoutIDEDirectory() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("agy-hub-\(UUID().uuidString)")
        let daemon = home.appendingPathComponent("antigravity-cli/daemon")
        try FileManager.default.createDirectory(at: daemon, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let data = try JSONSerialization.data(withJSONObject: [
            "pid": Int(ProcessInfo.processInfo.processIdentifier), "httpsPort": 4321,
            "httpPort": 4322, "csrfToken": "fixture-token", "lsVersion": "test",
        ])
        try data.write(to: daemon.appendingPathComponent("hub_test.json"))
        let hub = try XCTUnwrap(GeminiAPI.activeHub(in: home))
        XCTAssertEqual(hub.httpsPort, 4321)
        XCTAssertEqual(hub.httpPort, 4322)
        XCTAssertEqual(hub.csrfToken, "fixture-token")
    }

    func testGeminiProQuotaParsingOrderingAndWindows() throws {
        let now = Date(timeIntervalSince1970: 1_795_149_600) // 2026-11-20T04:40:00Z
        let jsonString = """
        {
          "response": {
            "groups": [
              {
                "displayName": "Gemini Models",
                "description": "Models within this group: Gemini 4 Neon, Gemini 4 Hydrogen, Orchestrator (Neon), Gemini 3.8 Flash",
                "buckets": [
                  {
                    "bucketId": "gemini-weekly",
                    "displayName": "Weekly Limit Remaining",
                    "window": "weekly",
                    "remainingFraction": 0.99272054,
                    "resetTime": "2026-11-27T04:39:32Z"
                  },
                  {
                    "bucketId": "gemini-5h",
                    "displayName": "Five Hour Limit Remaining",
                    "window": "5h",
                    "remainingFraction": 0.9745219,
                    "resetTime": "2026-11-20T09:39:32Z"
                  }
                ]
              },
              {
                "displayName": "Claude and GPT models",
                "buckets": [
                  {
                    "bucketId": "3p-weekly",
                    "displayName": "Weekly Limit Remaining",
                    "window": "weekly",
                    "remainingFraction": 0.75,
                    "resetTime": "2026-11-27T04:40:00Z"
                  },
                  {
                    "bucketId": "3p-5h",
                    "displayName": "Five Hour Limit Remaining",
                    "window": "5h",
                    "remainingFraction": 0.9,
                    "resetTime": "2026-11-20T09:40:00Z"
                  }
                ]
              },
              {
                "displayName": "Gemini 4 Argon",
                "buckets": [
                  {
                    "bucketId": "gemini-argon-wtu-weekly",
                    "displayName": "Gemini 4 Argon Weekly Limit",
                    "window": "weekly",
                    "remainingFraction": 1,
                    "resetTime": "2026-11-27T04:40:00Z"
                  }
                ]
              }
            ]
          }
        }
        """
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(jsonString.utf8)) as? [String: Any])
        let buckets = GeminiAPI.parseQuotaBuckets(from: root)
        XCTAssertEqual(buckets.count, 5)

        let limits = GeminiLimits(plan: "Pro", buckets: buckets, observedAt: now)
        XCTAssertEqual(limits.planTitle, "Pro")

        let items = limits.limitItems(now: now)
        XCTAssertEqual(items.count, 5)

        // 排序：Gemini 主组（5h → 周） → Gemini 4 Argon（周） → Claude / GPT（5h → 周）
        XCTAssertEqual(items.map(\.id), [
            "gemini-gemini-5h",
            "gemini-gemini-weekly",
            "gemini-gemini-argon-wtu-weekly",
            "gemini-3p-5h",
            "gemini-3p-weekly",
        ])

        // 0: Gemini 5h
        XCTAssertEqual(items[0].kind, "session")
        XCTAssertNil(items[0].scope)
        XCTAssertEqual(items[0].windowLength, 5 * 3600)
        XCTAssertEqual(items[0].percentText, "2.5%")
        XCTAssertTrue(items[0].detail?.contains("Gemini 4 Neon") == true)

        // 1: Gemini weekly
        XCTAssertEqual(items[1].kind, "weekly_all")
        XCTAssertNil(items[1].scope)
        XCTAssertEqual(items[1].windowLength, 7 * 86400)
        XCTAssertEqual(items[1].percentText, "0.7%")

        // 2: Gemini 4 Argon weekly
        XCTAssertEqual(items[2].kind, "weekly_scoped")
        XCTAssertEqual(items[2].scope, "Gemini 4 Argon")
        XCTAssertEqual(items[2].windowLength, 7 * 86400)
        XCTAssertEqual(items[2].percentText, "0%")

        // 3: Claude / GPT 5h
        XCTAssertEqual(items[3].kind, "session_scoped")
        XCTAssertEqual(items[3].scope, "Claude / GPT")
        XCTAssertEqual(items[3].windowLength, 5 * 3600)
        XCTAssertEqual(items[3].percentText, "10%")

        // 4: Claude / GPT weekly
        XCTAssertEqual(items[4].kind, "weekly_scoped")
        XCTAssertEqual(items[4].scope, "Claude / GPT")
        XCTAssertEqual(items[4].windowLength, 7 * 86400)
        XCTAssertEqual(items[4].percentText, "25%")
    }

    func testExpiredBucketResetsToZero() {
        let now = Date()
        let past = now.addingTimeInterval(-3600)
        let b = GeminiLimits.Bucket(
            id: "gemini-5h",
            groupName: "Gemini Models",
            displayName: "Five Hour Limit Remaining",
            window: "5h",
            remainingFraction: 0.2,
            resetTime: past
        )
        let items = GeminiLimits(plan: "Pro", buckets: [b], observedAt: now).limitItems(now: now)
        XCTAssertEqual(items.first?.percent, 0)
        XCTAssertNil(items.first?.resetsAt)
    }

    func testPlanParsingFromLoadCodeAssist() {
        let pro: [String: Any] = [
            "response": [
                "currentTier": ["id": "free-tier", "name": "Antigravity"],
                "paidTier": ["id": "g1-pro-tier", "name": "Google AI Pro"],
            ]
        ]
        XCTAssertEqual(GeminiLimits.parsePlan(fromLoadCodeAssist: pro), "Pro")

        let ultra: [String: Any] = [
            "response": [
                "paidTier": ["id": "g1-ultra-tier", "name": "Google AI Ultra"],
            ]
        ]
        XCTAssertEqual(GeminiLimits.parsePlan(fromLoadCodeAssist: ultra), "Ultra")

        let free: [String: Any] = [
            "response": [
                "currentTier": ["id": "free-tier", "name": "Antigravity"],
            ]
        ]
        XCTAssertEqual(GeminiLimits.parsePlan(fromLoadCodeAssist: free), "Free")
    }

    func testTranscriptDurationAndTokenParsing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("transcript.jsonl")
        let content = """
        {"step_index":0,"type":"USER_INPUT","created_at":"2026-11-20T04:00:00Z","content":"Hello Gemini"}
        {"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-11-20T04:00:01Z","model":"gemini-4-neon-high","input_tokens":2000,"cache_read_tokens":5000,"output_tokens":300,"tool_calls":[{"name":"read_file"}]}
        {"step_index":2,"type":"GENERIC","created_at":"2026-11-20T04:00:07Z","content":"file content"}
        {"step_index":3,"type":"PLANNER_RESPONSE","created_at":"2026-11-20T04:00:08Z","model":"gemini-4-neon-high","input_tokens":1000,"cache_read_tokens":8000,"output_tokens":450,"content":"Done!"}
        {"step_index":4,"type":"USER_INPUT","created_at":"2026-11-20T04:05:00Z","content":"Thanks"}
        """
        try content.write(to: file, atomically: true, encoding: .utf8)

        let parsed = GeminiLogs.parse(url: file, id: "conv-1")
        XCTAssertEqual(parsed.firstPrompt, "Hello Gemini")
        XCTAssertEqual(parsed.messages.count, 2)

        // 第一条带 tool_calls，耗时由下一条 GENERIC 的 created_at 结算：04:00:07 - 04:00:01 = 6s
        XCTAssertEqual(parsed.messages[0].tokens.input, 2000)
        XCTAssertEqual(parsed.messages[0].tokens.cacheRead, 5000)
        XCTAssertEqual(parsed.messages[0].tokens.output, 300)
        XCTAssertEqual(parsed.messages[0].duration ?? -1, 6.0, accuracy: 0.01)

        // 第二条后接 USER_INPUT（包含人工阅读等待），不计入耗时
        XCTAssertEqual(parsed.messages[1].tokens.output, 450)
        XCTAssertNil(parsed.messages[1].duration)
    }

    func testMultiToolPlannerResponseUsesLastGenericTimestampAndIgnoresLaterSystemMessage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("transcript.jsonl")
        let content = """
        {"step_index":0,"type":"USER_INPUT","created_at":"2026-12-07T10:15:00Z","content":"Write files"}
        {"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-07T10:15:03Z","model":"gemini-4-neon-high","input_tokens":2000,"output_tokens":30028,"tool_calls":[{"name":"update_steps"},{"name":"write_file"},{"name":"write_file"}]}
        {"step_index":2,"type":"GENERIC","created_at":"2026-12-07T10:15:27Z","content":"OK"}
        {"step_index":3,"type":"GENERIC","created_at":"2026-12-07T10:16:28Z","content":"Created file."}
        {"step_index":4,"type":"GENERIC","created_at":"2026-12-07T10:18:38Z","content":"Created file."}
        {"step_index":5,"type":"PLANNER_RESPONSE","created_at":"2026-12-07T10:20:00Z","model":"gemini-4-neon-high","input_tokens":1000,"output_tokens":600,"tool_calls":[{"name":"run_command"},{"name":"run_command"}]}
        {"step_index":6,"type":"GENERIC","created_at":"2026-12-07T10:20:04Z","content":"ok"}
        {"step_index":7,"type":"GENERIC","created_at":"2026-12-07T10:20:06Z","content":"running"}
        {"step_index":8,"type":"SYSTEM_MESSAGE","created_at":"2026-12-07T10:20:26Z","content":"background done"}
        {"step_index":9,"type":"PLANNER_RESPONSE","created_at":"2026-12-07T10:21:00Z","model":"gemini-4-neon-high","input_tokens":1000,"output_tokens":400,"tool_calls":[{"name":"read_file"},{"name":"read_file"},{"name":"read_file"}]}
        {"step_index":10,"type":"GENERIC","created_at":"2026-12-07T10:21:03Z","content":"f1"}
        {"step_index":11,"type":"GENERIC","created_at":"2026-12-07T10:21:08Z","content":"f2"}
        {"step_index":12,"type":"SYSTEM_MESSAGE","created_at":"2026-12-07T10:21:30Z","content":"late notice"}
        {"step_index":13,"type":"USER_INPUT","created_at":"2026-12-07T10:21:40Z","content":"next"}
        {"step_index":14,"type":"PLANNER_RESPONSE","created_at":"2026-12-07T10:22:00Z","model":"gemini-4-neon-high","input_tokens":500,"output_tokens":200,"tool_calls":[{"name":"run_command"}]}
        {"step_index":15,"type":"ERROR_MESSAGE","created_at":"2026-12-07T10:22:05Z","content":"failed"}
        {"step_index":16,"type":"PLANNER_RESPONSE","created_at":"2026-12-07T10:23:00Z","model":"gemini-4-neon-high","input_tokens":500,"output_tokens":500,"tool_calls":[{"name":"write_file"},{"name":"write_file"}]}
        {"step_index":17,"type":"GENERIC","created_at":"2026-12-07T10:23:10Z","content":"first"}
        {"step_index":18,"type":"GENERIC","created_at":"2026-12-07T10:40:00Z","content":"too late"}
        """
        try content.write(to: file, atomically: true, encoding: .utf8)

        let parsed = GeminiLogs.parse(url: file, id: "conv-multi-tool")
        XCTAssertEqual(parsed.messages.count, 5)

        // 1) 3 个工具流式输出：结束时间应取第 3 条 GENERIC（10:18:38 - 10:15:03 = 215s），而不是首条 24s
        XCTAssertEqual(parsed.messages[0].duration ?? -1, 215.0, accuracy: 0.01)
        XCTAssertEqual(parsed.messages[0].ts, SessionScanner.date("2026-12-07T10:18:38Z"))

        // 2) 2 个工具已收齐 GENERIC（6s），20 秒后的后台任务 SYSTEM_MESSAGE 不能拉长耗时
        XCTAssertEqual(parsed.messages[1].duration ?? -1, 6.0, accuracy: 0.01)
        XCTAssertEqual(parsed.messages[1].ts, SessionScanner.date("2026-12-07T10:20:06Z"))

        // 3) 预期 3 个工具但只收到 2 个 GENERIC：后续 SYSTEM_MESSAGE 同样不能污染耗时
        XCTAssertEqual(parsed.messages[2].duration ?? -1, 8.0, accuracy: 0.01)
        XCTAssertEqual(parsed.messages[2].ts, SessionScanner.date("2026-12-07T10:21:08Z"))

        // 4) 未收到任何 GENERIC 直接报错时，回退使用 ERROR_MESSAGE 的时间结算
        XCTAssertEqual(parsed.messages[3].duration ?? -1, 5.0, accuracy: 0.01)

        // 5) 后续 GENERIC 超出合理耗时上限（>900s）时应清空耗时，不能保留前一个工具的虚假短耗时
        XCTAssertNil(parsed.messages[4].duration)
        XCTAssertEqual(parsed.messages[4].ts, SessionScanner.date("2026-12-07T10:23:00Z"))
    }

    func testAdviceRecommendsGeminiWhenClaudeAndCodexAreTight() {
        let now = Date()
        let reset = now.addingTimeInterval(3600)
        let claude = [
            LimitItem(id: "c-5h", kind: "session", title: "5h", percent: 50, severity: nil, resetsAt: reset),
            LimitItem(id: "c-wk", kind: "weekly_all", title: "wk", percent: 99, severity: nil, resetsAt: reset),
        ]
        let codex = [
            LimitItem(id: "x-5h", kind: "session", title: "5h", percent: 67, severity: nil, resetsAt: reset),
            LimitItem(id: "x-wk", kind: "weekly_all", title: "wk", percent: 98, severity: nil, resetsAt: reset),
        ]
        let gemini = [
            LimitItem(id: "g-5h", kind: "session", title: "5h", percent: 2.5, severity: nil, resetsAt: reset,
                      isEstimated: true),
            LimitItem(id: "g-wk", kind: "weekly_all", title: "wk", percent: 0.7, severity: nil, resetsAt: reset),
        ]
        let advice = Advice.make(claude: claude, codex: codex, gemini: gemini, now: now, threshold: 90)
        XCTAssertNotNil(advice)
        XCTAssertTrue(advice?.title.contains("Gemini") == true)
        XCTAssertTrue(advice?.badge.contains("97.5%") == true)
        XCTAssertFalse(advice?.badge.contains("≈") == true)
        XCTAssertTrue(advice?.reason.contains("Claude") == true)
        XCTAssertTrue(advice?.reason.contains("Codex") == true)
    }

    func testGeminiModelNameFormatting() {
        XCTAssertEqual(Fmt.modelName("gemini-4-neon-high"), "Gemini 4 Neon (High)")
        XCTAssertEqual(Fmt.modelName("gemini-3.8-flash-high"), "Gemini 3.8 Flash (High)")
        XCTAssertEqual(Fmt.modelName("gemini-2.5-pro"), "Gemini 2.5 Pro")
    }

    func testGeminiPricingCalculation() {
        let tokens = TokenCount(input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheWrite: 0)
        let cost = Pricing.cost(model: "gemini-3.8-flash-high", tokens: tokens)
        XCTAssertNotNil(cost)
        if let cost {
            XCTAssertEqual(cost, 0.39375, accuracy: 0.0001)
        }
        // Gemini 4 Neon / Carbon / Hydrogen 已公开官方 API 定价
        XCTAssertEqual(Pricing.cost(model: "gemini-4-neon-high", tokens: tokens) ?? 0, 18.15, accuracy: 0.0001)
        XCTAssertEqual(Pricing.cost(model: "gemini-4-carbon-high", tokens: tokens) ?? 0, 24.20, accuracy: 0.0001)
        XCTAssertEqual(Pricing.cost(model: "gemini-4-hydrogen", tokens: tokens) ?? 0, 9.075, accuracy: 0.0001)
        // 未公开定价的未知代号不估算价格
        XCTAssertNil(Pricing.cost(model: "gemini-unknown-preview", tokens: tokens))
    }

    func testScansBothAntigravityIDEAndCLIDirectoriesAndWALMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func writeTranscript(appDir: String, id: String, prompt: String, ts: String) throws -> URL {
            let logDir = root.appendingPathComponent("\(appDir)/brain/\(id)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            let file = logDir.appendingPathComponent("transcript.jsonl")
            let content = """
            {"step_index":0,"type":"USER_INPUT","created_at":"\(ts)","content":"\(prompt)"}
            {"step_index":1,"type":"PLANNER_RESPONSE","created_at":"\(ts)","model":"gemini-4-neon-high","input_tokens":1500,"cache_read_tokens":200,"output_tokens":120,"content":"OK"}
            """
            try content.write(to: file, atomically: true, encoding: .utf8)
            return file
        }

        _ = try writeTranscript(
            appDir: "antigravity",
            id: "ide-conv-1",
            prompt: "<USER_REQUEST>\\nIDE 会话\\n</USER_REQUEST>\\n<ADDITIONAL_METADATA>meta</ADDITIONAL_METADATA>",
            ts: "2026-11-21T09:00:00Z"
        )
        _ = try writeTranscript(
            appDir: "antigravity-cli",
            id: "cli-conv-1",
            prompt: "<USER_REQUEST>\\n阅读一下这个项目\\n</USER_REQUEST>\\n<ADDITIONAL_METADATA>meta</ADDITIONAL_METADATA>",
            ts: "2026-11-21T09:37:15Z"
        )
        _ = try writeTranscript(
            appDir: "antigravity-cli",
            id: "cli-conv-untitled",
            prompt: "<USER_REQUEST>\\nReply with exactly: AGY_OK\\n</USER_REQUEST>\\n<ADDITIONAL_METADATA>meta</ADDITIONAL_METADATA>",
            ts: "2026-11-21T09:40:00Z"
        )

        // 在 antigravity-cli 的 SQLite 库中启用 WAL 并写入一条记录（保持打开连接以验证未 checkpoint 时也能读取）
        let cliDBPath = root.appendingPathComponent("antigravity-cli/conversation_summaries.db")
        var writerDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(cliDBPath.path, &writerDB), SQLITE_OK)
        defer { if let writerDB { sqlite3_close(writerDB) } }
        let initSQL = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, title text, workspace_uris text);
        INSERT INTO conversation_summaries VALUES ('cli-conv-1', '阅读项目文档', '["file:///Users/dev/Code/sample-asr"]');
        INSERT INTO conversation_summaries VALUES ('cli-conv-untitled', '', '["file:///Users/dev/Code/zhiliang"]');
        """
        XCTAssertEqual(sqlite3_exec(writerDB, initSQL, nil, nil, nil), SQLITE_OK)

        let files = GeminiLogs.files(modifiedAfter: Date.distantPast, in: root)
        XCTAssertEqual(files.count, 3)

        let byId = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
        XCTAssertEqual(byId["ide-conv-1"]?.isCLI, false)
        XCTAssertEqual(byId["cli-conv-1"]?.isCLI, true)
        XCTAssertEqual(byId["cli-conv-untitled"]?.isCLI, true)

        let metas = GeminiLogs.conversationMetas(in: root)
        XCTAssertEqual(metas["cli-conv-1"]?.title, "阅读项目文档")
        XCTAssertEqual(metas["cli-conv-1"]?.project, "sample-asr")
        XCTAssertEqual(metas["cli-conv-1"]?.cwd, "/Users/dev/Code/sample-asr")

        let parsed = files.map { GeminiLogs.parse(url: $0.url, id: $0.id, isCLI: $0.isCLI) }
        let built = GeminiLogs.build(parsed, metas: metas, cutoff: Date.distantPast, limits: nil)
        XCTAssertEqual(built.sessions.count, 3)

        let sessionsById = Dictionary(uniqueKeysWithValues: built.sessions.map { ($0.id, $0) })
        XCTAssertEqual(sessionsById["gemini-cli-conv-1"]?.title, "阅读项目文档")
        XCTAssertEqual(sessionsById["gemini-cli-conv-1"]?.project, "sample-asr")
        XCTAssertEqual(sessionsById["gemini-cli-conv-1"]?.isAntigravityCLI, true)
        XCTAssertEqual(sessionsById["gemini-cli-conv-1"]?.sourceLabel, "Antigravity CLI")

        // 数据库 title 为空时，回退标题应自动剥离 <USER_REQUEST> 标签
        XCTAssertEqual(sessionsById["gemini-cli-conv-untitled"]?.title, "Reply with exactly: AGY_OK")
        XCTAssertEqual(sessionsById["gemini-cli-conv-untitled"]?.sourceLabel, "Antigravity CLI")
        XCTAssertEqual(sessionsById["gemini-ide-conv-1"]?.title, "IDE 会话")
        XCTAssertEqual(sessionsById["gemini-ide-conv-1"]?.isAntigravityCLI, false)
        XCTAssertEqual(sessionsById["gemini-ide-conv-1"]?.sourceLabel, "Gemini")
    }

    func testGeminiTranscriptTracksLiveActivityPhases() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("transcript.jsonl")
        let generating = """
        {"step_index":0,"type":"USER_INPUT","created_at":"2026-11-21T09:00:00Z","content":"Hi"}
        """
        try generating.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GeminiLogs.parse(url: file, id: "conv-live", isCLI: true).activity?.phase, .generating)

        let tools = generating + "\n" + """
        {"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-11-21T09:00:02Z","model":"gemini-4-neon-high","input_tokens":500,"output_tokens":50,"tool_calls":[{"name":"run_command"}]}
        """
        try tools.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GeminiLogs.parse(url: file, id: "conv-live", isCLI: true).activity?.phase, .tools)

        let afterTool = tools + "\n" + """
        {"step_index":2,"type":"GENERIC","created_at":"2026-11-21T09:00:05Z","content":"ok"}
        """
        try afterTool.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GeminiLogs.parse(url: file, id: "conv-live", isCLI: true).activity?.phase, .generating)

        let done = afterTool + "\n" + """
        {"step_index":3,"type":"PLANNER_RESPONSE","created_at":"2026-11-21T09:00:09Z","model":"gemini-4-neon-high","input_tokens":800,"output_tokens":100,"content":"All set"}
        """
        try done.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GeminiLogs.parse(url: file, id: "conv-live", isCLI: true).activity?.phase, .idle)
    }

    func testParsesAgyUsageJSONAndFiltersEpochResetTime() throws {
        let now = Date(timeIntervalSince1970: 1_796_622_000) // 2026-12-07T05:40:00Z
        let json = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "description": "Models within this group: Gemini 4 Neon, Gemini 4 Carbon",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.9508,
                      "reset_time": "2026-12-13T11:52:36Z"
                    },
                    {
                      "id": "gemini-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 0.8504,
                      "reset_time": "2026-12-07T10:03:51Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "3p-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.5,
                      "reset_time": "2026-12-11T04:11:34Z"
                    },
                    {
                      "id": "3p-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 1,
                      "reset_time": "1970-01-01T00:00:00Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """
        let buckets = GeminiAPI.parseCLIQuotaBuckets(from: Data(json.utf8))
        XCTAssertEqual(buckets.count, 4)

        let limits = GeminiLimits(plan: "Pro", buckets: buckets, observedAt: now).limitItems(now: now)
        XCTAssertEqual(limits.map(\.id), ["gemini-gemini-5h", "gemini-gemini-weekly", "gemini-3p-5h", "gemini-3p-weekly"])
        XCTAssertEqual(limits[0].kind, "session")
        XCTAssertEqual(limits[0].percent, 15.0, accuracy: 0.1)
        XCTAssertNotNil(limits[0].resetsAt)
        XCTAssertEqual(limits[1].kind, "weekly_all")
        XCTAssertEqual(limits[1].percent, 4.9, accuracy: 0.1)
        XCTAssertEqual(limits[2].scope, "Claude / GPT")
        XCTAssertEqual(limits[2].percent, 0)
        XCTAssertNil(limits[2].resetsAt) // 1970-01-01T00:00:00Z must not be treated as a real reset time
        XCTAssertEqual(limits[3].scope, "Claude / GPT")
        XCTAssertEqual(limits[3].percent, 50.0, accuracy: 0.1)

        // 无活跃桌面端 hub 时，更新的 CLI 实时额度应优先于过期的缓存账号
        let account = GeminiAccount(key: "acct-1", name: "alexanderwhite")
        let staleCached = GeminiLimits(plan: "Pro", buckets: [], observedAt: now.addingTimeInterval(-172_800), account: account)
        let freshCLI = GeminiLimits(plan: "Pro", buckets: buckets, observedAt: now, account: nil)
        let readNoHub = GeminiQuotaRead(accounts: [staleCached], activeKey: nil, cliLimits: freshCLI)
        XCTAssertEqual(readNoHub.primary?.observedAt, now)
        XCTAssertEqual(readNoHub.primary?.buckets.count, 4)

        // 有活跃桌面端 hub 时，仍按 activeKey 匹配对应账号
        let readWithHub = GeminiQuotaRead(accounts: [staleCached], activeKey: account.key, cliLimits: freshCLI)
        XCTAssertEqual(readWithHub.primary?.account, account)
    }

    func testCLILogAuthParsingDetectsAccountSwitchAndLatestLogEntry() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let ref = cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 18, minute: 30))!

        let log = """
        I1207 17:02:03.642340     213 server_oauth.go:221] applyAuthResult: email=second.user@gmail.com, authMethod=consumer, quotaProject=
        I1207 18:17:02.404413   77222 server_oauth.go:221] applyAuthResult: email=First.User@gmail.com, authMethod=consumer, quotaProject=
        """
        let parsed = try XCTUnwrap(GeminiAPI.parseCLILogAuth(from: log, referenceDate: ref, calendar: cal))
        XCTAssertEqual(parsed.account.name, "first.user")
        XCTAssertEqual(parsed.account, GeminiAccount(email: "first.user@gmail.com"))
        let at = try XCTUnwrap(parsed.at)
        XCTAssertEqual(cal.component(.hour, from: at), 18)
        XCTAssertEqual(cal.component(.minute, from: at), 17)
        XCTAssertEqual(cal.component(.second, from: at), 2)

        // 仅含 OAuth 成功行时也能识别账号
        let fallbackLog = "I1207 18:21:08.127308 1 server_oauth.go:226] OAuth: authenticated successfully as fallback.user@gmail.com\n"
        let fallback = try XCTUnwrap(GeminiAPI.parseCLILogAuth(from: fallbackLog, referenceDate: ref, calendar: cal))
        XCTAssertEqual(fallback.account.name, "fallback.user")

        // 跨年边界（1 月读取去年 12 月日志）应回退一年
        let janRef = cal.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 9, minute: 0))!
        let decLog = "I1231 23:55:00.000000 1 server_oauth.go:221] applyAuthResult: email=year.end@gmail.com, authMethod=consumer\n"
        let decParsed = try XCTUnwrap(GeminiAPI.parseCLILogAuth(from: decLog, referenceDate: janRef, calendar: cal))
        XCTAssertEqual(cal.component(.year, from: try XCTUnwrap(decParsed.at)), 2026)

        // 多日志并存：旧会话持续运行导致文件 mtime 更新，仍应按日志内最新认证时间戳选择新账号
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("agy-cli-auth-\(UUID().uuidString)")
        let logDir = home.appendingPathComponent("antigravity-cli/log")
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let oldSession = logDir.appendingPathComponent("cli-20261207_170137.log")
        let newSession = logDir.appendingPathComponent("cli-20261207_181803.log")
        try "I1207 17:01:38.841380 33 server_oauth.go:221] applyAuthResult: email=ide.old@gmail.com, authMethod=consumer\n"
            .write(to: oldSession, atomically: true, encoding: .utf8)
        try "I1207 18:18:03.167970 311 server_oauth.go:221] applyAuthResult: email=cli.new@gmail.com, authMethod=consumer\n"
            .write(to: newSession, atomically: true, encoding: .utf8)
        // 故意把旧会话的 mtime 设得比新会话更新，模拟长驻旧终端继续输出日志
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: newSession.path)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: oldSession.path)

        let latest = try XCTUnwrap(GeminiAPI.latestCLILogAuth(in: home))
        XCTAssertEqual(latest.account.name, "cli.new")
    }

    func testResolveActiveKeyPrefersRecentlyActiveClientBetweenIDEAndCLI() throws {
        let ide = try XCTUnwrap(GeminiAccount(email: "ide.account@gmail.com"))
        let cli = try XCTUnwrap(GeminiAccount(email: "cli.account@gmail.com"))
        let t1 = Date(timeIntervalSince1970: 1_796_630_000)
        let t2 = t1.addingTimeInterval(600)

        // CLI 更新（用户在 CLI 切号/对话，IDE 停留在旧账号）→ 选 CLI 账号
        XCTAssertEqual(GeminiAPI.resolveActiveKey(hubAccount: ide, cliAccount: cli, ideActivityAt: t1, cliActivityAt: t2), cli.key)
        XCTAssertEqual(GeminiAPI.resolveActiveKey(hubAccount: ide, cliAccount: cli, ideActivityAt: nil, cliActivityAt: t2), cli.key)
        // IDE 更新 → 选 IDE 账号
        XCTAssertEqual(GeminiAPI.resolveActiveKey(hubAccount: ide, cliAccount: cli, ideActivityAt: t2, cliActivityAt: t1), ide.key)
        // 无时间戳差异时默认保持 IDE hub 账号
        XCTAssertEqual(GeminiAPI.resolveActiveKey(hubAccount: ide, cliAccount: cli, ideActivityAt: t1, cliActivityAt: t1), ide.key)
        XCTAssertEqual(GeminiAPI.resolveActiveKey(hubAccount: ide, cliAccount: cli, ideActivityAt: nil, cliActivityAt: nil), ide.key)
        // 仅 CLI 运行（IDE 关闭）→ 选 CLI 账号
        XCTAssertEqual(GeminiAPI.resolveActiveKey(hubAccount: nil, cliAccount: cli, ideActivityAt: t2, cliActivityAt: t1), cli.key)
        // 仅 IDE 运行 → 选 IDE 账号
        XCTAssertEqual(GeminiAPI.resolveActiveKey(hubAccount: ide, cliAccount: nil, ideActivityAt: t1, cliActivityAt: t2), ide.key)
    }

    func testParsesClixAgyReport() throws {
        func usage(_ weekly: Double) -> [String: Any] {
            ["status": "SUCCESS", "command": ["name": "usage", "data": ["groups": [[
                "name": "Gemini Models",
                "buckets": [
                    ["id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly",
                     "remaining_fraction": weekly, "reset_time": "2026-12-13T11:52:36Z"],
                    ["id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h",
                     "remaining_fraction": 0.98, "reset_time": "1970-01-01T00:00:00Z"]
                ]
            ]]]]]
        }
        let agy: [String: Any] = [
            "generated_at": "2026-12-08T03:30:00Z",
            "keychain_profile": "alex",
            "accounts": [
                ["profile": "betty", "email": "BettyChen2024@gmail.com", "observed_at": "2026-12-08T03:29:00Z",
                 "usage": usage(0.99), "error": NSNull()],
                ["profile": "alex", "email": "alexanderwhite@gmail.com", "observed_at": "2026-12-08T03:28:00Z",
                 "usage": usage(0.63), "error": "agy usage 超时"],
                ["profile": "carol", "email": "carol.lee.ch@gmail.com", "observed_at": NSNull(),
                 "usage": NSNull(), "error": "缺少 token"]
            ]
        ]
        let report: [String: Any] = ["clix_version": 1, "generated_at": "2026-12-08T03:30:00Z", "agy": agy]
        let read = try XCTUnwrap(GeminiAPI.parseClixAgyReport(from: JSONSerialization.data(withJSONObject: report)))
        XCTAssertEqual(read.accounts.map { $0.account?.name }, ["bettychen2024", "alexanderwhite"],
                       "没有额度数据的账号跳过；失败但有上次数据的账号保留")
        XCTAssertEqual(read.keychainAccount, GeminiAccount(email: "alexanderwhite@gmail.com"))
        XCTAssertEqual(read.accounts[0].account, GeminiAccount(email: "bettychen2024@gmail.com"))
        XCTAssertEqual(read.accounts[0].observedAt, ISO8601DateFormatter().date(from: "2026-12-08T03:29:00Z"))
        let weekly = try XCTUnwrap(read.accounts[1].buckets.first { $0.id == "gemini-weekly" })
        XCTAssertEqual(weekly.remainingFraction, 0.63, accuracy: 0.0001)
        XCTAssertNil(read.accounts[1].buckets.first { $0.id == "gemini-5h" }?.resetTime, "epoch 重置时间视为无")

        // 不是 clix 的输出（例如真 agy usage、别的叫 ai 的程序）不能被当成汇总报告
        XCTAssertNil(GeminiAPI.parseClixAgyReport(from: try JSONSerialization.data(withJSONObject: usage(0.5))))
        XCTAssertNil(GeminiAPI.parseClixAgyReport(from: try JSONSerialization.data(withJSONObject: ["agy": agy])))
        // 只查了 claude 时没有 agy 部分
        XCTAssertNil(GeminiAPI.parseClixAgyReport(from: try JSONSerialization.data(withJSONObject: ["clix_version": 1])))
    }

    func testMaskedAccountNameHidesMiddle() {
        XCTAssertEqual(GeminiAccount.maskedName("alexanderwhite"), "ale•••te")
        XCTAssertEqual(GeminiAccount.maskedName("bettychen2024"), "bet•••24")
        XCTAssertEqual(GeminiAccount.maskedName("carol.lee.ch"), "car•••ch")
        XCTAssertEqual(GeminiAccount.maskedName("abcdef"), "abc•••ef")
        XCTAssertEqual(GeminiAccount.maskedName("alice"), "a•••e")
        XCTAssertEqual(GeminiAccount.maskedName("abc"), "a•••c")
        XCTAssertEqual(GeminiAccount.maskedName("ab"), "a•")
        XCTAssertEqual(GeminiAccount.maskedName("a"), "a•")
        XCTAssertEqual(GeminiAccount.maskedName(""), "")
    }

    func testDetectsAccountsOfRunningAgyProcessesFromLogs() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-running-\(UUID().uuidString)")
        let logDir = home.appendingPathComponent("antigravity-cli/log")
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func writeLog(_ name: String, pid: Int32, emails: [String]) throws {
            var text = "I1208 11:38:58.086472      66 server.go:2994] Starting language server process with pid \(pid)\n"
            for (i, email) in emails.enumerated() {
                text += "I1208 11:39:0\(i).830411     323 server_oauth.go:221] applyAuthResult: email=\(email), authMethod=consumer\n"
            }
            try text.write(to: logDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try writeLog("cli-20261208_113858.log", pid: 101, emails: ["a@gmail.com"])
        try writeLog("cli-20261208_113501.log", pid: 102, emails: ["b@gmail.com", "c@gmail.com"])   // 窗口内换号取最后一次
        try writeLog("cli-20261208_113000.log", pid: 103, emails: ["d@gmail.com"])                  // 进程已退出
        try writeLog("cli-20261208_112900.log", pid: 104, emails: [])                               // 尚未登录
        try writeLog("cli-20261208_112800.log", pid: 105, emails: ["a@gmail.com"])                  // 同一账号两个窗口
        let alive: Set<Int32> = [101, 102, 104, 105]
        let running = GeminiAPI.runningCLIAccounts(in: home) { pid, _ in alive.contains(pid) }
        XCTAssertEqual(Set(running.map(\.name)), ["a", "c"])
        XCTAssertEqual(running.count, 2)

        // 三小时前就不再写入的日志不算
        let old = Date().addingTimeInterval(-4 * 3600)
        for name in ["cli-20261208_113858.log", "cli-20261208_112800.log"] {
            try FileManager.default.setAttributes([.modificationDate: old],
                                                  ofItemAtPath: logDir.appendingPathComponent(name).path)
        }
        XCTAssertEqual(GeminiAPI.runningCLIAccounts(in: home) { pid, _ in alive.contains(pid) }.map(\.name), ["c"])
        XCTAssertEqual(GeminiAPI.parseCLILogPID(from: "x Starting language server process with pid 6017\nI..."), 6017)
        XCTAssertNil(GeminiAPI.parseCLILogPID(from: "no pid here"))
    }

    func testRunningAgyProcessCheckUsesExecutableName() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-agy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = dir.appendingPathComponent("agy")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: fake.path)
        let proc = Process()
        proc.executableURL = fake
        proc.arguments = ["30"]
        guard (try? proc.run()) != nil else { throw XCTSkip("无法运行复制的 sleep") }
        defer { proc.terminate() }
        let pid = proc.processIdentifier
        XCTAssertTrue(GeminiAPI.isRunningAgyProcess(pid: pid, logCreatedAt: Date()))
        // 日志早于进程启动很久（pid 被复用）不算
        XCTAssertFalse(GeminiAPI.isRunningAgyProcess(pid: pid, logCreatedAt: Date().addingTimeInterval(-3600)))
        // 不是 agy 的进程不算
        XCTAssertFalse(GeminiAPI.isRunningAgyProcess(pid: ProcessInfo.processInfo.processIdentifier, logCreatedAt: Date()))
        proc.terminate()
        proc.waitUntilExit()
        XCTAssertFalse(GeminiAPI.isRunningAgyProcess(pid: pid, logCreatedAt: Date()))
    }
}
