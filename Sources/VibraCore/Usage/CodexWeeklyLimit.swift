import Foundation

/// How much of the ChatGPT plan's weekly Codex allowance was used, as Codex
/// last recorded it. It covers the whole account, not one session.
public struct CodexWeeklyLimit: Encodable, Sendable, Equatable {
    public let usedPercent: Double
    public let resetsAt: Date
    public let observedAt: Date

    static let windowMinutes = 7 * 24 * 60

    public init(usedPercent: Double, resetsAt: Date, observedAt: Date) {
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.observedAt = observedAt
    }

    /// Reads a `token_count` record. Nil for one without a weekly window, which
    /// is what an API key or another provider writes, and for a limit that
    /// covers only one model.
    init?(line: String) {
        guard lineContains(line, "\"rate_limits\""),
              let record = jsonObject(line),
              record["type"] as? String == "event_msg",
              let observedAt = (record["timestamp"] as? String).flatMap(parseISODate),
              let payload = record["payload"] as? [String: Any],
              payload["type"] as? String == "token_count",
              let limits = payload["rate_limits"] as? [String: Any],
              (limits["limit_id"] as? String ?? "codex") == "codex",
              let week = ["primary", "secondary"]
                .compactMap({ limits[$0] as? [String: Any] })
                .first(where: { $0["window_minutes"] as? Int == Self.windowMinutes }),
              let used = week["used_percent"] as? Double,
              let resets = week["resets_at"] as? Double
        else { return nil }
        self.init(usedPercent: used, resetsAt: Date(timeIntervalSince1970: resets), observedAt: observedAt)
    }
}

/// Finds the newest weekly reading in the Codex rollouts.
///
/// Separate from `SessionIngest` because the reading outlives the sessions the
/// menu shows: it stays true until the week resets, and any rollout can hold
/// it, a subagent's included.
public actor CodexWeeklyLimitReader {
    /// Codex writes a reading after every response, so the last one is near the
    /// end. Measured over a week of real rollouts, at most 26 KB from it.
    private static let tailBytes: UInt64 = 256 * 1024

    private let adapter: CodexAdapter
    private var cache: [URL: (source: SourceDescriptor, limit: CodexWeeklyLimit?)] = [:]
    public private(set) var lastBytesRead = 0

    public init(adapter: CodexAdapter = CodexAdapter()) {
        self.adapter = adapter
    }

    /// Nil when there is no reading, or when its week has ended and the
    /// percentage is no longer true.
    public func latest(now: Date) -> CodexWeeklyLimit? {
        lastBytesRead = 0
        let week = TimeInterval(CodexWeeklyLimit.windowMinutes * 60)
        let sources = ((try? adapter.sources()) ?? [])
            .filter { now.timeIntervalSince($0.modified) < week }
            .sorted { $0.modified > $1.modified }
        let listed = Set(sources.map(\.url))
        cache = cache.filter { listed.contains($0.key) }

        var best: CodexWeeklyLimit?
        for source in sources {
            // A file holds nothing newer than its last write.
            if let best, source.modified < best.observedAt { break }
            guard let limit = limit(in: source) else { continue }
            if best.map({ limit.observedAt > $0.observedAt }) ?? true { best = limit }
        }
        return best.flatMap { $0.resetsAt > now ? $0 : nil }
    }

    private func limit(in source: SourceDescriptor) -> CodexWeeklyLimit? {
        let previous = cache[source.url]
        if let previous, source.isUnchanged(from: previous.source) { return previous.limit }
        guard let tail = readTail(of: source.url) else { return previous?.limit }
        let found = tail.split(separator: "\n").reversed().lazy
            .compactMap { CodexWeeklyLimit(line: String($0)) }.first
        let carried = previous.flatMap { source.requiresReset(comparedTo: $0.source) ? nil : $0.limit }
        cache[source.url] = (source, found ?? carried)
        return found ?? carried
    }

    private func readTail(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(),
              (try? handle.seek(toOffset: end > Self.tailBytes ? end - Self.tailBytes : 0)) != nil,
              let data = try? handle.readToEnd() ?? Data()
        else { return nil }
        lastBytesRead += data.count
        return String(decoding: data, as: UTF8.self)
    }
}
