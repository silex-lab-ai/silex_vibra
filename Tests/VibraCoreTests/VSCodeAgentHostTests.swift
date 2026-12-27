import Foundation
import Testing
@testable import VibraCore

/// VS Code chats that run in its agent host: an event log per chat, and a
/// database that says which logs are chats. The logs hold the whole
/// conversation, so these tests also check that none of it survives.
struct VSCodeAgentHostTests {

    private static let canary = "VIBRA_VSCODE_HOST_CANARY_MUST_NOT_LEAK"

    private static let schema = """
        CREATE TABLE chats_v2 (chat_uri TEXT PRIMARY KEY NOT NULL, owner_session_uri TEXT NOT NULL, \
        provider_data TEXT, archived INTEGER NOT NULL DEFAULT 0, metadata TEXT NOT NULL, \
        tombstoned INTEGER NOT NULL DEFAULT 0);
        """

    /// One `User` directory per edition beside a shared session folder, as on
    /// a real Mac.
    private struct Home {
        let root: URL
        let stable: URL
        let insiders: URL
        let logs: URL

        init() throws {
            root = testScratchDirectory().appendingPathComponent(UUID().uuidString)
            stable = root.appendingPathComponent("Code/User")
            insiders = root.appendingPathComponent("Code - Insiders/User")
            logs = root.appendingPathComponent(".copilot/session-state")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            for user in [stable, insiders] {
                try FileManager.default.createDirectory(
                    at: user.appendingPathComponent("globalStorage"), withIntermediateDirectories: true)
            }
        }

        var adapter: VSCodeAdapter { VSCodeAdapter(userDirectories: [stable, insiders], copilotSessions: logs) }

        func log(_ id: String) -> URL { logs.appendingPathComponent("\(id)/events.jsonl") }

        /// Writes a log and the `workspace.yaml` beside it.
        func write(_ id: String, client: String? = "vscode-agent-host", _ events: [String]) throws {
            try FileManager.default.createDirectory(
                at: logs.appendingPathComponent(id), withIntermediateDirectories: true)
            if let client {
                try "id: \(id)\nclient_name: \(client)\nsummary: \(VSCodeAgentHostTests.canary)\n".write(
                    to: logs.appendingPathComponent("\(id)/workspace.yaml"), atomically: true, encoding: .utf8)
            }
            try (events.joined(separator: "\n") + "\n").write(to: log(id), atomically: true, encoding: .utf8)
        }

        func append(_ id: String, _ events: [String]) throws {
            let handle = try FileHandle(forWritingTo: log(id))
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((events.joined(separator: "\n") + "\n").utf8))
        }

        func list(_ rows: [String], in user: URL? = nil) throws {
            try makeDB(
                at: (user ?? stable).appendingPathComponent("globalStorage/agent-host.db"),
                statements: [VSCodeAgentHostTests.schema] + rows)
        }
    }

    private func row(
        _ id: String, title: String = "Fix the login flow", interactivity: String = "full",
        archived: Int = 0, tombstoned: Int = 0
    ) -> String {
        """
        INSERT INTO chats_v2 VALUES ('ahp-chat:/\(id)', 'ahp-session:/session-of-\(id)', \
        '{"sdkSessionId":"\(id)","model":{"id":"gpt-5"}}', \(archived), \
        '{"data":{"interactivity":"\(interactivity)","summary":"\(title)"},"metadataVersion":1}', \(tombstoned));
        """
    }

    private func event(
        _ type: String, at second: Int = 0, agent: String? = nil, _ data: String = "{}"
    ) -> String {
        let stamp = String(format: "2026-12-26T10:00:%02d.000Z", second)
        let agentField = agent.map { #""agentId":"\#($0)","# } ?? ""
        return #"{"type":"\#(type)","id":"e","parentId":null,\#(agentField)"timestamp":"\#(stamp)","data":\#(data)}"#
    }

    private var start: String {
        event("session.start", #"{"sessionId":"s","selectedModel":"gpt-5","context":{"cwd":"/Users/dev/app","branch":"main"}}"#)
    }

    private var prompt: [String] {
        [start,
         event("user.message", at: 1, #"{"content":"\#(Self.canary)"}"#),
         event("assistant.turn_start", at: 2, #"{"turnId":"0"}"#)]
    }

    private func message(at second: Int, tools: [String] = []) -> String {
        let requests = tools.map { #"{"toolCallId":"\#($0)","name":"\#($0)"}"# }.joined(separator: ",")
        return event("assistant.message", at: second,
                     #"{"messageId":"m","content":"\#(Self.canary)","toolRequests":[\#(requests)]}"#)
    }

    private func lastEvent(after events: [String]) throws -> LastEventKind? {
        let home = try Home()
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.list([row("a")])
        try home.write("a", events)
        return try home.adapter.discoverSessions().first?.lastEvent
    }

    @Test func readsAChatFromItsLogAndTheChatList() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.list([row("a")])
        try home.write("a", prompt)

        let session = try #require(home.adapter.discoverSessions().first)
        #expect(session.id == "a")
        #expect(session.agent == .vsCode)
        #expect(session.cwd == "/Users/dev/app")
        #expect(session.gitBranch == "main")
        #expect(session.model == "gpt-5")
        #expect(session.displayName == "Fix the login flow")
        #expect(session.lastEvent == .producing)
        #expect(session.lastActivity == parseISODate("2026-12-26T10:00:02.000Z"))
        #expect(session.editorBundleID == "com.microsoft.VSCode")
    }

    @Test func aTurnEndsWithTheRoundThatAsksForNoTool() throws {
        let toolRound = prompt + [
            message(at: 3, tools: ["shell"]),
            event("tool.execution_start", at: 4, #"{"toolCallId":"shell","toolName":"shell"}"#),
            event("tool.execution_complete", at: 5, #"{"toolCallId":"shell","success":true}"#),
            event("assistant.turn_end", at: 6, #"{"turnId":"0"}"#),
        ]
        #expect(try lastEvent(after: toolRound) == .producing)
        #expect(try lastEvent(after: toolRound + [
            event("assistant.turn_start", at: 7, #"{"turnId":"1"}"#),
            message(at: 8),
            event("assistant.turn_end", at: 9, #"{"turnId":"1"}"#),
        ]) == .turnComplete)
    }

    @Test func aTaskCompleteEndsTheTurnUnlessItWasRefused() throws {
        let asked = prompt + [message(at: 3, tools: ["task_complete"])]
        let turnEnd = event("assistant.turn_end", at: 5)
        #expect(try lastEvent(after: asked + [event("session.task_complete", at: 4, #"{"success":true}"#), turnEnd])
            == .turnComplete)
        #expect(try lastEvent(after: asked + [event("session.task_complete", at: 4, #"{"success":false}"#), turnEnd])
            == .producing)
    }

    @Test func anOpenPermissionRequestNeedsApproval() throws {
        let asked = prompt + [
            message(at: 3, tools: ["shell"]),
            event("permission.requested", at: 4,
                  #"{"requestId":"p1","permissionRequest":{"kind":"shell","fullCommandText":"\#(Self.canary)"}}"#),
        ]
        #expect(try lastEvent(after: asked) == .permissionPrompt)
        #expect(try lastEvent(after: asked + [
            event("permission.completed", at: 5, #"{"requestId":"p1","result":{"kind":"approved"}}"#),
        ]) == .producing)
        // Another request is still open.
        #expect(try lastEvent(after: asked + [
            event("permission.completed", at: 5, #"{"requestId":"p0","result":{"kind":"approved"}}"#),
        ]) == .permissionPrompt)
    }

    @Test func aRequestARuleDecidedAsksNobody() throws {
        #expect(try lastEvent(after: prompt + [
            event("permission.requested", at: 4, #"{"requestId":"p1","resolvedByHook":true}"#),
        ]) == .producing)
    }

    @Test func aQuestionToYouWaitsForItsAnswer() throws {
        let asked = prompt + [
            message(at: 3, tools: ["q"]),
            event("tool.execution_start", at: 4, #"{"toolCallId":"q","toolName":"ask_user"}"#),
        ]
        #expect(try lastEvent(after: asked) == .permissionPrompt)
        #expect(try lastEvent(after: asked + [
            event("tool.execution_complete", at: 5, #"{"toolCallId":"q","success":true}"#),
        ]) == .producing)
    }

    @Test func aSubagentOnlyMattersWhenItNeedsYou() throws {
        // Its finished turn is not the chat's.
        let running = prompt + [
            message(at: 3, tools: ["task"]),
            event("assistant.turn_start", at: 4, agent: "agent-1"),
            event("assistant.message", at: 5, agent: "agent-1", #"{"messageId":"m2","content":"done"}"#),
            event("assistant.turn_end", at: 6, agent: "agent-1"),
        ]
        #expect(try lastEvent(after: running) == .producing)
        #expect(try lastEvent(after: running + [
            event("permission.requested", at: 7, agent: "agent-1", #"{"requestId":"p1"}"#),
        ]) == .permissionPrompt)
        // Older logs name the subagent by the call that started it.
        #expect(try lastEvent(after: prompt + [
            event("assistant.turn_end", at: 4, #"{"turnId":"9","parentToolCallId":"task"}"#),
        ]) == .producing)
    }

    @Test func stoppedAndFailedTurns() throws {
        let asked = prompt + [event("permission.requested", at: 3, #"{"requestId":"p1"}"#)]
        #expect(try lastEvent(after: asked + [event("abort", at: 4, #"{"reason":"user_initiated"}"#)]) == .settled)
        #expect(try lastEvent(after: prompt + [
            event("session.error", at: 4, #"{"errorType":"quota","message":"\#(Self.canary)"}"#),
        ]) == .turnComplete)
        // VS Code went away mid-turn, and opened the chat again later.
        #expect(try lastEvent(after: asked + [event("session.resume", at: 9)]) == .settled)
        #expect(try lastEvent(after: asked + [event("session.resume", at: 9, #"{"continuePendingWork":true}"#)])
            == .permissionPrompt)
    }

    @Test func openingAFinishedChatIsNotActivity() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.list([row("a")])
        try home.write("a", prompt + [
            message(at: 3), event("assistant.turn_end", at: 4),
            event("session.shutdown", at: 30), event("session.resume", at: 50),
        ])
        let session = try #require(home.adapter.discoverSessions().first)
        #expect(session.lastEvent == .turnComplete)
        #expect(session.lastActivity == parseISODate("2026-12-26T10:00:04.000Z"))
    }

    @Test func onlyVSCodeChatsAreListed() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.list([
            row("chat"), row("cli"), row("noclient"), row("unused"),
            row("hidden", interactivity: "hidden"), row("archived", archived: 1), row("deleted", tombstoned: 1),
        ])
        for id in ["chat", "hidden", "archived", "deleted"] { try home.write(id, prompt) }
        // VS Code lists chats from the Copilot CLI too.
        try home.write("cli", client: "github/cli", prompt)
        try home.write("noclient", client: nil, prompt)
        // The helper session that names a chat is in no list.
        try home.write("helper", prompt)
        // Opened, but nothing sent.
        try home.write("unused", [start])

        #expect(Set(try home.adapter.discoverSessions().map(\.id)) == ["chat", "noclient"])
    }

    @Test func aChatBelongsToTheEditionThatListsIt() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.list([row("a")])
        try home.list([row("b")], in: home.insiders)
        try home.write("a", prompt)
        try home.write("b", prompt)

        let bundles = Dictionary(uniqueKeysWithValues: try home.adapter.discoverSessions().map {
            ($0.id, $0.editorBundleID)
        })
        #expect(bundles == ["a": "com.microsoft.VSCode", "b": "com.microsoft.VSCodeInsiders"])
    }

    @Test func withoutAChatListNothingInTheFolderIsRead() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.write("a", prompt)
        #expect(try home.adapter.sources().isEmpty)

        // VS Code before 1.142: the database exists without the table.
        try makeDB(at: home.stable.appendingPathComponent("globalStorage/agent-host.db"),
                   statements: ["CREATE TABLE sessions (session_uri TEXT);"])
        #expect(try home.adapter.discoverSessions().isEmpty)
    }

    @Test func aChangedChatListIsAnErrorNotAnEmptyList() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(at: home.root) }
        try makeDB(at: home.stable.appendingPathComponent("globalStorage/agent-host.db"),
                   statements: ["CREATE TABLE chats_v2 (chat_uri TEXT);"])
        try home.write("a", prompt)
        #expect(throws: SourceSchemaError.self) { try home.adapter.discoverSessions() }
    }

    @Test func incrementalIngestMatchesFullParse() async throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.list([row("a")])
        try home.write("a", prompt)
        let adapter = home.adapter
        let ingest = SessionIngest(adapters: [adapter], horizon: nil)

        #expect(await ingest.refresh().first?.lastEvent == .producing)
        try home.append("a", [message(at: 3), event("assistant.turn_end", at: 4)])
        let incremental = await ingest.refresh()
        #expect(incremental == (try adapter.discoverSessions()))
        #expect(incremental.first?.lastEvent == .turnComplete)
    }

    @Test func conversationTextNeverSurfaces() throws {
        let home = try Home()
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.list([row("a")])
        try home.write("a", prompt + [
            message(at: 3, tools: ["shell"]),
            event("tool.execution_start", at: 4,
                  #"{"toolCallId":"shell","toolName":"shell","arguments":{"command":"\#(Self.canary)"}}"#),
            event("tool.execution_complete", at: 5,
                  #"{"toolCallId":"shell","success":true,"result":{"content":"\#(Self.canary)"}}"#),
        ])
        // The canary is genuinely in the log, so its absence below means something.
        #expect(try String(contentsOf: home.log("a"), encoding: .utf8).contains(Self.canary))

        let sessions = try home.adapter.discoverSessions()
        #expect(sessions.count == 1)
        let encoded = String(decoding: try JSONEncoder().encode(sessions), as: UTF8.self)
        #expect(!String(describing: sessions).contains(Self.canary))
        #expect(!encoded.contains(Self.canary))
    }

    @Test func theChatListQueryIsPinned() {
        #expect(VSCodeChatCatalog.selectSQL ==
            "SELECT owner_session_uri, provider_data, metadata, archived FROM chats_v2 WHERE tombstoned = 0")
    }
}
