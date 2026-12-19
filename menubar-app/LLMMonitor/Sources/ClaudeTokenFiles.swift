import Foundation

/// Claude OAuth tokens delivered as one file per account, read at launch and
/// on every poll tick so a rolled token is picked up without a restart.
///
/// ### Why a directory, not this app's own store
///
/// After the 2026-09-26 leak response, the pool is minted and distributed
/// **outside** this app (`2am/scripts/claude-oauth-roll.py`): each new token
/// lands in chezmoi (`~/.claude-oauth/<name>.token` on operator Macs), in SSM
/// for the Linux workers, and in every host's Loom pool (`~/.loom/tokens/`,
/// which the workers fill from SSM and the other Macs fill with `pool-sync`).
/// This app is a **reader** of those tokens, not their source. Reading the
/// directories keeps it free of an AWS dependency while still reaching SSM's
/// values on the workers, through the pool.
///
/// ### Directories, in precedence order
///
/// `$LLM_MONITOR_CLAUDE_TOKEN_DIRS` (colon-separated) replaces the default:
///
/// 1. `~/.claude-oauth` — the chezmoi-delivered copy (operator Macs).
/// 2. The Loom shared pool — `$LOOM_SHARED_TOKENS_DIR` (an explicitly empty
///    value disables it, as in loom-daemon), else `~/.loom/tokens`.
///
/// The first directory that holds a given `<name>.token` wins.
///
/// ### Identity
///
/// The token reports its organization. Its directory’s `index.json`
/// names the seat and can identify an existing row whose stored org is wrong.
/// An unindexed copy can get its seat email from another directory’s index.
///
/// **No token is ever logged or printed** — only file names and org-id
/// prefixes.
///
/// Portable core: no AppKit / SwiftUI / Combine / os.Logger — builds on Linux.
struct ClaudeTokenFile: Equatable {
    /// File stem, e.g. `agent18-2amlogic`.
    let name: String
    /// From the selected file's directory index or another index with a matching entry.
    let email: String?
    let token: String
}

enum ClaudeTokenFiles {
    struct ChangedDuringSync: LocalizedError {
        let name: String

        var errorDescription: String? {
            "Token file \(name) or its Claude seat changed during sync. Sync again to use the current token."
        }
    }

    static func directories(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        func expand(_ p: String) -> String { (p as NSString).expandingTildeInPath }
        if let raw = AppPaths.environment("CLAUDE_TOKEN_DIRS", in: environment) {
            return raw.split(separator: ":").map { expand(String($0).trimmingCharacters(in: .whitespaces)) }
                .filter { !$0.isEmpty }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = [(home as NSString).appendingPathComponent(".claude-oauth")]
        if let pool = environment["LOOM_SHARED_TOKENS_DIR"] {
            let trimmed = pool.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { dirs.append(expand(trimmed)) }
        } else {
            dirs.append((home as NSString).appendingPathComponent(".loom/tokens"))
        }
        return dirs
    }

    /// A token file's content, or nil unless it is a single Claude OAuth token.
    /// Whitespace anywhere is stripped (a token never contains any, and a
    /// copy-pasted file may carry a trailing newline or a wrapped line).
    static func parseToken(_ content: String) -> String? {
        let token = ClaudeSeat.normalizedToken(content)
        guard token.hasPrefix("sk-ant-"), token.count >= 40 else { return nil }
        return token
    }

    private static func readToken(named name: String, in directory: String) -> String? {
        let path = (directory as NSString).appendingPathComponent(name + ".token")
        return (try? String(contentsOfFile: path, encoding: .utf8)).flatMap(parseToken)
    }

    /// One directory's index. Explicit filenames and name aliases stay apart so
    /// an alias can never hide the owner of an identically named file.
    private struct EmailIndex {
        var files: [String: String] = [:]
        var aliases: [String: String] = [:]

        /// Ownership established by this index for `name`: filename first, then alias.
        func email(for name: String) -> String? { files[name] ?? aliases[name] }
    }

    private static func emailIndex(in directory: String) -> EmailIndex {
        let path = (directory as NSString).appendingPathComponent("index.json")
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accounts = root["accounts"] as? [[String: Any]] else { return EmailIndex() }

        var index = EmailIndex()
        for entry in accounts {
            guard let email = (entry["email"] as? String)?.trimmingCharacters(in: .whitespaces),
                  email.contains("@") else { continue }
            // A name is an alias for `<name>.token` only when the entry does not
            // point at some other file: `{name: blue, file: alice.token}` names
            // alice.token, and says nothing about a file called blue.token.
            let file = entry["file"] as? String
            if let name = entry["name"] as? String, index.aliases[name] == nil,
               file == nil || file == name + ".token" {
                index.aliases[name] = email
            }
            if let file = entry["file"] as? String, file.hasSuffix(".token") {
                let stem = String(file.dropLast(".token".count))
                if index.files[stem] == nil { index.files[stem] = email }
            }
        }
        return index
    }

    /// Email for a token file: an entry in its own directory's index decides.
    /// An unindexed copy takes the owner named by explicit filenames in any index
    /// before aliases; owners that disagree resolve to nil (the import is refused). Disagreeing owners
    /// resolve to nil so the import is refused rather than merging seats.
    private static func resolveEmail(name: String, directoryIndex: EmailIndex, all: [EmailIndex]) -> String? {
        if let own = directoryIndex.email(for: name) { return own }
        for candidates in [all.compactMap { $0.files[name] }, all.compactMap { $0.aliases[name] }] {
            let distinct = Set(candidates.map { ClaudeSeat.normalizedEmail($0) ?? $0 })
            if distinct.count == 1 { return candidates.first }
            if distinct.count > 1 { return nil }
        }
        return nil
    }

    /// Every usable `<name>.token` across `directories`, first directory
    /// winning per name, sorted by name. Hidden files and unreadable or
    /// malformed files are skipped. An unindexed copy resolves via `resolveEmail`.
    static func scan(directories: [String] = directories()) -> [ClaudeTokenFile] {
        let indexes = directories.map { emailIndex(in: $0) }
        var seen = Set<String>()
        var files: [ClaudeTokenFile] = []
        for (dir, index) in zip(directories, indexes) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for entry in names.sorted() where entry.hasSuffix(".token") && !entry.hasPrefix(".") {
                let name = String(entry.dropLast(".token".count))
                guard !name.isEmpty, !seen.contains(name) else { continue }
                guard let token = readToken(named: name, in: dir) else { continue }
                seen.insert(name)
                let email = resolveEmail(name: name, directoryIndex: index, all: indexes)
                files.append(ClaudeTokenFile(name: name, email: email, token: token))
            }
        }
        return files.sorted { $0.name < $1.name }
    }

    // MARK: - Mapping a token onto an account

    enum Target: Equatable {
        /// Replace the credential of the resolved seat and keep its history.
        case roll(accountId: String)
        /// The old credential confirms that this row belongs to the reported org.
        case rekey(from: String, to: String)
        case create(accountId: String)
    }

    static func rekeyCandidate(reportedOrg: String, fileEmail: String?, existing: [String: String?]) -> String? {
        guard let email = ClaudeSeat.normalizedEmail(fileEmail) else { return nil }
        let matches = existing.filter { ClaudeSeat.normalizedEmail($0.value) == email }
        guard matches.count == 1, let id = matches.first?.key,
              ClaudeSeat.org(of: id) != reportedOrg else { return nil }
        return id
    }

    static func resolveTarget(
        reportedOrg: String, fileEmail: String?, existing: [String: String?],
        tokenMatches: Set<String> = [], verifiedOldId: String? = nil
    ) throws -> Target {
        if let oldId = verifiedOldId {
            guard tokenMatches.isEmpty || tokenMatches == [oldId],
                  rekeyCandidate(reportedOrg: reportedOrg, fileEmail: fileEmail, existing: existing) == oldId else {
                throw ClaudeSeat.IdentityError.conflictingIdentity
            }
            let id = try ClaudeSeat.accountId(org: reportedOrg, email: fileEmail, existing: existing)
            return .rekey(from: oldId, to: id)
        }
        let id = try ClaudeSeat.accountId(
            org: reportedOrg, email: fileEmail, existing: existing, tokenMatches: tokenMatches)
        if existing.keys.contains(id) { return .roll(accountId: id) }

        return .create(accountId: id)
    }

    // MARK: - accounts.env

    /// What an account list file says about each entry index.
    struct EnvEntries {
        /// An index's address: `ACCOUNT_SEAT_EMAIL_` when the file has one for
        /// it, else `ACCOUNT_EMAIL_`, lowercased as written.
        var emailByIndex: [String: String] = [:]
        /// An index's `ACCOUNT_KEY_`, with whitespace removed.
        var keyByIndex: [String: String] = [:]
        /// The effective key assignment's value range in the original file.
        var keyRanges: [String: Range<String.Index>] = [:]
        var nonAnthropic = Set<String>()

        /// The address of the Anthropic entry at `index`: nil when the index
        /// is absent or belongs to another provider.
        func anthropicEmail(at index: String) -> String? {
            nonAnthropic.contains(index) ? nil : emailByIndex[index]
        }
    }

    /// Whether a string can name an entry, by the rule `parseAccountPairs`
    /// applies: digits only, with no leading zero.
    static func isEnvIndex(_ index: String) -> Bool {
        !index.isEmpty && !index.hasPrefix("0") && index.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Every entry the file mentions, using the importer's assignment rules.
    /// The last assignment to a field wins, and the seat email takes priority.
    static func parseEnvEntries(_ content: String) -> EnvEntries {
        var entries = EnvEntries()
        var seatEmailByIndex: [String: String] = [:]
        let prefixes = [AccountEnv.emailPrefix, AccountEnv.seatEmailPrefix, "ACCOUNT_KEY_", "ACCOUNT_PROVIDER_"]
        for line in AccountEnv.lines(in: content) {
            guard let field = AccountEnv.assignment(in: line),
                  let prefix = prefixes.first(where: field.name.hasPrefix) else { continue }
            let index = String(field.name.dropFirst(prefix.count))
            guard isEnvIndex(index) else { continue }
            switch prefix {
            case AccountEnv.emailPrefix:
                entries.emailByIndex[index] = ClaudeSeat.normalizedEmail(field.value) ?? ""
            case AccountEnv.seatEmailPrefix:
                seatEmailByIndex[index] = ClaudeSeat.normalizedEmail(field.value) ?? ""
            case "ACCOUNT_KEY_":
                entries.keyByIndex[index] = ClaudeSeat.normalizedToken(field.value)
                entries.keyRanges[index] = field.valueRange
            case "ACCOUNT_PROVIDER_":
                // The last provider assignment wins, just as in the importer.
                // An empty value is a legacy entry with no provider. A nonempty
                // one that is not `anthropic` (another provider, a newer
                // version's name, a typo) is never ours to write: the
                // importer's fallback to Anthropic must not license a rewrite.
                let raw = field.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if raw.isEmpty || AccountProvider(rawValue: raw) == .anthropic {
                    entries.nonAnthropic.remove(index)
                } else {
                    entries.nonAnthropic.insert(index)
                }
            default: break
            }
        }
        entries.emailByIndex.merge(seatEmailByIndex) { _, seatEmail in seatEmail }
        return entries
    }

    /// Rotate only the env entry holding the seat's verified previous key.
    /// The same email can belong to another org known only to the env file.
    ///
    /// Exists because loom-daemon's `tokens bootstrap` ranks this app's
    /// `accounts.env` first on a Mac: a file still holding revoked tokens would
    /// be copied back over a freshly rolled pool.
    struct Rotation {
        let email: String
        let previousKey: String?
        let key: String
        let otherSeatKeys: Set<String>
    }

    static func rewriteAccountsEnv(_ content: String, rotation: Rotation) -> (content: String, replaced: Int, ambiguous: [String]) {
        let entries = parseEnvEntries(content)
        let emailByIndex = entries.emailByIndex
        let keyByIndex = entries.keyByIndex
        let matching = Set(emailByIndex.keys.filter { emailByIndex[$0] == rotation.email }).subtracting(entries.nonAnthropic)
        let previousIndices = matching.filter { index in
            guard let key = keyByIndex[index], key == rotation.previousKey else { return false }
            return !rotation.otherSeatKeys.contains(key)
        }
        let oldIndex = previousIndices.count == 1 ? previousIndices.first : nil
        let alreadyPresent = matching.contains { keyByIndex[$0] == rotation.key }
        var replaced = 0
        var ambiguous: [String] = []
        var updated = content
        for (idx, range) in entries.keyRanges.sorted(by: { $0.value.lowerBound < $1.value.lowerBound }) {
            guard matching.contains(idx), let current = keyByIndex[idx], current != rotation.key else { continue }
            guard idx == oldIndex, current == rotation.previousKey else {
                if !rotation.otherSeatKeys.contains(current) || (oldIndex == nil && !alreadyPresent) {
                    ambiguous.append(idx)
                }
                continue
            }
            replaced += 1
            updated.replaceSubrange(range, with: rotation.key)
        }
        return (updated, replaced, ambiguous)
    }

    // MARK: - Recovering an entry that missed a rotation

    // `rewriteAccountsEnv` rotates an entry only while it still holds the
    // seat's verified previous key. An entry that missed a rotation holds an
    // older, revoked key instead, and every later sync preserves and reports
    // it forever. Recovery gives it the seat's current key (the one the last
    // sync verified and stored) at one entry named by file and index.
    //
    // The target must be an Anthropic entry carrying the seat's email that
    // holds a key no other seat owns. That alone does not make it the seat's:
    // two memberships can share an email, and one known only to the env file
    // leaves an entry whose key nobody recognizes. So an unselected entry is
    // recovered only when it is the only unrecognized one across both files
    // and the seat is known to have retired its key (`reconcileClaudeEnvEntry`
    // checks that). Anything else is left for an explicit selection.

    /// One entry of an account list file beside the database. The file is part
    /// of the identity: the same index can occur in both files.
    struct EnvEntryRef: Hashable {
        static let masterFile = "accounts.env"
        static let localFile = "accounts.local.env"
        /// Master first: the order every report lists the files in.
        static let files = [masterFile, localFile]

        let file: String
        let index: String

        /// `accounts.env:3`
        var label: String { "\(file):\(index)" }
    }

    /// What an entry carrying the seat's email holds, for the seat being
    /// recovered.
    enum EnvEntryState: Equatable {
        /// The seat's current key already.
        case current
        /// A key no known seat holds: this seat's retired key, or another
        /// membership's. Nothing here tells the two apart.
        case unverified
        /// Another seat's key. It is never rewritten for this seat.
        case otherSeat
        /// No key, or an empty one: malformed for an Anthropic entry, and one
        /// the app drops at parse time, so there is no credential to recover.
        case keyless
    }

    /// One of the seat's credential entries in an account list file.
    struct SeatEntry {
        let entry: EnvEntryRef
        /// The key the entry holds, with whitespace removed.
        let key: String
        let state: EnvEntryState
    }

    /// One seat's facts, as the last sync left them in SQLite.
    struct Recovery {
        /// The seat's normalized email.
        let email: String
        /// The seat's current key.
        let key: String
        /// Every key that belongs to another seat.
        let otherSeatKeys: Set<String>
    }

    enum RecoveryError: Error, LocalizedError, Equatable {
        /// The selector is neither a local Claude account ID nor the email of exactly one.
        case accountNotFound(String)
        /// The email belongs to several seats. These IDs are the ones to choose from.
        case ambiguousAccount(String, ids: [String])
        /// The seat has no stored email, so no entry can be matched to it.
        case noEmail(String)
        /// The seat has no single active credential to write.
        case noCurrentKey(String)
        /// Polling has established that the current credential is unusable.
        case unusableCurrentKey(String)
        /// The entry is not an Anthropic entry for the seat's email.
        case notSeatEntry(EnvEntryRef)
        /// The entry holds another seat's key.
        case anotherSeatKey(EnvEntryRef)
        /// The entry has no key to replace.
        case noKey(EnvEntryRef)
        /// The named file does not exist beside the database.
        case fileMissing(String)
        /// There is no database at the path, so there is no current key to write.
        case noDatabase(String)
        /// The named file could not be rewritten, for the given reason.
        case writeFailed(String, String)

        var errorDescription: String? {
            switch self {
            case .accountNotFound(let selector):
                return "No Claude account matches '\(selector)'. Nothing changed."
            case .ambiguousAccount(let selector, let ids):
                return "Multiple Claude accounts match '\(selector)'. Use an account ID from \(ids.joined(separator: ", ")). Nothing changed."
            case .noEmail(let accountId):
                return "\(accountId) has no stored email, so no env entry can be matched to it. Nothing changed."
            case .noCurrentKey(let accountId):
                return "\(accountId) has no single active Claude credential. Run `llm-monitor claude sync` first. Nothing changed."
            case .unusableCurrentKey(let accountId):
                return "\(accountId) has a rejected Claude credential or an organization mismatch. Sync a valid token first. Nothing changed."
            case .notSeatEntry(let entry):
                return "\(entry.label) is not an Anthropic entry for this seat's email. Nothing changed."
            case .anotherSeatKey(let entry):
                return "\(entry.label) holds another seat's key. Nothing changed."
            case .noKey(let entry):
                return "\(entry.label) has no key to recover. Nothing changed."
            case .fileMissing(let file):
                return "\(file) does not exist beside the database. Nothing changed."
            case .noDatabase(let path):
                return "No database at \(path). Launch the app (or run the headless daemon) once first. Nothing changed."
            case .writeFailed(let file, let reason):
                return "Could not update \(file): \(reason)"
            }
        }
    }

    /// Resolve `--account <id|email>` to one local Claude seat. An account ID
    /// is exact; an email must belong to exactly one seat, because two
    /// memberships can share one.
    static func seat(matching selector: String, seats: [String: String?]) throws -> String {
        if seats.keys.contains(selector) { return selector }
        guard let email = ClaudeSeat.normalizedEmail(selector) else { throw RecoveryError.accountNotFound(selector) }
        let matches = seats.filter { ClaudeSeat.normalizedEmail($0.value) == email }.keys.sorted()
        guard let id = matches.first else { throw RecoveryError.accountNotFound(selector) }
        guard matches.count == 1 else { throw RecoveryError.ambiguousAccount(selector, ids: matches) }
        return id
    }

    /// The seat's credential entries in `content`, in index order: every
    /// Anthropic entry carrying its email that has a key.
    static func seatEntries(in content: String, file: String, recovery: Recovery) -> [SeatEntry] {
        let entries = parseEnvEntries(content)
        return entries.emailByIndex.keys
            .filter { isEnvIndex($0) && entries.anthropicEmail(at: $0) == recovery.email }
            .sorted { NaturalSort.compareDigitRuns($0, $1) == .orderedAscending }
            .compactMap { index in
                guard let state = entryState(in: entries, at: index, recovery: recovery), state != .keyless,
                      let key = entries.keyByIndex[index] else { return nil }
                return SeatEntry(entry: EnvEntryRef(file: file, index: index), key: key, state: state)
            }
    }

    /// What the entry holds for the seat, or nil when the index is not an
    /// Anthropic entry for the seat's email.
    static func entryState(in content: String, at entry: EnvEntryRef, recovery: Recovery) -> EnvEntryState? {
        entryState(in: parseEnvEntries(content), at: entry.index, recovery: recovery)
    }

    static func entryState(
        in entries: EnvEntries, at index: String, recovery: Recovery
    ) -> EnvEntryState? {
        guard isEnvIndex(index), entries.anthropicEmail(at: index) == recovery.email else { return nil }
        guard let key = entries.keyByIndex[index], !key.isEmpty else { return .keyless }
        if key == recovery.key { return .current }
        return recovery.otherSeatKeys.contains(key) ? .otherSeat : .unverified
    }

    /// Replace only the entry's `ACCOUNT_KEY_` line with the seat's current
    /// key. An entry that already holds it is returned as is; anything else
    /// that is not an unrecognized key is refused. Whether an unrecognized key
    /// is the seat's own is the caller's to establish.
    static func recoverAccountsEnvEntry(in content: String, at entry: EnvEntryRef, recovery: Recovery) throws -> String {
        let entries = parseEnvEntries(content)
        switch entryState(in: entries, at: entry.index, recovery: recovery) {
        case .unverified: break
        case .current: return content
        case .otherSeat: throw RecoveryError.anotherSeatKey(entry)
        case .keyless: throw RecoveryError.noKey(entry)
        case nil: throw RecoveryError.notSeatEntry(entry)
        }
        guard let range = entries.keyRanges[entry.index] else { throw RecoveryError.noKey(entry) }
        var updated = content
        updated.replaceSubrange(range, with: recovery.key)
        return updated
    }
}
