import Foundation
import SQLite3

/// What Vibra keeps about one VS Code chat that runs in the agent host.
struct VSCodeAgentHostChat: Equatable, Sendable {
    var title: String?
    var isArchived = false
    /// Which edition's list the chat is in; see `Session.editorBundleID`.
    var entrypoint: String
}

/// VS Code's own list of its agent host chats, one database per edition.
///
/// The chats' event logs sit in a folder VS Code shares with the Copilot CLI
/// and between its editions, and VS Code writes short-lived helper sessions
/// there too, such as the one that names a chat. This list is what says that a
/// log is a chat, in which edition, and under which title.
///
/// Opened read-only, with one hardcoded SELECT on one table. `provider_data`
/// holds the log's id, the model and the agent; nothing else in it is read.
///
/// A class so the cache outlives the value-type adapter holding it. All state
/// is guarded by `lock`, hence `@unchecked Sendable`.
final class VSCodeChatCatalog: @unchecked Sendable {
    static let columns = ["owner_session_uri", "provider_data", "metadata", "archived", "tombstoned"]
    static let schemaSQL = "PRAGMA table_info(chats_v2)"
    static let selectSQL =
        "SELECT owner_session_uri, provider_data, metadata, archived FROM chats_v2 WHERE tombstoned = 0"

    private let databases: [URL]
    private var cache: [URL: (descriptor: SourceDescriptor, chats: [String: VSCodeAgentHostChat])] = [:]
    private let lock = NSLock()

    init(userDirectories: [URL]) {
        databases = userDirectories.map { $0.appendingPathComponent("globalStorage/agent-host.db") }
    }

    /// Whether any edition has such a list. Only stats.
    var exists: Bool {
        databases.contains { SourceDescriptor.describing($0) != nil }
    }

    /// The chat whose event log has this id, or nil when no edition lists it.
    func chat(logID: String) throws -> VSCodeAgentHostChat? {
        lock.lock()
        defer { lock.unlock() }
        for database in databases {
            // Re-read only when the file moved: a busy chat appends to its log
            // many times a minute, and the list hardly ever changes.
            guard let descriptor = OpenCodeAdapter.describeDatabase(database) else { continue }
            let chats: [String: VSCodeAgentHostChat]
            if let cached = cache[database], cached.descriptor == descriptor {
                chats = cached.chats
            } else {
                chats = try Self.read(database)
                cache[database] = (descriptor, chats)
            }
            if let chat = chats[logID] { return chat }
        }
        return nil
    }

    private static func read(_ url: URL) throws -> [String: VSCodeAgentHostChat] {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2("file:\(url.path)?mode=ro", &db, flags, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            throw VSCodeCatalogError()
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)

        var present: Set<String> = []
        try rows(db, schemaSQL) { statement in
            if let name = text(statement, 1) { present.insert(name) }
        }
        // VS Code before 1.142 has no such table, and nothing to list here.
        guard !present.isEmpty else { return [:] }
        guard present.isSuperset(of: columns) else { throw SourceSchemaError() }

        let entrypoint = VSCodeAdapter.edition(ofSessionFile: url) + "-agent-host"
        var chats: [String: VSCodeAgentHostChat] = [:]
        try rows(db, selectSQL) { statement in
            let backing = text(statement, 1).flatMap(jsonObject)
            // A chat with no recorded log uses its session's own id.
            guard let id = backing?["sdkSessionId"] as? String
                ?? text(statement, 0)?.split(separator: "/").last.map(String.init)
            else { return }
            let details = text(statement, 2).flatMap(jsonObject)?["data"] as? [String: Any]
            // Subagents get hidden rows of their own.
            if details?["interactivity"] as? String == "hidden" { return }
            chats[id] = VSCodeAgentHostChat(
                title: details?["summary"] as? String,
                isArchived: sqlite3_column_int64(statement, 3) != 0,
                entrypoint: entrypoint
            )
        }
        return chats
    }

    private static func rows(_ db: OpaquePointer?, _ sql: String, _ body: (OpaquePointer) -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw VSCodeCatalogError()
        }
        defer { sqlite3_finalize(statement) }
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            body(statement)
            result = sqlite3_step(statement)
        }
        // A list cut short by a lock would make chats disappear.
        guard result == SQLITE_DONE else { throw VSCodeCatalogError() }
    }

    private static func text(_ statement: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }
}

/// VS Code's chat list could not be read. Text-free, like `SourceListError`.
struct VSCodeCatalogError: Error, Equatable {}

/// The running state of one agent host chat, folded from its `events.jsonl`.
///
/// Each line is one event: `type`, `timestamp`, `data`, and `agentId` when a
/// subagent caused it. The log holds the whole conversation; only the fields
/// below are kept, and message text and tool output are dropped as they parse.
///
/// The runtime never writes "the session is idle" to this file, so the end of
/// a turn is read from its last round: one that asked for no tool ends it.
struct VSCodeAgentHostCheckpoint: AdapterCheckpoint {
    private enum Turn { case running, done, stopped }

    /// Tools that do nothing but wait for your answer.
    private static let questionTools: Set<String> = ["ask_user", "exit_plan_mode"]

    private var turn: Turn?
    private var roundAskedForTools = false
    private var taskCompleted = false
    /// Open approval prompts by request id, and open questions by tool call.
    private var openRequests: Set<String> = []
    private var openQuestions: Set<String> = []

    private var cwd: String?
    private var branch: String?
    private var model: String?
    private var startedAt: String?
    private var lastActivityAt: String?

    mutating func fold(_ line: String) {
        guard let event = jsonObject(line), let type = event["type"] as? String else { return }
        let data = event["data"] as? [String: Any] ?? [:]
        let timestamp = event["timestamp"] as? String
        if startedAt == nil { startedAt = timestamp }

        // A subagent's prompt stops for your answer like the chat's own.
        switch type {
        case "permission.requested":
            // Already decided by a rule or a hook: nobody is asked.
            if data["resolvedByHook"] as? Bool != true, let id = data["requestId"] as? String {
                openRequests.insert(id)
            }
        case "permission.completed":
            if let id = data["requestId"] as? String { openRequests.remove(id) }
        case "tool.execution_start":
            if let name = data["toolName"] as? String, Self.questionTools.contains(name),
               let id = data["toolCallId"] as? String {
                openQuestions.insert(id)
            }
        case "tool.execution_complete":
            if let id = data["toolCallId"] as? String { openQuestions.remove(id) }
        default:
            break
        }

        // VS Code also writes to the log when it opens or closes a chat, which
        // is not activity in it.
        let isHousekeeping = type.hasPrefix("session.")
            && type != "session.error" && type != "session.task_complete"
        if !isHousekeeping, let timestamp { lastActivityAt = timestamp }

        // The rest is about the chat's own turn. Older logs name a subagent by
        // the tool call that started it.
        guard event["agentId"] as? String == nil, data["parentToolCallId"] as? String == nil else { return }
        switch type {
        case "session.start", "session.resume":
            place(data["context"] as? [String: Any])
            if let selected = data["selectedModel"] as? String { model = selected }
            let carriesOn = data["sessionWasActive"] as? Bool == true || data["continuePendingWork"] as? Bool == true
            if !carriesOn { stopIfRunning() }
        case "session.context_changed":
            place(data)
        case "session.model_change":
            if let selected = data["newModel"] as? String { model = selected }
        case "session.shutdown":
            stopIfRunning()
        case "user.message":
            begin()
        case "assistant.turn_start":
            begin()
            if let used = data["model"] as? String { model = used }
        case "assistant.message":
            turn = .running
            if let used = data["model"] as? String { model = used }
            if let requests = data["toolRequests"] as? [Any], !requests.isEmpty { roundAskedForTools = true }
        case "assistant.turn_end":
            if !roundAskedForTools || taskCompleted { end(.done) }
        case "session.task_complete":
            // False when the runtime sent the agent back to work.
            if data["success"] as? Bool != false {
                taskCompleted = true
                end(.done)
            }
        case "session.error":
            if turn == .running { end(.done) }
        case "abort":
            end(.stopped)
        default:
            break
        }
    }

    private mutating func begin() {
        turn = .running
        roundAskedForTools = false
        taskCompleted = false
    }

    private mutating func end(_ outcome: Turn) {
        turn = outcome
        openRequests = []
        openQuestions = []
    }

    private mutating func stopIfRunning() {
        let isWaiting = !openRequests.isEmpty || !openQuestions.isEmpty
        if turn == .running || isWaiting { end(.stopped) }
    }

    private mutating func place(_ context: [String: Any]?) {
        guard let folder = context?["cwd"] as? String else { return }
        cwd = folder
        branch = context?["branch"] as? String
    }

    /// The session row, or nil for a chat nobody has sent anything in.
    func buildSession(id: String, chat: VSCodeAgentHostChat, fileModified: Date) -> Session? {
        guard let turn, !chat.isArchived else { return nil }

        let lastEvent: LastEventKind
        if !openRequests.isEmpty || !openQuestions.isEmpty {
            lastEvent = .permissionPrompt
        } else {
            switch turn {
            case .running: lastEvent = .producing
            case .done: lastEvent = .turnComplete
            case .stopped: lastEvent = .settled
            }
        }
        let lastActivity = lastActivityAt.flatMap(parseISODate) ?? fileModified
        let title = chat.title?.trimmingCharacters(in: .whitespacesAndNewlines)

        return Session(
            id: id,
            agent: .vsCode,
            cwd: cwd ?? "",
            gitBranch: branch,
            model: model,
            startedAt: startedAt.flatMap(parseISODate) ?? lastActivity,
            lastActivity: lastActivity,
            title: (title?.isEmpty ?? true) ? (cwd == nil ? "Copilot chat" : nil) : title,
            lastEvent: lastEvent,
            entrypoint: chat.entrypoint
        )
    }
}
