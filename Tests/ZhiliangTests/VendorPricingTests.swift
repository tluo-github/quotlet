import XCTest
@testable import Zhiliang

final class VendorPricingTests: XCTestCase {
    func testVendorDetectionPrefersModelFamilyAndFallsBackToSource() {
        XCTAssertEqual(AIVendor.detect(model: "claude-opus-5-5", source: .gemini), .anthropic)
        XCTAssertEqual(AIVendor.detect(model: "gpt-5.3-codex", source: .codex), .openai)
        XCTAssertEqual(AIVendor.detect(model: "gpt-6.2-sol", source: .codex), .openai)
        XCTAssertEqual(AIVendor.detect(model: "o3-mini", source: .codex), .openai)
        XCTAssertEqual(AIVendor.detect(model: "gemini-4-neon-high", source: .gemini), .google)
        XCTAssertEqual(AIVendor.detect(model: "orchestrator-neon", source: .gemini), .google)
        XCTAssertEqual(AIVendor.detect(model: "unknown-model", source: .codex), .openai)
        XCTAssertEqual(AIVendor.detect(model: "unknown-model", source: .gemini), .google)
        XCTAssertEqual(AIVendor.detect(model: "unknown-model", source: .claude), .anthropic)
    }

    func testOpenAIPublishedPricingAndUnpricedPreviewModels() throws {
        let tokens = TokenCount(input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheWrite: 0)
        let gpt62Sol = try XCTUnwrap(Pricing.cost(model: "gpt-6.2-sol", tokens: tokens))
        XCTAssertEqual(gpt62Sol, 2.0 + 10.0 + 0.10, accuracy: 0.0001)

        let gpt62Astra = try XCTUnwrap(Pricing.cost(model: "gpt-6.2-astra", tokens: tokens))
        XCTAssertEqual(gpt62Astra, 8.0 + 40.0 + 0.40, accuracy: 0.0001)

        let gpt53 = try XCTUnwrap(Pricing.cost(model: "gpt-5.3-codex", tokens: tokens))
        XCTAssertEqual(gpt53, 1.75 + 14.0 + 0.175, accuracy: 0.0001)

        let gpt54 = try XCTUnwrap(Pricing.cost(model: "gpt-5.4", tokens: tokens))
        XCTAssertEqual(gpt54, 2.50 + 15.0 + 0.25, accuracy: 0.0001)

        XCTAssertNil(Pricing.cost(model: "codex-auto.review", tokens: tokens))
    }

    func testLocalSnapshotAggregatesVendorTokensAndCosts() {
        let now = Date(timeIntervalSince1970: 1_796_623_000)
        let msgs: [MessageUsage] = [
            // Claude Opus via Claude Code (priced)
            MessageUsage(ts: now, model: "claude-opus-5-5",
                         tokens: TokenCount(input: 500_000, output: 100_000, cacheRead: 1_000_000, cacheWrite: 200_000),
                         source: .claude),
            // Claude Sonnet via Antigravity (still归入 Anthropic!)
            MessageUsage(ts: now, model: "claude-sonnet-5-5",
                         tokens: TokenCount(input: 500_000, output: 100_000, cacheRead: 0, cacheWrite: 0),
                         source: .gemini),
            // OpenAI GPT-6.2 Sol (priced) + Codex auto.review (unpriced)
            MessageUsage(ts: now, model: "gpt-6.2-sol",
                         tokens: TokenCount(input: 1_000_000, output: 0, cacheRead: 0, cacheWrite: 0),
                         source: .codex),
            MessageUsage(ts: now, model: "codex-auto.review",
                         tokens: TokenCount(input: 100_000, output: 50_000, cacheRead: 2_000_000, cacheWrite: 0),
                         source: .codex),
            // Google Gemini 4 Neon (priced: 0.2*3 + 0.1*15 + 0.5*0.15 = 2.175)
            MessageUsage(ts: now, model: "gemini-4-neon-high",
                         tokens: TokenCount(input: 200_000, output: 100_000, cacheRead: 500_000, cacheWrite: 0),
                         source: .gemini),
        ]
        let snap = LocalSnapshot(sessions: [], messages: msgs)
        let vendors = snap.vendors(since: now.addingTimeInterval(-3600))
        XCTAssertEqual(vendors.map(\.vendor), [.openai, .anthropic, .google])

        let openai = vendors[0]
        XCTAssertEqual(openai.tokens.total, 3_150_000)
        XCTAssertEqual(openai.tokens.input, 1_100_000)
        XCTAssertEqual(openai.tokens.output, 50_000)
        XCTAssertEqual(openai.cacheTotal, 2_000_000)
        XCTAssertEqual(openai.requests, 2)
        XCTAssertEqual(openai.cost, 2.0, accuracy: 0.001)
        XCTAssertEqual(openai.unpricedRequests, 1)
        XCTAssertEqual(openai.costText, "≥US$2.00")

        let anthropic = vendors[1]
        XCTAssertEqual(anthropic.tokens.total, 2_400_000)
        XCTAssertEqual(anthropic.requests, 2)
        XCTAssertEqual(anthropic.unpricedRequests, 0)
        // Opus: 0.5*4 + 0.1*20 + 1*0.2 + 0.2*5 = 5.2; Sonnet: 0.5*2 + 0.1*10 = 2.0 => 7.2
        XCTAssertEqual(anthropic.cost, 7.2, accuracy: 0.001)

        let google = vendors[2]
        XCTAssertEqual(google.tokens.total, 800_000)
        XCTAssertEqual(google.cost, 2.175, accuracy: 0.001)
        XCTAssertEqual(google.unpricedRequests, 0)
        XCTAssertEqual(google.costText, "US$2.17")
    }
}
