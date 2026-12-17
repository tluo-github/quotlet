import Foundation
import SQLite3
import XCTest
@testable import Zhiliang

final class OpenCodeTests: XCTestCase {
    func testNormalizeModel() {
        XCTAssertEqual(
            OpenCodeLogs.normalizeModel(#"{"id":"qwen/qwen4-35b-a3b","providerID":"lmstudio"}"#),
            "lmstudio/qwen/qwen4-35b-a3b"
        )
        XCTAssertEqual(
            OpenCodeLogs.normalizeModel(#"{"id":"deepseek-flash","providerID":"deepseek"}"#),
            "deepseek/deepseek-flash"
        )
        XCTAssertEqual(
            OpenCodeLogs.normalizeModel(#"{"id":"claude-opus-4-6"}"#),
            "claude-opus-4-6"
        )
        XCTAssertEqual(OpenCodeLogs.normalizeModel("gpt-5.4"), "gpt-5.4")
        XCTAssertNil(OpenCodeLogs.normalizeModel("   "))
        XCTAssertNil(OpenCodeLogs.normalizeModel(nil))
    }

    func testScanReadsSessionsMessagesAndAlignsCompactionDiff() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("opencode.db")
        try createFixtureDB(at: dbURL)

        let now = Date(timeIntervalSince1970: 1_797_500_000) // 2026-12-17
        let result = OpenCodeLogs.scan(dbURL: dbURL, days: 31, now: now)

        // 空会话应被过滤，只保留 2 个有效会话
        XCTAssertEqual(result.sessions.count, 2)

        let s1 = try XCTUnwrap(result.sessions.first { $0.id == "ses_main_001" })
        XCTAssertEqual(s1.source, .opencode)
        XCTAssertEqual(s1.cwd, "/Users/test/Code/haiyin")
        XCTAssertEqual(s1.project, "haiyin")
        XCTAssertEqual(s1.title, "实现海印对接")
        XCTAssertEqual(s1.mainModel, "lmstudio/qwen/qwen4-35b-a3b")
        XCTAssertEqual(s1.start.timeIntervalSince1970, 1_797_380_000, accuracy: 0.001)
        XCTAssertEqual(s1.end.timeIntervalSince1970, 1_797_485_000, accuracy: 0.001)
        // output = tokens_output (200) + tokens_reasoning (500) = 700
        XCTAssertEqual(s1.tokens.input, 1500)
        XCTAssertEqual(s1.tokens.output, 700)
        XCTAssertEqual(s1.tokens.cacheRead, 300)
        XCTAssertEqual(s1.tokens.cacheWrite, 50)
        XCTAssertEqual(s1.requests, 2)

        // s2 没有逐条 tokens 字段，应均摊 session_v2 汇总到 2 条 assistant 消息
        let s2 = try XCTUnwrap(result.sessions.first { $0.id == "ses_fallback_002" })
        XCTAssertEqual(s2.mainModel, "deepseek/deepseek-flash")
        XCTAssertEqual(s2.tokens.input, 1001)
        XCTAssertEqual(s2.tokens.output, 205)
        XCTAssertEqual(s2.requests, 2)

        // 消息总数 = 2 + 2 = 4，且汇总 token 与 sessions 完全一致
        XCTAssertEqual(result.messages.count, 4)
        XCTAssertTrue(result.messages.allSatisfy { $0.source == .opencode })
        let s1Msgs = result.messages.filter { $0.sessionId == "ses_main_001" }
        XCTAssertEqual(s1Msgs.reduce(0) { $0 + $1.tokens.input }, 1500)
        XCTAssertEqual(s1Msgs.reduce(0) { $0 + $1.tokens.output }, 700)
        XCTAssertEqual(s1Msgs.reduce(0) { $0 + $1.tokens.cacheRead }, 300)
        XCTAssertEqual(s1Msgs.reduce(0) { $0 + $1.tokens.cacheWrite }, 50)
        XCTAssertEqual(s1Msgs[0].duration ?? 0, 10.0, accuracy: 0.01)

        let s2Msgs = result.messages.filter { $0.sessionId == "ses_fallback_002" }
        XCTAssertEqual(s2Msgs.reduce(0) { $0 + $1.tokens.input }, 1001)
        XCTAssertEqual(s2Msgs.reduce(0) { $0 + $1.tokens.output }, 205)
    }

    @MainActor
    func testLocalAPIExposesOpenCodeSourceAndDailyDistribution() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-api-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("opencode.db")
        try createFixtureDB(at: dbURL)

        let now = Date(timeIntervalSince1970: 1_797_500_000)
        let scanned = OpenCodeLogs.scan(dbURL: dbURL, days: 31, now: now)
        let snap = LocalSnapshot(sessions: scanned.sessions, messages: scanned.messages)
        let stats = LocalAPIServer.buildStats(snap: snap, historyRows: [], sinceDay: nil, untilDay: nil, now: now)

        XCTAssertEqual(stats.bySource.count, 1)
        XCTAssertEqual(stats.bySource[0].source, "opencode")
        XCTAssertEqual(stats.bySource[0].requests, 4)
        XCTAssertEqual(stats.bySource[0].input, 2501)
        XCTAssertEqual(stats.bySource[0].output, 905)
        XCTAssertEqual(stats.bySource[0].cacheRead, 300)
        XCTAssertEqual(stats.bySource[0].cacheWrite, 50)

        // s1 的两条 assistant 消息跨两天，daily 应分成两天
        XCTAssertEqual(stats.daily.count, 2)
        XCTAssertEqual(stats.daily.reduce(0) { $0 + $1.requests }, 4)

        XCTAssertEqual(stats.sessions.count, 2)
        XCTAssertTrue(stats.sessions.allSatisfy { $0.source == "opencode" })
        XCTAssertTrue(stats.sessions.contains { $0.id == "ses_main_001" && $0.mainModel == "lmstudio/qwen/qwen4-35b-a3b" })
    }

    private func createFixtureDB(at url: URL) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let schema = """
        CREATE TABLE session_v2 (
            id text PRIMARY KEY,
            directory text NOT NULL,
            title text,
            model text,
            time_created integer NOT NULL,
            time_updated integer NOT NULL,
            tokens_input integer DEFAULT 0 NOT NULL,
            tokens_output integer DEFAULT 0 NOT NULL,
            tokens_reasoning integer DEFAULT 0 NOT NULL,
            tokens_cache_read integer DEFAULT 0 NOT NULL,
            tokens_cache_write integer DEFAULT 0 NOT NULL
        );
        CREATE TABLE session_message (
            id text PRIMARY KEY,
            session_id text NOT NULL,
            type text NOT NULL,
            seq integer NOT NULL,
            time_created integer NOT NULL,
            time_updated integer NOT NULL,
            data text NOT NULL
        );
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)

        // s1: 2 条 assistant 消息（跨两天）+ compaction 额外差额 (input +500, output +100, reasoning +100)
        // s2: 2 条无 tokens 字段的 assistant 消息，验证均摊
        // s3: 0 token 且无消息的空会话，验证过滤
        let seed = """
        INSERT INTO session_v2 VALUES
            ('ses_main_001', '/Users/test/Code/haiyin', '实现海印对接', '{"id":"qwen/qwen4-35b-a3b","providerID":"lmstudio"}', 1797380000000, 1797485000000, 1500, 200, 500, 300, 50),
            ('ses_fallback_002', '/Users/test/Code/zhiliang', '', '{"id":"deepseek-flash","providerID":"deepseek"}', 1797484000000, 1797484500000, 1001, 105, 100, 0, 0),
            ('ses_empty_003', '/Users/test/Code/empty', '空会话', '{"id":"deepseek-flash","providerID":"deepseek"}', 1797484000000, 1797484000000, 0, 0, 0, 0, 0);

        INSERT INTO session_message VALUES
            ('m1', 'ses_main_001', 'user', 1, 1797380000000, 1797380000000, '{}'),
            ('m2', 'ses_main_001', 'assistant', 2, 1797380001000, 1797380011000,
             '{"time":{"created":1797380001000,"completed":1797380011000},"model":{"id":"qwen/qwen4-35b-a3b","providerID":"lmstudio"},"tokens":{"input":400,"output":40,"reasoning":160,"cache":{"read":100,"write":20}}}'),
            ('m3', 'ses_main_001', 'compaction', 3, 1797484000000, 1797484000000,
             '{"tokens":{"input":500,"output":100,"reasoning":100,"cache":{"read":0,"write":0}}}'),
            ('m4', 'ses_main_001', 'assistant', 4, 1797484990000, 1797485000000,
             '{"time":{"created":1797484990000,"completed":1797485000000},"model":{"id":"qwen/qwen4-35b-a3b","providerID":"lmstudio"},"tokens":{"input":600,"output":60,"reasoning":240,"cache":{"read":200,"write":30}}}'),
            ('m5', 'ses_fallback_002', 'assistant', 1, 1797484100000, 1797484105000, '{}'),
            ('m6', 'ses_fallback_002', 'assistant', 2, 1797484400000, 1797484405000, '{}');
        """
        XCTAssertEqual(sqlite3_exec(db, seed, nil, nil, nil), SQLITE_OK)
    }
}
