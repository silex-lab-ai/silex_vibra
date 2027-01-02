import Foundation
import SQLite3

/// Reads sessions from the OpenCode SQLite database.
///
/// Security contract (all mandatory):
/// - The file is opened read-only (`SQLITE_OPEN_READONLY` plus a `mode=ro`
///   file URI), so Vibra is structurally incapable of corrupting the live DB.
/// - Only a hardcoded allowlist of columns on one session table is read:
///   OpenCode 2's `session_v2`, else OpenCode 1's `session`. `SELECT *` is
///   never used. `session_part`, which holds message text, only answers
///   whether a question is open; none of its values leave the query.
/// - The `account`, `credential`, `account_state`, and `control_account`
///   tables (which hold tokens) are never referenced.
/// - Raw rows are never logged, printed, or surfaced; errors are generic.
public struct OpenCodeAdapter: AgentAdapter {
    public let kind: AgentKind = .openCode

    private let dbURL: URL

    public init(dbURL: URL = VibraPaths.openCodeDB) {
        self.dbURL = dbURL
    }

    public var isAvailable: Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: dbURL.path, isDirectory: &isDir) && !isDir.boolValue
    }

    // MARK: - Incremental ingest

    /// SQLite is not JSONL, so this returns a single descriptor and the ingest
    /// layer re-runs the query on every change. The descriptor folds the WAL
    /// sidecar files into size/mtime — see `describeDatabase`.
    public func sources() throws -> [SourceDescriptor] {
        guard isAvailable else { return [] }
        guard let descriptor = Self.describeDatabase(dbURL) else { return [] }
        return [descriptor]
    }

    /// Change-detection descriptor for a SQLite database. In WAL mode the main
    /// `.db` file's size and mtime can stay FIXED while data flows through
    /// `opencode.db-wal`; fingerprinting only the `.db` would make Vibra go
    /// permanently stale. Fold `-wal` in when it exists.
    ///
    /// `-shm` is deliberately left out: it is the shared wal-index, and every
    /// reader writes to it, Vibra's own read-only queries included. Folding
    /// it in made each refresh look like a change to the next one, a
    /// self-sustaining loop that re-ran the Cursor query about 4 times a
    /// second while Cursor itself was closed.
    static func describeDatabase(_ url: URL) -> SourceDescriptor? {
        guard let main = SourceDescriptor.describing(url) else { return nil }

        let walURL = URL(fileURLWithPath: url.path + "-wal")

        var size = main.size
        var modified = main.modified
        if let wal = SourceDescriptor.describing(walURL) {
            size += wal.size
            if wal.modified > modified { modified = wal.modified }
        }

        return SourceDescriptor(
            url: main.url,
            deviceID: main.deviceID,
            fileID: main.fileID,
            size: size,
            modified: modified
        )
    }

    // MARK: - Reporting

    /// OpenCode stores per-session totals with no per-record timestamps, so its
    /// usage is real but undatable. A fabricated day would be worse than an
    /// honest "day unknown", so the default sampler yields nothing and
    /// `ReportBuilder` reports the totals on its undated line.
    public var reportsUndatedTotals: Bool { true }

    // MARK: - Allowlist

    /// The only tables this adapter may read. One query reads one session
    /// table; the `session_v2` one may also check `session_part`.
    static let allowedTables = ["session_v2", "session", "session_part"]

    /// The columns read from either table.
    static let sessionColumns = [
        "id", "directory", "title", "model",
        "tokens_input", "tokens_output",
        "tokens_cache_read", "tokens_cache_write",
        "time_created", "time_updated",
    ]

    /// OpenCode 1's approval signal.
    static let v1Columns = ["permission"]

    /// How OpenCode 2 records a run: `time_busy` is the start of the latest
    /// one and `time_idle` the end of the latest finished one.
    static let v2Columns = ["time_busy", "time_idle", "idle_outcome", "parent_id", "time_archived"]

    private static let sharedSelect =
        "SELECT id, directory, title, model, tokens_input, tokens_output, " +
        "tokens_cache_read, tokens_cache_write, time_created, time_updated, "

    static let v1SelectSQL = sharedSelect +
        "permission FROM session ORDER BY time_updated DESC"

    /// OpenCode 2 can keep a `/btw` question as a session of its own, a side
    /// thread. It has no parent, and only this key in `metadata` marks it: an
    /// ordinary fork has the same columns. `metadata` can hold other things,
    /// so the query yields 1 or 0 and never its contents.
    private static let isSideThreadSQL: String =
        "CASE WHEN json_valid(metadata) THEN " +
        "json_type(metadata, '$.\"$opencode_experimental_side\"') IS 'true' ELSE 0 END"

    /// The columns of `session_part` that `hasOpenQuestionSQL` uses.
    static let partColumns = ["session_id", "type", "time_updated", "data"]

    /// OpenCode 2's `question` tool stays `running` until you answer. `data`
    /// holds the question itself, so the query compares two of its fields and
    /// yields 1 or 0. Only a running session is checked, and only parts written
    /// since its run began: an older one was left behind, not waiting.
    private static let hasOpenQuestionSQL: String =
        "CASE WHEN time_busy > COALESCE(time_idle, 0) THEN EXISTS (" +
        "SELECT 1 FROM session_part AS part WHERE part.session_id = session_v2.id " +
        "AND part.type = 'tool' AND part.time_updated >= session_v2.time_busy " +
        "AND CASE WHEN json_valid(part.data) THEN json_extract(part.data, '$.name') = 'question' " +
        "AND json_extract(part.data, '$.state.status') = 'running' ELSE 0 END) ELSE 0 END"

    /// OpenCode 2 copies `time_idle` here once you have seen that run's end:
    /// its terminal had focus with the session open.
    private static let isReadSQL = "COALESCE(time_viewed >= time_idle, 0)"

    /// `metadata`, `session_part` and `time_viewed` are optional: a database
    /// without one reads as having no side threads, no open questions, or no
    /// replies you have seen.
    static func v2SelectSQL(hasMetadata: Bool, hasParts: Bool, hasViewed: Bool) -> String {
        sharedSelect +
            "time_busy, time_idle, idle_outcome, parent_id, time_archived, " +
            "\(hasMetadata ? isSideThreadSQL : "0"), \(hasParts ? hasOpenQuestionSQL : "0"), " +
            "\(hasViewed ? isReadSQL : "0") " +
            "FROM session_v2 ORDER BY time_updated DESC"
    }

    static let v1SchemaSQL = "PRAGMA table_info(session)"
    static let v2SchemaSQL = "PRAGMA table_info(session_v2)"
    static let partSchemaSQL = "PRAGMA table_info(session_part)"

    /// Every SQL string this adapter can emit, surfaced for the security test.
    static var allSQL: [String] {
        var all = [v1SelectSQL, v1SchemaSQL, v2SchemaSQL, partSchemaSQL]
        for hasMetadata in [false, true] {
            for hasParts in [false, true] {
                for hasViewed in [false, true] {
                    all.append(v2SelectSQL(hasMetadata: hasMetadata, hasParts: hasParts, hasViewed: hasViewed))
                }
            }
        }
        return all
    }

    // MARK: - Discovery

    public func discoverSessions() throws -> [Session] {
        guard isAvailable else { return [] }

        let uri = "file:\(dbURL.path)?mode=ro"
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        var db: OpaquePointer?
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            throw OpenCodeError.unavailable
        }
        defer { sqlite3_close(db) }

        // OpenCode 2 copies the old sessions into `session_v2` and leaves
        // `session` behind, so the old table is stale once the new one exists.
        let v2Seen = try columns(db, Self.v2SchemaSQL)
        let isV2 = !v2Seen.isEmpty
        let seen = isV2 ? v2Seen : try columns(db, Self.v1SchemaSQL)
        guard seen.isSuperset(of: Self.sessionColumns + (isV2 ? Self.v2Columns : Self.v1Columns)) else {
            throw SourceSchemaError()
        }

        let select: String
        if isV2 {
            let parts = try columns(db, Self.partSchemaSQL)
            select = Self.v2SelectSQL(
                hasMetadata: seen.contains("metadata"),
                hasParts: parts.isSuperset(of: Self.partColumns),
                hasViewed: seen.contains("time_viewed")
            )
        } else {
            select = Self.v1SelectSQL
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, select, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw OpenCodeError.unavailable
        }
        defer { sqlite3_finalize(statement) }

        var sessions: [Session] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = columnText(statement, 0) ?? ""
            let directory = columnText(statement, 1) ?? ""
            let title = columnText(statement, 2)
            let model = Self.parseModel(columnText(statement, 3))

            let input = columnInt(statement, 4)
            let output = columnInt(statement, 5)
            let cacheRead = columnInt(statement, 6)
            let cacheWrite = columnInt(statement, 7)
            let createdMS = columnInt(statement, 8)
            var activeMS = columnInt(statement, 9)

            let usage = TokenUsage(
                input: input,
                output: output,
                cacheCreation: cacheWrite,
                cacheRead: cacheRead
            )

            let lastEvent: LastEventKind
            if isV2 {
                let busyMS = columnInt(statement, 10)
                let idleMS = columnInt(statement, 11)
                activeMS = max(activeMS, busyMS, idleMS)
                lastEvent = Self.lastEvent(
                    isRunning: busyMS > idleMS,
                    outcome: columnText(statement, 12),
                    isSideWork: columnText(statement, 13) != nil || columnInt(statement, 15) == 1,
                    isArchived: columnInt(statement, 14) > 0,
                    isAsking: columnInt(statement, 16) == 1,
                    isRead: columnInt(statement, 17) == 1
                )
            } else {
                // OpenCode 1's only sitting-on-approval signal is a non-empty
                // `permission` column. It has no reliable "producing" vs
                // "turn complete" marker, so anything else is `.unknown`.
                lastEvent = columnText(statement, 10)?.isEmpty == false ? .permissionPrompt : .unknown
            }

            sessions.append(Session(
                id: id,
                agent: kind,
                cwd: directory,
                model: model,
                state: .idle,
                startedAt: Date(timeIntervalSince1970: Double(createdMS) / 1000.0),
                lastActivity: Date(timeIntervalSince1970: Double(activeMS) / 1000.0),
                usage: usage,
                title: title,
                lastEvent: lastEvent
            ))
        }
        return sessions
    }

    /// OpenCode 2 stores a question it asks you, but not a permission prompt,
    /// so a session waiting for permission reads as a running one. The end of a
    /// subagent or a `/btw` side thread is not a question for anyone, and
    /// neither is a run you stopped. Once you have seen a reply in OpenCode, the
    /// session is idle rather than "your turn", as in Cursor.
    private static func lastEvent(
        isRunning: Bool, outcome: String?, isSideWork: Bool, isArchived: Bool, isAsking: Bool, isRead: Bool
    ) -> LastEventKind {
        if isArchived { return .settled }
        if isRunning { return isAsking ? .permissionPrompt : .producing }
        switch outcome {
        case "succeeded", "failed": return isSideWork || isRead ? .settled : .turnComplete
        case "interrupted": return .settled
        default: return .unknown
        }
    }

    // MARK: - Schema

    /// The columns a table has, empty when there is no such table. A PRAGMA
    /// that cannot even be prepared is a read failure.
    private func columns(_ db: OpaquePointer?, _ pragma: String) throws -> Set<String> {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, pragma, -1, &statement, nil) == SQLITE_OK else {
            throw OpenCodeError.unavailable
        }
        defer { sqlite3_finalize(statement) }

        var present = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = columnText(statement, 1) { present.insert(name) }
        }
        return present
    }

    // MARK: - Column accessors

    private func columnText(_ statement: OpaquePointer?, _ index: Int32) -> String? {
        guard let c = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: c)
    }

    private func columnInt(_ statement: OpaquePointer?, _ index: Int32) -> Int {
        Int(sqlite3_column_int64(statement, index))
    }

    /// The `model` column is JSON such as `{"id":"deepseek-chat",...}`. Return
    /// the `id`, or the raw string when it is not JSON.
    private static func parseModel(_ value: String?) -> String? {
        guard let value else { return nil }
        guard let data = value.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String else {
            return value
        }
        return id
    }
}

public enum OpenCodeError: Error, LocalizedError {
    case unavailable

    public var errorDescription: String? {
        "OpenCode database is unavailable."
    }
}
