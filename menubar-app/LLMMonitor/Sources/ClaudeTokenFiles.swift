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
        var emailByIndex: [String: String] = [:]
        var seatEmailByIndex: [String: String] = [:]
        var keyByIndex: [String: String] = [:]
        var nonAnthropic = Set<String>()
        let lines = content.components(separatedBy: "\n")
        func field(_ t: String, _ prefix: String) -> (index: String, value: String)? {
            guard t.hasPrefix(prefix), let eq = t.firstIndex(of: "=") else { return nil }
            return (String(t[t.index(t.startIndex, offsetBy: prefix.count)..<eq]),
                    String(t[t.index(after: eq)...]).trimmingCharacters(in: .whitespaces))
        }
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if let f = field(t, AccountEnv.emailPrefix) { emailByIndex[f.index] = f.value.lowercased() }
            if let f = field(t, AccountEnv.seatEmailPrefix) { seatEmailByIndex[f.index] = f.value.lowercased() }
            if let f = field(t, "ACCOUNT_KEY_") { keyByIndex[f.index] = ClaudeSeat.normalizedToken(f.value) }
            // One email can be both a Claude account and another provider's
            // entry (robb@ is a z.ai key too): only Anthropic entries — no
            // provider line, or `anthropic` — may receive a Claude token.
            if let f = field(t, "ACCOUNT_PROVIDER_"),
               AccountProvider(stored: f.value) != .anthropic { nonAnthropic.insert(f.index) }
        }
        emailByIndex.merge(seatEmailByIndex) { _, seatEmail in seatEmail }
        let matching = Set(emailByIndex.keys.filter { emailByIndex[$0] == rotation.email }).subtracting(nonAnthropic)
        let previousIndices = matching.filter { index in
            guard let key = keyByIndex[index], key == rotation.previousKey else { return false }
            return !rotation.otherSeatKeys.contains(key)
        }
        let oldIndex = previousIndices.count == 1 ? previousIndices.first : nil
        let alreadyPresent = matching.contains { keyByIndex[$0] == rotation.key }
        var replaced = 0
        var ambiguous: [String] = []
        let out = lines.map { line -> String in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("ACCOUNT_KEY_"), let eq = t.firstIndex(of: "=") else { return line }
            let idx = String(t[t.index(t.startIndex, offsetBy: "ACCOUNT_KEY_".count)..<eq])
            guard matching.contains(idx) else { return line }
            let current = ClaudeSeat.normalizedToken(String(t[t.index(after: eq)...]))
            guard current != rotation.key else { return line }
            guard idx == oldIndex, current == rotation.previousKey else {
                if !rotation.otherSeatKeys.contains(current) || (oldIndex == nil && !alreadyPresent) {
                    ambiguous.append(idx)
                }
                return line
            }
            replaced += 1
            return "ACCOUNT_KEY_\(idx)=\(rotation.key)"
        }
        return (out.joined(separator: "\n"), replaced, ambiguous)
    }
}
