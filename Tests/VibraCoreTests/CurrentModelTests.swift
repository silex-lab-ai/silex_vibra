import Foundation
import Testing
@testable import VibraCore

/// Which model a session is on now, what each of its models used, and how full
/// its context is.
struct CurrentModelTests {
    private let date = Date(timeIntervalSince1970: 1_790_000_000)

    private func claude(_ lines: [String]) throws -> Session {
        var checkpoint = ClaudeCheckpoint()
        lines.forEach { checkpoint.fold($0) }
        return try #require(checkpoint.buildSession(agent: .claudeCode, fallbackID: "s", fallbackDate: date))
    }

    private func codex(_ lines: [String]) throws -> Session {
        var checkpoint = CodexCheckpoint()
        checkpoint.fold(#"{"type":"session_meta","payload":{"session_id":"s","cwd":"/w","model_provider":"openai"}}"#)
        lines.forEach { checkpoint.fold($0) }
        return try #require(checkpoint.buildSession(agent: .codex, fallbackDate: date))
    }

    private func response(_ id: String, _ model: String, input: Int, output: Int = 0, sidechain: Bool = false) -> String {
        #"{"type":"assistant","isSidechain":\#(sidechain),"message":{"id":"\#(id)","model":"\#(model)","usage":{"input_tokens":\#(input),"output_tokens":\#(output)}}}"#
    }

    // MARK: - Claude Code

    @Test func claudeShowsTheLatestModelAndPricesEachShare() throws {
        let session = try claude([
            response("a", "claude-opus-5-6", input: 1_000_000),
            response("b", "claude-haiku-4-5", input: 1_000_000),
        ])
        #expect(session.model == "claude-haiku-4-5")
        #expect(session.usage.input == 2_000_000)
        // $4 on Opus 5.6 plus $1 on Haiku 4.5.
        let cost = try #require(UsageAggregator().cost(for: session))
        #expect(abs(cost - 5.0) < 1e-9)
    }

    @Test func aResponseSplitOverSeveralRecordsCountsOnce() throws {
        let session = try claude([
            response("a", "claude-opus-5-6", input: 100, output: 1),
            response("a", "claude-opus-5-6", input: 100, output: 9),
        ])
        #expect(session.usageByModel == ["claude-opus-5-6": TokenUsage(input: 100, output: 9)])
        #expect(session.context == ContextUse(tokens: 109))
    }

    @Test func syntheticAndSubagentRecordsAreNotTheSessionsModel() throws {
        let session = try claude([
            response("a", "claude-opus-5-6", input: 500),
            response("b", "claude-haiku-4-5", input: 40, sidechain: true),
            response("c", "<synthetic>", input: 0),
        ])
        #expect(session.model == "claude-opus-5-6")
        #expect(session.context == ContextUse(tokens: 500))
        #expect(session.usage.input == 540, "a subagent's tokens still count")
        #expect(UsageAggregator().cost(for: session) != nil, "an empty share needs no rate")
    }

    @Test func anUnpricedShareLeavesTheWholeCostUnknown() throws {
        let session = try claude([
            response("a", "claude-opus-5-6", input: 500), response("b", "claude-unlisted-9", input: 1),
        ])
        #expect(UsageAggregator().cost(for: session) == nil)
    }

    @Test func aClaudeCompactionReplacesTheContextUntilTheNextResponse() throws {
        let before = response("a", "claude-opus-5-6", input: 180_000)
        let compact = #"{"type":"system","subtype":"compact_boundary","compactMetadata":{"preTokens":180000,"postTokens":21000}}"#
        #expect(try claude([before, compact]).context == ContextUse(tokens: 21_000))
        #expect(try claude([before, compact, response("b", "claude-opus-5-6", input: 30_000)]).context
            == ContextUse(tokens: 30_000))
        let bare = #"{"type":"system","subtype":"compact_boundary"}"#
        #expect(try claude([before, bare]).context == nil, "the old size is no longer true")
    }

    // MARK: - Codex

    private func turn(_ model: String) -> String {
        #"{"type":"turn_context","payload":{"model":"\#(model)"}}"#
    }

    private func usage(cumulativeInput: Int, model: String? = nil) -> String {
        let field = model.map { #""model":"\#($0)","# } ?? ""
        return #"{"type":"token_usage_record","payload":{\#(field)"thread_token_usage":{"input_tokens":\#(cumulativeInput),"output_tokens":0},"usage":{"input_tokens":1000000,"output_tokens":0}}}"#
    }

    @Test func codexShowsTheTurnsModelAndPricesEachShare() throws {
        let lines = [
            turn("gpt-6.2-sol"), usage(cumulativeInput: 1_000_000, model: "gpt-6.2-sol"),
            turn("gpt-6-astra"), usage(cumulativeInput: 2_000_000),
        ]
        let session = try codex(lines)
        #expect(session.model == "gpt-6-astra")
        #expect(session.usage.input == 2_000_000)
        #expect(session.usageByModel.mapValues(\.input) == ["gpt-6.2-sol": 1_000_000, "gpt-6-astra": 1_000_000])
        // $2 on Sol plus $10 on Astra.
        let cost = try #require(UsageAggregator().cost(for: session))
        #expect(abs(cost - 12.0) < 1e-9)

        var sampler = CodexUsageSampler()
        #expect(sampler.add(lines).map(\.model) == ["gpt-6.2-sol", "gpt-6-astra"], "the report agrees")
    }

    @Test func aCodexCounterThatRestartsNeverGivesANegativeShare() throws {
        let session = try codex([
            usage(cumulativeInput: 1_000_000, model: "gpt-6.2-sol"), usage(cumulativeInput: 400_000, model: "gpt-6-astra"),
        ])
        #expect(session.usageByModel == ["gpt-6-astra": TokenUsage(input: 400_000)])
    }

    @Test func aSessionNoKnownModelAnsweredHasNoCost() throws {
        #expect(UsageAggregator().cost(for: try claude([response("a", "<synthetic>", input: 0)])) == nil)
    }

    @Test func codexContextComesFromTheLatestTokenCount() throws {
        func count(_ total: Int) -> String {
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":0,"total_tokens":\#(total)},"model_context_window":258400}}}"#
        }
        let empty = #"{"type":"event_msg","payload":{"type":"token_count","info":null}}"#
        #expect(try codex([count(243_269), count(22_184), empty]).context == ContextUse(tokens: 22_184, window: 258_400))
        #expect(try codex([empty]).context == nil)
    }

    // MARK: - Shown text

    @Test(arguments: [
        (ContextUse(tokens: 152_900, window: 258_400), "152k of 258k tokens (59%)"),
        (ContextUse(tokens: 257_000, window: 258_400), "257k of 258k tokens (99%)"),
        (ContextUse(tokens: 152_900), "152k tokens"),
        (ContextUse(tokens: 109), "109 tokens"),
        (ContextUse(tokens: 109, window: 0), "109 tokens"),
    ])
    func contextIsShortAndNeverRoundedUp(context: ContextUse, text: String) {
        #expect(contextText(context) == text)
    }

    @Test func windowTooltipAndQueryShowModelAndContext() throws {
        let session = Session(
            id: "s", agent: .codex, cwd: "/w", model: "gpt-6.2-sol", startedAt: date, lastActivity: date,
            context: ContextUse(tokens: 152_000, window: 258_400))
        let bare = Session(id: "t", agent: .openCode, cwd: "/w", startedAt: date, lastActivity: date)
        let snapshot = StatusSnapshot(sessions: [session, bare], health: [:], attention: [:])

        let detail = SessionDetailModel.build(session: session, snapshot: snapshot, now: date)
        #expect(detail.modelLine == "gpt-6.2-sol")
        #expect(detail.contextLine == "152k of 258k tokens (58%)")
        #expect(SessionDetailModel.build(session: bare, snapshot: snapshot, now: date).contextLine == "Not reported")
        #expect(tooltipText(session).contains("Context: 152k of 258k tokens (58%)"))
        #expect(!tooltipText(bare).contains("Context"))

        let data = try QueryOutput(sessions: [session, bare], settings: .defaults, now: date).json()
        let top = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try #require(top["sessions"] as? [[String: Any]])
        #expect(rows[0]["context"] as? [String: Int] == ["tokens": 152_000, "window": 258_400])
        #expect(rows[1]["context"] is NSNull)
    }
}
