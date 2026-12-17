import Foundation
import Network

// MARK: - 知量本地只读 HTTP API（127.0.0.1:19836）
//
// 仅绑定 IPv4 回环地址 127.0.0.1（不对外暴露、不连公网），供海印等本机工具实时查询统计与会话 Token，
// 与知量弹窗展示数字 100% 同源一致，不再写中间 JSON 文件。
//
// 端点：
//   GET /v1/health
//   GET /v1/stats?since=YYYY-MM-DD&until=YYYY-MM-DD

struct LocalAPIStatsResponse: Codable {
    struct TokenSummary: Codable {
        var input: Int = 0
        var output: Int = 0
        var cacheRead: Int = 0
        var cacheWrite: Int = 0
        var requests: Int = 0
        var total: Int { input + output + cacheRead + cacheWrite }

        enum CodingKeys: String, CodingKey {
            case input, output, cacheRead, cacheWrite, requests, total
        }

        init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, requests: Int = 0) {
            self.input = input
            self.output = output
            self.cacheRead = cacheRead
            self.cacheWrite = cacheWrite
            self.requests = requests
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            input = try c.decode(Int.self, forKey: .input)
            output = try c.decode(Int.self, forKey: .output)
            cacheRead = try c.decode(Int.self, forKey: .cacheRead)
            cacheWrite = try c.decode(Int.self, forKey: .cacheWrite)
            requests = try c.decode(Int.self, forKey: .requests)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(input, forKey: .input)
            try c.encode(output, forKey: .output)
            try c.encode(cacheRead, forKey: .cacheRead)
            try c.encode(cacheWrite, forKey: .cacheWrite)
            try c.encode(requests, forKey: .requests)
            try c.encode(total, forKey: .total)
        }
    }

    struct DailyItem: Codable {
        let day: String
        let input: Int
        let output: Int
        let cacheRead: Int
        let cacheWrite: Int
        let requests: Int
        let total: Int
    }

    struct SourceItem: Codable {
        let source: String
        let input: Int
        let output: Int
        let cacheRead: Int
        let cacheWrite: Int
        let requests: Int
        let total: Int
    }

    struct ProjectItem: Codable {
        let project: String
        let input: Int
        let output: Int
        let cacheRead: Int
        let cacheWrite: Int
        let requests: Int
        let total: Int
    }

    struct SessionItem: Codable {
        let id: String
        let source: String
        let isAntigravityCLI: Bool
        let project: String
        let cwd: String?
        let title: String
        let start: Double
        let end: Double
        let input: Int
        let output: Int
        let cacheRead: Int
        let cacheWrite: Int
        let requests: Int
        let total: Int
        let mainModel: String
    }

    let schema: Int
    let generatedAt: Double
    let since: String?
    let until: String?
    let total: TokenSummary
    let daily: [DailyItem]
    let bySource: [SourceItem]
    let byProject: [ProjectItem]
    let sessions: [SessionItem]
}

@MainActor
final class LocalAPIServer {
    static let shared = LocalAPIServer()
    nonisolated static let defaultPort: UInt16 = 19836

    private var listener: NWListener?
    private weak var store: Store?
    private let queue = DispatchQueue(label: "local.zhiliang.api", qos: .userInitiated)

    private init() {}

    func start(store: Store, port: UInt16 = defaultPort) {
        guard Snapshot.directory == nil, !Showcase.enabled, !Demo.enabled else { return }
        self.store = store
        guard listener == nil else { return }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: port)!
        )

        do {
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed = state {
                    Task { @MainActor in self?.listener = nil }
                }
            }
            l.start(queue: queue)
            self.listener = l
        } catch {
            // 端口被占时不阻塞主程序启动
        }
    }

    nonisolated private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, error in
            guard let self, let data, !data.isEmpty, error == nil,
                  let reqText = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let firstLine = reqText.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET" else {
                self.sendResponse(conn: conn, status: "405 Method Not Allowed", body: Data("{\"error\":\"method_not_allowed\"}".utf8))
                return
            }
            let rawTarget = String(parts[1])
            let comps = URLComponents(string: "http://127.0.0.1" + rawTarget)
            let path = comps?.path ?? rawTarget

            if path == "/v1/health" {
                self.sendResponse(conn: conn, status: "200 OK", body: Data("{\"ok\":true,\"app\":\"zhiliang\"}".utf8))
                return
            }

            if path == "/v1/stats" {
                let since = comps?.queryItems?.first(where: { $0.name == "since" })?.value
                let until = comps?.queryItems?.first(where: { $0.name == "until" })?.value
                Task { @MainActor in
                    let payload = self.buildStats(sinceDay: since, untilDay: until)
                    let body = (try? JSONEncoder().encode(payload)) ?? Data("{}".utf8)
                    self.sendResponse(conn: conn, status: "200 OK", body: body)
                }
                return
            }

            self.sendResponse(conn: conn, status: "404 Not Found", body: Data("{\"error\":\"not_found\"}".utf8))
        }
    }

    nonisolated private func sendResponse(conn: NWConnection, status: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func buildStats(sinceDay: String?, untilDay: String?) -> LocalAPIStatsResponse {
        Self.buildStats(
            snap: store?.rawLocal ?? store?.local,
            historyRows: HistoryStore.shared.rows,
            sinceDay: sinceDay,
            untilDay: untilDay
        )
    }

    static func buildStats(snap: LocalSnapshot?,
                           historyRows: [HistoryStore.DayRow],
                           sinceDay: String?,
                           untilDay: String?,
                           now: Date = Date()) -> LocalAPIStatsResponse {
        let rules = ProjectRulesStore.shared

        // 与知量弹窗完全同源：
        // 1) 实时内存 snap.messages 覆盖扫描窗口内全部完整天（含今天实时消息）；
        // 2) 更早的历史天从 HistoryStore.shared.rows 补齐。
        var liveDays = Set<String>()
        var dailyAcc: [String: LocalAPIStatsResponse.TokenSummary] = [:]
        var sourceAcc: [String: LocalAPIStatsResponse.TokenSummary] = [:]
        var projectAcc: [String: LocalAPIStatsResponse.TokenSummary] = [:]
        var total = LocalAPIStatsResponse.TokenSummary()

        func add(day: String, source: String, rawProject: String, input: Int, output: Int, cacheRead: Int, cacheWrite: Int, requests: Int) {
            if let s = sinceDay, !s.isEmpty, day < s { return }
            if let u = untilDay, !u.isEmpty, day > u { return }
            let proj = rules.resolve(rawProject)

            total.input += input
            total.output += output
            total.cacheRead += cacheRead
            total.cacheWrite += cacheWrite
            total.requests += requests

            var d = dailyAcc[day] ?? .init()
            d.input += input; d.output += output; d.cacheRead += cacheRead; d.cacheWrite += cacheWrite; d.requests += requests
            dailyAcc[day] = d

            var sr = sourceAcc[source] ?? .init()
            sr.input += input; sr.output += output; sr.cacheRead += cacheRead; sr.cacheWrite += cacheWrite; sr.requests += requests
            sourceAcc[source] = sr

            var pr = projectAcc[proj] ?? .init()
            pr.input += input; pr.output += output; pr.cacheRead += cacheRead; pr.cacheWrite += cacheWrite; pr.requests += requests
            projectAcc[proj] = pr
        }

        if let snap {
            for m in snap.messages {
                let day = HistoryStore.dayKey(m.ts)
                liveDays.insert(day)
                add(
                    day: day,
                    source: m.source.rawValue,
                    rawProject: m.project,
                    input: m.tokens.input,
                    output: m.tokens.output,
                    cacheRead: m.tokens.cacheRead,
                    cacheWrite: m.tokens.cacheWrite,
                    requests: 1
                )
            }
        }

        // 仅补入不在 liveDays 里的历史存档日（避免与实时内存重复计数）
        for r in historyRows where !liveDays.contains(r.day) {
            add(
                day: r.day,
                source: r.source,
                rawProject: r.project,
                input: r.input,
                output: r.output,
                cacheRead: r.cacheRead,
                cacheWrite: r.cacheWrite,
                requests: r.requests
            )
        }

        let dailyItems = dailyAcc.keys.sorted().map { day -> LocalAPIStatsResponse.DailyItem in
            let v = dailyAcc[day]!
            return .init(day: day, input: v.input, output: v.output, cacheRead: v.cacheRead, cacheWrite: v.cacheWrite, requests: v.requests, total: v.total)
        }
        let sourceItems = sourceAcc.map { src, v -> LocalAPIStatsResponse.SourceItem in
            .init(source: src, input: v.input, output: v.output, cacheRead: v.cacheRead, cacheWrite: v.cacheWrite, requests: v.requests, total: v.total)
        }.sorted { $0.total > $1.total }

        let projectItems = projectAcc.map { proj, v -> LocalAPIStatsResponse.ProjectItem in
            .init(project: proj, input: v.input, output: v.output, cacheRead: v.cacheRead, cacheWrite: v.cacheWrite, requests: v.requests, total: v.total)
        }.sorted { $0.total > $1.total }

        let sessionItems: [LocalAPIStatsResponse.SessionItem] = (snap?.sessions ?? []).compactMap { s -> LocalAPIStatsResponse.SessionItem? in
            let endDay = HistoryStore.dayKey(s.end)
            let startDay = HistoryStore.dayKey(s.start)
            if let since = sinceDay, !since.isEmpty, endDay < since { return nil }
            if let until = untilDay, !until.isEmpty, startDay > until { return nil }
            return LocalAPIStatsResponse.SessionItem(
                id: s.id,
                source: s.source.rawValue,
                isAntigravityCLI: s.isAntigravityCLI,
                project: rules.resolve(s.project),
                cwd: s.cwd,
                title: s.title,
                start: s.start.timeIntervalSince1970,
                end: s.end.timeIntervalSince1970,
                input: s.tokens.input,
                output: s.tokens.output,
                cacheRead: s.tokens.cacheRead,
                cacheWrite: s.tokens.cacheWrite,
                requests: s.requests,
                total: s.tokens.total,
                mainModel: s.mainModel
            )
        }

        return LocalAPIStatsResponse(
            schema: 1,
            generatedAt: now.timeIntervalSince1970,
            since: sinceDay,
            until: untilDay,
            total: total,
            daily: dailyItems,
            bySource: sourceItems,
            byProject: projectItems,
            sessions: sessionItems
        )
    }
}
