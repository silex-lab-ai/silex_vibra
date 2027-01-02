import Foundation
import Testing
@testable import VibraCore

struct OpenCodeAdapterTests {
    private let sessionSchema = """
        CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT, title TEXT, model TEXT, \
        tokens_input INTEGER, tokens_output INTEGER, \
        tokens_cache_read INTEGER, tokens_cache_write INTEGER, \
        time_created INTEGER, time_updated INTEGER, permission TEXT);
        """

    @Test func sqlNeverReferencesAccountOrCredential() {
        for sql in OpenCodeAdapter.allSQL {
            let lower = sql.lowercased()
            #expect(!lower.contains("account"))
            #expect(!lower.contains("credential"))
        }
    }

    @Test func canaryTokenNeverLeaks() throws {
        let canary = "VIBRA_CANARY_MUST_NOT_LEAK"
        let dir = testScratchDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("opencode.db")

        let sql = [
            sessionSchema,
            """
            INSERT INTO session VALUES ('ses_test_1','/Users/demo/workplace/sample','benign title',\
            '{"id":"deepseek-chat","providerID":"deepseek"}',1000,200,400,500,1789877120102,1789877509576,NULL);
            """,
            "CREATE TABLE account (id TEXT PRIMARY KEY, access_token TEXT, refresh_token TEXT);",
            "INSERT INTO account VALUES ('acct_1','\(canary)','refresh_123');",
            "CREATE TABLE credential (id TEXT PRIMARY KEY, token TEXT);",
            "INSERT INTO credential VALUES ('cred_1','another_secret');",
        ]
        try makeDB(at: dbURL, statements: sql)

        // Prove the canary is genuinely present in the raw file, so the check
        // that it does NOT surface in our output is meaningful.
        let rawBytes = try Data(contentsOf: dbURL)
        #expect(rawBytes.range(of: Data(canary.utf8)) != nil)

        let adapter = OpenCodeAdapter(dbURL: dbURL)
        var sessions: [Session] = []
        var thrown: (any Error)?
        do {
            sessions = try adapter.discoverSessions()
        } catch {
            thrown = error
        }

        if let error = thrown {
            #expect(!error.localizedDescription.contains(canary))
        }
        #expect(thrown == nil)

        #expect(sessions.count == 1)

        for session in sessions {
            #expect(!session.id.contains(canary))
            #expect(!session.cwd.contains(canary))
            #expect(!(session.title ?? "").contains(canary))
            #expect(!(session.model ?? "").contains(canary))
        }
        let encoded = try JSONEncoder().encode(sessions)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(canary))
    }

    @Test func readOnlyDoesNotMutateFixtureDB() throws {
        let dir = testScratchDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("ro.db")

        let sql = [
            sessionSchema,
            """
            INSERT INTO session VALUES ('ses_test_1','/Users/demo/workplace/sample','title',\
            '{"id":"deepseek-chat","providerID":"deepseek"}',1000,200,400,500,1789877120102,1789877509576,NULL);
            """,
        ]
        try makeDB(at: dbURL, statements: sql)

        // Strip write permission: opening read-only must still succeed.
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: dbURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dbURL.path)
        }

        let before = try fileSignature(dbURL)
        let sessions = try OpenCodeAdapter(dbURL: dbURL).discoverSessions()
        let after = try fileSignature(dbURL)

        #expect(sessions.count == 1)
        #expect(before == after)
    }

    @Test func permissionColumnMapsToLastEvent() throws {
        let dir = testScratchDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("perm.db")

        let sql = [
            sessionSchema,
            """
            INSERT INTO session VALUES ('ses_pending','/Users/demo/workplace/sample','t',\
            '{"id":"deepseek-chat"}',0,0,0,0,1789877120102,1789877509576,'ask');
            """,
            """
            INSERT INTO session VALUES ('ses_quiet','/Users/demo/workplace/sample','t',\
            '{"id":"deepseek-chat"}',0,0,0,0,1789877120102,1789877509576,NULL);
            """,
        ]
        try makeDB(at: dbURL, statements: sql)

        let sessions = try OpenCodeAdapter(dbURL: dbURL).discoverSessions()
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })

        #expect(byID["ses_pending"]?.lastEvent == .permissionPrompt)
        #expect(byID["ses_quiet"]?.lastEvent == .unknown)
    }

    /// The columns are OpenCode 2.6.7's, less the ones Vibra never reads.
    private let v2Schema = """
        CREATE TABLE session_v2 (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT NOT NULL, title TEXT, \
        model TEXT, permission TEXT, tokens_input INTEGER NOT NULL DEFAULT 0, tokens_output INTEGER NOT NULL DEFAULT 0, \
        tokens_cache_read INTEGER NOT NULL DEFAULT 0, tokens_cache_write INTEGER NOT NULL DEFAULT 0, \
        time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, \
        time_busy INTEGER, time_idle INTEGER, idle_outcome TEXT, time_archived INTEGER);
        """

    private func discover(_ statements: [String]) throws -> [String: Session] {
        let dir = testScratchDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("opencode.db")
        try makeDB(at: dbURL, statements: statements)
        return Dictionary(uniqueKeysWithValues: try OpenCodeAdapter(dbURL: dbURL).discoverSessions().map { ($0.id, $0) })
    }

    private func v2Row(
        _ id: String, busy: Int?, idle: Int?, outcome: String? = nil, parent: String? = nil, archived: Int? = nil
    ) -> String {
        func number(_ value: Int?) -> String { value.map { "\($0)" } ?? "NULL" }
        func text(_ value: String?) -> String { value.map { "'\($0)'" } ?? "NULL" }
        return """
            INSERT INTO session_v2 (id, parent_id, directory, model, permission, tokens_input, time_created, \
            time_updated, time_busy, time_idle, idle_outcome, time_archived) VALUES ('\(id)', \(text(parent)), \
            '/fake/proj', '{"id":"deepseek-chat","providerID":"deepseek"}', '[{"action":"ask"}]', 7, 1000, 2000, \
            \(number(busy)), \(number(idle)), \(text(outcome)), \(number(archived)));
            """
    }

    @Test func openCode2RunsMapToEvents() throws {
        let sessions = try discover([
            v2Schema,
            v2Row("running", busy: 5000, idle: 3000, outcome: "succeeded"),
            v2Row("first_run", busy: 5000, idle: nil),
            v2Row("done", busy: 5000, idle: 6000, outcome: "succeeded"),
            v2Row("failed", busy: 5000, idle: 6000, outcome: "failed"),
            v2Row("stopped", busy: 5000, idle: 6000, outcome: "interrupted"),
            v2Row("subagent", busy: 5000, idle: 6000, outcome: "succeeded", parent: "done"),
            v2Row("archived", busy: 5000, idle: 6000, outcome: "succeeded", archived: 7000),
            v2Row("never_run", busy: nil, idle: nil),
        ])
        #expect(sessions.mapValues(\.lastEvent) == [
            "running": .producing, "first_run": .producing,
            "done": .turnComplete, "failed": .turnComplete,
            "stopped": .settled, "subagent": .settled, "archived": .settled,
            "never_run": .unknown,
        ])
        // The start and end of a run leave `time_updated` alone.
        #expect(sessions["running"]?.lastActivity == Date(timeIntervalSince1970: 5))
        #expect(sessions["done"]?.lastActivity == Date(timeIntervalSince1970: 6))
        #expect(sessions["never_run"]?.lastActivity == Date(timeIntervalSince1970: 2))
        #expect(sessions["done"]?.model == "deepseek-chat")
        #expect(sessions["done"]?.usage.input == 7)
    }

    @Test func aSideThreadsEndIsNotYourTurn() throws {
        let side = "$opencode_experimental_side"
        let sessions = try discover([
            v2Schema,
            "ALTER TABLE session_v2 ADD COLUMN fork_session_id TEXT;",
            "ALTER TABLE session_v2 ADD COLUMN metadata TEXT;",
            v2Row("main", busy: 5000, idle: 6000, outcome: "succeeded"),
            v2Row("fork", busy: 5000, idle: 6000, outcome: "succeeded"),
            v2Row("side", busy: 5000, idle: 6000, outcome: "succeeded"),
            v2Row("side_running", busy: 5000, idle: 3000),
            v2Row("unmarked", busy: 5000, idle: 6000, outcome: "succeeded"),
            v2Row("not_json", busy: 5000, idle: 6000, outcome: "succeeded"),
            "UPDATE session_v2 SET fork_session_id = 'main' WHERE id NOT IN ('main');",
            "UPDATE session_v2 SET metadata = '{\"note\":\"CANARY\"}' WHERE id = 'fork';",
            "UPDATE session_v2 SET metadata = '{\"note\":\"CANARY\",\"\(side)\":true}' WHERE id LIKE 'side%';",
            "UPDATE session_v2 SET metadata = '{\"\(side)\":false}' WHERE id = 'unmarked';",
            "UPDATE session_v2 SET metadata = 'CANARY' WHERE id = 'not_json';",
        ])
        #expect(sessions.mapValues(\.lastEvent) == [
            "main": .turnComplete, "fork": .turnComplete,
            "side": .settled, "side_running": .producing,
            "unmarked": .turnComplete, "not_json": .turnComplete,
        ])
        #expect(!"\(sessions)".contains("CANARY"))
    }

    @Test func aReplyYouHaveReadIsNotYourTurn() throws {
        let sessions = try discover([
            v2Schema,
            "ALTER TABLE session_v2 ADD COLUMN time_viewed INTEGER;",
            v2Row("unread", busy: 5000, idle: 6000, outcome: "succeeded"),
            v2Row("read", busy: 5000, idle: 6000, outcome: "succeeded"),
            v2Row("read_failure", busy: 5000, idle: 6000, outcome: "failed"),
            v2Row("read_the_one_before", busy: 5000, idle: 6000, outcome: "succeeded"),
            v2Row("running_again", busy: 7000, idle: 6000, outcome: "succeeded"),
            v2Row("never_run", busy: nil, idle: nil),
            "UPDATE session_v2 SET time_viewed = 6000 WHERE id IN ('read', 'read_failure', 'running_again');",
            "UPDATE session_v2 SET time_viewed = 3000 WHERE id = 'read_the_one_before';",
        ])
        #expect(sessions.mapValues(\.lastEvent) == [
            "unread": .turnComplete, "read": .settled, "read_failure": .settled,
            "read_the_one_before": .turnComplete, "running_again": .producing,
            "never_run": .unknown,
        ])
    }

    /// The columns are OpenCode 2.7.0's, less the ones Vibra never reads.
    private let partSchema = """
        CREATE TABLE session_part (session_id TEXT NOT NULL, type TEXT NOT NULL, \
        time_updated INTEGER NOT NULL, data TEXT NOT NULL);
        """

    private func toolPart(_ session: String, _ name: String, _ status: String, at time: Int = 5000) -> String {
        """
        INSERT INTO session_part VALUES ('\(session)', 'tool', \(time), '{"type":"tool","name":"\(name)",\
        "state":{"status":"\(status)","input":{"questions":[{"question":"CANARY"}]}}}');
        """
    }

    @Test func anOpenQuestionNeedsYou() throws {
        let sessions = try discover([
            v2Schema, partSchema,
            v2Row("asking", busy: 5000, idle: 3000, outcome: "succeeded"),
            toolPart("asking", "read", "completed"), toolPart("asking", "question", "running", at: 5500),
            v2Row("first_run", busy: 5000, idle: nil), toolPart("first_run", "question", "running"),
            v2Row("subagent", busy: 5000, idle: nil, parent: "asking"), toolPart("subagent", "question", "running"),
            v2Row("answered", busy: 5000, idle: nil), toolPart("answered", "question", "completed"),
            v2Row("dismissed", busy: 5000, idle: nil), toolPart("dismissed", "question", "error"),
            v2Row("still_writing_it", busy: 5000, idle: nil), toolPart("still_writing_it", "question", "streaming"),
            v2Row("other_tool", busy: 5000, idle: nil), toolPart("other_tool", "shell", "running"),
            v2Row("left_behind", busy: 5000, idle: nil), toolPart("left_behind", "question", "running", at: 4000),
            v2Row("done", busy: 5000, idle: 6000, outcome: "succeeded"), toolPart("done", "question", "running"),
            v2Row("archived", busy: 5000, idle: nil, archived: 7000), toolPart("archived", "question", "running"),
            v2Row("not_json", busy: 5000, idle: nil),
            "INSERT INTO session_part VALUES ('not_json', 'tool', 5000, 'CANARY');",
        ])
        #expect(sessions.mapValues(\.lastEvent) == [
            "asking": .permissionPrompt, "first_run": .permissionPrompt, "subagent": .permissionPrompt,
            "answered": .producing, "dismissed": .producing, "still_writing_it": .producing,
            "other_tool": .producing, "left_behind": .producing,
            "done": .turnComplete, "archived": .settled, "not_json": .producing,
        ])
        #expect(!"\(sessions)".contains("CANARY"))
    }

    @Test func aPartTableMissingAColumnIsNotAnError() throws {
        let sessions = try discover([
            v2Schema, "CREATE TABLE session_part (session_id TEXT, type TEXT);",
            v2Row("running", busy: 5000, idle: nil),
        ])
        #expect(sessions["running"]?.lastEvent == .producing)
    }

    @Test func theTableOpenCode2LeftBehindIsNotRead() throws {
        let old = """
            INSERT INTO session VALUES ('ses_old','/fake/proj','t','{"id":"deepseek-chat"}',\
            0,0,0,0,1789877120102,1789877509576,'ask');
            """
        let both = try discover([sessionSchema, old, v2Schema, v2Row("ses_new", busy: 5000, idle: 6000, outcome: "succeeded")])
        #expect(Array(both.keys) == ["ses_new"])
    }

    @Test func anOpenCode2TableMissingAColumnIsASchemaError() {
        #expect(throws: SourceSchemaError.self) {
            try discover(["CREATE TABLE session_v2 (id TEXT PRIMARY KEY, directory TEXT);"])
        }
    }

    @Test func touchingWALChangesDescriptor() throws {
        let dir = testScratchDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("opencode.db")
        try Data("main db bytes".utf8).write(to: dbURL)

        let adapter = OpenCodeAdapter(dbURL: dbURL)
        let before = try #require(adapter.sources().first)

        // In WAL mode the main .db size/mtime can stay fixed while data flows
        // through the -wal sidecar. Touching only the -wal must move the
        // descriptor, or Vibra goes permanently stale.
        let walURL = dir.appendingPathComponent("opencode.db-wal")
        try Data("wal data".utf8).write(to: walURL)

        let after = try #require(adapter.sources().first)
        #expect(after != before)
        #expect(after.size > before.size)
    }

    @Test func touchingSHMLeavesDescriptorUnchanged() throws {
        let dir = testScratchDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("opencode.db")
        try Data("main db bytes".utf8).write(to: dbURL)

        let adapter = OpenCodeAdapter(dbURL: dbURL)
        let before = try #require(adapter.sources().first)

        // Readers write the -shm wal-index too, Vibra's own queries included.
        // If that moved the descriptor, every refresh would trigger the next.
        let shmURL = dir.appendingPathComponent("opencode.db-shm")
        try Data(count: 32768).write(to: shmURL)

        let after = try #require(adapter.sources().first)
        #expect(after == before)
    }
}
