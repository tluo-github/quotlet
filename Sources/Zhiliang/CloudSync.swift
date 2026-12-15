import Combine
import Foundation

// 登录后把额度、会话、每日 token 上报到 Zhiliang Cloud（docs/cloud-design.md 第 5 节）。
//
// - 只发有变化的：记住每样东西上次成功发出去的“签名”，签名没变就不发
// - 发失败不更新签名，下一轮（Store 每分钟扫描一次）自动重试
// - 什么都没变时每 2 分钟发一次心跳，网站据此判断这台 Mac 在线
// - 没开 hooks 时会话状态按日志时间估算：3 分钟内有新回复算“执行中”，否则“已完成”

@MainActor
final class CloudSync: ObservableObject {
    static let shared = CloudSync()

    enum Key {
        static let enabled = "cloudSyncEnabled"
        static let titles = "cloudUploadTitles"
    }

    /// 上报开关：登录后默认开
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Key.enabled)
            resetSent()
            lastError = nil
            kick()
            RemoteCommandManager.shared.ensureConnectionState()
        }
    }
    /// 关掉后网站和手机上只显示项目名
    @Published var uploadTitles: Bool {
        didSet {
            UserDefaults.standard.set(uploadTitles, forKey: Key.titles)
            sentSessions = [:]   // 所有会话按新设置重发一遍
            kick()
        }
    }
    @Published private(set) var lastSyncAt: Date?
    @Published private(set) var lastError: String?

    private var usage: (snapshot: UsageSnapshot, at: Date, accountKey: String?)?
    private var codexDeskUsage: (limits: CodexLimits, accountKey: String)?
    private var local: LocalSnapshot?

    private var sentUsage: [String: String] = [:]
    private var sentSessions: [String: String] = [:]
    /// nil = 还没做过全量同步（app 刚启动 / 刚登录）
    private var sentDaily: [String: String]?
    private var sentHeartbeatSig: String?
    private var heartbeatSent = false
    private var supportsGeminiAccounts = false
    private var supportsThroughput = false
    private var lastRequestAt = Date.distantPast
    private var lastThroughputPushAt = Date.distantPast
    private var lastThroughputActive = false
    private var throughputTimer: Timer?
    private var capabilities: DeviceCapabilities?
    private var pendingEvents: [[String: Any]] = []

    private var running = false
    private var pendingKick = false
    private var userWatch: AnyCancellable?

    private static let heartbeatInterval: TimeInterval = 120

    private init() {
        UserDefaults.standard.register(defaults: [Key.enabled: true, Key.titles: true])
        enabled = UserDefaults.standard.bool(forKey: Key.enabled)
        uploadTitles = UserDefaults.standard.bool(forKey: Key.titles)
        // 登录 / 退出 / 换账号：清空记录，登录后立即全量同步
        userWatch = Cloud.shared.$user
            .map { $0?.id }
            .removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.resetSent()
                    self?.lastSyncAt = nil
                    self?.lastError = nil
                    self?.kick()
                }
            }
    }

    /// 截图、演示模式不上报（演示模式下会话名是假的）
    var isActive: Bool {
        enabled && Cloud.shared.isSignedIn && !Cloud.isPreview && !Demo.enabled
            && !UserDefaults.standard.bool(forKey: "offline")
    }

    // MARK: Store 调用

    func usageUpdated(_ u: UsageSnapshot, at: Date, accountKey: String? = nil) {
        usage = (u, at, accountKey)
        kick()
    }

    func codexDeskUsageUpdated(_ account: Clix.CodexAccount?) {
        var next: (limits: CodexLimits, accountKey: String)?
        if let limits = account?.codexLimits, let email = SharedQuotaResolver.normalizedEmail(account?.email),
           account?.lastSuccessAt != nil || account?.observedAt != nil {
            next = (limits, SharedQuotaResolver.accountKey(for: email))
        }
        guard next?.limits != codexDeskUsage?.limits || next?.accountKey != codexDeskUsage?.accountKey else { return }
        codexDeskUsage = next
        kick()
    }

    func localUpdated(_ l: LocalSnapshot) {
        local = l
        kick()
    }

    func capabilitiesUpdated(_ caps: DeviceCapabilities) {
        capabilities = caps
        kick()
    }

    /// Hook 事件导致会话状态切换时立即上报 `/api/ingest/events`
    func hookStatusChanged(_ state: HookSessionState, record: HookEventRecord) {
        var ev: [String: Any] = [
            "session_id": state.sessionId,
            "ts": record.ts,
            "status": state.status,
        ]
        if let detail = state.detail, !detail.isEmpty {
            if !state.isPromptExcerpt || uploadTitles {
                ev["detail"] = detail
            }
        }
        pendingEvents.append(ev)
        if pendingEvents.count > 200 {
            pendingEvents.removeFirst(pendingEvents.count - 200)
        }
        kick()
    }

    // MARK: 同步

    private func resetSent() {
        sentUsage = [:]
        sentSessions = [:]
        sentDaily = nil
        sentHeartbeatSig = nil
        heartbeatSent = false
        supportsGeminiAccounts = false
        supportsThroughput = false
        lastThroughputPushAt = .distantPast
        lastThroughputActive = false
        throughputTimer?.invalidate()
        throughputTimer = nil
    }

    /// 同一时间只跑一轮；跑的过程中又有新数据，跑完再来一轮
    private func kick() {
        guard isActive else { return }
        if running { pendingKick = true; return }
        running = true
        Task {
            await syncOnce()
            running = false
            if pendingKick { pendingKick = false; kick() }
        }
    }

    private func syncOnce() async {
        guard let token = Cloud.shared.token else { return }
        do {
            var sent = false
            let hb = heartbeatPayload()
            let hbSig = Self.signature(hb)
            if !heartbeatSent || sentHeartbeatSig != hbSig {
                try await sendHeartbeat(hb, token: token)
                heartbeatSent = true
                sentHeartbeatSig = hbSig
                sent = true
            }
            if !pendingEvents.isEmpty {
                let batch = Array(pendingEvents.prefix(200))
                try await send("POST", "/api/ingest/events", ["events": batch], token: token)
                pendingEvents.removeFirst(min(batch.count, pendingEvents.count))
                sent = true
            }
            if let (u, at, key) = usage {
                let (payload, sig) = Self.usagePayload(u, at: at, provider: "claude", accountKey: key, includeObservedAt: key != nil)
                if sig != sentUsage["claude"] {
                    try await send("PUT", "/api/ingest/usage", payload, token: token)
                    sentUsage["claude"] = sig
                    sent = true
                }
            }
            if let l = local {
                let desk = codexDeskUsage
                if let c = desk?.limits ?? l.codexLimits {
                    let snapshot = UsageSnapshot(limits: c.limitItems(now: desk == nil ? Date() : c.observedAt),
                                                 breakdown: [], breakdownStart: nil, extra: nil, plan: c.planTitle)
                    let (payload, sig) = Self.usagePayload(snapshot, at: c.observedAt, provider: "codex",
                                                          accountKey: desk?.accountKey, includeObservedAt: desk != nil)
                    if sentUsage["codex"] != sig {
                        try await send("PUT", "/api/ingest/usage", payload, token: token)
                        sentUsage["codex"] = sig
                        sent = true
                    }
                }
                var gemini = supportsGeminiAccounts && !l.geminiQuota.accounts.isEmpty
                    ? l.geminiQuota.accounts : [l.geminiLimits].compactMap { $0 }
                if let cli = l.geminiQuota.cliLimits, !gemini.contains(where: { $0.account == nil }) {
                    gemini.append(cli)
                }
                for g in gemini {
                    let account = supportsGeminiAccounts ? g.account : nil
                    let snapshot = UsageSnapshot(limits: g.limitItems(now: g.observedAt), breakdown: [],
                                                 breakdownStart: nil, extra: nil, plan: g.planTitle)
                    let deskObservation = account.map { l.geminiQuota.throttleByKey[$0.key]?.lastSuccessAt == g.observedAt } ?? false
                    let (payload, sig) = Self.usagePayload(snapshot, at: g.observedAt, provider: "gemini",
                                                          accountKey: account?.key, accountName: account?.name,
                                                          includeObservedAt: deskObservation)
                    let key = "gemini:" + (account?.key ?? "default")
                    if sentUsage[key] != sig {
                        try await send("PUT", "/api/ingest/usage", payload, token: token)
                        sentUsage[key] = sig
                        sent = true
                    }
                }
                if try await syncSessions(l, token: token) { sent = true }
                if try await syncDaily(l, token: token) { sent = true }
                if try await syncThroughput(l, token: token) { sent = true }
            }
            if !sent && Date().timeIntervalSince(lastRequestAt) >= Self.heartbeatInterval - 5 {
                let hb = heartbeatPayload()
                try await sendHeartbeat(hb, token: token)
                sentHeartbeatSig = Self.signature(hb)
            }
            lastError = nil
        } catch SyncError.unauthorized {
            Cloud.shared.handleUnauthorized()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func syncSessions(_ l: LocalSnapshot, token: String) async throws -> Bool {
        let now = Date()
        var changed: [(id: String, sig: String, payload: [String: Any])] = []
        for s in l.sessions {
            let p = sessionPayload(s, now: now)
            let sig = Self.signature(p, excluding: ["status_at"])
            if sentSessions[s.id] != sig { changed.append((s.id, sig, p)) }
        }
        // 第一次同步可能有几百个会话：每批 100 个，最近的先发
        for start in stride(from: 0, to: changed.count, by: 100) {
            let batch = changed[start..<min(start + 100, changed.count)]
            try await send("POST", "/api/ingest/sessions", ["sessions": batch.map(\.payload)], token: token)
            for c in batch { sentSessions[c.id] = c.sig }
        }
        return !changed.isEmpty
    }

    private func syncDaily(_ l: LocalSnapshot, token: String) async throws -> Bool {
        let rows = Self.dailyRows(l)
        let full = sentDaily == nil
        let changed = full ? rows : rows.filter { sentDaily?[$0.key] != $0.sig }
        guard full || !changed.isEmpty else { return false }
        // 全量时第一批带 full，服务端先清掉这台 Mac 的旧数据
        var first = true
        for start in stride(from: 0, to: max(changed.count, 1), by: 1000) {
            let batch = changed[start..<min(start + 1000, changed.count)]
            try await send("PUT", "/api/ingest/daily", ["full": full && first, "rows": batch.map(\.payload)], token: token)
            first = false
        }
        var next = full ? [:] : (sentDaily ?? [:])
        for r in changed { next[r.key] = r.sig }
        sentDaily = next
        return true
    }

    private enum SyncError: Error { case unauthorized }

    private func sendHeartbeat(_ body: [String: Any], token: String) async throws {
        let data = try await send("POST", "/api/ingest/heartbeat", body, token: token)
        let response = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let supportsAccounts = response?["gemini_accounts"] as? Bool ?? false
        if supportsAccounts != supportsGeminiAccounts {
            sentUsage = sentUsage.filter { !$0.key.hasPrefix("gemini:") }
            supportsGeminiAccounts = supportsAccounts
        }
        supportsThroughput = response?["throughput"] as? Bool ?? false
    }

    /// 活跃期间每 4 秒上报一次实时吞吐与近 5 分钟 2 秒采样；空闲后补发一次归零即停。
    private func syncThroughput(_ l: LocalSnapshot, token: String) async throws -> Bool {
        guard supportsThroughput else { return false }
        let now = Date()
        let tp = Throughput(snapshot: l, now: now)
        let speed = tp.currentSpeed
        let active = speed > 0 || tp.generating > 0 || tp.tools > 0
        updateThroughputTimer(active: active)
        guard active || lastThroughputActive else { return false }
        if active && now.timeIntervalSince(lastThroughputPushAt) < 3.5 { return false }

        var bySource: [String: Double] = [:]
        for r in tp.readings where r.speed > 0 {
            bySource[r.source.rawValue] = (r.speed * 10).rounded() / 10
        }
        let payload: [String: Any] = [
            "updated_at": Self.ms(now),
            "total_speed": (speed * 10).rounded() / 10,
            "generating": tp.generating,
            "tools": tp.tools,
            "by_source": bySource,
            "samples": tp.wireSamples(windowSeconds: 300),
        ]
        try await send("PUT", "/api/ingest/throughput", payload, token: token)
        lastThroughputPushAt = now
        lastThroughputActive = active
        return true
    }

    private func updateThroughputTimer(active: Bool) {
        if active {
            guard throughputTimer == nil else { return }
            throughputTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.kick() }
            }
        } else {
            throughputTimer?.invalidate()
            throughputTimer = nil
        }
    }

    @discardableResult
    private func send(_ method: String, _ path: String, _ body: [String: Any], token: String) async throws -> Data {
        let (data, status) = try await Cloud.request(method, path, json: body, token: token)
        if status == 401 { throw SyncError.unauthorized }
        guard (200..<300).contains(status) else { throw CloudError.http(status) }
        lastRequestAt = Date()
        lastSyncAt = lastRequestAt
        return data
    }

    // MARK: 数据格式

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    private static func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }

    /// 字段排好序的 JSON，用来判断有没有变化
    private static func signature(_ p: [String: Any], excluding: Set<String> = []) -> String {
        let filtered = p.filter { !excluding.contains($0.key) }
        guard let d = try? JSONSerialization.data(withJSONObject: filtered, options: [.sortedKeys]) else { return UUID().uuidString }
        return String(decoding: d, as: UTF8.self)
    }

    static func usagePayload(_ u: UsageSnapshot, at: Date, provider: String, accountKey: String? = nil,
                             accountName: String? = nil, includeObservedAt: Bool = false) -> ([String: Any], String) {
        let limits: [[String: Any]] = u.limits.map { l in
            var d: [String: Any] = ["kind": l.kind, "title": l.title, "percent": l.percent]
            if let s = l.scope { d["scope"] = s }
            if let s = l.severity { d["severity"] = s }
            if let r = l.resetsAt { d["resets_at"] = ms(r) }
            return d
        }
        var payload: [String: Any] = ["provider": provider, "limits": limits, "fetched_at": ms(at)]
        if let plan = u.plan { payload["plan"] = plan }
        if let accountKey { payload["account_key"] = accountKey }
        if let accountName { payload["account_name"] = accountName }
        // AgentDesk 的成功采集时间参与去重，同样的额度再查成功也能让另一台 Mac 看见；服务端仍按原频率归档历史。
        let sigLimits = limits.map { $0.filter { $0.key != "title" } }
        let sig = signature(["plan": u.plan ?? "", "limits": sigLimits, "account_key": accountKey ?? "default",
                             "sample": includeObservedAt ? ms(at) : Int64(at.timeIntervalSince1970 / 900)])
        return (payload, sig)
    }

    /// 扫描器在没有标题时填的占位文字，不上传
    private static let untitled: Set<String> = ["（无标题）", "(untitled)", "（無題）", "(제목 없음)"]

    private func heartbeatPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "app_version": Self.appVersion,
            "device_name": Host.current().localizedName ?? "Mac",
        ]
        if let mid = Cloud.machineId {
            payload["machine_id"] = mid
        }
        if let capabilities {
            payload["capabilities"] = capabilities.jsonObject()
        }
        if let local {
            payload["gemini_account_key"] = local.geminiQuota.activeKey as Any? ?? NSNull()
            let cutoff = Date().addingTimeInterval(-30 * 86400)
            var seen = Set<String>()
            var projects: [String] = []
            for s in local.sessions where s.end >= cutoff && s.cwd != nil {
                let p = s.project.trimmingCharacters(in: .whitespacesAndNewlines)
                if !p.isEmpty && !p.contains("/") && !p.contains("\\") && seen.insert(p).inserted {
                    projects.append(p)
                    if projects.count >= 200 { break }
                }
            }
            payload["projects"] = projects
        }
        return payload
    }

    private func sessionPayload(_ s: SessionSummary, now: Date) -> [String: Any] {
        let hookState = HookManager.shared.hookState(for: s.id)
        let active = s.isActive(now: now)
        let resolvedStatus: String
        let resolvedStatusAt: Date
        var resolvedDetail: String? = nil

        if let h = hookState, h.updatedAt >= s.end.addingTimeInterval(-5) {
            resolvedStatus = h.effectiveStatus(now: now)
            resolvedStatusAt = h.updatedAt
            if let detail = h.detail, !detail.isEmpty, (!h.isPromptExcerpt || uploadTitles) {
                resolvedDetail = detail
            }
        } else {
            resolvedStatus = active ? "running" : "done"
            resolvedStatusAt = active ? now : s.end
        }

        var p: [String: Any] = [
            "id": s.id,
            "source": s.source.rawValue,
            "project": s.project,
            "model": s.mainModel,
            "status": resolvedStatus,
            "status_at": Self.ms(resolvedStatusAt),
            "started_at": Self.ms(s.start),
            "last_activity_at": Self.ms(s.end),
            "tokens_in": s.tokens.input,
            "tokens_out": s.tokens.output,
            "tokens_cache_read": s.tokens.cacheRead,
            "tokens_cache_write": s.tokens.cacheWrite,
            "requests": s.requests,
        ]
        if s.source == .gemini && s.isAntigravityCLI { p["is_antigravity_cli"] = true }
        if let resolvedDetail { p["status_detail"] = resolvedDetail }
        if uploadTitles && !Self.untitled.contains(s.title) { p["title"] = s.title }
        return p
    }

    /// 按天 + 项目 + 模型 + 会话汇总。带上会话 ID，云端才能在多台 Mac 上报同一会话时只算一次。
    static func dailyRows(_ l: LocalSnapshot) -> [(key: String, sig: String, payload: [String: Any])] {
        struct Agg { var t = TokenCount(); var n = 0 }
        var by: [String: (day: String, project: String, model: String, source: String, session: String, agg: Agg)] = [:]
        for m in l.messages {
            let day = SharedCloud.dayString(m.ts)
            let session = m.sessionId ?? ""
            let key = "\(day)|\(m.project)|\(m.model)|\(m.source.rawValue)|\(session)"
            var e = by[key] ?? (day, m.project, m.model, m.source.rawValue, session, Agg())
            e.agg.t += m.tokens
            e.agg.n += 1
            by[key] = e
        }
        return by.map { key, e in
            let t = e.agg.t
            return (key, "\(t.input)|\(t.output)|\(t.cacheRead)|\(t.cacheWrite)|\(e.agg.n)", [
                "day": e.day, "project": e.project, "model": e.model,
                "source": e.source, "session_id": e.session,
                "tokens_in": t.input, "tokens_out": t.output,
                "tokens_cache_read": t.cacheRead, "tokens_cache_write": t.cacheWrite,
                "requests": e.agg.n,
            ])
        }
    }
}
