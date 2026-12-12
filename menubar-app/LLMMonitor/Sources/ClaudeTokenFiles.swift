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
/// The token reports its organization. The pool’s `index.json`
/// (`accounts[].file` → `accounts[].email`) names the seat and can identify
/// an existing row whose stored org is wrong.
///
/// **No token is ever logged or printed** — only file names and org-id
/// prefixes.
///
/// Portable core: no AppKit / SwiftUI / Combine / os.Logger — builds on Linux.
struct ClaudeTokenFile: Equatable {
    /// File stem, e.g. `agent18-2amlogic`.
    let name: String
    /// From the pool index, when the name is listed there.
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
        let token = content.filter { !$0.isWhitespace }
        guard token.hasPrefix("sk-ant-"), token.count >= 40 else { return nil }
        return token
    }

    private static func readToken(named name: String, in directory: String) -> String? {
        let path = (directory as NSString).appendingPathComponent(name + ".token")
        return (try? String(contentsOfFile: path, encoding: .utf8)).flatMap(parseToken)
    }

    static func checkCurrent(_ file: ClaudeTokenFile, directories: [String]) throws {
        let token = directories.lazy.compactMap { readToken(named: file.name, in: $0) }.first
        guard token == file.token, emailIndex(directories: directories)[file.name] == file.email else {
            throw ChangedDuringSync(name: file.name)
        }
    }

    /// `name → email` from every directory's `index.json` (Loom pool shape:
    /// `{"accounts":[{"name":…,"file":…,"email":…}]}`). Earlier directories
    /// win on conflict.
    static func emailIndex(directories: [String]) -> [String: String] {
        var map: [String: String] = [:]
        for dir in directories {
            let path = (dir as NSString).appendingPathComponent("index.json")
            guard let data = FileManager.default.contents(atPath: path),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let accounts = root["accounts"] as? [[String: Any]] else { continue }
            for entry in accounts {
                guard let email = (entry["email"] as? String)?.trimmingCharacters(in: .whitespaces),
                      email.contains("@") else { continue }
                var keys: [String] = []
                if let name = entry["name"] as? String { keys.append(name) }
                if let file = entry["file"] as? String, file.hasSuffix(".token") {
                    keys.append(String(file.dropLast(".token".count)))
                }
                for key in keys where map[key] == nil { map[key] = email }
            }
        }
        return map
    }

    /// Every usable `<name>.token` across `directories`, first directory
    /// winning per name, sorted by name. Hidden files and unreadable or
    /// malformed files are skipped.
    static func scan(directories: [String] = directories()) -> [ClaudeTokenFile] {
        let emails = emailIndex(directories: directories)
        var seen = Set<String>()
        var files: [ClaudeTokenFile] = []
        for dir in directories {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for entry in names.sorted() where entry.hasSuffix(".token") && !entry.hasPrefix(".") {
                let name = String(entry.dropLast(".token".count))
                guard !name.isEmpty, !seen.contains(name) else { continue }
                guard let token = readToken(named: name, in: dir) else { continue }
                seen.insert(name)
                files.append(ClaudeTokenFile(name: name, email: emails[name], token: token))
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

    /// A previous key identifies the membership even when two orgs use the
    /// same email. Email alone is sufficient only when unique across the env
    /// file, database, and sync batch, and the env key has no other owner.
    ///
    /// Exists because loom-daemon's `tokens bootstrap` ranks this app's
    /// `accounts.env` first on a Mac: a file still holding revoked tokens would
    /// be copied back over a freshly rolled pool.
    struct Rotation {
        let email: String
        let previousKey: String?
        let key: String
        let uniqueEmail: Bool
        let otherSeatKeys: Set<String>
    }

    static func rewriteAccountsEnv(_ content: String, rotation: Rotation) -> (content: String, replaced: Int, ambiguous: [String]) {
        var emailByIndex: [String: String] = [:]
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
            if let f = field(t, "ACCOUNT_EMAIL_") { emailByIndex[f.index] = f.value.lowercased() }
            if let f = field(t, "ACCOUNT_KEY_") { keyByIndex[f.index] = f.value }
            // One email can be both a Claude account and another provider's
            // entry (robb@ is a z.ai key too): only Anthropic entries — no
            // provider line, or `anthropic` — may receive a Claude token.
            if let f = field(t, "ACCOUNT_PROVIDER_"),
               AccountProvider(stored: f.value) != .anthropic { nonAnthropic.insert(f.index) }
        }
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
            let current = String(t[t.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard current != rotation.key else { return line }
            guard !rotation.otherSeatKeys.contains(current),
                  (idx == oldIndex && current == rotation.previousKey) || (rotation.uniqueEmail && matching.count == 1) else {
                if oldIndex == nil && !alreadyPresent { ambiguous.append(idx) }
                return line
            }
            replaced += 1
            return "ACCOUNT_KEY_\(idx)=\(rotation.key)"
        }
        return (out.joined(separator: "\n"), replaced, ambiguous)
    }
}
