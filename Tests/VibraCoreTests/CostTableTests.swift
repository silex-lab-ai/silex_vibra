import Foundation
import Testing
@testable import VibraCore

struct CostTableTests {
    /// Published prices, dollars per million tokens, read 2026-12-25.
    @Test(arguments: [
        ("claude-fable-5-2", 8.0, 40.0, 10.0, 16.0, 0.20),
        ("claude-fable-5-1", 10.0, 50.0, 12.5, 20.0, 0.25),
        ("claude-opus-5-6", 4.0, 20.0, 5.0, 8.0, 0.20),
        ("claude-opus-5", 5.0, 25.0, 6.25, 10.0, 0.50),
        ("claude-opus-4-1", 15.0, 75.0, 18.75, 30.0, 1.50),
        ("claude-sonnet-5-6", 2.0, 10.0, 2.5, 4.0, 0.10),
        ("claude-sonnet-4-6", 3.0, 15.0, 3.75, 6.0, 0.30),
        ("claude-haiku-5-5", 0.10, 0.50, 0.125, 0.20, 0.01),
        ("claude-haiku-4-5", 1.0, 5.0, 1.25, 2.0, 0.10),
        ("gpt-6.3-astra", 8.0, 40.0, 10.0, 10.0, 0.40),
        ("gpt-6.2-sol", 2.0, 10.0, 2.5, 2.5, 0.10),
        ("gpt-5.6-sol", 5.0, 30.0, 6.25, 6.25, 0.50),
        ("deepseek-v4-pro", 0.66, 1.98, 0.66, 0.66, 0.022),
    ])
    func publishedRates(
        model: String, input: Double, output: Double, write: Double, write1h: Double, read: Double
    ) throws {
        let rate = try #require(CostTable.rate(for: model))
        for (got, want) in [(rate.input, input), (rate.output, output), (rate.cacheCreation, write),
                            (rate.cacheCreation1h, write1h), (rate.cacheRead, read)] {
            #expect(abs(got - want) < 1e-9)
        }
    }

    @Test(arguments: [
        ("claude-haiku-4-5-20251001", "claude-haiku-4-5"),
        ("claude-opus-4-20250514", "claude-opus-4"),
        ("us.anthropic.claude-opus-4-5-20251101-v1:0", "claude-opus-4-5"),
        ("claude-opus-4-6@20260101", "claude-opus-4-6"),
        ("claude-opus-5-6[1m]", "claude-opus-5-6"),
        ("copilot/claude-sonnet-4.5", "claude-sonnet-4-5"),
        ("us.openai.gpt-6.2-sol", "gpt-6.2-sol"),
        ("gpt-6.2-sol-2026-11-02", "gpt-6.2-sol"),
    ])
    func decoratedNamesResolve(reported: String, key: String) {
        #expect(CostTable.canonicalModel(reported) == key)
    }

    /// A new version of a known family is unpriced until its price is listed.
    @Test(arguments: ["chatgpt-6-sol", "notclaude-opus-4", "claude-opus-9", "claude-opus-5-6-mini", "gpt-6.9-sol", "gpt-6", "deepseek-chat",
                      "gemini-3-flash", "some-random-model", "openai", "<synthetic>", ""])
    func unlistedModelReturnsNil(model: String) {
        #expect(CostTable.rate(for: model) == nil)
    }

    @Test func missingModelReturnsNil() {
        #expect(CostTable.rate(for: nil) == nil)
    }

    @Test func oneHourWritesCostTheirOwnRate() throws {
        // Opus 5.6: 1M at the $5 five-minute rate plus 2M at the $8 one-hour rate.
        let rate = try #require(CostTable.rate(for: "claude-opus-5-6"))
        let usage = TokenUsage(cacheCreation: 3_000_000, cacheCreation1h: 2_000_000)
        #expect(abs(UsageAggregator.cost(usage, rate: rate) - 21.0) < 1e-9)
    }
}
