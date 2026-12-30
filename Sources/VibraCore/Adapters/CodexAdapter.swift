import Foundation

/// Reads Codex sessions from `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`.
///
/// The `session_meta` record identifies the session (id, cwd, model) and the
/// `token_usage_record` records carry `thread_token_usage`, which is cumulative
/// across the thread. The last `thread_token_usage` seen therefore holds the
/// session total; summing `thread_token_usage` across records would multi-count.
///
/// Steady-state polling goes through `sources()` + `update(...)`. The cumulative
/// rule and the full-parse rule are the same code path, so a folded result is
/// byte-for-byte the same as a fresh parse.
public struct CodexAdapter: AgentAdapter {
    public let kind: AgentKind = .codex

    private let sessionsRoot: URL?
    private let file: URL?
    /// Keeps the per-directory listing between refreshes.
    private let scanner = JSONLTreeScanner()

    /// Production entry point: read the whole sessions tree.
    public init(sessionsRoot: URL = VibraPaths.codexSessions) {
        self.sessionsRoot = sessionsRoot
        self.file = nil
    }

    /// Test/fixture entry point: read exactly one `.jsonl` file.
    public init(file: URL) {
        self.sessionsRoot = nil
        self.file = file
    }

    public var isAvailable: Bool {
        if let file {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir) && !isDir.boolValue
        }
        guard let sessionsRoot else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: sessionsRoot.path, isDirectory: &isDir) && isDir.boolValue
    }

    // MARK: - Incremental ingest

    public func sources() throws -> [SourceDescriptor] {
        let files: [URL]
        if let file {
            files = [file]
        } else if let sessionsRoot {
            files = try scanner.files(under: sessionsRoot)
                .filter { $0.lastPathComponent.hasPrefix("rollout-") }
        } else {
            files = []
        }
        // Stat only - never open or read a file here.
        return files.compactMap { SourceDescriptor.describing($0) }
    }

    public func update(
        source: SourceDescriptor,
        input: SourceInput,
        previous: ParsedState?
    ) throws -> ParsedState {
        guard case .records(let lines, let reset) = input else {
            return ParsedState(sessions: try discoverSessions(), checkpoint: nil)
        }

        var checkpoint: CodexCheckpoint
        if reset {
            checkpoint = CodexCheckpoint()
        } else if let previous, let carried = previous.checkpoint as? CodexCheckpoint {
            checkpoint = carried
        } else {
            checkpoint = CodexCheckpoint()
        }

        for line in lines {
            checkpoint.fold(line)
        }

        let session = checkpoint.buildSession(
            agent: kind,
            fallbackDate: source.modified
        )
        return ParsedState(sessions: session.map { [$0] } ?? [], checkpoint: checkpoint)
    }

    // MARK: - Reporting

    public func makeUsageSampler(for source: URL) -> any UsageSampler {
        CodexUsageSampler()
    }

    // MARK: - History

    public func historyExtractor() -> (any HistoryExtractor)? { CodexHistoryExtractor() }
    public func waitExtractor() -> (any WaitExtractor)? { CodexWaitExtractor() }

    // MARK: - Evidence

    public func evidenceExtractor() -> (any EvidenceExtractor)? { CodexEvidenceExtractor() }

    // MARK: - Incidents

    public func incidentExtractor() -> (any IncidentExtractor)? { CodexIncidentExtractor() }

    /// The root's rollout is named for its id. A subagent's is not, so any
    /// rollout written since the session started is kept when its first
    /// `session_meta` names this session as its root.
    public func evidenceSources(for session: Session) -> [URL] {
        if let file { return [file] }
        guard let all = try? sources() else { return [] }
        return all.filter { source in
            if source.url.deletingPathExtension().lastPathComponent.hasSuffix(session.id) { return true }
            guard source.modified >= session.startedAt,
                  let first = firstLine(of: source.url),
                  lineContains(first, session.id),
                  let record = jsonObject(first),
                  record["type"] as? String == "session_meta",
                  let payload = record["payload"] as? [String: Any]
            else { return false }
            return payload["session_id"] as? String == session.id
        }.map(\.url)
    }

    /// `session_meta` carries the whole prompt, so it can be large. Capped so
    /// a file with no newline cannot be read whole.
    private func firstLine(of url: URL, limit: Int = 1 << 20) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var data = Data()
        while data.count < limit,
              let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            data.append(chunk)
            if let newline = data.firstIndex(of: 0x0A) {
                return String(data: data[..<newline], encoding: .utf8)
            }
        }
        return nil
    }

    // MARK: - Full parse

    public func discoverSessions() throws -> [Session] {
        let files: [URL]
        if let file {
            files = [file]
        } else if let sessionsRoot {
            files = try jsonlFiles(under: sessionsRoot)
                .filter { $0.lastPathComponent.hasPrefix("rollout-") }
        } else {
            files = []
        }

        var sessions: [Session] = []
        for file in files {
            if let session = parseSession(at: file) {
                sessions.append(session)
            }
        }
        return sessions.sorted { $0.lastActivity > $1.lastActivity }
    }

    private func parseSession(at file: URL) -> Session? {
        var checkpoint = CodexCheckpoint()
        foldLineBatches(of: file) { lines in
            for line in lines {
                checkpoint.fold(line)
            }
        }
        return checkpoint.buildSession(
            agent: kind,
            fallbackDate: fileModificationDate(file) ?? Date()
        )
    }
}

// MARK: - Codex token counts

/// Codex's `input_tokens` includes the cached and the cache-write tokens, and
/// `TokenUsage.input` excludes both, so they are taken out here.
private func codexTokenUsage(_ counts: [String: Any]) -> TokenUsage {
    let cached = jsonInt(counts["cached_input_tokens"])
    let written = jsonInt(counts["cache_write_input_tokens"])
    return TokenUsage(
        input: max(0, jsonInt(counts["input_tokens"]) - cached - written),
        output: jsonInt(counts["output_tokens"]),
        cacheCreation: written,
        cacheRead: cached
    )
}

// MARK: - Codex usage sampler

/// One timestamped sample per `token_usage_record`, using the PER-TURN
/// `payload.usage` field. `thread_token_usage` is cumulative over the
/// session, so emitting it as a sample would count a multi-day session's
/// tokens once per day. Per-turn usage is a delta, and its sum equals the
/// final `thread_token_usage`.
struct CodexUsageSampler: UsageSampler {
    let isSubagent = false
    /// For the usage records that name no model of their own: the turn's, else
    /// what `session_meta` says. Both come before the usage, so this is kept
    /// across batches or a later batch's samples would be unpriced.
    private var model: String?

    mutating func add(_ lines: [String]) -> [UsageSample] {
        var samples: [UsageSample] = []
        for line in lines {
            guard let record = jsonObject(line) else { continue }
            let type = record["type"] as? String

            if type == "session_meta", let payload = record["payload"] as? [String: Any], model == nil {
                model = CodexCheckpoint.findModel(in: payload)
            }
            if type == "turn_context", let payload = record["payload"] as? [String: Any] {
                model = payload["model"] as? String ?? model
            }

            guard type == "token_usage_record" else { continue }
            guard let payload = record["payload"] as? [String: Any] else { continue }
            guard let perTurn = payload["usage"] as? [String: Any] else { continue }

            let timestamp = (record["timestamp"] as? String).flatMap(parseISODate)
            samples.append(UsageSample(
                timestamp: timestamp,
                model: payload["model"] as? String ?? model,
                usage: codexTokenUsage(perTurn)
            ))
        }
        return samples
    }

    mutating func finish() -> [UsageSample] { [] }
}

// MARK: - Codex session predicates

/// `session_meta` payload: true when `payload.source` is an object with a
/// `subagent` key, i.e. a thread Codex spawned inside a session (the approval
/// guardian, a spawned thread). Its prompts come from the parent agent, not a
/// person. Shared by `CodexCheckpoint`, History and the wait extractor so the
/// three agree on what a subagent session is.
func codexSourceIsSubagent(_ payload: [String: Any]) -> Bool {
    (payload["source"] as? [String: Any])?["subagent"] != nil
}

/// `task_started` payload: true when the turn was started by an automation
/// (a Codex app heartbeat, a scheduler) rather than a person or a fleet
/// dispatch. A rollout without `turn_attribution` is a person's turn.
func codexTurnIsAutomation(_ payload: [String: Any]) -> Bool {
    let attribution = payload["turn_attribution"] as? [String: Any]
    let trigger = attribution?["turn_trigger"] as? String ?? "user"
    return trigger.hasPrefix("automation")
}

// MARK: - Codex checkpoint

/// Per-file running summary for a Codex rollout. `thread_token_usage` is
/// cumulative, so folding REPLACES the stored usage rather than adding to it.
struct CodexCheckpoint: AdapterCheckpoint {
    var sessionID: String?
    /// `session_meta.source.subagent`: a thread Codex spawned inside a session.
    /// Its `session_id` is the root session's, and only its `id` is its own.
    var isSubagent = false
    var cwd: String?
    var model: String?
    /// `session_meta.originator`: "codex-tui" (interactive CLI), "codex_exec"
    /// (headless `codex exec`), or a desktop app / IDE extension's own name.
    var originator: String?
    var usage = TokenUsage.zero
    var usageByModel: [String: TokenUsage] = [:]
    var context: ContextUse?
    var earliest: Date?
    var latest: Date?
    var lastRecordType: String?
    var lastEventKind: String?
    /// The latest `turn_aborted` was Codex's own doing (an error, a spent
    /// budget), not a person's.
    var abortedByCodex = false
    /// False when the latest turn was started by a Codex app automation or a
    /// fleet dispatch: its end is a delivered result, not a question.
    var lastTurnIsHumans = true
    /// Calls to `questionTool` with no output yet: Codex waits for your answer.
    private var openQuestions: Set<String> = []

    /// The tool a turn stops on until you answer, by default in Plan mode.
    /// `request_user_input_async` asks too, but the turn goes on.
    private static let questionTool = "request_user_input"

    /// Events about the thread that Codex can write between turns.
    private static let threadEvents: Set<String> = [
        "thread_settings_applied", "thread_goal_updated", "thread_rolled_back",
    ]

    mutating func fold(_ line: String) {
        guard let record = jsonObject(line) else { return }

        let type = record["type"] as? String
        if let type { lastRecordType = type }

        // The end-of-turn signal lives in payload.type, not the outer type:
        // every lifecycle event arrives as an "event_msg" whose payload carries
        // task_started / item_completed / task_complete.
        if type == "event_msg",
           let payload = record["payload"] as? [String: Any],
           let eventType = payload["type"] as? String {
            // A settings or goal change says nothing about the turn.
            if !Self.threadEvents.contains(eventType) { lastEventKind = eventType }
            if eventType == "turn_aborted" {
                abortedByCodex = payload["error"] is [String: Any]
                    || payload["reason"] as? String == "budget_limited"
            }
            // A turn that ended, or a new one, leaves no question open.
            if ["task_started", "task_complete", "turn_aborted"].contains(eventType) {
                openQuestions = []
            }
            if eventType == "task_started" {
                lastTurnIsHumans = !codexTurnIsAutomation(payload)
            }
            // `total_tokens` is the latest prompt and its reply. After a
            // compaction it is the only count Codex fills in.
            if eventType == "token_count",
               let info = payload["info"] as? [String: Any],
               let last = info["last_token_usage"] as? [String: Any],
               let tokens = last["total_tokens"] as? Int {
                context = ContextUse(tokens: tokens, window: info["model_context_window"] as? Int)
            }
        }

        if type == "response_item",
           let payload = record["payload"] as? [String: Any],
           payload["role"] as? String == "user",
           let content = payload["content"] as? [[String: Any]],
           let text = content.first?["text"] as? String,
           isFleetDispatch(text) {
            lastTurnIsHumans = false
        }

        if type == "response_item",
           let payload = record["payload"] as? [String: Any],
           let callID = payload["call_id"] as? String {
            switch payload["type"] as? String {
            case "function_call" where payload["name"] as? String == Self.questionTool:
                openQuestions.insert(callID)
            case "function_call_output":
                openQuestions.remove(callID)
            default:
                break
            }
        }

        if let raw = record["timestamp"] as? String, let ts = parseISODate(raw) {
            if earliest == nil || ts < earliest! { earliest = ts }
            if latest == nil || ts > latest! { latest = ts }
        }

        guard let payload = record["payload"] as? [String: Any] else { return }

        switch type {
        case "session_meta":
            if sessionID == nil {
                sessionID = payload["session_id"] as? String
                isSubagent = codexSourceIsSubagent(payload)
            }
            if cwd == nil { cwd = payload["cwd"] as? String }
            if model == nil { model = Self.findModel(in: payload) }
            if originator == nil { originator = payload["originator"] as? String }
        case "turn_context":
            model = payload["model"] as? String ?? model
            if cwd == nil {
                cwd = (payload["cwd"] as? String) ?? (payload["workspace_roots"] as? [String])?.first
            }
        case "token_usage_record":
            if let cumulative = payload["thread_token_usage"] as? [String: Any] {
                // Cumulative: the latest value IS the total. Replace, never
                // add. Its growth belongs to the model this record names.
                let latest = codexTokenUsage(cumulative)
                // A counter that went back restarted, so the split does too.
                let name = payload["model"] as? String ?? model ?? ""
                if latest.total < usage.total {
                    usageByModel = [name: latest]
                } else {
                    usageByModel[name, default: .zero] += latest.since(usage)
                }
                usage = latest
            }
        default:
            break
        }
    }

    func buildSession(agent: AgentKind, fallbackDate: Date) -> Session? {
        guard let id = sessionID, !isSubagent else { return nil }

        let started = earliest ?? fallbackDate
        let last = latest ?? started

        // Codex marks end of turn in payload.type, not the outer record type.
        // Reading only the outer type makes every finished session look like it
        // is still producing, so it ages into `stalled` and never reports "your
        // turn".
        let lastEvent: LastEventKind
        switch lastEventKind {
        case _ where !openQuestions.isEmpty:
            lastEvent = .permissionPrompt
        case "task_complete":
            lastEvent = lastTurnIsHumans ? .turnComplete : .settled
        case "turn_aborted":
            // You know about a turn you stopped. One Codex gave up on is news.
            lastEvent = abortedByCodex && lastTurnIsHumans ? .turnComplete : .settled
        case "task_started", "item_completed", "token_count":
            lastEvent = .producing
        default:
            switch lastRecordType {
            case "event_msg", "response_item": lastEvent = .producing
            default: lastEvent = .unknown
            }
        }

        return Session(
            id: id,
            agent: agent,
            cwd: cwd ?? "",
            gitBranch: nil,
            model: model,
            state: .idle,
            startedAt: started,
            lastActivity: last,
            usage: usage,
            usageByModel: usageByModel,
            context: context,
            lastEvent: lastEvent,
            entrypoint: originator
        )
    }

    /// Prefers a specific model name when present (e.g.
    /// `base_instructions.provenance.model`); otherwise falls back to
    /// `model_provider` (e.g. `"openai"`), which is the only model identifier
    /// Codex's `session_meta` always exposes.
    static func findModel(in payload: [String: Any]) -> String? {
        if let found = recursivelyFindModel(in: payload) { return found }
        return payload["model_provider"] as? String
    }

    static func recursivelyFindModel(in value: Any) -> String? {
        if let dict = value as? [String: Any] {
            if let model = dict["model"] as? String { return model }
            for (_, child) in dict {
                if let found = recursivelyFindModel(in: child) { return found }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let found = recursivelyFindModel(in: child) { return found }
            }
        }
        return nil
    }
}
