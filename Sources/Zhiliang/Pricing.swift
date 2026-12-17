import Foundation

/// 按官方 API 标价估算「这些用量如果按 API 付费值多少钱」（API 等值）。
/// 包月套餐实际不按这个收费，界面上一律标「API 等值」。价格未知的模型不算，单独计数提示。
/// 价格：美元 / 百万 token（Anthropic / OpenAI / Google 已公开官方 API 标价）。
enum Pricing {
    struct Price {
        let input: Double
        let output: Double
        let cacheRead: Double
        let cacheWrite: Double
    }

    /// 按模型 id 的前缀匹配，越具体的放越前面
    private static let table: [(prefix: String, price: Price)] = [
        // Anthropic Claude 官方 API 标价
        ("claude-fable-5-2", .init(input: 8, output: 40, cacheRead: 0.20, cacheWrite: 10)),
        ("claude-mythos-5-2", .init(input: 8, output: 40, cacheRead: 0.20, cacheWrite: 10)),
        ("claude-fable-5", .init(input: 10, output: 50, cacheRead: 1.0, cacheWrite: 12.5)),
        ("claude-mythos-5", .init(input: 10, output: 50, cacheRead: 1.0, cacheWrite: 12.5)),
        ("claude-opus-5-5", .init(input: 4, output: 20, cacheRead: 0.20, cacheWrite: 5)),
        ("claude-opus-5", .init(input: 5, output: 25, cacheRead: 0.50, cacheWrite: 6.25)),
        ("claude-opus-4-8", .init(input: 5, output: 25, cacheRead: 0.50, cacheWrite: 6.25)),
        ("claude-opus-4-7", .init(input: 5, output: 25, cacheRead: 0.50, cacheWrite: 6.25)),
        ("claude-opus-4-6", .init(input: 5, output: 25, cacheRead: 0.50, cacheWrite: 6.25)),
        ("claude-opus-4-5", .init(input: 5, output: 25, cacheRead: 0.50, cacheWrite: 6.25)),
        ("claude-opus-4", .init(input: 15, output: 75, cacheRead: 1.50, cacheWrite: 18.75)),
        ("claude-sonnet-5-5", .init(input: 2, output: 10, cacheRead: 0.10, cacheWrite: 2.5)),
        ("claude-sonnet-5", .init(input: 2, output: 10, cacheRead: 0.20, cacheWrite: 2.5)),
        ("claude-sonnet-4", .init(input: 3, output: 15, cacheRead: 0.30, cacheWrite: 3.75)),
        ("claude-haiku-5-5", .init(input: 0.10, output: 0.50, cacheRead: 0.01, cacheWrite: 0.125)),
        ("claude-haiku-4-5", .init(input: 1, output: 5, cacheRead: 0.10, cacheWrite: 1.25)),
        // OpenAI 官方 API 标价（2026-12）
        ("gpt-6.2-astra", .init(input: 8.0, output: 40.0, cacheRead: 0.40, cacheWrite: 10.0)),
        ("gpt-6.2-sol", .init(input: 2.0, output: 10.0, cacheRead: 0.10, cacheWrite: 2.50)),
        ("gpt-6.1-sol", .init(input: 2.0, output: 10.0, cacheRead: 0.10, cacheWrite: 2.50)),
        ("gpt-5.4-codex", .init(input: 2.50, output: 15.0, cacheRead: 0.25, cacheWrite: 0)),
        ("gpt-5.4", .init(input: 2.50, output: 15.0, cacheRead: 0.25, cacheWrite: 0)),
        ("gpt-5.3-codex", .init(input: 1.75, output: 14.0, cacheRead: 0.175, cacheWrite: 0)),
        ("gpt-5.2-codex", .init(input: 1.75, output: 14.0, cacheRead: 0.175, cacheWrite: 0)),
        ("gpt-5.2", .init(input: 1.75, output: 14.0, cacheRead: 0.175, cacheWrite: 0)),
        ("gpt-5.1-codex-mini", .init(input: 0.25, output: 2.0, cacheRead: 0.025, cacheWrite: 0)),
        ("gpt-5.1-codex", .init(input: 1.25, output: 10.0, cacheRead: 0.125, cacheWrite: 0)),
        ("gpt-5.1", .init(input: 1.25, output: 10.0, cacheRead: 0.125, cacheWrite: 0)),
        ("gpt-5-mini", .init(input: 0.25, output: 2.0, cacheRead: 0.025, cacheWrite: 0)),
        ("gpt-5-nano", .init(input: 0.05, output: 0.40, cacheRead: 0.005, cacheWrite: 0)),
        ("gpt-5-codex", .init(input: 1.25, output: 10.0, cacheRead: 0.125, cacheWrite: 0)),
        ("gpt-5", .init(input: 1.25, output: 10.0, cacheRead: 0.125, cacheWrite: 0)),
        ("gpt-4.1-mini", .init(input: 0.40, output: 1.60, cacheRead: 0.10, cacheWrite: 0)),
        ("gpt-4.1-nano", .init(input: 0.10, output: 0.40, cacheRead: 0.025, cacheWrite: 0)),
        ("gpt-4.1", .init(input: 2.0, output: 8.0, cacheRead: 0.50, cacheWrite: 0)),
        ("gpt-4o-mini", .init(input: 0.15, output: 0.60, cacheRead: 0.075, cacheWrite: 0)),
        ("gpt-4o", .init(input: 2.50, output: 10.0, cacheRead: 1.25, cacheWrite: 0)),
        ("o4-mini", .init(input: 1.10, output: 4.40, cacheRead: 0.275, cacheWrite: 0)),
        ("o3-mini", .init(input: 1.10, output: 4.40, cacheRead: 0.55, cacheWrite: 0)),
        ("o3", .init(input: 2.0, output: 8.0, cacheRead: 0.50, cacheWrite: 0)),
        // Google Gemini 官方 API 标价（2026-12）
        ("gemini-4-carbon", .init(input: 4.0, output: 20.0, cacheRead: 0.20, cacheWrite: 0)),
        ("gemini-4-argon", .init(input: 4.0, output: 20.0, cacheRead: 0.20, cacheWrite: 0)),
        ("gemini-4-neon", .init(input: 3.0, output: 15.0, cacheRead: 0.15, cacheWrite: 0)),
        ("gemini-4-hydrogen", .init(input: 1.50, output: 7.50, cacheRead: 0.075, cacheWrite: 0)),
        ("gemini-3.8-flash", .init(input: 0.075, output: 0.30, cacheRead: 0.01875, cacheWrite: 0)),
        ("gemini-3.1-pro", .init(input: 1.25, output: 5.0, cacheRead: 0.3125, cacheWrite: 0)),
        ("gemini-3.0-pro", .init(input: 1.25, output: 5.0, cacheRead: 0.3125, cacheWrite: 0)),
        ("gemini-2.5-pro", .init(input: 1.25, output: 5.0, cacheRead: 0.3125, cacheWrite: 0)),
        ("gemini-2.5-flash", .init(input: 0.15, output: 0.60, cacheRead: 0.0375, cacheWrite: 0)),
        ("gemini-2.0-flash", .init(input: 0.10, output: 0.40, cacheRead: 0.025, cacheWrite: 0)),
        ("gemini-1.5-pro", .init(input: 1.25, output: 5.0, cacheRead: 0.3125, cacheWrite: 0)),
        ("gemini-1.5-flash", .init(input: 0.075, output: 0.30, cacheRead: 0.01875, cacheWrite: 0)),
    ]

    static func price(for model: String) -> Price? {
        let m = model.lowercased()
        return table.first { m.hasPrefix($0.prefix) }?.price
    }

    /// 一条回复的 API 等值费用；模型价格未知返回 nil
    static func cost(model: String, tokens t: TokenCount) -> Double? {
        guard let p = price(for: model) else { return nil }
        return (Double(t.input) * p.input + Double(t.output) * p.output
              + Double(t.cacheRead) * p.cacheRead + Double(t.cacheWrite) * p.cacheWrite) / 1_000_000
    }
}

/// 一段时间里的汇总：面板「今天」和用量历史窗口都用它
struct UsageStats {
    var tokens = TokenCount()
    var requests = 0
    var cost = 0.0
    var unpricedRequests = 0
    /// 有耗时的回复：输出 token 之和、耗时之和（算平均速度）
    var timedOutput = 0
    var timedSeconds = 0.0
    var peakSpeed = 0.0
    var peakAt: Date?

    /// 输入（含缓存读写）
    var inputAll: Int { tokens.input + tokens.cacheRead + tokens.cacheWrite }
    /// 平均速度 tok/s：输出 token ÷ 回复花的时间
    var avgSpeed: Double? { timedSeconds > 0 ? Double(timedOutput) / timedSeconds : nil }

    mutating func add(_ m: MessageUsage) {
        tokens += m.tokens
        requests += 1
        if let c = Pricing.cost(model: m.model, tokens: m.tokens) { cost += c } else { unpricedRequests += 1 }
        if let (out, d) = m.timed {
            timedOutput += out
            timedSeconds += d
            // 峰值只看输出够多、时间够长的回复，否则几个 token / 零点几秒算出来的速度没有意义
            if m.tokens.output >= 200, d >= 2 {
                let s = Double(m.tokens.output) / d
                if s > peakSpeed { peakSpeed = s; peakAt = m.ts }
            }
        }
    }

    static func of<S: Sequence>(_ messages: S) -> UsageStats where S.Element == MessageUsage {
        var s = UsageStats()
        for m in messages { s.add(m) }
        return s
    }
}

/// AI 模型厂商：优先按模型归属识别（例如在 Antigravity 里运行的 Claude Opus 归入 Anthropic），未知模型再按来源兜底。
enum AIVendor: String, CaseIterable, Identifiable, Hashable {
    case anthropic, openai, google
    var id: String { rawValue }

    var title: String {
        switch self {
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        case .google: return "Google"
        }
    }

    static func detect(model: String, source: Source? = nil) -> AIVendor {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if m.contains("claude") || m.contains("opus") || m.contains("sonnet") || m.contains("haiku")
            || m.contains("fable") || m.contains("mythos") {
            return .anthropic
        }
        if m.hasPrefix("gpt") || m.hasPrefix("codex") || m.hasPrefix("o1") || m.hasPrefix("o3") || m.hasPrefix("o4")
            || m.contains("openai") || m.contains("chatgpt") {
            return .openai
        }
        if m.contains("gemini") || m.contains("orchestrator") || m.contains("gemma") {
            return .google
        }
        switch source {
        case .codex, .opencode: return .openai
        case .gemini: return .google
        case .claude, .none: return .anthropic
        }
    }

    static func detect(model: String, sourceRaw: String?) -> AIVendor {
        detect(model: model, source: sourceRaw.flatMap(Source.init(rawValue:)))
    }
}

/// 按 AI 厂商汇总的 token 拆解与 API 预估金额。
struct VendorUsage: Identifiable {
    let vendor: AIVendor
    var tokens = TokenCount()
    var requests = 0
    var cost = 0.0
    var unpricedRequests = 0

    var id: String { vendor.id }
    /// 缓存 token 总计（缓存读 + 缓存写）
    var cacheTotal: Int { tokens.cacheRead + tokens.cacheWrite }

    mutating func add(model: String, tokens t: TokenCount, requests req: Int = 1) {
        tokens += t
        requests += req
        if let c = Pricing.cost(model: model, tokens: t) {
            cost += c
        } else {
            unpricedRequests += req
        }
    }

    var costText: String {
        if cost == 0 && unpricedRequests > 0 {
            return L("未定价", "Unpriced", ja: "価格不明", ko: "미정")
        }
        return (unpricedRequests > 0 ? "≥" : "") + Fmt.money(cost)
    }

    var costHelp: String {
        var lines = [
            L("\(vendor.title) · 总计 \(Fmt.tokens(tokens.total))（输入 \(Fmt.tokens(tokens.input)) · 输出 \(Fmt.tokens(tokens.output)) · 缓存读 \(Fmt.tokens(tokens.cacheRead)) · 缓存写 \(Fmt.tokens(tokens.cacheWrite))）",
              "\(vendor.title) · Total \(Fmt.tokens(tokens.total)) (In \(Fmt.tokens(tokens.input)) · Out \(Fmt.tokens(tokens.output)) · Cache read \(Fmt.tokens(tokens.cacheRead)) · Cache write \(Fmt.tokens(tokens.cacheWrite)))",
              ja: "\(vendor.title) · 合計 \(Fmt.tokens(tokens.total))（入力 \(Fmt.tokens(tokens.input)) · 出力 \(Fmt.tokens(tokens.output)) · キャッシュ読 \(Fmt.tokens(tokens.cacheRead)) · キャッシュ書 \(Fmt.tokens(tokens.cacheWrite))）",
              ko: "\(vendor.title) · 합계 \(Fmt.tokens(tokens.total)) (입력 \(Fmt.tokens(tokens.input)) · 출력 \(Fmt.tokens(tokens.output)) · 캐시 읽기 \(Fmt.tokens(tokens.cacheRead)) · 캐시 쓰기 \(Fmt.tokens(tokens.cacheWrite)))"),
            L("请求 \(Fmt.count(requests)) 次 · 按已公开官方 API 单价估算",
              "\(Fmt.count(requests)) requests · Estimated from published official API prices",
              ja: "\(Fmt.count(requests)) 回のリクエスト · 公開公式 API 単価で試算",
              ko: "요청 \(Fmt.count(requests))회 · 공개된 공식 API 단가로 추정"),
        ]
        if unpricedRequests > 0 {
            lines.append(L("其中 \(Fmt.count(unpricedRequests)) 次请求使用了未公开 API 定价的模型，未计入金额。",
                           "\(Fmt.count(unpricedRequests)) requests used models without published API prices and are excluded.",
                           ja: "うち \(Fmt.count(unpricedRequests)) 件は API 価格未公開モデルのため金額に含まれていません。",
                           ko: "이 중 \(Fmt.count(unpricedRequests))건은 공식 API 가격이 공개되지 않은 모델이라 금액에서 제외되었습니다."))
        }
        return lines.joined(separator: "\n")
    }
}

extension Fmt {
    static func money(_ v: Double) -> String {
        if v >= 1000 { return String(format: "US$%.0f", v) }
        return String(format: "US$%.2f", v)
    }

    static func speed(_ v: Double) -> String {
        v >= 1000 ? String(format: "%.2fk", v / 1000) : String(format: "%.0f", v)
    }

    static func count(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }
}
