import Foundation
import Testing
@testable import VibraCore

struct CodexWeeklyLimitTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private var nextWeek: Int { 1_790_000_000 + 3 * 86_400 }

    private func record(
        _ used: Double, minutesAgo: Double, window: Int = 10_080, resets: Int? = nil,
        slot: String = "primary", id: String = "codex"
    ) -> String {
        let time = ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutesAgo * 60))
        return #"{"timestamp":"\#(time)","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"\#(id)","\#(slot)":{"used_percent":\#(used),"window_minutes":\#(window),"resets_at":\#(resets ?? nextWeek)}}}}"#
    }

    private func withRoot(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("limit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root)
    }

    private func write(_ lines: [String], _ name: String, in root: URL, minutesAgo: Double) throws {
        let url = root.appendingPathComponent("rollout-\(name).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-minutesAgo * 60)], ofItemAtPath: url.path)
    }

    private func reader(_ root: URL) -> CodexWeeklyLimitReader {
        CodexWeeklyLimitReader(adapter: CodexAdapter(sessionsRoot: root))
    }

    @Test func readsTheWeeklyWindowFromEitherSlot() {
        #expect(CodexWeeklyLimit(line: record(41, minutesAgo: 0))?.usedPercent == 41)
        #expect(CodexWeeklyLimit(line: record(42, minutesAgo: 0, slot: "secondary"))?.usedPercent == 42)
        #expect(CodexWeeklyLimit(line: record(43, minutesAgo: 0, window: 300)) == nil, "the 5-hour window")
        #expect(CodexWeeklyLimit(line: record(44, minutesAgo: 0, id: "one-model")) == nil)
        #expect(CodexWeeklyLimit(line: #"{"timestamp":"2026-09-21T00:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":null}}}"#) == nil)
    }

    @Test func theNewestReadingWinsEvenWhenANewerFileHasNone() async throws {
        try await withRoot { root in
            try write([record(10, minutesAgo: 3000), record(60, minutesAgo: 1000)], "old", in: root, minutesAgo: 1000)
            try write([record(50, minutesAgo: 1200)], "older", in: root, minutesAgo: 900)
            try write([#"{"type":"event_msg","payload":{"type":"task_started"}}"#], "api-key", in: root, minutesAgo: 1)
            let limit = try #require(await reader(root).latest(now: now))
            #expect(limit.usedPercent == 60, "16 hours old, past the menu's 12-hour window, and still true")
            #expect(limit.observedAt == now.addingTimeInterval(-60_000))
        }
    }

    @Test func aReadingFromAWeekThatEndedIsNotShown() async throws {
        try await withRoot { root in
            try write([record(90, minutesAgo: 60, resets: Int(now.timeIntervalSince1970) - 1)], "a", in: root, minutesAgo: 60)
            #expect(await reader(root).latest(now: now) == nil)
        }
        let limit = CodexWeeklyLimit(usedPercent: 90, resetsAt: now, observedAt: now)
        #expect(SessionMenuModel.build(StatusSnapshot(codexWeeklyLimit: limit), now: now).weeklyLimitLine == nil)
    }

    @Test func anUnchangedFileIsNotReadAgainAndAGrownOneIs() async throws {
        try await withRoot { root in
            let reader = reader(root)
            try write([record(5, minutesAgo: 60)], "a", in: root, minutesAgo: 60)
            #expect(await reader.latest(now: now)?.usedPercent == 5)
            #expect(await reader.lastBytesRead > 0)
            #expect(await reader.latest(now: now)?.usedPercent == 5)
            #expect(await reader.lastBytesRead == 0)

            try write([record(5, minutesAgo: 60), record(6, minutesAgo: 1)], "a", in: root, minutesAgo: 1)
            #expect(await reader.latest(now: now)?.usedPercent == 6)
        }
    }

    @Test func aLongFileIsReadOnlyFromItsEnd() async throws {
        try await withRoot { root in
            let filler = Array(repeating: #"{"type":"event_msg","payload":{"type":"x","t":"日本語日本語日本語"}}"#, count: 20_000)
            try write(filler + [record(7, minutesAgo: 1)], "a", in: root, minutesAgo: 1)
            let reader = reader(root)
            #expect(await reader.latest(now: now)?.usedPercent == 7)
            #expect(await reader.lastBytesRead == 256 * 1024)
        }
    }

    @Test func theMenuLineAndTheQueryCarryPercentResetAndAge() throws {
        let limit = CodexWeeklyLimit(
            usedPercent: 42.9, resetsAt: now.addingTimeInterval(3 * 86_400), observedAt: now.addingTimeInterval(-300))
        #expect(SessionMenuModel.build(StatusSnapshot(codexWeeklyLimit: limit), now: now).weeklyLimitLine
            == "Codex weekly limit: 42% used · resets in 3d · as of 5m ago")
        #expect(SessionMenuModel.build(StatusSnapshot(), now: now).weeklyLimitLine == nil)

        func query(_ limit: CodexWeeklyLimit?) throws -> [String: Any] {
            let data = try QueryOutput(sessions: [], settings: .defaults, codexWeeklyLimit: limit, now: now).json()
            return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let shown = try #require(try query(limit)["codexWeeklyLimit"] as? [String: Any])
        #expect(Set(shown.keys) == ["usedPercent", "resetsAt", "observedAt"])
        #expect(try query(nil)["codexWeeklyLimit"] is NSNull)
    }
}
