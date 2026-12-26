import Foundation

/// Token counts for a session.
///
/// Cache reads and cache writes are tracked separately because they are priced
/// separately; collapsing them into one number makes the cost estimate wrong by
/// roughly an order of magnitude on a cache-heavy session.
public struct TokenUsage: Codable, Sendable, Equatable {
    public var input: Int
    public var output: Int
    public var cacheCreation: Int
    /// The part of `cacheCreation` written with a one-hour lifetime, which
    /// costs more than a five-minute write. Already inside `cacheCreation`, so
    /// `total` does not add it.
    public var cacheCreation1h: Int
    public var cacheRead: Int

    /// `input` excludes cached and cache-write tokens. An adapter whose source
    /// reports an inclusive figure subtracts them first.
    public init(input: Int = 0, output: Int = 0, cacheCreation: Int = 0, cacheCreation1h: Int = 0, cacheRead: Int = 0) {
        self.input = input
        self.output = output
        self.cacheCreation = cacheCreation
        self.cacheCreation1h = cacheCreation1h
        self.cacheRead = cacheRead
    }

    public static let zero = TokenUsage()

    /// The change from an earlier reading of one cumulative counter.
    func since(_ earlier: TokenUsage) -> TokenUsage {
        TokenUsage(
            input: input - earlier.input,
            output: output - earlier.output,
            cacheCreation: cacheCreation - earlier.cacheCreation,
            cacheCreation1h: cacheCreation1h - earlier.cacheCreation1h,
            cacheRead: cacheRead - earlier.cacheRead
        )
    }

    public var total: Int { input + output + cacheCreation + cacheRead }

    public static func + (lhs: TokenUsage, rhs: TokenUsage) -> TokenUsage {
        TokenUsage(
            input: lhs.input + rhs.input,
            output: lhs.output + rhs.output,
            cacheCreation: lhs.cacheCreation + rhs.cacheCreation,
            cacheCreation1h: lhs.cacheCreation1h + rhs.cacheCreation1h,
            cacheRead: lhs.cacheRead + rhs.cacheRead
        )
    }

    public static func += (lhs: inout TokenUsage, rhs: TokenUsage) { lhs = lhs + rhs }
}
