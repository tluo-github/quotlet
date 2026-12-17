import Foundation
import SQLite3

// 读 OpenCode 写在本机的只读 SQLite 数据库：
// ~/.local/share/opencode/opencode.db
// - session_v2：会话元数据与累计 token（含 tokens_reasoning 计入 output）
// - session_message：type = 'assistant' 的逐条回复，用于统计 requests、按日分布与吞吐耗时

enum OpenCodeLogs {
    static var dbURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode/opencode.db")
    }

    static var watchedPaths: [URL] {
        [dbURL.deletingLastPathComponent()]
    }

    struct FileSignature: Equatable {
        let dbMtime: Date?
        let dbSize: Int
        let walMtime: Date?
        let walSize: Int
    }

    struct ScanResult {
        var sessions: [SessionSummary] = []
        var messages: [MessageUsage] = []
    }

    private struct RawSession {
        let id: String
        let directory: String
        let title: String?
        let modelRaw: String?
        let timeCreatedMs: Int64
        let timeUpdatedMs: Int64
        let tokensInput: Int
        let tokensOutput: Int
        let tokensReasoning: Int
        let tokensCacheRead: Int
        let tokensCacheWrite: Int

        var tokens: TokenCount {
            TokenCount(
                input: max(0, tokensInput),
                output: max(0, tokensOutput) + max(0, tokensReasoning),
                cacheRead: max(0, tokensCacheRead),
                cacheWrite: max(0, tokensCacheWrite)
            )
        }
    }

    private struct RawAssistantMessage {
        let sessionId: String
        let timeCreatedMs: Int64
        let dataJSON: String
    }

    /// 计算 opencode.db 与同目录 -wal 文件的修改签名，用于跳过无变化时的重复查询。
    static func signature(for dbURL: URL = dbURL) -> FileSignature? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dbURL.path) else { return nil }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let dbVals = try? dbURL.resourceValues(forKeys: keys)
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let walVals = try? walURL.resourceValues(forKeys: keys)
        return FileSignature(
            dbMtime: dbVals?.contentModificationDate,
            dbSize: dbVals?.fileSize ?? 0,
            walMtime: walVals?.contentModificationDate,
            walSize: walVals?.fileSize ?? 0
        )
    }

    /// 归一化 OpenCode 的 model 字段：
    /// JSON `{"id":"...","providerID":"..."}` → `providerID/id`；
    /// 若只有 `id` 返回 `id`；若本身是普通字符串则直接返回。
    static func normalizeModel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return normalizeModelObject(obj)
        }
        return trimmed
    }

    static func normalizeModelObject(_ obj: [String: Any]?) -> String? {
        guard let obj else { return nil }
        let id = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let provider = (obj["providerID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !provider.isEmpty && !id.isEmpty {
            return "\(provider)/\(id)"
        }
        if !id.isEmpty { return id }
        if !provider.isEmpty { return provider }
        return nil
    }

    /// 只读扫描 OpenCode SQLite 数据库，返回窗口内的 sessions 与 messages。
    static func scan(dbURL: URL = dbURL, days: Int = 31, now: Date = Date()) -> ScanResult {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return ScanResult() }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return ScanResult()
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        let cutoffDate = now.addingTimeInterval(-Double(days) * 86400)
        let cutoffMs = Int64(cutoffDate.timeIntervalSince1970 * 1000)

        let rawSessions = querySessions(db: db, cutoffMs: cutoffMs)
        guard !rawSessions.isEmpty else { return ScanResult() }
        let assistantMessages = queryAssistantMessages(db: db, cutoffMs: cutoffMs)

        return build(sessions: rawSessions, assistantMessages: assistantMessages, cutoffDate: cutoffDate)
    }

    private static func querySessions(db: OpaquePointer, cutoffMs: Int64) -> [RawSession] {
        let sql = """
        SELECT id, directory, title, model, time_created, time_updated,
               coalesce(tokens_input, 0), coalesce(tokens_output, 0),
               coalesce(tokens_reasoning, 0), coalesce(tokens_cache_read, 0),
               coalesce(tokens_cache_write, 0)
        FROM session_v2
        WHERE time_updated >= ?
        ORDER BY time_updated DESC
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, cutoffMs)

        var out: [RawSession] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(stmt, 0) else { continue }
            let id = String(cString: idPtr)
            let directory = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let title = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            let modelRaw = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            let timeCreated = sqlite3_column_int64(stmt, 4)
            let timeUpdated = sqlite3_column_int64(stmt, 5)
            let input = Int(sqlite3_column_int64(stmt, 6))
            let output = Int(sqlite3_column_int64(stmt, 7))
            let reasoning = Int(sqlite3_column_int64(stmt, 8))
            let cacheRead = Int(sqlite3_column_int64(stmt, 9))
            let cacheWrite = Int(sqlite3_column_int64(stmt, 10))
            out.append(RawSession(
                id: id,
                directory: directory,
                title: title,
                modelRaw: modelRaw,
                timeCreatedMs: timeCreated,
                timeUpdatedMs: timeUpdated,
                tokensInput: input,
                tokensOutput: output,
                tokensReasoning: reasoning,
                tokensCacheRead: cacheRead,
                tokensCacheWrite: cacheWrite
            ))
        }
        return out
    }

    private static func queryAssistantMessages(db: OpaquePointer, cutoffMs: Int64) -> [String: [RawAssistantMessage]] {
        let sql = """
        SELECT session_id, time_created, data
        FROM session_message
        WHERE type = 'assistant' AND time_created >= ?
        ORDER BY time_created ASC, seq ASC
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, cutoffMs)

        var bySession: [String: [RawAssistantMessage]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let sidPtr = sqlite3_column_text(stmt, 0) else { continue }
            let sid = String(cString: sidPtr)
            let ts = sqlite3_column_int64(stmt, 1)
            let dataJSON = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            bySession[sid, default: []].append(RawAssistantMessage(sessionId: sid, timeCreatedMs: ts, dataJSON: dataJSON))
        }
        return bySession
    }

    private static func parseAssistantPayload(_ json: String) -> (tokens: TokenCount, model: String?, duration: TimeInterval?) {
        guard !json.isEmpty,
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (TokenCount(), nil, nil)
        }
        var tokens = TokenCount()
        if let t = obj["tokens"] as? [String: Any] {
            tokens.input = max(0, (t["input"] as? NSNumber)?.intValue ?? 0)
            let out = max(0, (t["output"] as? NSNumber)?.intValue ?? 0)
            let reasoning = max(0, (t["reasoning"] as? NSNumber)?.intValue ?? 0)
            tokens.output = out + reasoning
            if let cache = t["cache"] as? [String: Any] {
                tokens.cacheRead = max(0, (cache["read"] as? NSNumber)?.intValue ?? 0)
                tokens.cacheWrite = max(0, (cache["write"] as? NSNumber)?.intValue ?? 0)
            }
        }
        let model = normalizeModelObject(obj["model"] as? [String: Any])
            ?? normalizeModel(obj["model"] as? String)

        var duration: TimeInterval?
        if let time = obj["time"] as? [String: Any],
           let createdMs = (time["created"] as? NSNumber)?.doubleValue,
           let completedMs = (time["completed"] as? NSNumber)?.doubleValue,
           completedMs > createdMs {
            duration = SessionScanner.sane((completedMs - createdMs) / 1000.0)
        }
        return (tokens, model, duration)
    }

    private static func build(sessions rawSessions: [RawSession],
                              assistantMessages: [String: [RawAssistantMessage]],
                              cutoffDate: Date) -> ScanResult {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var sessions: [SessionSummary] = []
        var messages: [MessageUsage] = []

        for s in rawSessions {
            let rawMsgs = assistantMessages[s.id] ?? []
            let sessionTokens = s.tokens
            // 跳过既无 assistant 请求又无 token 消耗的空会话
            guard !rawMsgs.isEmpty || sessionTokens.total > 0 else { continue }

            let cwd = s.directory.isEmpty ? nil : s.directory
            let project: String = {
                guard let cwd else { return L("未知目录", "Unknown folder", ja: "不明なフォルダ", ko: "알 수 없는 폴더") }
                return cwd == home ? "~" : (cwd as NSString).lastPathComponent
            }()

            let sessionModel = normalizeModel(s.modelRaw) ?? "?"
            var title = (s.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty {
                title = L("（无标题）", "(untitled)", ja: "（無題）", ko: "(제목 없음)")
            }
            title = title.replacingOccurrences(of: "\n", with: " ")
            if title.count > 60 { title = String(title.prefix(60)) + "…" }

            let start = Date(timeIntervalSince1970: Double(s.timeCreatedMs) / 1000.0)
            let end = Date(timeIntervalSince1970: Double(max(s.timeCreatedMs, s.timeUpdatedMs)) / 1000.0)

            var sessionMsgs: [MessageUsage] = []
            var sumFromMsgs = TokenCount()
            var modelWeights: [String: Int] = [:]

            for rm in rawMsgs {
                let ts = Date(timeIntervalSince1970: Double(rm.timeCreatedMs) / 1000.0)
                guard ts >= cutoffDate else { continue }
                let parsed = parseAssistantPayload(rm.dataJSON)
                let model = parsed.model ?? sessionModel
                sumFromMsgs += parsed.tokens
                modelWeights[model, default: 0] += parsed.tokens.input + parsed.tokens.output
                sessionMsgs.append(MessageUsage(
                    ts: ts,
                    model: model,
                    tokens: parsed.tokens,
                    project: project,
                    source: .opencode,
                    duration: parsed.duration,
                    isFinal: true,
                    sessionId: s.id
                ))
            }

            // 对齐 session_v2 汇总与逐条消息：
            // 1) 若 assistant 消息均无逐条 tokens 字段，则按条数将 session_v2.tokens 均摊到各 assistant 消息（保留按日分布）；
            // 2) 若有逐条 tokens，但 session_v2 包含 compaction 等额外 token 差额，将正差额补到最后一条 assistant 消息（不增加 requests）；
            // 3) 若无窗口内 assistant 消息但 session_v2 有 token，补 1 条归属到 end 的汇总消息。
            if sessionMsgs.isEmpty {
                if sessionTokens.total > 0 && end >= cutoffDate {
                    sessionMsgs.append(MessageUsage(
                        ts: end,
                        model: sessionModel,
                        tokens: sessionTokens,
                        project: project,
                        source: .opencode,
                        duration: nil,
                        isFinal: true,
                        sessionId: s.id
                    ))
                }
            } else if sumFromMsgs.total == 0 && sessionTokens.total > 0 {
                let n = sessionMsgs.count
                let baseIn = sessionTokens.input / n, remIn = sessionTokens.input % n
                let baseOut = sessionTokens.output / n, remOut = sessionTokens.output % n
                let baseCR = sessionTokens.cacheRead / n, remCR = sessionTokens.cacheRead % n
                let baseCW = sessionTokens.cacheWrite / n, remCW = sessionTokens.cacheWrite % n
                for i in sessionMsgs.indices {
                    sessionMsgs[i].tokens = TokenCount(
                        input: baseIn + (i == n - 1 ? remIn : 0),
                        output: baseOut + (i == n - 1 ? remOut : 0),
                        cacheRead: baseCR + (i == n - 1 ? remCR : 0),
                        cacheWrite: baseCW + (i == n - 1 ? remCW : 0)
                    )
                }
            } else if sessionTokens.total > sumFromMsgs.total {
                let extra = TokenCount(
                    input: max(0, sessionTokens.input - sumFromMsgs.input),
                    output: max(0, sessionTokens.output - sumFromMsgs.output),
                    cacheRead: max(0, sessionTokens.cacheRead - sumFromMsgs.cacheRead),
                    cacheWrite: max(0, sessionTokens.cacheWrite - sumFromMsgs.cacheWrite)
                )
                if extra.total > 0 {
                    sessionMsgs[sessionMsgs.count - 1].tokens += extra
                }
            }

            let resolvedMainModel: String = {
                if sessionModel != "?" { return sessionModel }
                return modelWeights.max { $0.value < $1.value }?.key ?? "?"
            }()

            let effectiveTokens = sessionTokens.total > 0 ? sessionTokens : sumFromMsgs
            let requests = !rawMsgs.isEmpty ? rawMsgs.count : (effectiveTokens.total > 0 ? 1 : 0)

            sessions.append(SessionSummary(
                id: s.id,
                project: project,
                cwd: cwd,
                title: title,
                start: start,
                end: end,
                tokens: effectiveTokens,
                subagentTokens: 0,
                requests: requests,
                mainModel: resolvedMainModel,
                source: .opencode
            ))
            messages.append(contentsOf: sessionMsgs)
        }

        sessions.sort { $0.end > $1.end }
        messages.sort { $0.ts < $1.ts }
        return ScanResult(sessions: sessions, messages: messages)
    }
}
