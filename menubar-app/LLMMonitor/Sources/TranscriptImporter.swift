import Foundation

/// Ingests Claude Code transcript token counters into `token_sessions` /
/// `token_usage` (#197).
///
/// This is a port of the pre-v2.0 native host's `syncTokenUsage` /
/// `processJsonlFile` (deleted wholesale in `b9db622`), which is why the two
/// tables it writes keep their legacy column shapes byte-for-byte: an existing
/// host still holds ~85k historical rows and those must be preserved, not
/// reshaped. Everything else here is new, because the old importer's
/// assumptions no longer hold at fleet scale:
///
/// * **The tree is nested.** The old importer read one level
///   (`projects/<project>/*.jsonl`). Claude Code now also writes
///   `projects/<project>/<session>/subagents/agent-<hash>.jsonl`, so the walk
///   is recursive.
/// * **`agent-*.jsonl` is *not* excluded.** The old importer skipped it
///   (`claude_monitor_host.cjs:385`); the fleet's work is substantially
///   subagent-driven (894 such files on the host measured for #197), so
///   skipping them drops real spend. Sidechain records count too.
/// * **The scan is incremental.** A full re-read every poll is not viable
///   against a tree with ~10^5 transcripts. A file is opened only when its
///   mtime is newer than the stamp recorded for it. A transcript that was
///   read successfully and carried no usage-bearing record records its stamp
///   in `token_scan_stamps` (#441) rather than `token_sessions`, which stays
///   reserved for transcripts with usage; without that stamp the same empty
///   file would take a per-run budget slot on every run, and a budgeted run
///   could never advance past it to the older spend behind it.
/// * **`inferred_account_id` stays NULL.** The old "whichever account was
///   polled most recently before the session started" inference is close to
///   uniform noise with ~20 staggered accounts, and transcripts carry no
///   account identity at all. The session→account mapping is tracked
///   separately (rjwalters/loom#8059); this importer records the key that
///   mapping will join on and leaves attribution to a future consumer.
///
/// ## One row per response (#486)
///
/// Claude Code writes one assistant response as several lines, one per content
/// block. Each line has its own `uuid`; all of them share `message.id` and each
/// repeats the usage of the whole response. `message.id` is therefore the key a
/// response is counted under, within a file and across imports, keeping the
/// largest value of each counter. A line without `message.id` is keyed on its
/// `uuid`. Rows written one per line before this rule have a NULL
/// `token_usage.message_id` and are folded into one row when their transcript
/// is read again; rows whose transcript is gone stay as they are.
///
/// ## Privacy
///
/// Transcript text is user data and file contents. Nothing here ever reads it
/// into a persisted or logged value: `TranscriptRecord` decodes **only**
/// counters, model name, uuid, message id (an opaque identifier), timestamp and
/// session id — `message.content`
/// has no representation in the type at all, so there is no path by which a
/// message body could reach the database or `debug.log`. Log lines carry
/// counts. Project paths and bare path diagnostics use `redactHomePath(_:)`, free-form
/// diagnostics use `redactHomePaths(inText:)`, and per-file stamps store a path digest.
///
/// ## Isolation
///
/// A plain `enum` namespace of pure static functions over a database path — no
/// shared mutable state, no actor isolation, safe to call from a detached Task
/// (which is exactly how `OAuthPoller` runs it, to keep a multi-second scan off
/// the main actor).
enum TranscriptImporter {

    // MARK: - Configuration

    /// Files opened per run by default. The scan is cheap (a stat per file);
    /// *reading* is not, and a cold host has a five-figure backlog of
    /// transcripts totalling many GB. A per-run budget keeps the first sync
    /// from stalling a poll cycle for minutes, and because candidates are
    /// processed newest-mtime-first the useful (recent) spend lands on the
    /// first run while the backlog drains over subsequent ones. `0` = no cap.
    static let defaultFileBudget = 2000

    /// Files per write transaction. One transaction for the whole run would
    /// make a large backfill all-or-nothing (and hold a write lock for its
    /// duration); one per file would fsync tens of thousands of times.
    private static let filesPerTransaction = 64

    /// Root of the transcript tree, honoring the same overrides Claude Code
    /// itself uses, plus a test-only override.
    ///
    /// * `LLM_MONITOR_TRANSCRIPT_ROOT` — points the importer at a fixture
    ///   tree (used by `selftest`; also an escape hatch for an operator whose
    ///   transcripts live somewhere unusual).
    /// * `CLAUDE_CONFIG_DIR` — Claude Code's own config-dir override.
    /// * otherwise `~/.claude/projects`.
    static func defaultTranscriptRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let override = AppPaths.environment("TRANSCRIPT_ROOT", in: environment) {
            return override
        }
        if let configDir = environment["CLAUDE_CONFIG_DIR"], !configDir.isEmpty {
            return (configDir as NSString).appendingPathComponent("projects")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects").path
    }

    static var defaultDBPath: String {
        AppPaths.databasePath
    }

    // MARK: - Results

    /// What one sync run did. Every field is a count — there is deliberately
    /// no sample row, path, or message in here, because this struct is what
    /// gets logged and printed.
    ///
    /// `filesRead` is the incrementality signal: a second run over an
    /// unchanged tree must report `filesScanned > 0, filesRead == 0` — for
    /// a tree of usage-free transcripts as much as for one with spend, since
    /// a successful read of either records a stamp (#441).
    struct ImportStats: Sendable, Equatable {
        /// Transcript files found in the tree (stat'd, not opened).
        var filesScanned = 0
        /// Files actually opened and parsed this run.
        var filesRead = 0
        /// Files skipped because their mtime was no newer than their stamp.
        var filesSkipped = 0
        /// Files deferred to a later run by the per-run budget.
        var filesDeferred = 0
        /// Files whose read/parse failed outright (unreadable, vanished).
        var filesFailed = 0
        /// `token_sessions` rows inserted or updated.
        var sessionsWritten = 0
        /// `token_scan_stamps` rows inserted or updated (#441): files read
        /// successfully that carried no usage-bearing record.
        var usageFreeStampsWritten = 0
        /// Responses that had no `token_usage` row before this run. A re-read,
        /// or folding an older per-line row, adds nothing here.
        var messagesImported = 0
        /// Responses carrying `message.usage` that were seen this run (counted
        /// once per file, not once per line), whether or not they were new.
        var messagesSeen = 0

        /// One-line, identity-free summary for `debug.log` and the CLI.
        var summary: String {
            "scanned \(filesScanned) file(s), read \(filesRead), skipped \(filesSkipped)"
                + (filesDeferred > 0 ? ", deferred \(filesDeferred)" : "")
                + (filesFailed > 0 ? ", failed \(filesFailed)" : "")
                + ", \(sessionsWritten) session(s), \(messagesImported) new message(s) of \(messagesSeen) seen"
                + (usageFreeStampsWritten > 0 ? ", \(usageFreeStampsWritten) usage-free file(s) stamped" : "")
        }
    }

    enum ImportError: Error, LocalizedError, CustomStringConvertible {
        case rootMissing(String)
        case database(String)

        var description: String {
            switch self {
            case .rootMissing(let path):
                return "No Claude Code transcript directory at \(path) — nothing to import."
            case .database(let message):
                return "Transcript import failed: \(message)"
            }
        }
        var errorDescription: String? { description }
    }

    // MARK: - Entry point

    /// Scans `root` and imports every transcript record carrying
    /// `message.usage` that this database has not already seen.
    ///
    /// - Parameters:
    ///   - dbPath: database to write. Opened read-write; the schema is applied
    ///     first, so this works against a database the app has never created.
    ///   - root: transcript tree root (defaults to `~/.claude/projects`).
    ///   - fileBudget: maximum files to *open* this run; `0` for no cap.
    @discardableResult
    static func sync(
        dbPath: String = defaultDBPath,
        root: String? = nil,
        fileBudget: Int = defaultFileBudget
    ) throws -> ImportStats {
        let root = root ?? defaultTranscriptRoot()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw ImportError.rootMissing(redactHomePath(root))
        }

        let db: Connection
        do {
            try ensureParentDirectory(of: dbPath)
            db = try openDatabase(dbPath)
            try UsageStore.applySchema(db)
        } catch {
            throw ImportError.database("\(error)")
        }

        var stats = ImportStats()

        // 1. Walk the tree. Only mtimes are collected here — no file is opened.
        var candidates = scanTranscripts(root: root)
        stats.filesScanned = candidates.count
        guard !candidates.isEmpty else { return stats }

        // 2. Drop the files whose recorded stamp already covers their mtime.
        let stamps = try loadStamps(db)
        candidates = candidates.filter { candidate in
            guard let modified = stamps[candidate.pathDigest] else { return true }
            return candidate.modified.timeIntervalSince1970 > modified
        }
        stats.filesSkipped = stats.filesScanned - candidates.count

        // 3. Newest first: recent spend is what a calibration series needs, and
        //    a budgeted run should deliver that before draining the backlog.
        candidates.sort { $0.modified > $1.modified }
        if fileBudget > 0 && candidates.count > fileBudget {
            stats.filesDeferred = candidates.count - fileBudget
            candidates = Array(candidates.prefix(fileBudget))
        }

        // 4. Read and write, in bounded transactions. A file that could not be
        //    opened never reaches a batch, so it records no stamp and the next
        //    run retries it.
        var batch: [ParsedFile] = []
        batch.reserveCapacity(filesPerTransaction)
        for candidate in candidates {
            guard let parsed = parse(candidate) else {
                stats.filesFailed += 1
                continue
            }
            stats.filesRead += 1
            stats.messagesSeen += parsed.messages.count
            batch.append(parsed)
            if batch.count >= filesPerTransaction {
                try commit(batch, to: db, stats: &stats)
                batch.removeAll(keepingCapacity: true)
            }
        }
        if !batch.isEmpty {
            try commit(batch, to: db, stats: &stats)
        }

        return stats
    }

    // MARK: - Scanning

    /// One transcript file the scan found, with everything the skip decision
    /// needs and nothing read from inside it.
    struct Candidate {
        let url: URL
        /// Primary key for `token_sessions`: the file's basename without
        /// `.jsonl`, exactly as the legacy importer keyed it. For a top-level
        /// transcript that *is* the Claude session id; for a subagent file it
        /// is `agent-<hash>` (whose parent session is recorded separately, see
        /// `parent_session_id`).
        let sessionKey: String
        /// Distinguishes source files without storing an unredacted path.
        let pathDigest: Data
        /// `~/.claude/projects/<project-dir>` with the home directory
        /// collapsed to `~`, matching the legacy column's contents.
        let projectPath: String
        let modified: Date
    }

    /// Every `*.jsonl` under `root`, recursively, with its mtime. Does not open
    /// a single file.
    static func scanTranscripts(root: String) -> [Candidate] {
        let rootURL = URL(fileURLWithPath: root)
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in true }   // an unreadable subtree skips, never aborts the walk
        ) else { return [] }

        var found: [Candidate] = []
        for case let url as URL in walker {
            guard url.pathExtension == "jsonl" else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            guard !name.isEmpty else { continue }
            found.append(Candidate(
                url: url,
                sessionKey: name,
                pathDigest: Data(SHA256.digest(Data(url.standardizedFileURL.path.utf8))),
                projectPath: projectPath(of: url, under: rootURL),
                modified: modified
            ))
        }
        return found
    }

    /// The project directory a transcript belongs to — the first path
    /// component below `root`, irrespective of how deeply the file is nested
    /// (`<project>/<session>/subagents/agent-*.jsonl` resolves to
    /// `<project>`). Returned with the home directory collapsed to `~`, which
    /// is the form the legacy column held.
    private static func projectPath(of url: URL, under root: URL) -> String {
        let rootComponents = root.standardizedFileURL.pathComponents
        let fileComponents = url.standardizedFileURL.pathComponents
        guard fileComponents.count > rootComponents.count,
              Array(fileComponents.prefix(rootComponents.count)) == rootComponents else {
            return redactHomePath(url.deletingLastPathComponent().path)
        }
        let projectDir = fileComponents[rootComponents.count]
        return redactHomePath(root.appendingPathComponent(projectDir).path)
    }

    // MARK: - Stamps

    /// Stored in `transcript_import_stamps.counting`; 0 is one row per line.
    private static let countingRule = 1

    // Legacy rows contain a project path and basename, but even a single
    // matching candidate could be a replacement for a different nested file.
    // Read each source without a digest once, within the usual file budget.
    // The UUID constraint preserves existing messages during this backfill.
    //
    // A stamp written before responses were counted by `message.id` (#486) does
    // not count either: that file is read once more, newest first and inside
    // the same budget, so its per-line rows are folded.
    private static func loadStamps(_ db: Connection) throws -> [Data: TimeInterval] {
        var stamps: [Data: TimeInterval] = [:]
        for row in try db.prepare(
            "SELECT path_digest, modified FROM transcript_import_stamps WHERE counting = \(countingRule)") {
            if let digest = row[0] as? Data, let modified = row[1] as? Double {
                stamps[digest] = modified
            }
        }

        return stamps
    }

    // MARK: - Parsing

    /// The *only* shape a transcript line is decoded into. There is no field
    /// here for message content — that is the structural guarantee behind
    /// "never log or persist transcript content".
    private struct TranscriptRecord: Decodable {
        let type: String?
        let uuid: String?
        let timestamp: String?
        let sessionId: String?
        let message: Message?

        struct Message: Decodable {
            let id: String?
            let model: String?
            let usage: Usage?
        }

        struct Usage: Decodable {
            let inputTokens: Int?
            let outputTokens: Int?
            let cacheCreationInputTokens: Int?
            let cacheReadInputTokens: Int?

            enum CodingKeys: String, CodingKey {
                case inputTokens = "input_tokens"
                case outputTokens = "output_tokens"
                case cacheCreationInputTokens = "cache_creation_input_tokens"
                case cacheReadInputTokens = "cache_read_input_tokens"
            }
        }
    }

    /// One usage-bearing response, reduced to the columns `token_usage` holds.
    struct MessageRow {
        /// `message.id`, or "" for a line that has none.
        let messageId: String
        /// Every line of this response in the file, first line first.
        var uuids: [String]
        var timestamp: String
        let model: String
        var inputTokens: Int
        var outputTokens: Int
        var cacheCreationTokens: Int
        var cacheReadTokens: Int

        /// Folds in another line of the same response: the largest of each
        /// counter (the final usage) and the earliest timestamp.
        mutating func merge(_ other: MessageRow) {
            uuids += other.uuids
            timestamp = min(timestamp, other.timestamp)
            inputTokens = max(inputTokens, other.inputTokens)
            outputTokens = max(outputTokens, other.outputTokens)
            cacheCreationTokens = max(cacheCreationTokens, other.cacheCreationTokens)
            cacheReadTokens = max(cacheReadTokens, other.cacheReadTokens)
        }
    }

    struct ParsedFile {
        let candidate: Candidate
        /// The `sessionId` the records themselves carry, when it differs from
        /// the file's own key — i.e. the parent session of a subagent
        /// transcript. nil for a top-level transcript (where they agree).
        let parentSessionId: String?
        let messages: [MessageRow]
        let firstTimestamp: String
        let lastTimestamp: String
        let totalInput: Int
        let totalOutput: Int
        let totalCacheCreation: Int
        let totalCacheRead: Int
    }

    /// Reads one transcript and reduces it to counters. Returns nil only when
    /// the file could not be read at all; a malformed *line* is skipped
    /// silently (transcripts are appended live, so a half-written last line is
    /// normal, not an error).
    static func parse(_ candidate: Candidate) -> ParsedFile? {
        // `.mappedIfSafe`: transcripts reach tens of MB and this avoids
        // pulling each one fully into the heap.
        guard let data = try? Data(contentsOf: candidate.url, options: .mappedIfSafe) else {
            return nil
        }

        let decoder = JSONDecoder()
        var messages: [MessageRow] = []
        var parentSessionId: String?
        var indexByMessageId: [String: Int] = [:]
        var seenUUIDs = Set<String>()

        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            guard let record = try? decoder.decode(TranscriptRecord.self, from: Data(line)) else {
                continue
            }
            // Assistant records are the ones that carry billing counters. A
            // record without `usage` (user turn, tool result, summary) is not
            // an error — it simply has nothing to import.
            guard record.type == "assistant", let usage = record.message?.usage,
                  let uuid = record.uuid, !uuid.isEmpty,
                  let timestamp = record.timestamp, !timestamp.isEmpty else { continue }
            // A transcript can legitimately repeat a uuid (a resumed session
            // replays earlier turns); a replayed line adds nothing.
            guard seenUUIDs.insert(uuid).inserted else { continue }

            if let sessionId = record.sessionId, !sessionId.isEmpty,
               sessionId != candidate.sessionKey {
                parentSessionId = sessionId
            }

            let row = MessageRow(
                messageId: record.message?.id ?? "",
                uuids: [uuid],
                timestamp: timestamp,
                model: record.message?.model ?? "unknown",
                inputTokens: usage.inputTokens ?? 0,
                outputTokens: usage.outputTokens ?? 0,
                cacheCreationTokens: usage.cacheCreationInputTokens ?? 0,
                cacheReadTokens: usage.cacheReadInputTokens ?? 0
            )
            if row.messageId.isEmpty {
                messages.append(row)
            } else if let index = indexByMessageId[row.messageId] {
                messages[index].merge(row)
            } else {
                indexByMessageId[row.messageId] = messages.count
                messages.append(row)
            }
        }

        // ISO 8601 with a fixed `Z` offset sorts lexically, which is how the
        // legacy importer tracked first/last too.
        let timestamps = messages.map(\.timestamp)
        guard let firstTimestamp = timestamps.min(), let lastTimestamp = timestamps.max() else {
            // No usage-bearing record: still a successful read (so the caller
            // counts it as read, not failed) with nothing to put in
            // `token_sessions` — the caller records a scan stamp for the
            // file instead (#441).
            return ParsedFile(
                candidate: candidate, parentSessionId: nil, messages: [],
                firstTimestamp: "", lastTimestamp: "",
                totalInput: 0, totalOutput: 0, totalCacheCreation: 0, totalCacheRead: 0
            )
        }

        return ParsedFile(
            candidate: candidate,
            parentSessionId: parentSessionId,
            messages: messages,
            firstTimestamp: firstTimestamp,
            lastTimestamp: lastTimestamp,
            totalInput: messages.reduce(0) { $0 + $1.inputTokens },
            totalOutput: messages.reduce(0) { $0 + $1.outputTokens },
            totalCacheCreation: messages.reduce(0) { $0 + $1.cacheCreationTokens },
            totalCacheRead: messages.reduce(0) { $0 + $1.cacheReadTokens }
        )
    }

    // MARK: - Writing

    /// Writes one batch inside a single transaction, rolling back as a unit on
    /// failure — the shape `UsageStore.mergeAccountRow` established. A file
    /// with usage gets its `token_sessions` row; one read successfully with
    /// none gets only a scan stamp (#441), so `token_sessions` stays reserved
    /// for transcripts with usage while the empty file's read still counts.
    private static func commit(_ batch: [ParsedFile], to db: Connection, stats: inout ImportStats) throws {
        var sessionsWritten = 0
        var usageFreeStampsWritten = 0
        var messagesImported = 0
        do {
            try db.execute("BEGIN")

            let upsertScanStamp = try db.prepare("""
                INSERT INTO token_scan_stamps (session_id, project_path, last_import_ts)
                VALUES (?, ?, ?)
                ON CONFLICT(session_id, project_path) DO UPDATE SET
                    last_import_ts = excluded.last_import_ts
            """)
            let upsertSession = try db.prepare("""
                INSERT INTO token_sessions (
                    session_id, project_path, first_message_ts, last_message_ts,
                    inferred_account_id, total_input_tokens, total_output_tokens,
                    total_cache_creation_tokens, total_cache_read_tokens, message_count,
                    last_import_ts, parent_session_id
                ) VALUES (?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_id) DO UPDATE SET
                    project_path = excluded.project_path,
                    first_message_ts = excluded.first_message_ts,
                    last_message_ts = excluded.last_message_ts,
                    total_input_tokens = excluded.total_input_tokens,
                    total_output_tokens = excluded.total_output_tokens,
                    total_cache_creation_tokens = excluded.total_cache_creation_tokens,
                    total_cache_read_tokens = excluded.total_cache_read_tokens,
                    message_count = excluded.message_count,
                    last_import_ts = excluded.last_import_ts,
                    parent_session_id = excluded.parent_session_id
            """)
            let writer = try MessageWriter(db)
            let stampFile = try db.prepare("""
                INSERT INTO transcript_import_stamps (session_id, path_digest, modified, counting)
                VALUES (?, ?, ?, \(countingRule))
                ON CONFLICT(session_id, path_digest) DO UPDATE SET
                    modified = excluded.modified, counting = excluded.counting
                """)

            for file in batch {
                let key = file.candidate.sessionKey
                // The stamp and the rows from this read commit or roll back together.
                try runStatement(stampFile, [key, file.candidate.pathDigest, file.candidate.modified.timeIntervalSince1970])
                // No usage-bearing record: a session row requires a
                // first-message timestamp, so stamp the file instead.
                guard !file.messages.isEmpty else {
                    try runStatement(upsertScanStamp, [
                        key,
                        file.candidate.projectPath,
                        isoString(file.candidate.modified)
                    ])
                    usageFreeStampsWritten += 1
                    continue
                }

                try runStatement(upsertSession, [
                    key,
                    file.candidate.projectPath,
                    file.firstTimestamp,
                    file.lastTimestamp,
                    file.totalInput,
                    file.totalOutput,
                    file.totalCacheCreation,
                    file.totalCacheRead,
                    file.messages.count,
                    isoString(file.candidate.modified),
                    file.parentSessionId
                ])
                sessionsWritten += 1

                for message in file.messages where try writer.write(message, session: key) {
                    messagesImported += 1
                }
            }

            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            throw ImportError.database("\(error)")
        }
        stats.sessionsWritten += sessionsWritten
        stats.usageFreeStampsWritten += usageFreeStampsWritten
        stats.messagesImported += messagesImported
    }

    /// Binds and runs a prepared statement to completion. The wrapper's
    /// `Connection.run` re-prepares every call; batches here reuse one
    /// statement across thousands of rows.
    private static func runStatement(_ statement: Statement, _ bindings: [Any?]) throws {
        try statement.bind(values: bindings).run()
    }

    /// The `token_usage` statements for one batch.
    private struct MessageWriter {
        let findResponse: Statement
        let findPerLine: Statement
        let findUUID: Statement
        let fold: Statement
        let delete: Statement
        let insert: Statement

        init(_ db: Connection) throws {
            // The `<> ''` term lets SQLite use the partial index.
            findResponse = try db.prepare(
                "SELECT id FROM token_usage WHERE message_id = ? AND message_id <> ''")
            // A row that is not yet keyed on a response: written per line by
            // the old rule (NULL), or for a line without `message.id` ('').
            findPerLine = try db.prepare("""
                SELECT id, timestamp, input_tokens, output_tokens,
                       cache_creation_tokens, cache_read_tokens
                FROM token_usage WHERE message_uuid = ? AND IFNULL(message_id, '') = ''
                """)
            findUUID = try db.prepare("SELECT id FROM token_usage WHERE message_uuid = ?")
            fold = try db.prepare("""
                UPDATE token_usage SET
                    message_id = ?, timestamp = MIN(timestamp, ?),
                    input_tokens = MAX(IFNULL(input_tokens, 0), ?),
                    output_tokens = MAX(IFNULL(output_tokens, 0), ?),
                    cache_creation_tokens = MAX(IFNULL(cache_creation_tokens, 0), ?),
                    cache_read_tokens = MAX(IFNULL(cache_read_tokens, 0), ?)
                WHERE id = ?
                """)
            delete = try db.prepare("DELETE FROM token_usage WHERE id = ?")
            insert = try db.prepare("""
                INSERT OR IGNORE INTO token_usage (
                    session_id, timestamp, model, input_tokens, output_tokens,
                    cache_creation_tokens, cache_read_tokens, message_uuid, message_id
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
        }

        /// Writes one response so that it ends up as exactly one row, however
        /// many of its lines, files or imports came before. Returns true when
        /// the response is new to the database.
        func write(_ message: MessageRow, session: String) throws -> Bool {
            var merged = message
            var perLine: [Int64] = []
            for uuid in message.uuids {
                for row in findPerLine.bind(uuid) {
                    guard let id = row[0] as? Int64 else { continue }
                    perLine.append(id)
                    merged.merge(MessageRow(
                        messageId: message.messageId, uuids: [],
                        timestamp: row[1] as? String ?? message.timestamp,
                        model: message.model,
                        inputTokens: Int(row[2] as? Int64 ?? 0),
                        outputTokens: Int(row[3] as? Int64 ?? 0),
                        cacheCreationTokens: Int(row[4] as? Int64 ?? 0),
                        cacheReadTokens: Int(row[5] as? Int64 ?? 0)))
                }
            }

            // The row the response already has; else adopt one of its
            // per-line rows, which keeps that row's session.
            var target = message.messageId.isEmpty ? nil : firstID(findResponse, message.messageId)
            target = target ?? perLine.first

            guard let target else {
                // A line without `message.id` whose uuid already belongs to a
                // response row is a replay of it.
                guard firstID(findUUID, message.uuids[0]) == nil else { return false }
                try runStatement(insert, [
                    session, merged.timestamp, merged.model,
                    merged.inputTokens, merged.outputTokens,
                    merged.cacheCreationTokens, merged.cacheReadTokens,
                    merged.uuids[0], merged.messageId
                ])
                return true
            }

            for id in perLine where id != target {
                try runStatement(delete, [id])
            }
            try runStatement(fold, [
                merged.messageId, merged.timestamp,
                merged.inputTokens, merged.outputTokens,
                merged.cacheCreationTokens, merged.cacheReadTokens,
                target
            ])
            return false
        }

        private func firstID(_ statement: Statement, _ key: String) -> Int64? {
            var found: Int64?
            for row in statement.bind(key) { found = row[0] as? Int64 }
            return found
        }
    }

    // MARK: - Helpers

    private static func ensureParentDirectory(of path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        guard !dir.isEmpty, !FileManager.default.fileExists(atPath: dir) else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    /// ISO 8601 with fractional seconds — the format `UsageRecord.parseISO`
    /// reads back, and the format the legacy stamps were written in.
    static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}
