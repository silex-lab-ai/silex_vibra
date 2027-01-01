import Foundation
import SQLite3
import Testing
@testable import VibraCore

/// Records every SQL string an adapter prepares.
final class PreparedSQL: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    func record(_ sql: String) { lock.lock(); seen.append(sql); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return seen }
}

struct HermesAdapterTests {
    /// A temp `.hermes` directory holding the fixture db, plus the secret
    /// files a real one has next to it.
    private func makeHermesHome(extraSQL: [String] = []) throws -> (dir: URL, db: URL) {
        let dir = testScratchDirectory().appendingPathComponent("hermes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = dir.appendingPathComponent("state.db")
        let sql = try String(contentsOf: fixtureURL("Fixtures/hermes_state.sql"), encoding: .utf8)
        try makeDB(at: db, statements: [sql] + extraSQL)
        return (dir, db)
    }

    private func sessions(_ db: URL) throws -> [String: Session] {
        let list = try HermesAdapter(dbURL: db).discoverSessions()
        return Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }

    @Test func stateRulesFollowTheLatestActiveMessage() throws {
        let (dir, db) = try makeHermesHome()
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try sessions(db)

        #expect(s["h_turn"]?.lastEvent == .turnComplete)
        #expect(s["h_tool"]?.lastEvent == .producing)
        #expect(s["h_toolres"]?.lastEvent == .producing)
        #expect(s["h_user"]?.lastEvent == .producing)
        #expect(s["h_length"]?.lastEvent == .turnComplete)
        // The rewound (inactive) user message is ignored.
        #expect(s["h_rewound"]?.lastEvent == .turnComplete)
        #expect(s["h_rewound"]?.lastActivity == Date(timeIntervalSince1970: 1790000070))
        // A trailing session_meta row is not conversation.
        #expect(s["h_meta"]?.lastEvent == .turnComplete)
        #expect(s["h_meta"]?.lastActivity == Date(timeIntervalSince1970: 1790000090))
        // No messages: unknown, active since it started.
        #expect(s["h_nomsg"]?.lastEvent == .unknown)
        #expect(s["h_nomsg"]?.lastActivity == Date(timeIntervalSince1970: 1790000050))
        // Ended: settled at its end time, however recent.
        #expect(s["h_ended"]?.lastEvent == .settled)
        #expect(s["h_ended"]?.lastActivity == Date(timeIntervalSince1970: 1790000900))
        #expect(s["h_gateway"]?.lastEvent == .turnComplete)
        // No message in the fixture asks a question.
        #expect(!s.values.contains { $0.lastEvent == .permissionPrompt })
    }

    /// One stored `tool_calls` value, shaped like Hermes writes it, with ids
    /// `c0`, `c1`, … in order.
    private func toolCalls(_ names: String...) -> String {
        let calls = names.enumerated().map { index, name in
            #"{"id": "c\#(index)", "call_id": "c\#(index)", "type": "function", "function": "# +
                #"{"name": "\#(name)", "arguments": "{\"questions\": [{\"question\": \"clarify this?\"}]}"}}"#
        }
        return "[" + calls.joined(separator: ", ") + "]"
    }

    /// A row to add after the fixture's.
    private struct Row {
        var role: String
        var toolCalls: String?
        var answers: String?

        static func calls(_ json: String) -> Row { Row(role: "assistant", toolCalls: json) }
        static func result(_ id: String) -> Row { Row(role: "tool", answers: id) }
        static let user = Row(role: "user")
    }

    /// The last event of `h_tool` once these rows follow the fixture's.
    private func lastEvent(after rows: [Row]) throws -> LastEventKind? {
        func quoted(_ value: String?) -> String {
            guard let value else { return "NULL" }
            return "'" + value + "'"
        }
        var inserts: [String] = []
        for (index, row) in rows.enumerated() {
            let finish: String? = row.toolCalls == nil ? nil : "tool_calls"
            let values = [
                "'h_tool'", quoted(row.role), quoted(row.toolCalls), quoted(row.answers),
                String(1790000100 + index), quoted(finish), "1",
            ]
            inserts.append(
                "INSERT INTO messages (session_id, role, tool_calls, tool_call_id, timestamp, finish_reason, active) "
                    + "VALUES (" + values.joined(separator: ",") + ");"
            )
        }
        let (dir, db) = try makeHermesHome(extraSQL: inserts)
        defer { try? FileManager.default.removeItem(at: dir) }
        return try sessions(db)["h_tool"]?.lastEvent
    }

    @Test func aQuestionNeedsYouUntilItIsAnswered() throws {
        let ask = Row.calls(toolCalls("clarify"))
        let run = Row.calls(toolCalls("terminal"))
        #expect(try lastEvent(after: [ask]) == .permissionPrompt)
        #expect(try lastEvent(after: [ask, .result("c0")]) == .producing)
        // Hermes quit while it waited, then the user wrote again.
        #expect(try lastEvent(after: [ask, .user]) == .producing)
        // An id that an earlier message used does not answer this one.
        #expect(try lastEvent(after: [run, .result("c0"), ask]) == .permissionPrompt)
        // Only the tool's name counts, not a word in its arguments.
        #expect(try lastEvent(after: [run]) == .producing)
    }

    @Test func aQuestionInABatchWaitsForItsTurn() throws {
        let readThenAsk = Row.calls(toolCalls("read_file", "clarify"))
        #expect(try lastEvent(after: [readThenAsk]) == .producing)
        #expect(try lastEvent(after: [readThenAsk, .result("c0")]) == .permissionPrompt)
        #expect(try lastEvent(after: [readThenAsk, .result("c0"), .result("c1")]) == .producing)

        let askThenRun = Row.calls(toolCalls("clarify", "terminal"))
        #expect(try lastEvent(after: [askThenRun]) == .permissionPrompt)
        #expect(try lastEvent(after: [askThenRun, .result("c0")]) == .producing)
        // Hermes writes the error for an unknown tool before it asks.
        #expect(try lastEvent(after: [askThenRun, .result("c1")]) == .permissionPrompt)
    }

    @Test func unreadableToolCallsAreNotAQuestion() throws {
        for value in ["{clarify", #"["clarify", 1, null]"#, #"{"a": "clarify"}"#, #"[{"id": "c0"}]"#, ""] {
            #expect(try lastEvent(after: [.calls(value)]) == .producing, "\(value)")
        }
    }

    @Test func aStoreWithoutToolCallColumnsKeepsItsSessions() throws {
        let (dir, db) = try makeHermesHome(extraSQL: ["ALTER TABLE messages DROP COLUMN tool_calls;"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let seen = PreparedSQL()
        let list = try HermesAdapter(dbURL: db, onPrepare: { seen.record($0) }).discoverSessions()
        #expect(list.count == 11)
        #expect(list.first { $0.id == "h_tool" }?.lastEvent == .producing)
        #expect(!seen.all.contains(HermesAdapter.openQuestionSQL))
    }

    @Test func archivedDroppedAndSubagentUnattended() throws {
        let (dir, db) = try makeHermesHome()
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try sessions(db)

        #expect(s["h_archived"] == nil)
        #expect(s.count == 11)
        #expect(s["h_sub"]?.entrypoint == "subagent")
        #expect(s["h_sub"]?.isUnattended == true)
        #expect(s["h_gateway"]?.entrypoint == "feishu")
        #expect(s["h_gateway"]?.isUnattended == false)
        #expect(s["h_turn"]?.isUnattended == false)
    }

    @Test func anAutomatedRunsEndIsNotYourTurn() throws {
        // `h_turn` ends on a finished reply, `h_tool` on a tool call.
        for source in HermesAdapter.unattendedSources {
            let (dir, db) = try makeHermesHome(extraSQL: [
                "UPDATE sessions SET source = '\(source)' WHERE id IN ('h_turn','h_tool');",
            ])
            defer { try? FileManager.default.removeItem(at: dir) }
            let s = try sessions(db)
            #expect(s["h_turn"]?.isUnattended == true, "\(source)")
            #expect(s["h_turn"]?.lastEvent == .settled, "\(source)")
            #expect(s["h_tool"]?.lastEvent == .producing, "\(source)")
            let asked = HermesAdapter(dbURL: db).storedQuestions(since: Date(timeIntervalSince1970: 0))
            #expect(!asked.contains { $0.sessionID == "h_turn" }, "\(source)")
        }
        // Someone may be reading these.
        for source in ["cli", "tui", "acp", "telegram", "api_server"] {
            let (dir, db) = try makeHermesHome(extraSQL: ["UPDATE sessions SET source = '\(source)' WHERE id = 'h_turn';"])
            defer { try? FileManager.default.removeItem(at: dir) }
            #expect(try sessions(db)["h_turn"]?.lastEvent == .turnComplete, "\(source)")
        }
    }

    @Test func fieldsAndUsageMapWithoutReasoningTokens() throws {
        let (dir, db) = try makeHermesHome()
        defer { try? FileManager.default.removeItem(at: dir) }
        let turn = try #require(try sessions(db)["h_turn"])

        #expect(turn.agent == .hermes)
        #expect(turn.cwd == "/Users/demo/proj-a")
        #expect(turn.gitBranch == "main")
        #expect(turn.model == "demo-model")
        #expect(turn.usage == TokenUsage(input: 100, output: 20, cacheCreation: 1, cacheRead: 5))
    }

    @Test func schemaMismatchThrowsAndTheSafeEntryYieldsNothing() throws {
        let dir = testScratchDirectory().appendingPathComponent("hermes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("state.db")
        // A future schema that renamed `active`.
        try makeDB(at: db, statements: [
            "CREATE TABLE sessions (id TEXT, source TEXT, model TEXT, started_at REAL, ended_at REAL, cwd TEXT, git_branch TEXT, title TEXT, input_tokens INT, output_tokens INT, cache_read_tokens INT, cache_write_tokens INT, archived INT, parent_session_id TEXT);",
            "CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT, finish_reason TEXT, timestamp REAL, is_live INT);",
            "INSERT INTO sessions VALUES ('x','cli','m',1,NULL,'/tmp','main',NULL,0,0,0,0,0,NULL);",
        ])
        let adapter = HermesAdapter(dbURL: db)
        #expect(throws: SourceSchemaError.self) { try adapter.discoverSessions() }
        #expect(adapter.discoverSessionsSafely().isEmpty)
        #expect(adapter.storedQuestions(since: .distantPast).isEmpty)
    }

    // MARK: - SQL discipline

    @Test func statusSQLNeverSelectsContent() {
        for sql in HermesAdapter.statusSQL {
            #expect(!sql.lowercased().contains("content"), "status SQL selects content: \(sql)")
        }
        #expect(HermesAdapter.historySQL.lowercased().contains("content"))
    }

    @Test func everyStatementStaysOnAllowedTables() {
        // `json_each` is SQLite's JSON function, not a table.
        let known = ["sessions", "messages", "json_each"]
        for sql in HermesAdapter.statusSQL + HermesAdapter.historyOnlySQL {
            let lower = sql.lowercased()
            #expect(!lower.contains("select *"))
            #expect(!lower.contains(".env") && !lower.contains("auth"))
            // Every FROM / JOIN names an allowed table.
            let pattern = try! NSRegularExpression(pattern: #"(?:from|join)\s+([a-z_]+)"#)
            for match in pattern.matches(in: lower, range: NSRange(lower.startIndex..., in: lower)) {
                let table = String(lower[Range(match.range(at: 1), in: lower)!])
                #expect(known.contains(table), "unexpected table \(table)")
            }
        }
    }

    @Test func statusPathPreparesOnlyStatusSQL() throws {
        let (dir, db) = try makeHermesHome()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seen = PreparedSQL()
        _ = try HermesAdapter(dbURL: db, onPrepare: { seen.record($0) }).discoverSessions()

        #expect(!seen.all.isEmpty)
        for sql in seen.all {
            #expect(HermesAdapter.statusSQL.contains(sql), "status path prepared \(sql)")
        }
        #expect(!seen.all.contains(HermesAdapter.historySQL))
        // Ended sessions need no message read: one lookup per open session.
        let open = try sessions(db).values.filter { $0.lastEvent != .settled }.count
        #expect(seen.all.filter { $0 == HermesAdapter.lastMessageSQL }.count == open)
    }

    @Test func lastMessageLookupUsesTheSessionIndex() throws {
        let (dir, db) = try makeHermesHome()
        defer { try? FileManager.default.removeItem(at: dir) }
        var handle: OpaquePointer?
        #expect(sqlite3_open(db.path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        #expect(sqlite3_prepare_v2(handle, "EXPLAIN QUERY PLAN " + HermesAdapter.lastMessageSQL, -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var plan: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let c = sqlite3_column_text(statement, 3) { plan.append(String(cString: c)) }
        }
        let text = plan.joined(separator: "\n")
        #expect(text.contains("SEARCH messages USING INDEX"), "\(text)")
        #expect(!text.contains("SCAN messages"), "\(text)")
        #expect(!text.contains("TEMP B-TREE"), "\(text)")
    }

    @Test func openQuestionLookupNeverScansMessages() throws {
        let (dir, db) = try makeHermesHome()
        defer { try? FileManager.default.removeItem(at: dir) }
        var handle: OpaquePointer?
        #expect(sqlite3_open(db.path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        #expect(sqlite3_prepare_v2(handle, "EXPLAIN QUERY PLAN " + HermesAdapter.openQuestionSQL, -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var plan: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let c = sqlite3_column_text(statement, 3) { plan.append(String(cString: c)) }
        }
        let text = plan.joined(separator: "\n")
        #expect(text.contains("SEARCH m USING"), "\(text)")
        #expect(text.contains("SEARCH t USING"), "\(text)")
        #expect(!text.contains("SCAN m") && !text.contains("SCAN t"), "\(text)")
    }

    // MARK: - Canary

    @Test func hermesCanaryNeverLeaks() throws {
        let canary = "VIBRA_HERMES_CANARY_MUST_NOT_LEAK"
        let (dir, db) = try makeHermesHome(extraSQL: [
            "INSERT INTO messages (session_id, role, content, timestamp, active) VALUES ('h_turn','user','\(canary)',1790000015,1);",
            "UPDATE sessions SET system_prompt = '\(canary)' WHERE id = 'h_tool';",
            #"UPDATE messages SET tool_calls = '[{"id":"\#(canary)","function":{"name":"clarify","arguments":"\#(canary)"}}]' WHERE session_id = 'h_tool' AND role = 'assistant';"#,
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        try "API_KEY=\(canary)\n".write(to: dir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "{\"token\":\"\(canary)\"}".write(to: dir.appendingPathComponent("auth.json"), atomically: true, encoding: .utf8)

        let rawBytes = try Data(contentsOf: db)
        #expect(rawBytes.range(of: Data(canary.utf8)) != nil)

        let list = try HermesAdapter(dbURL: db).discoverSessions()
        #expect(!list.isEmpty)
        let encoded = try JSONEncoder().encode(list)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(canary))

        let query = try QueryOutput(sessions: list, settings: .defaults, now: Date()).json()
        #expect(!String(decoding: query, as: UTF8.self).contains(canary))

        #expect(!(HermesError.unavailable.errorDescription ?? "").contains(canary))
    }

    @Test func descriptorChangesWhenOnlyTheWALChanges() throws {
        let (dir, db) = try makeHermesHome()
        defer { try? FileManager.default.removeItem(at: dir) }
        let adapter = HermesAdapter(dbURL: db)
        let before = try #require(try adapter.sources().first)
        try Data(repeating: 1, count: 64).write(to: URL(fileURLWithPath: db.path + "-wal"))
        let after = try #require(try adapter.sources().first)
        #expect(before.size != after.size)
    }

    // MARK: - History

    @Test func storedQuestionsAreUserMessagesSinceCutoff() throws {
        let (dir, db) = try makeHermesHome()
        defer { try? FileManager.default.removeItem(at: dir) }
        let adapter = HermesAdapter(dbURL: db)

        let all = adapter.storedQuestions(since: Date(timeIntervalSince1970: 0))
        let texts = Set(all.map(\.text))
        #expect(texts.contains("first question in proj-a"))
        #expect(texts.contains("chat from the gateway"))
        #expect(texts.contains("question in ended session"))
        #expect(!texts.contains("rewound away"))         // inactive
        #expect(!texts.contains("archived question"))    // archived
        #expect(!texts.contains("subagent instruction")) // unattended
        #expect(!texts.contains("an answer"))            // not a user message
        #expect(all.allSatisfy { $0.agent == .hermes })
        #expect(all.first { $0.text == "first question in proj-a" }?.project == "proj-a")

        let late = adapter.storedQuestions(since: Date(timeIntervalSince1970: 1790000060))
        #expect(Set(late.map(\.text)) == ["question in ended session", "chat from the gateway"])
    }
}
