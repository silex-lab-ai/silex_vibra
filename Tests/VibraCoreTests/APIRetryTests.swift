import Foundation
import Testing
@testable import VibraCore

/// Claude Code writes an `api_error` record each time it retries a request.
struct APIRetryTests {
    private let date = Date(timeIntervalSince1970: 1_790_000_000)
    private let ended = #"{"type":"assistant","message":{"id":"a","model":"claude-opus-5-6","stop_reason":"end_turn"}}"#
    private let prompt = #"{"type":"user","message":{"content":"synthetic"}}"#

    private func failure(_ attempt: Int, sidechain: Bool = false) -> String {
        #"{"type":"system","subtype":"api_error","isSidechain":\#(sidechain),"error":{"message":"SENTINEL"},"retryAttempt":\#(attempt),"maxRetries":10}"#
    }

    private func session(_ lines: [String]) throws -> Session {
        var checkpoint = ClaudeCheckpoint()
        lines.forEach { checkpoint.fold($0) }
        return try #require(checkpoint.buildSession(agent: .claudeCode, fallbackID: "s", fallbackDate: date))
    }

    @Test func aRetryingSessionIsWorkingAndSaysSo() throws {
        let retrying = try session([ended, prompt, failure(1), failure(6)])
        #expect(retrying.apiRetry == APIRetry(attempt: 6, limit: 10))
        let engine = StateEngine()
        #expect(engine.classify(lastEvent: retrying.lastEvent, lastActivity: date, now: date) == .working)
        #expect(engine.classify(lastEvent: retrying.lastEvent, lastActivity: date, now: date + 301) == .stalled)

        let text = "The last API request failed; retry 6 of 10 is the latest record"
        let snapshot = StatusSnapshot(sessions: [retrying], health: [:], attention: [:])
        #expect(SessionDetailModel.build(session: retrying, snapshot: snapshot, now: date).evidenceLine == text + ".")
        #expect(tooltipText(retrying).contains(text))
        #expect(!tooltipText(retrying).contains("SENTINEL"))
    }

    @Test func theNextTurnEndsTheRetry() throws {
        let recovered = try session([prompt, failure(2), ended])
        #expect(recovered.apiRetry == nil)
        #expect(recovered.lastEvent == .turnComplete)
        #expect(!tooltipText(recovered).contains("retry"))
    }

    @Test func aSubagentsRetryIsNotTheSessions() throws {
        #expect(try session([ended, failure(3, sidechain: true)]).lastEvent == .turnComplete)
    }
}
