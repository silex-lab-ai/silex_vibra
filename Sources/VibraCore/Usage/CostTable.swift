import Foundation

/// Cost in US dollars per million tokens, split by the chargeable classes.
///
/// `cacheCreation` is a cache *write*: you pay to fill the cache (typically
/// 1.25x the input rate). `cacheRead` is a cache *hit* (typically 0.1x the
/// input rate or less). Keeping them separate matters because a cache-heavy
/// session is dominated by cache reads, not by fresh input.
public struct ModelRate: Sendable, Equatable {
    public let input: Double
    public let output: Double
    public let cacheCreation: Double
    /// The rate for a cache write that lives one hour.
    public let cacheCreation1h: Double
    public let cacheRead: Double

    public init(input: Double, output: Double, cacheCreation: Double, cacheCreation1h: Double, cacheRead: Double) {
        self.input = input
        self.output = output
        self.cacheCreation = cacheCreation
        self.cacheCreation1h = cacheCreation1h
        self.cacheRead = cacheRead
    }

    /// The average rate of `usage`'s cache writes, given how many of them were
    /// one-hour writes. The only place the two write rates are combined.
    public func cacheWrite(for usage: TokenUsage) -> Double {
        guard usage.cacheCreation > 0 else { return cacheCreation }
        let share = Double(usage.cacheCreation1h) / Double(usage.cacheCreation)
        return cacheCreation + share * (cacheCreation1h - cacheCreation)
    }
}

/// Lookup table of model pricing. An unknown model returns `nil` — we would
/// rather under-report cost than invent a number.
///
/// A model matches by its exact name, never by family: one family's versions
/// differ in price by more than three times.
public enum CostTable {
    // Rates last verified: 2026-12-25, from
    //   https://platform.claude.com/docs/en/about-claude/pricing
    //   https://developers.openai.com/api/docs/pricing
    //   https://api-docs.deepseek.com/quick_start/pricing
    //
    // These are standard base rates. A request over a vendor's long-prompt
    // threshold (100k tokens for Haiku 5.5, 272k for GPT) costs more than this.
    private static let rates: [String: ModelRate] = {
        var table: [String: ModelRate] = [:]

        /// Anthropic writes cost 1.25x input for five minutes and 2x for an hour.
        func claude(_ models: String..., input: Double, output: Double, read: Double) {
            for model in models {
                table["claude-" + model] = ModelRate(
                    input: input, output: output,
                    cacheCreation: input * 1.25, cacheCreation1h: input * 2, cacheRead: read)
            }
        }
        claude("fable-5-2", "mythos-5-2", input: 8, output: 40, read: 0.20)
        claude("fable-5-1", "mythos-5-1", input: 10, output: 50, read: 0.25)
        claude("fable-5", "mythos-5", input: 10, output: 50, read: 1)
        claude("opus-5-6", "opus-5-5", input: 4, output: 20, read: 0.20)
        claude("opus-5", "opus-4-8", "opus-4-7", "opus-4-6", "opus-4-5", input: 5, output: 25, read: 0.50)
        claude("opus-4-1", "opus-4", input: 15, output: 75, read: 1.50)
        claude("sonnet-5-6", "sonnet-5-5", input: 2, output: 10, read: 0.10)
        claude("sonnet-5", input: 2, output: 10, read: 0.20)
        claude("sonnet-4-6", "sonnet-4-5", "sonnet-4", input: 3, output: 15, read: 0.30)
        claude("haiku-5-5", input: 0.10, output: 0.50, read: 0.01)
        claude("haiku-4-5", input: 1, output: 5, read: 0.10)

        /// OpenAI writes cost 1.25x input. Codex does not record a write's
        /// lifetime, so the longer tier never applies.
        func gpt(_ models: String..., input: Double, output: Double, read: Double) {
            for model in models {
                table["gpt-" + model] = ModelRate(
                    input: input, output: output,
                    cacheCreation: input * 1.25, cacheCreation1h: input * 1.25, cacheRead: read)
            }
        }
        gpt("6.3-astra", "6.2-astra", input: 8, output: 40, read: 0.40)
        gpt("6-astra", input: 10, output: 50, read: 1)
        gpt("6.2-sol", "6.1-sol", input: 2, output: 10, read: 0.10)
        gpt("6-sol", input: 2, output: 10, read: 0.20)
        gpt("6.1-terra", input: 1, output: 5, read: 0.05)
        gpt("6-luna", input: 0.10, output: 0.50, read: 0.01)
        gpt("5.6-sol", input: 5, output: 30, read: 0.50)
        gpt("5.6-terra", input: 2, output: 12, read: 0.20)
        gpt("5.6-luna", input: 0.20, output: 1.20, read: 0.02)

        /// DeepSeek bills a cache miss as input and has no write charge. These
        /// are the off-peak rates, which cover 133 of a week's 168 hours. Peak
        /// hours cost twice as much, and session totals carry no time of day.
        func deepseek(_ models: String..., input: Double, output: Double, read: Double) {
            for model in models {
                table["deepseek-" + model] = ModelRate(
                    input: input, output: output,
                    cacheCreation: input, cacheCreation1h: input, cacheRead: read)
            }
        }
        deepseek("flash", "v4-flash", "v4-flash-vision-exp", input: 0.15, output: 0.60, read: 0.003)
        deepseek("v4-pro", input: 0.66, output: 1.98, read: 0.022)
        return table
    }()

    /// The table key for a model name as an agent reports it, or `nil` when the
    /// model is not listed. Accepts a provider prefix (`copilot/`,
    /// `us.anthropic.`), a release date, a Bedrock revision and a context-window
    /// tag such as `[1m]`.
    public static func canonicalModel(_ model: String?) -> String? {
        guard var name = model?.lowercased(),
              let start = name.range(of: #"(?<![a-z0-9])(claude|gpt|deepseek)-"#, options: .regularExpression)
        else { return nil }
        name = String(name[start.lowerBound...])
        for suffix in [#"\[[0-9a-z]+\]$"#, #"-v[0-9]+(:[0-9]+)?$"#, #"[-@](20[0-9]{6}|20[0-9]{2}-[0-9]{2}-[0-9]{2})$"#] {
            name = name.replacingOccurrences(of: suffix, with: "", options: .regularExpression)
        }
        if name.hasPrefix("claude-") { name = name.replacingOccurrences(of: ".", with: "-") }
        return rates[name] == nil ? nil : name
    }

    public static func rate(for model: String?) -> ModelRate? {
        canonicalModel(model).flatMap { rates[$0] }
    }
}
