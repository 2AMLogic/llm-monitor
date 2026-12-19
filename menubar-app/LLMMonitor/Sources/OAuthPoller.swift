import Foundation

private let flog = FileLogger.shared
private let fcat = "OAuth"

/// A conservative "well-formed enough" email check — not full RFC 5322
/// validation, just enough to distinguish a real address (e.g. one a user
/// typed as an account label/alias) from an opaque account ID (a UUID/org ID,
/// which never contains '@'). Used to backfill the `accounts.email` column —
/// the join key `loom-daemon tokens import-from-monitor` uses to find
/// accounts (#15) — whenever a profile-fetch-derived email is unavailable but
/// the label plainly carries the address.
func looksLikeEmailAddress(_ s: String) -> Bool {
    guard !s.isEmpty, !s.contains(where: { $0.isWhitespace }) else { return false }
    let parts = s.split(separator: "@", omittingEmptySubsequences: false)
    guard parts.count == 2 else { return false }  // exactly one '@'
    let local = parts[0]
    let domain = parts[1]
    guard !local.isEmpty, domain.contains("."), !domain.hasPrefix("."), !domain.hasSuffix(".") else {
        return false
    }
    return true
}

// MARK: - Token Status

enum TokenStatus: String {
    case valid
    case expired
    case refreshing
    case missing
    case revoked
    case error
    /// The Codex home this account is registered against is currently logged
    /// in as a *different* identity (#146). Distinct from every other case:
    /// not a transient poll failure (`.error`/`.revoked`), not `.missing` (a
    /// credential exists — it just cannot be attributed), and never `.valid`,
    /// because the numbers on this row stopped advancing the moment the home
    /// drifted. Re-derived fresh on every poll rather than latched, so a
    /// later poll that finds the identity restored — home re-registered, or
    /// the original login restored — reports `.valid` again with no restart.
    ///
    /// Raw value is deliberately `"drift"`, matching `CodexCLI.driftLabel` —
    /// `SelfTest` pins the two literals equal so the popover and
    /// `codex list` can never name this condition two different ways.
    case drifted = "drift"
}

struct CredentialStatus: Identifiable {
    let id: Int64
    let label: String
    let accountId: String?
    var status: TokenStatus
    var lastPoll: Date?
    var lastError: String?
}

struct OAuthCredential {
    let id: Int64?
    let accountId: String?
    /// Which upstream this credential authenticates against. Pre-migration rows
    /// resolve to `.anthropic`.
    let provider: AccountProvider
    let label: String
    let source: String  // "token" or "env"
    let accessToken: String?
    let refreshToken: String?
    let expiresAt: Int64?  // epoch ms — vestigial keychain-era column
    /// When `accessToken` expires, parsed from `oauth_credentials.token_expires_at`.
    /// nil for Anthropic (long-lived tokens); OpenAI access tokens live ~10 days
    /// and must be refreshed before this instant (spike #26).
    let tokenExpiresAt: Date?
    let subscriptionType: String?
    let rateLimitTier: String?
    let isActive: Bool
    /// The `accounts.codex_home` of the account this credential belongs to,
    /// carried along so the poll loop can build this account's own
    /// `CodexAppServerClient` without a second query. nil = no registered home
    /// (the ambient `$CODEX_HOME`, else `~/.codex`).
    let codexHome: String?
    /// `accounts.codex_home_mode`. `CodexProfiles.snapshotMode` means this
    /// is a pooled profile. Its quota comes from `pollCodexSnapshot`, which
    /// compares rollout data with the cached Loom and opt-in container readings.
    let codexHomeMode: String?

    init(
        id: Int64?,
        accountId: String?,
        provider: AccountProvider = .anthropic,
        label: String,
        source: String,
        accessToken: String?,
        refreshToken: String?,
        expiresAt: Int64?,
        tokenExpiresAt: Date? = nil,
        subscriptionType: String?,
        rateLimitTier: String?,
        isActive: Bool,
        codexHome: String? = nil,
        codexHomeMode: String? = nil
    ) {
        self.id = id
        self.accountId = accountId
        self.provider = provider
        self.label = label
        self.source = source
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.tokenExpiresAt = tokenExpiresAt
        self.subscriptionType = subscriptionType
        self.rateLimitTier = rateLimitTier
        self.isActive = isActive
        self.codexHome = codexHome
        self.codexHomeMode = codexHomeMode
    }

    var isCodexSnapshotOnly: Bool { codexHomeMode == CodexProfiles.snapshotMode }
}

/// Raised when a credential's access token is past expiry and could not be
/// renewed. Distinct from `ProviderAPIError.unauthorized` so the retry loop can
/// preserve the `.expired` token-health state (and its actionable message)
/// instead of flattening it to the generic "revoked".
struct CredentialExpiredError: Error, LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

/// Raised when a poll cannot even be attempted because this host holds no
/// usable credential for the row (no stored token or key, or — for OpenAI —
/// every Codex tier exhausted). The throwing site has already recorded the
/// specific `.missing` status; the retry loop persists `reason` and stops.
/// Distinct from `ProviderAPIError.unauthorized` because nothing was rejected:
/// treating it as a 401 overwrote the actionable message with "revoked" and,
/// once that was persisted, exported the row as `blocked` in `ranking.json`.
struct CredentialMissingError: Error, LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

struct EnvImportResult {
    let email: String
    let success: Bool
    let error: String?
    var warning: String? = nil
    /// The local account identified by a successful env import.
    var accountId: String? = nil
    /// Which upstream this entry authenticated against. Defaults to
    /// `.anthropic` so existing call sites that predate multi-provider
    /// clipboard transfer (#67) — the file-read-error path in
    /// `importFromEnvFile`, `syncFromAccountFiles`, which stays Anthropic-only
    /// — don't need updating. `pasteAccounts()` (UsagePopoverView.swift) reads
    /// this to scope its replace-semantics deletion to only the providers a
    /// paste actually described.
    var provider: AccountProvider = .anthropic
    /// This entry carried no credential — it declared an identity this host is
    /// expected to have (#135) rather than importing an account. Kept distinct
    /// from a merely failed import so `pasteAccounts()` can exclude it from
    /// replace semantics: a declaration says "this identity exists", never
    /// "every other identity of this provider should be deleted".
    var identityOnly: Bool = false
}

enum AccountEnv {
    static let emailPrefix = "ACCOUNT_EMAIL_"
    static let seatEmailPrefix = "ACCOUNT_SEAT_EMAIL_"

    /// Split into lines without normalizing the original line endings.
    static func lines(in content: String) -> [Substring] {
        content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }

    /// Parse one assignment using the account importer's whitespace rules.
    /// The value's range also lets credential rewrites preserve all other bytes.
    static func assignment(in line: Substring) -> (name: String, value: String, valueRange: Range<String.Index>)? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let name = line[..<eq].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.hasPrefix("#") else { return nil }
        let raw = line[line.index(after: eq)...]
        let value = raw.trimmingCharacters(in: .whitespaces)
        let range = value.isEmpty ? raw.endIndex..<raw.endIndex : raw.range(of: value, options: .literal)
        guard let range else { return nil }
        return (name, value, range)
    }

    static func containsAccounts(_ content: String) -> Bool {
        (content.contains(emailPrefix) || content.contains(seatEmailPrefix))
            && (content.contains("ACCOUNT_KEY_") || content.contains("ACCOUNT_PROVIDER_"))
    }
}

/// Selects removal candidates for Paste Accounts (#338). The store rechecks
/// each candidate's scope under the write lock before deleting it.
enum PasteReplacement {
    /// A credentialed entry arms replacement for its provider. An unresolved
    /// Claude entry could belong to any local seat, even one with a different
    /// email. Defer Claude removals until every pasted seat has a local ID.
    static func accountsToRemove(from accounts: [Account], results: [EnvImportResult]) -> [Account] {
        var providersInPaste = Set(results.filter { !$0.identityOnly }.map(\.provider))
        if results.contains(where: { $0.provider == .anthropic && $0.accountId == nil }) {
            providersInPaste.remove(.anthropic)
        }
        let importedIds = Set(results.compactMap(\.accountId))
        // A Codex declaration identifies homes by email and can match several
        // registrations. Keep them all, even if the lookup returned one ID.
        let emailProtected = results.filter { $0.accountId == nil || ($0.provider == .openai && $0.identityOnly) }
        let protectedEmails = Dictionary(grouping: emailProtected, by: \.provider)
            .mapValues { Set($0.map { $0.email.lowercased() }) }
        return accounts.filter { account in
            guard account.scope != .personal, providersInPaste.contains(account.provider),
                  !importedIds.contains(account.id) else { return false }
            return protectedEmails[account.provider]?.contains((account.email ?? "").lowercased()) != true
        }
    }

    @MainActor
    static func removeOmittedAccounts(from store: UsageStore, results: [EnvImportResult]) -> Int {
        guard results.contains(where: \.success) else { return 0 }
        store.loadFromDatabase()
        let candidates = accountsToRemove(from: store.accounts, results: results)
        var removed = 0
        for account in candidates {
            if store.deleteAccount(accountId: account.id, preservingPersonal: true) {
                removed += 1
            }
        }
        return removed
    }
}

// `@Published`-driven state is only ever read/written from the main thread
// today (SwiftUI views on macOS; a single Task-driven headless loop that
// pumps via `dispatchMain()` on Linux) — @MainActor isolation matches actual
// usage and lets Swift 6 verify it, rather than sprinkling per-call
// `Task { @MainActor in ... }` hops that only *assert* the same invariant.
@MainActor
class OAuthPoller: ObservableObject {
    private let apiClient: AnthropicAPIClient
    private let openAIClient: OpenAIAPIClient
    private let zaiClient = ZaiAPIClient()
    /// Claude rows whose org-id drift has been logged this process, so the
    /// warning is written once, not every poll.
    private var claudeDriftReported = Set<String>()
    private nonisolated static let claudeDriftPrefix = "This token answers as org "

    /// The drift diagnostic for a Claude row, or nil when the token reports
    /// the row's own org (or no org at all). Pure, for the self-test.
    nonisolated static func claudeOrgDriftMessage(rowId: String, reportedOrg: String) -> String? {
        guard !reportedOrg.isEmpty, reportedOrg != ClaudeSeat.org(of: rowId) else { return nil }
        return "\(claudeDriftPrefix)\(reportedOrg.prefix(8))…, not this account's \(rowId.prefix(8))…, "
            + "so its usage is not recorded here. Put the account's token in its token file "
            + "(~/.claude-oauth or the Loom pool); the next sync re-keys or rolls the row."
    }
    @Published var lastError: String?
    @Published var credentialStatuses: [CredentialStatus] = []

    private let dbPath: String

    /// `dbPath` defaults to `~/.llm-monitor/usage.db`. An explicit path lets
    /// the CLI (and tests) exercise the real add/poll paths against a throwaway
    /// database — the same escape hatch `UsageStore(dbPath:)` provides, and the
    /// only safe one: `homeDirectoryForCurrentUser` ignores a `HOME` override on
    /// macOS, so redirecting via the environment silently hits the live store
    /// (issue #16).
    init(dbPath: String? = nil, apiClient: AnthropicAPIClient = AnthropicAPIClient(),
         openAIClient: OpenAIAPIClient = OpenAIAPIClient()) {
        self.dbPath = dbPath ?? AppPaths.databasePath
        self.apiClient = apiClient
        self.openAIClient = openAIClient
    }

    // MARK: - Add Account with Token

    private final class ClaudeImportBatch {
        var seats: [String: ClaudeSeat.Selection]

        init(seats: [String: ClaudeSeat.Selection]) {
            self.seats = seats
        }
    }

    private func beginClaudeImport(accountId: String? = nil) -> ClaudeImportBatch? {
        do {
            let db = try openDatabase(dbPath, readonly: true)
            return ClaudeImportBatch(seats: try ClaudeSeat.selections(in: db, accountId: accountId))
        } catch {
            flog.error("Could not read Claude seats for import: \(error.localizedDescription)", category: fcat)
            return nil
        }
    }

    private func withWriteTransaction<T>(_ write: (Connection) throws -> T) throws -> T {
        let db = try openDatabase(dbPath)
        try db.execute("BEGIN IMMEDIATE")
        do {
            let result = try write(db)
            try db.execute("COMMIT")
            return result
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }

    /// Resolve the seat, upsert its credential and record the validation ping
    /// under the same lock. Another process can delete or rotate this seat.
    private func saveClaudeImport(
        token: String, email: String?, source: String, ping: PingResponse?,
        batch: ClaudeImportBatch? = nil,
        resolve: (Connection, [String: String?], Set<String>) throws -> String
    ) throws -> String {
        let (accountId, savedSeat) = try withWriteTransaction { db in
            let accounts = try ClaudeSeat.stored(in: db)
            let tokenMatches = Set(try ClaudeSeat.stored(in: db, matchingToken: token).keys)

            let id = try resolve(db, accounts, tokenMatches)
            try ClaudeSeat.checkRetiredTokenOwner(token, accountId: id, in: db)
            let seatEmail = ClaudeSeat.normalizedEmail(email) ?? ClaudeSeat.normalizedEmail(accounts[id] ?? nil)
            try saveCredentialForAccount(
                in: db, accountId: id, email: seatEmail, orgName: nil, plan: "Max",
                accessToken: token, source: source, provider: .anthropic,
                refreshToken: nil, tokenExpiresAt: nil)
            if let ping { try writePing(in: db, accountId: id, ping: ping) }
            let savedSeat = batch == nil ? nil : try ClaudeSeat.selections(in: db, accountId: id)[id]
            return (id, savedSeat)
        }
        // Advance only the seat this batch committed. A fresh database snapshot
        // would also accept other writers' changes to pending entries.
        if let savedSeat { batch?.seats[accountId] = savedSeat }
        return accountId
    }

    /// Validate a token and return its resolved seat id. Roll Token supplies
    /// an explicit account selection. Env imports and Add Account can name
    /// the seat by email.
    func addAccountWithToken(
        _ token: String, email: String? = nil, selection: ClaudeSeat.Selection? = nil
    ) async -> (orgId: String?, error: String?) {
        await importClaudeToken(token, email: email, selection: selection,
                               batch: beginClaudeImport(accountId: selection?.accountId))
    }

    private func importClaudeToken(
        _ token: String, email: String?, selection: ClaudeSeat.Selection? = nil, batch: ClaudeImportBatch?,
        conflicts: Set<String> = [], checkSource: (String) throws -> Void = { _ in }
    ) async -> (orgId: String?, error: String?) {
        let token = ClaudeSeat.normalizedToken(token)
        guard !token.isEmpty else { return (nil, "Token is empty") }
        guard !conflicts.contains(token) else {
            return (nil, ClaudeSeat.IdentityError.conflictingBatchClaims.localizedDescription)
        }

        // The API identifies the org after validation. Use the seat state
        // from when the batch began to detect changes to this entry.
        guard let batch else {
            return (nil, "Could not read the Claude accounts")
        }
        let initialSeats = batch.seats
        if let selection, initialSeats[selection.accountId] != selection {
            return (nil, ClaudeSeat.IdentityError.selectionChanged.localizedDescription)
        }

        let ping: PingResponse?
        let orgId: String
        do {
            let reading = try await apiClient.pingToken(accessToken: token)
            ping = reading
            orgId = reading.organizationId
        } catch {
            // Fall back to count_tokens for identification (no quota cost).
            do {
                orgId = try await apiClient.identifyToken(accessToken: token)
                ping = nil
            } catch {
                flog.error("addAccountWithToken: both ping and identify failed: \(error.localizedDescription)", category: fcat)
                return (nil, "Invalid token: \(error.localizedDescription)")
            }
        }

        guard !orgId.isEmpty else { return (nil, "Could not identify account from token") }
        do {
            let expectedId = try selection?.accountId ?? ClaudeSeat.accountId(
                org: orgId, email: email, existing: initialSeats.mapValues(\.email),
                tokenMatches: ClaudeSeat.matchingToken(token, in: initialSeats))
            let changed: ClaudeSeat.IdentityError = selection == nil ? .importChanged : .selectionChanged
            let accountId = try saveClaudeImport(token: token, email: email, source: "token", ping: ping,
                                                 batch: batch) { db, accounts, tokenMatches in
                try checkSource(token)
                guard try ClaudeSeat.selections(in: db, accountId: expectedId)[expectedId] == initialSeats[expectedId] else {
                    throw changed
                }
                let id = try ClaudeSeat.accountId(
                    org: orgId, email: email, existing: accounts,
                    tokenMatches: tokenMatches, selectedId: selection?.accountId)
                guard id == expectedId else { throw changed }
                return id
            }
            return (accountId, nil)
        } catch let error as ClaudeSeat.IdentityError {
            return (nil, error.localizedDescription)
        } catch {
            flog.error("addAccountWithToken: could not save Claude seat: \(error.localizedDescription)", category: fcat)
            return (nil, "Could not save the Claude account")
        }
    }

    // MARK: - Add OpenAI / Codex Account

    /// Validate an OpenAI credential against `GET /backend-api/wham/usage`,
    /// then create/update the account from the identity that same response
    /// carries (`account_id`, `email`, `plan_type` — no separate profile call).
    ///
    /// Returns the OpenAI account id on success.
    func addOpenAIAccount(
        accessToken: String,
        refreshToken: String? = nil,
        expiresAt: Date? = nil
    ) async -> (accountId: String?, error: String?) {
        let accessToken = accessToken.filter { !$0.isWhitespace }
        guard !accessToken.isEmpty else { return (nil, "Token is empty") }

        var credentials = ProviderCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken,
            // Fall back to the token's own `exp` claim when the caller has no
            // stated expiry — an OpenAI access token lives ~10 days and the
            // poller must know when to renew it.
            expiresAt: expiresAt ?? OpenAIAPIClient.accessTokenExpiry(accessToken)
        )

        // Renew up front if the imported credential is already stale, so an
        // account added from an old auth.json works immediately.
        if credentials.isExpiring(within: refreshLeadTime), credentials.isRefreshable {
            if let refreshed = try? await openAIClient.refresh(credentials) {
                credentials = refreshed
            }
        }

        let snapshot: ProviderUsageSnapshot
        do {
            snapshot = try await openAIClient.fetchUsage(credentials)
        } catch {
            flog.error("addOpenAIAccount: usage fetch failed: \(error.localizedDescription)", category: fcat)
            return (nil, "Invalid OpenAI credential: \(error.localizedDescription)")
        }

        var accountId = snapshot.accountKey
        if FileManager.default.fileExists(atPath: dbPath),
           let db = try? openDatabase(dbPath, readonly: true) {
            accountId = Self.resolveOpenAIAccountId(
                email: snapshot.email, nativeId: snapshot.accountKey, db: db
            )
        }

        saveCredentialForAccount(
            accountId: accountId,
            email: snapshot.email,
            orgName: nil,
            plan: snapshot.plan ?? "ChatGPT",
            accessToken: credentials.accessToken,
            source: "codex",
            provider: .openai,
            refreshToken: credentials.refreshToken,
            tokenExpiresAt: credentials.expiresAt
        )

        writeSnapshotToDB(accountId: accountId, snapshot: snapshot)

        flog.info("addOpenAIAccount: account \(accountId.prefix(8))... plan \(snapshot.plan ?? "?")", category: fcat)
        return (accountId, nil)
    }

    /// The account row a fresh OpenAI import must land on. Rows created before
    /// the native-id era are keyed by a locally generated UUID rather than
    /// OpenAI's `user-…` account id, so upserting on the native id alone would
    /// create a duplicate sibling for the same account. Match by email within
    /// the provider first — the same guard `AccountSync.importAccount` applies
    /// on multi-host import.
    // Pure function of its arguments (plus the module-level `flog`) — touches
    // no instance/class main-actor state.
    nonisolated static func resolveOpenAIAccountId(email: String?, nativeId: String, db: Connection) -> String {
        guard let email, !email.isEmpty else { return nativeId }
        do {
            let stmt = try db.prepare("""
                SELECT id FROM accounts
                WHERE email = ? AND COALESCE(provider, 'anthropic') = 'openai'
                ORDER BY last_updated DESC
                LIMIT 1
            """)
            for row in stmt.bind(email) {
                if let id = row[0] as? String, !id.isEmpty { return id }
            }
        } catch {
            flog.error("resolveOpenAIAccountId: \(error.localizedDescription)", category: fcat)
        }
        return nativeId
    }

    /// Which existing `provider = 'openai'` account row (if any) an identity
    /// belongs to — the read half of re-attribution (#147). Same precedence
    /// `resolveOpenAIAccountId` already uses for a fresh import (native id,
    /// the stable key `codex add --home` registers by, then email), so an
    /// automatic re-attribution and a manual `codex add --home` can never
    /// disagree about which row an identity belongs to. Unlike
    /// `resolveOpenAIAccountId`, this returns `nil` — not a guessed id —
    /// when nothing matches, so the caller can tell "reuse this row" apart
    /// from "nothing exists yet, mint one."
    // Pure function of its arguments (plus the module-level `flog`) — touches
    // no instance/class main-actor state.
    nonisolated static func lookupOpenAIAccountId(nativeId: String?, email: String?, db: Connection) -> String? {
        do {
            if let nativeId, !nativeId.isEmpty {
                if let id = try db.scalar(
                    "SELECT id FROM accounts WHERE id = ? AND COALESCE(provider, 'anthropic') = 'openai'",
                    nativeId
                ) as? String, !id.isEmpty {
                    return id
                }
            }
            if let email, !email.isEmpty {
                if let id = try db.scalar("""
                    SELECT id FROM accounts
                    WHERE email = ? AND COALESCE(provider, 'anthropic') = 'openai'
                    ORDER BY last_updated DESC
                    LIMIT 1
                """, email) as? String, !id.isEmpty {
                    return id
                }
            }
        } catch {
            flog.error("lookupOpenAIAccountId: \(error.localizedDescription)", category: fcat)
        }
        return nil
    }

    /// Import the credential Codex CLI stores at `~/.codex/auth.json` (or
    /// `$CODEX_HOME/auth.json`). `path` overrides the location — the self-test
    /// and CLI pass an explicit scratch path rather than relying on a `HOME`
    /// override, which `FileManager.homeDirectoryForCurrentUser` ignores on
    /// macOS (issue #16).
    func importCodexCredential(path: String? = nil) async -> (accountId: String?, error: String?) {
        let credential: CodexAuth.Credential
        do {
            credential = try CodexAuth.load(path: path)
        } catch {
            flog.error("importCodexCredential: \(error.localizedDescription)", category: fcat)
            return (nil, error.localizedDescription)
        }
        return await addOpenAIAccount(
            accessToken: credential.accessToken,
            refreshToken: credential.refreshToken,
            expiresAt: credential.expiresAt
        )
    }

    // MARK: - Register a Codex home (per-account CODEX_HOME, #103)

    /// One registered Codex account, for `llm-monitor codex list`.
    ///
    /// The CLI identifies accounts by the truncated-id convention the rest of
    /// this surface uses — `email` below is carried for internal comparison
    /// only and is never printed.
    struct CodexAccountRegistration {
        let accountId: String
        /// nil = no registered home (the ambient `$CODEX_HOME`, else `~/.codex`).
        let codexHome: String?
        let plan: String?
        /// Whether a token is still stored for this account (tier 3). A
        /// home-registered account has none, which is the point.
        let hasStoredToken: Bool
        /// The email on the account row, carried **only** so a drift check can
        /// compare it with what the home reports. `codex list` never prints
        /// it — see the file comment on `CodexCLI`.
        let email: String?
        /// The display label on the account row (`accounts.account_name`).
        /// For a declared-but-absent identity this is the `<label>` half of
        /// `~/.codex-<label>` carried across by the transfer payload, which is
        /// exactly the argument `codex provision <label>` wants. Never a path.
        let accountName: String?
        /// Whether this host has ever recorded a usage reading for this
        /// account — the conservative guard in `isAbsentCodexIdentity`.
        var hasLocalReading: Bool = false
        /// A Loom-owned profile read only from rollout snapshots
        /// (`CodexProfiles`). `codex list` must never probe it.
        var isSnapshotOnly: Bool = false

        /// This host is expected to have this identity but was never
        /// provisioned with it (#135) — no stored token, no registered home,
        /// and no reading ever taken here. Same rule the popover and
        /// `ranking.json` apply (`isAbsentCodexIdentity`).
        var isAbsent: Bool {
            isAbsentCodexIdentity(
                provider: .openai,
                hasStoredToken: hasStoredToken,
                hasCodexHome: codexHome != nil,
                hasLocalReading: hasLocalReading
            )
        }

        /// This host *did* provision this identity, and no longer has any
        /// credential path to poll it with (#194) — the same three "nothing to
        /// poll with" conditions as `isAbsent`, separated only by having taken a
        /// reading here. Same rule the popover and `reportStrandedCodexIdentities`
        /// apply (`isStrandedCodexIdentity`), so `codex list` cannot name this
        /// condition differently from the status the poller writes.
        var isStranded: Bool {
            isStrandedCodexIdentity(
                provider: .openai,
                hasStoredToken: hasStoredToken,
                hasCodexHome: codexHome != nil,
                hasLocalReading: hasLocalReading
            )
        }

        /// The `codex provision <label>` argument that would fill this gap, or
        /// nil when the payload carried no label. Only ever a bare label — a
        /// value containing a path separator is rejected rather than echoed,
        /// since `provision` would reject it too.
        var provisionLabel: String? {
            OAuthPoller.codexHomeLabel(codexHome) ?? OAuthPoller.provisionLabelCandidate(accountName)
        }
    }

    /// Register an account by its `CODEX_HOME`, storing **no token**.
    ///
    /// The identity comes from two places, in order:
    ///
    /// 1. `<home>/auth.json`'s `tokens.account_id` — read via
    ///    `CodexAuth.accountId(inHome:)`, which touches that one opaque field
    ///    and never a token. `account/read` carries no account id on any
    ///    verified `app-server` version, so this is the only source of a stable
    ///    `user-…` key.
    /// 2. The email `account/read` reports, matched against an existing
    ///    `provider = 'openai'` row by `resolveOpenAIAccountId` — so a home
    ///    registered for an account that already exists updates that row rather
    ///    than minting a duplicate sibling (the #45 failure mode).
    ///
    /// Returns the account id it landed on, plus a non-fatal warning when the
    /// home registered but its usage could not be read yet.
    func registerCodexHome(_ rawHome: String) async -> (accountId: String?, error: String?) {
        let home = Self.normalizeCodexHome(rawHome)
        guard FileManager.default.fileExists(atPath: home) else {
            return (nil, CodexAppServerError.homeMissing(home).localizedDescription)
        }
        // A Loom profile's refresh chain belongs to its session container; the
        // probe below spawns `codex` against the home, which may refresh it.
        guard !Self.isLoomCodexProfile(home) else {
            return (nil, "That home is a Loom Codex profile. It is registered automatically in read-only "
                    + "snapshot mode (never probed), so there is nothing to add.")
        }

        // Read before the probe: an account id from auth.json lets registration
        // still succeed on a codex too old to answer `account/read`.
        let nativeId = CodexAuth.accountId(inHome: home)

        let client = CodexAppServerClient(codexHome: home)
        var identity: CodexAccountIdentity?
        var snapshot: ProviderUsageSnapshot?
        var warning: String?

        do {
            let usage = try await client.fetchUsage()
            snapshot = usage
            identity = CodexAccountIdentity(email: usage.email, planType: usage.plan)
        } catch let error as CodexAppServerError {
            switch error {
            case .notLoggedIn, .homeMissing:
                // The actionable states: there is nothing to register yet.
                return (nil, error.localizedDescription)
            case .methodUnsupported:
                // A codex too old for `account/rateLimits/read` may still answer
                // `account/read`; and even if it doesn't, auth.json's account id
                // is enough to register a home the fallback tiers can use.
                identity = try? await client.fetchAccountIdentity()
                warning = error.localizedDescription
            case .binaryNotFound, .launchFailed:
                guard nativeId != nil else { return (nil, error.localizedDescription) }
                warning = error.localizedDescription
            case .timedOut, .protocolFailure:
                return (nil, error.localizedDescription)
            }
        } catch {
            return (nil, error.localizedDescription)
        }

        let email = identity?.email
        var accountId = nativeId ?? ""
        if FileManager.default.fileExists(atPath: dbPath),
           let db = try? openDatabase(dbPath, readonly: true) {
            accountId = Self.resolveOpenAIAccountId(email: email, nativeId: accountId, db: db)
        }
        if accountId.isEmpty {
            // No `account_id` in auth.json and no existing row to match. Mint a
            // local id, which is safe precisely because the email lookup above
            // already ruled out a duplicate.
            guard email?.isEmpty == false else {
                return (nil, "Could not identify the account at \(home) — its auth.json carries no account_id and `account/read` reported no email. Run `CODEX_HOME=\(home) codex login --device-auth` and try again.")
            }
            accountId = "openai-\(UUID().uuidString.lowercased())"
        }

        // Deliberately optional: on a degraded registration (no codex binary,
        // a codex too old) we learned no plan, and a placeholder would
        // *overwrite* the real one an earlier read had already stored.
        saveCodexHomeAccount(
            accountId: accountId,
            email: email,
            plan: identity?.planType ?? snapshot?.plan,
            codexHome: home
        )

        if let snapshot = snapshot {
            writeSnapshotToDB(accountId: accountId, snapshot: snapshot)
        }

        // Never the home path: this line goes to debug.log.
        flog.info("codex add: registered OpenAI account \(accountId.prefix(8))… against its own CODEX_HOME", category: fcat)
        return (accountId, warning)
    }

    /// `~`-expansion plus trimming, so `codex list` echoes back a stable path
    /// and two spellings of the same home don't register twice.
    nonisolated static func normalizeCodexHome(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        return (trimmed as NSString).expandingTildeInPath
    }

    /// Upsert the account row **and** make sure the poll loop can see it.
    ///
    /// The credential row is the load-bearing half: `loadActiveCredentials` is
    /// the only enumeration the poll loop uses, so an account with no row there
    /// registers, lists, and then never updates. It is created token-free
    /// (`access_token = NULL`, `source = 'codex-home'`) and an **existing** row's
    /// token is never touched — re-registering a home on an account that still
    /// has a stored credential must not destroy it (that removal is #104's).
    // Not private: exercised directly by SelfTest, which drives the whole DB
    // half of registration synchronously and offline (the subprocess half is
    // covered by the stub-binary spawn test). Same pattern as
    // `resolveOpenAIAccountId` and `parseAccountPairs`.
    ///
    /// `email` and `plan` are optional and merged with `COALESCE`: a
    /// registration that could not learn them (an old or absent `codex`) must
    /// never blank out values an earlier read already stored.
    func saveCodexHomeAccount(
        accountId: String, email: String?, plan: String?, codexHome: String
    ) {
        guard FileManager.default.fileExists(atPath: dbPath) else { return }
        do {
            let db = try openDatabase(dbPath)
            let now = ISO8601DateFormatter().string(from: Date())
            let label = email ?? accountId

            try db.run("""
                INSERT INTO accounts (id, account_name, email, plan, last_updated, sort_order, provider, codex_home)
                VALUES (?, ?, ?, ?, ?, COALESCE((SELECT MAX(sort_order) + 1 FROM accounts), 0), 'openai', ?)
                ON CONFLICT(id) DO UPDATE SET
                    email = COALESCE(excluded.email, accounts.email),
                    plan = COALESCE(excluded.plan, accounts.plan),
                    last_updated = excluded.last_updated,
                    provider = 'openai',
                    codex_home = excluded.codex_home
            """, accountId, label, email, plan, now, codexHome)

            let existing = try db.scalar(
                "SELECT id FROM oauth_credentials WHERE account_id = ? LIMIT 1", accountId
            ) as? Int64

            if let credId = existing {
                try db.run("""
                    UPDATE oauth_credentials SET provider = 'openai', is_active = 1, updated_at = ?
                    WHERE id = ?
                """, now, credId)
            } else {
                try db.run("""
                    INSERT INTO oauth_credentials (
                        account_id, label, source, provider,
                        access_token, refresh_token, token_expires_at,
                        is_active, created_at, updated_at
                    ) VALUES (?, ?, 'codex-home', 'openai', NULL, NULL, NULL, 1, ?, ?)
                """, accountId, label, now, now)
            }
        } catch {
            flog.error("Failed to register codex home: \(error.localizedDescription)", category: fcat)
        }
    }

    /// Every OpenAI account row, for `llm-monitor codex list`.
    func codexAccounts() -> [CodexAccountRegistration] {
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        do {
            let db = try openDatabase(dbPath, readonly: true)
            let accountColumns = tableColumns(db, "accounts")
            guard accountColumns.contains("provider") else { return [] }
            let hasCodexHome = accountColumns.contains("codex_home")
            let hasCodexHomeMode = accountColumns.contains("codex_home_mode")
            // One shared spelling of "has a usable stored token" (#169) — this
            // site used to omit the `TRIM(...) != ''` guard the popover and
            // `ranking.json` applied, so an empty-string token made `codex list`
            // disagree with them about the very same account.
            let storedTokenCount = storedTokenCountSQL(
                accountRef: "a.id",
                credentialsTableExists: !tableColumns(db, "oauth_credentials").isEmpty
            )
            let stmt = try db.prepare("""
                SELECT a.id, \(hasCodexHome ? "a.codex_home" : "NULL"), a.plan,
                       \(storedTokenCount),
                       a.email, a.account_name,
                       EXISTS (SELECT 1 FROM usage_history u WHERE u.account_id = a.id),
                       \(hasCodexHomeMode ? "a.codex_home_mode" : "NULL")
                FROM accounts a
                WHERE COALESCE(a.provider, 'anthropic') = 'openai'
                ORDER BY a.sort_order, a.id
            """)
            var rows: [CodexAccountRegistration] = []
            for row in stmt {
                guard let id = row[0] as? String else { continue }
                rows.append(CodexAccountRegistration(
                    accountId: id,
                    codexHome: (row[1] as? String).flatMap {
                        $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0
                    },
                    plan: row[2] as? String,
                    hasStoredToken: ((row[3] as? Int64) ?? 0) > 0,
                    email: (row[4] as? String).flatMap { $0.isEmpty ? nil : $0 },
                    accountName: (row[5] as? String).flatMap { $0.isEmpty ? nil : $0 },
                    hasLocalReading: ((row[6] as? Int64) ?? 0) != 0,
                    isSnapshotOnly: (row[7] as? String) == CodexProfiles.snapshotMode
                ))
            }
            return rows
        } catch {
            flog.error("codexAccounts failed: \(error.localizedDescription)", category: fcat)
            return []
        }
    }

    // MARK: - Import from .env File

    /// Import the account entries in an env file.
    func importFromEnvFile(url: URL) async -> [EnvImportResult] {
        let batch = beginClaudeImport()
        let content: String
        do {
            content = try String(contentsOf: url, encoding: .utf8)
        } catch {
            flog.error("importFromEnvFile: could not read file: \(error.localizedDescription)", category: fcat)
            return [EnvImportResult(email: url.lastPathComponent, success: false, error: "Could not read file")]
        }

        return await importFromEnvString(content, batch: batch)
    }

    /// Parse env entries and import each through its provider's add-account path.
    func importFromEnvString(_ content: String) async -> [EnvImportResult] {
        await importFromEnvString(content, batch: beginClaudeImport())
    }

    private func importFromEnvString(_ content: String, batch: ClaudeImportBatch?) async -> [EnvImportResult] {
        let accounts = parseAccountPairs(content)

        if accounts.isEmpty {
            flog.warning("importFromEnvFile: no account entries found", category: fcat)
            return [EnvImportResult(email: "—", success: false, error: "No account entries found")]
        }

        flog.info("importFromEnvFile: found \(accounts.count) account(s)", category: fcat)

        let conflicts = Self.conflictingClaudeTokens(in: accounts.filter { $0.provider == .anthropic })
        var results: [EnvImportResult] = []
        for account in accounts {
            let accountId: String?
            let error: String?
            var identityOnly = false
            switch (account.provider, account.token) {
            case (.anthropic, let token?):
                (accountId, error) = await importClaudeToken(token, email: account.email, batch: batch, conflicts: conflicts)
            case (.openai, let token?):
                (accountId, error) = await addOpenAIAccount(
                    accessToken: token,
                    refreshToken: account.refreshToken,
                    expiresAt: account.tokenExpiresAt
                )
            case (.zai, let token?):
                (accountId, error) = await addZaiAccount(
                    apiKey: token, email: account.email,
                    label: account.homeLabel ?? account.email
                )
            case (.zai, nil):
                // Identity-only declarations are a Codex concept (#135); a z.ai
                // entry without its key has nothing to register.
                accountId = nil
                error = "z.ai entry carries no API key"
            case (_, nil):
                // A declared identity: no credential to validate, so nothing
                // is fetched or authenticated — a placeholder row is created
                // and `codex provision` fills it in later (#135).
                identityOnly = true
                (accountId, error) = declareCodexIdentity(email: account.email, homeLabel: account.homeLabel)
            }
            results.append(EnvImportResult(
                email: account.email,
                success: error == nil,
                error: error,
                accountId: accountId,
                provider: account.provider,
                identityOnly: identityOnly
            ))
        }

        return results
    }

    private static func conflictingClaudeTokens(
        in accounts: [ParsedAccountEntry], files: [ClaudeTokenFile] = []
    ) -> Set<String> {
        let envClaims = accounts.compactMap { account -> (String, String)? in
            guard let token = account.token, let email = ClaudeSeat.normalizedEmail(account.email) else { return nil }
            return (ClaudeSeat.normalizedToken(token), email)
        }
        let fileClaims = files.compactMap { file -> (String, String)? in
            guard let email = ClaudeSeat.normalizedEmail(file.email) else { return nil }
            return (file.token, email)
        }
        return ClaudeSeat.conflictingTokens(in: envClaims + fileClaims)
    }

    // MARK: - Claude token files (chezmoi / Loom pool)

    /// Read the effective assignments just before saving a file-backed import.
    /// The caller also checks that the entry it validated is still present.
    private func currentClaudeFileClaims(for token: String, directories: [String]) throws
        -> (accounts: [ParsedAccountEntry], files: [ClaudeTokenFile]) {
        let accounts = accountFileEntries(logCounts: false)
        let files = ClaudeTokenFiles.scan(directories: directories)
        guard !Self.conflictingClaudeTokens(in: accounts, files: files).contains(token) else {
            throw ClaudeSeat.IdentityError.conflictingBatchClaims
        }
        return (accounts, files)
    }

    private func checkClaudeFileClaims(for file: ClaudeTokenFile, directories: [String]) throws {
        let claims = try currentClaudeFileClaims(for: file.token, directories: directories)
        guard claims.files.contains(file) else { throw ClaudeTokenFiles.ChangedDuringSync(name: file.name) }
    }

    /// An unchanged file can acquire an indexed email between polls. Bind it
    /// while the credential still identifies the row, before the next rotation.
    private func reconcileStoredClaudeToken(_ file: ClaudeTokenFile, directories: [String]) throws -> Bool {
        guard FileManager.default.fileExists(atPath: dbPath) else { return false }
        let db = try openDatabase(dbPath)
        // Keep the common read-only path free of a write lock. Closing this
        // connection ends the snapshot on early return or error.
        try db.execute("BEGIN")
        let matches = try ClaudeSeat.stored(in: db, matchingToken: file.token)
        guard !matches.isEmpty else { return false }
        // A poll can have observed that this exact credential is filed under
        // the wrong org. Recheck it against the live API before moving history.
        if file.email != nil, let error = try db.scalar("""
            SELECT last_error FROM oauth_credentials WHERE access_token = ? AND is_active = 1
            """, file.token) as? String, error.hasPrefix(Self.claudeDriftPrefix) { return false }
        guard let email = ClaudeSeat.normalizedEmail(file.email) else { return true }
        guard matches.count == 1, let seat = matches.first else { throw ClaudeSeat.IdentityError.conflictingIdentity }
        if let saved = ClaudeSeat.normalizedEmail(seat.value) {
            guard saved == email else { throw ClaudeSeat.IdentityError.conflictingIdentity }
            return true
        }
        let id = try ClaudeSeat.accountId(org: ClaudeSeat.org(of: seat.key), email: email,
                                         existing: ClaudeSeat.stored(in: db), tokenMatches: [seat.key])
        try checkClaudeFileClaims(for: file, directories: directories)
        try db.run("UPDATE accounts SET email = ?, last_updated = ? WHERE id = ?",
                   email, ISO8601DateFormatter().string(from: Date()), id)
        try db.execute("COMMIT")
        return true
    }

    private func uniqueActiveClaudeToken(in db: Connection, for id: String) throws -> String? {
        let rows = try db.prepare("""
            SELECT access_token FROM oauth_credentials WHERE account_id = ? AND is_active = 1
            AND COALESCE(provider, 'anthropic') = 'anthropic'
            """).bind(id)
        guard let token = try rows.stepRow()?[0] as? String, !token.isEmpty,
              try rows.stepRow() == nil, try ClaudeSeat.stored(in: db, matchingToken: token).count == 1 else { return nil }
        return token
    }

    /// Two orgs can have the same member. Verify the old row's own credential
    /// outside the write transaction and check it again under the write lock.
    private func verifiedRekeySource(for file: ClaudeTokenFile, org: String) async throws -> (id: String, token: String)? {
        let db = try openDatabase(dbPath, readonly: true)
        guard let id = try ClaudeTokenFiles.rekeyCandidate(reportedOrg: org, fileEmail: file.email,
                                                           existing: ClaudeSeat.stored(in: db)),
              let token = try uniqueActiveClaudeToken(in: db, for: id) else { return nil }
        if token != file.token {
            do {
                guard try await apiClient.identifyToken(accessToken: token) == org else { return nil }
            } catch ProviderAPIError.unauthorized {
                return nil
            }
        }
        return (id, token)
    }

    /// Sync new and rotated tokens onto the seats named by their org and
    /// configured email. Unchanged credentials need no network call. Update
    /// the matching entries in accounts.env so bootstrap sees the new keys.
    @discardableResult
    func syncClaudeTokenFiles(directories: [String] = ClaudeTokenFiles.directories()) async -> [EnvImportResult] {
        let files = ClaudeTokenFiles.scan(directories: directories)
        guard !files.isEmpty else { return [] }
        let conflicts = Self.conflictingClaudeTokens(in: accountFileEntries(logCounts: false), files: files)
        return await syncClaudeTokenFiles(files, directories: directories, conflicts: conflicts)
    }

    private func syncClaudeTokenFiles(
        _ files: [ClaudeTokenFile], directories: [String], conflicts: Set<String>
    ) async -> [EnvImportResult] {
        var results: [EnvImportResult] = []
        for file in files {
            let label = file.email ?? file.name
            if conflicts.contains(file.token) {
                results.append(EnvImportResult(email: label, success: false,
                                               error: ClaudeSeat.IdentityError.conflictingBatchClaims.localizedDescription))
                continue
            }
            let ping: PingResponse
            let initialSeats: [String: ClaudeSeat.Selection]
            do {
                if try reconcileStoredClaudeToken(file, directories: directories) { continue }
                initialSeats = try ClaudeSeat.selections(in: openDatabase(dbPath, readonly: true))
                ping = try await apiClient.pingToken(accessToken: file.token)
            } catch {
                let why: String
                if case ProviderAPIError.unauthorized = error {
                    why = "token file \(file.name) was rejected (401): not a live token"
                } else {
                    why = "could not verify token file \(file.name): \(error.localizedDescription)"
                }
                flog.warning("syncClaudeTokenFiles: \(why)", category: fcat)
                results.append(EnvImportResult(email: label, success: false, error: why))
                continue
            }
            let org = ping.organizationId
            guard !org.isEmpty else {
                results.append(EnvImportResult(email: label, success: false, error: "token file \(file.name) reported no org id"))
                continue
            }

            let accountId: String
            var previousKey: String?
            do {
                let source = try await verifiedRekeySource(for: file, org: org)
                accountId = try saveClaudeImport(token: file.token, email: file.email, source: "token-file", ping: ping) { db, accounts, tokenMatches in
                    try checkClaudeFileClaims(for: file, directories: directories)
                    if let source, try uniqueActiveClaudeToken(in: db, for: source.id) != source.token {
                        throw ClaudeTokenFiles.ChangedDuringSync(name: file.name)
                    }
                    let target = try ClaudeTokenFiles.resolveTarget(
                        reportedOrg: org, fileEmail: file.email, existing: accounts,
                        tokenMatches: tokenMatches, verifiedOldId: source?.id
                    )
                    let initialTarget = try? ClaudeTokenFiles.resolveTarget(
                        reportedOrg: org, fileEmail: file.email, existing: initialSeats.mapValues(\.email),
                        tokenMatches: ClaudeSeat.matchingToken(file.token, in: initialSeats), verifiedOldId: source?.id
                    )
                    guard target == initialTarget else { throw ClaudeTokenFiles.ChangedDuringSync(name: file.name) }

                    let id: String
                    let currentSeats = try ClaudeSeat.selections(in: db)
                    switch target {
                    case .rekey(let from, let to):
                        guard currentSeats[from] == initialSeats[from], currentSeats[to] == initialSeats[to] else {
                            throw ClaudeTokenFiles.ChangedDuringSync(name: file.name)
                        }
                        guard UsageStore.rekeyAccount(db, from: from, to: to, inTransaction: true) else {
                            throw ClaudeSeat.IdentityError.conflictingIdentity
                        }
                        id = to
                    case .roll(let account), .create(let account):
                        guard currentSeats[account] == initialSeats[account] else {
                            throw ClaudeTokenFiles.ChangedDuringSync(name: file.name)
                        }
                        id = account
                    }
                    previousKey = try uniqueActiveClaudeToken(in: db, for: id)
                    if !tokenMatches.isEmpty {
                        try db.run("""
                            UPDATE oauth_credentials SET last_error = NULL
                            WHERE account_id = ? AND access_token = ? AND last_error LIKE ?
                            """, id, file.token, Self.claudeDriftPrefix + "%")
                    }
                    return id
                }
            } catch ClaudeSeat.IdentityError.emailRequired {
                let why = "token file \(file.name) needs a seat email in index.json for an existing organization"
                results.append(EnvImportResult(email: label, success: false, error: why))
                continue
            } catch {
                results.append(EnvImportResult(email: label, success: false, error: error.localizedDescription))
                continue
            }
            let warning = updateAccountsEnvFiles(for: file, accountId: accountId, previousKey: previousKey,
                                                 directories: directories)
            flog.info("syncClaudeTokenFiles: \(file.name) → org \(org.prefix(8))…", category: fcat)
            results.append(EnvImportResult(email: label, success: true, error: nil, warning: warning))
        }
        return results
    }

    /// Replace the rolled accounts' `ACCOUNT_KEY_N` in the master and local
    /// `accounts.env` (only lines for those emails change; the file stays
    /// `0600`, written atomically). Logs counts, never keys.
    private func updateAccountsEnvFiles(
        for file: ClaudeTokenFile, accountId: String, previousKey: String?, directories: [String]
    ) -> String? {
        guard let email = ClaudeSeat.normalizedEmail(file.email) else { return nil }
        var warnings: [String] = []
        do {
            // CLI and app syncs share this lock. Recheck the committed key
            // and its source before rewriting either file.
            let db = try openDatabase(dbPath)
            try db.execute("BEGIN IMMEDIATE")
            defer { try? db.execute("ROLLBACK") }
            guard try uniqueActiveClaudeToken(in: db, for: accountId) == file.token else { return nil }
            let seats = try ClaudeSeat.stored(in: db)
            guard ClaudeSeat.normalizedEmail(seats[accountId] ?? nil) == email else { return nil }
            let files = ClaudeTokenFiles.scan(directories: directories)
            guard files.contains(file) else { return nil }
            let otherKeys = try db.prepare("SELECT DISTINCT access_token FROM oauth_credentials WHERE account_id != ?")
                .bind(accountId)
            // Protect files that have yet to be processed, including unindexed
            // ones. The batch alone cannot override a verified previous key.
            var otherSeatKeys = Set(files.map(\.token))
            otherSeatKeys.remove(file.token)
            if let previousKey { otherSeatKeys.remove(previousKey) }
            while let row = try otherKeys.stepRow() {
                if let key = row[0] as? String { otherSeatKeys.insert(key) }
            }
            let rotation = ClaudeTokenFiles.Rotation(
                email: email, previousKey: previousKey, key: file.token, otherSeatKeys: otherSeatKeys)
            for path in [masterAccountsPath, localAccountsPath] where FileManager.default.fileExists(atPath: path) {
                do {
                    let content = try String(contentsOfFile: path, encoding: .utf8)
                    let (updated, replaced, ambiguous) = ClaudeTokenFiles.rewriteAccountsEnv(content, rotation: rotation)
                    if !ambiguous.isEmpty {
                        warnings.append("Kept unverified keys at indices \(ambiguous.joined(separator: ", ")) in \((path as NSString).lastPathComponent)")
                    }
                    guard replaced > 0 else { continue }
                    try updated.write(toFile: path, atomically: true, encoding: .utf8)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                    flog.info("Updated \(replaced) rolled key(s) in \((path as NSString).lastPathComponent)", category: fcat)
                } catch {
                    warnings.append("Could not update \((path as NSString).lastPathComponent): \(error.localizedDescription)")
                }
            }
        } catch {
            warnings.append("Could not verify the current seat for accounts.env: \(error.localizedDescription)")
        }
        guard !warnings.isEmpty else { return nil }
        let warning = warnings.joined(separator: ". ")
        flog.warning(warning, category: fcat)
        return warning
    }

    // MARK: - Recovering an env entry that missed a rotation

    /// What `reconcileClaudeEnvEntry` did.
    struct RecoveryReport: Equatable {
        let accountId: String
        let email: String
        /// Entries that received the seat's current key.
        var recovered: [ClaudeTokenFiles.EnvEntryRef] = []
        /// Entries that already held it.
        var current: [ClaudeTokenFiles.EnvEntryRef] = []
        /// Entries holding an unrecognized key that were left alone: none was
        /// selected, and none could be shown to be the seat's own.
        var unresolved: [ClaudeTokenFiles.EnvEntryRef] = []
    }

    /// Seats recorded as having retired this credential. An empty set means
    /// its ownership is unknown on this host.
    private func retiredClaudeKeyOwners(_ key: String, in db: Connection) throws -> Set<String> {
        guard !tableColumns(db, "claude_retired_tokens").isEmpty else { return [] }
        let rows = try db.prepare("SELECT account_id FROM claude_retired_tokens WHERE fingerprint = ?")
            .bind(SHA256.hex(Data(key.utf8)))
        var owners = Set<String>()
        while let row = try rows.stepRow() {
            if let id = row[0] as? String { owners.insert(id) }
        }
        return owners
    }

    /// Give an env entry that missed a rotation the seat's current key (#420).
    ///
    /// `syncClaudeTokenFiles` rewrites an env entry only while it still holds
    /// the seat's verified previous key. An entry that missed a rotation holds
    /// an older, revoked key instead, is preserved and reported by every sync,
    /// and can be copied back over the rolled pool by a later bootstrap. The
    /// key written here is the one the last sync verified and stored, so this
    /// makes no network call and works once SQLite is already current.
    ///
    /// With `selection` (a file and an index, because the same index can occur
    /// in both files) that entry must be an Anthropic entry for the seat's
    /// email and must not hold a current or retired key of another seat;
    /// the operator vouches for the rest. Without one, an entry is recovered
    /// only when it is the only unrecognized one across both files **and**
    /// the seat is known to have retired its key. Otherwise nothing is written
    /// and each unrecognized entry is reported as unresolved.
    func reconcileClaudeEnvEntry(
        matching selector: String, selection: ClaudeTokenFiles.EnvEntryRef? = nil,
        directories: [String] = ClaudeTokenFiles.directories()
    ) throws -> RecoveryReport {
        guard FileManager.default.fileExists(atPath: dbPath) else {
            throw ClaudeTokenFiles.RecoveryError.noDatabase(dbPath)
        }
        // CLI and app syncs share this lock. The seat, its current key and its
        // siblings are read under it, before either file is rewritten.
        let db = try openDatabase(dbPath)
        try db.execute("BEGIN IMMEDIATE")
        defer { try? db.execute("ROLLBACK") }
        let seats = try ClaudeSeat.stored(in: db)
        let accountId = try ClaudeTokenFiles.seat(matching: selector, seats: seats)
        guard let email = ClaudeSeat.normalizedEmail(seats[accountId] ?? nil) else {
            throw ClaudeTokenFiles.RecoveryError.noEmail(accountId)
        }
        guard let key = try uniqueActiveClaudeToken(in: db, for: accountId) else {
            throw ClaudeTokenFiles.RecoveryError.noCurrentKey(accountId)
        }
        // Polling may leave a rejected or mismatched credential active.
        // Check its persisted diagnostic under the same lock as the key read.
        let lastError = try db.scalar("""
            SELECT last_error FROM oauth_credentials WHERE account_id = ? AND is_active = 1
            AND COALESCE(provider, 'anthropic') = 'anthropic' AND access_token = ?
            """, accountId, key) as? String
        if lastError == ProviderAPIError.unauthorizedMessage || lastError?.hasPrefix(Self.claudeDriftPrefix) == true {
            throw ClaudeTokenFiles.RecoveryError.unusableCurrentKey(accountId)
        }
        // The set `updateAccountsEnvFiles` protects: every credential of
        // another account, and every token file's token but this seat's own.
        var otherSeatKeys = Set(ClaudeTokenFiles.scan(directories: directories).map(\.token))
        otherSeatKeys.remove(key)
        let otherKeys = try db.prepare("SELECT DISTINCT access_token FROM oauth_credentials WHERE account_id != ?")
            .bind(accountId)
        while let row = try otherKeys.stepRow() {
            if let other = row[0] as? String { otherSeatKeys.insert(other) }
        }
        let recovery = ClaudeTokenFiles.Recovery(email: email, key: key, otherSeatKeys: otherSeatKeys)
        let paths = [ClaudeTokenFiles.EnvEntryRef.masterFile: masterAccountsPath,
                     ClaudeTokenFiles.EnvEntryRef.localFile: localAccountsPath]
        func content(of file: String) throws -> String? {
            guard let path = paths[file], FileManager.default.fileExists(atPath: path) else { return nil }
            return try String(contentsOfFile: path, encoding: .utf8)
        }
        func recover(_ updated: String, at entry: ClaudeTokenFiles.EnvEntryRef) throws {
            guard let path = paths[entry.file] else {
                throw ClaudeTokenFiles.RecoveryError.fileMissing(entry.file)
            }
            do {
                try updated.write(toFile: path, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            } catch {
                throw ClaudeTokenFiles.RecoveryError.writeFailed(entry.file, error.localizedDescription)
            }
            flog.info("Recovered a stale key at \(entry.label) for account \(accountId.prefix(8))…", category: fcat)
        }

        var report = RecoveryReport(accountId: accountId, email: email)
        if let selection {
            guard let content = try content(of: selection.file) else {
                throw ClaudeTokenFiles.RecoveryError.fileMissing(selection.file)
            }
            let entries = ClaudeTokenFiles.parseEnvEntries(content)
            switch ClaudeTokenFiles.entryState(in: entries, at: selection.index, recovery: recovery) {
            case .current:
                report.current = [selection]
            case .unverified:
                guard let staleKey = entries.keyByIndex[selection.index] else {
                    throw ClaudeTokenFiles.RecoveryError.noKey(selection)
                }
                let owners = try retiredClaudeKeyOwners(staleKey, in: db)
                guard owners.isEmpty || owners == [accountId] else {
                    throw ClaudeTokenFiles.RecoveryError.anotherSeatKey(selection)
                }
                try recover(ClaudeTokenFiles.recoverAccountsEnvEntry(in: content, at: selection, recovery: recovery),
                            at: selection)
                report.recovered = [selection]
            case .otherSeat:
                throw ClaudeTokenFiles.RecoveryError.anotherSeatKey(selection)
            case .keyless:
                throw ClaudeTokenFiles.RecoveryError.noKey(selection)
            case nil:
                throw ClaudeTokenFiles.RecoveryError.notSeatEntry(selection)
            }
            return report
        }

        var unrecognized: [(seatEntry: ClaudeTokenFiles.SeatEntry, content: String)] = []
        for file in ClaudeTokenFiles.EnvEntryRef.files {
            guard let content = try content(of: file) else { continue }
            for seatEntry in ClaudeTokenFiles.seatEntries(in: content, file: file, recovery: recovery) {
                if seatEntry.state == .unverified { unrecognized.append((seatEntry, content)) }
                if seatEntry.state == .current { report.current.append(seatEntry.entry) }
            }
        }
        guard unrecognized.count == 1, let target = unrecognized.first,
              try retiredClaudeKeyOwners(target.seatEntry.key, in: db) == [accountId] else {
            report.unresolved = unrecognized.map(\.seatEntry.entry)
            return report
        }
        try recover(
            ClaudeTokenFiles.recoverAccountsEnvEntry(
                in: target.content, at: target.seatEntry.entry, recovery: recovery),
            at: target.seatEntry.entry)
        report.recovered = [target.seatEntry.entry]
        return report
    }

    // MARK: - Loom Codex profiles (snapshot mode)

    /// What a snapshot-mode row with no reading yet says. One literal for the
    /// popover hover, `debug.log`, and `last_error`. Carries no path.
    nonisolated static let noCodexSnapshotMessage =
        "No rate-limit snapshot in this Loom Codex profile yet. One Codex turn on the "
        + "account records one; this app never queries a Loom-owned profile directly."

    /// What a snapshot-mode row says once its newest reading has rolled over.
    ///
    /// Deliberately no longer says "usage unknown" (#320): a rolled-over
    /// snapshot means this host has seen no Codex activity lately — the
    /// account reads as **inactive on this host**, and the actionable fix when
    /// the account is active elsewhere is the peer list, not waiting for a
    /// turn that may never come here.
    nonisolated static let rolledOverCodexSnapshotMessage =
        "No current Codex reading on this host — the account reads as inactive here. "
            + "If it is active on another host, add that host to the Codex peer list "
            + "(\(CodexPeerReadings.peersEnvKey) or \(CodexPeerReadings.peersFileBaseName)) to mirror its readings."

    /// What a snapshot-mode row says when its profile has no login at all —
    /// the one case where "wait for a Codex turn" is the wrong advice, because
    /// no turn can run. Names the profile (a label Loom chose, never a path).
    nonisolated static func codexProfileNotLoggedInMessage(profile: String) -> String {
        "This Loom Codex profile is not logged in on this host, so it records no usage. "
            + "Log it in with `loom-daemon accounts reauth codex \(profile)`."
    }

    /// The diagnostic for a snapshot-mode row that has no current reading.
    /// A profile with no `tokens.account_id` in its `auth.json` was never
    /// logged in (or was logged out); that outranks the generic messages.
    nonisolated static func codexSnapshotDiagnostic(home: String, rolledOver: Bool) -> String {
        if CodexAuth.accountId(inHome: home) == nil {
            return codexProfileNotLoggedInMessage(profile: (home as NSString).lastPathComponent)
        }
        return rolledOver ? rolledOverCodexSnapshotMessage : noCodexSnapshotMessage
    }

    /// Read one Loom profile's current rate limits, from whichever of the four
    /// sources saw the account most recently. The host reads identity
    /// metadata to check the registration (see `CodexProfiles` / `LoomAccountsCheck` /
    /// `CodexQuotaContainer` / `CodexPeerReadings`); the probed and mirrored
    /// sources are cached per cycle.
    ///
    /// 1. **Loom's live check** (`LoomAccountsCheck`, #230) — measured inside
    ///    the profile's own session container by the process that owns its
    ///    refresh chain, and cached by `refreshLoomCodexLiveReadings`.
    /// 2. **The profile's rollout snapshot** (`CodexProfiles`) — whatever Codex
    ///    itself last recorded on disk during normal use.
    /// 3. **This app's own quota container** (`CodexQuotaContainer`) — run only
    ///    for a profile with no Loom session container, and cached by
    ///    `refreshCodexQuotaContainerReadings`.
    /// 4. **A peer host's reading** (`CodexPeerReadings`, #320) — mirrored over
    ///    ssh from a host where the account is still active, cached by
    ///    `refreshCodexPeerReadings`. This is what keeps the pool visible on a
    ///    host Codex no longer runs on.
    ///
    /// **Newer-wins, strictly.** A source wins only when it is genuinely newer
    /// than what is already chosen (a tie keeps the incumbent, in the order
    /// rollout → live → container → peer), never merely because it is live,
    /// local, or a peer: a host whose container is down reports
    /// `session_unavailable` with no measurement at all, and a peer that
    /// measured nothing carries no evidence about the account. Letting either
    /// displace a good reading is precisely the stale-overwrite the freshness
    /// rules (#148) exist to prevent. Either way the row carries *the
    /// observation's own* timestamp, so `AccountFreshness`'s backstop applies
    /// unchanged.
    // Not private: SelfTest drives it directly (it is synchronous, so the
    // real poll path runs without an async hop), like `updateCredentialStatus`.
    func pollCodexSnapshot(_ credential: OAuthCredential) {
        guard let accountId = credential.accountId, !accountId.isEmpty,
              let home = credential.codexHome else { return }
        // A row with no current reading reports why, both in memory and in
        // `oauth_credentials.last_error`. The stored field matters: without
        // this write it kept whatever an older transport left there (e.g. a
        // pre-snapshot "Token refresh failed"), which read as the cause.
        // `persistCredentialError` deliberately leaves `last_poll_at` alone,
        // so the staleness backstop still sees an unpolled row (#148).
        let login = CodexAuth.profileIdentity(inHome: home)
        func reportNoReading(rolledOver: Bool) {
            let message = Self.codexSnapshotDiagnostic(home: home, rolledOver: rolledOver)
            updateCredentialStatus(credential, status: login.accountId == nil || !rolledOver ? .missing : .valid, error: message)
            if let id = credential.id { persistCredentialError(id: id, error: message) }
        }
        guard let registration = profileRegistration(accountId: accountId, home: home, login: login) else { return }
        let nativeKey = registration.id.hasPrefix(CodexProfiles.accountIdPrefix) ? nil : login.accountId
        if login.accountId != nil, case .drifted = Self.codexHomeDrift(
            registeredAccountId: registration.id, registeredEmail: registration.email,
            homeAccountId: nativeKey, homeEmail: login.email
        ) {
            // A rollout or live result for this home could also belong to the new login.
            let message = "The Loom profile is logged in to a different account than its registration."
            updateCredentialStatus(credential, status: .drifted, error: message)
            if let id = credential.id { persistCredentialError(id: id, error: message) }
            return
        }
        let now = Date()
        let rollout = CodexProfiles.latestSnapshot(home: home, now: now)
        let usableRollout = rollout.flatMap { $0.rateLimit.isEmpty ? nil : $0 }
        let live = loomCodexLiveReading(home: home, now: now)

        // Candidates in precedence order (rollout → live → container → peer);
        // each displaces the incumbent only when strictly newer, so an exact tie
        // keeps the earlier source.
        var best: (observedAt: Date, rateLimit: RateLimitSnapshot, plan: String?, source: String)?
        func prefer(observedAt: Date, rateLimit: RateLimitSnapshot, plan: String?, source: String) {
            if let current = best, current.observedAt >= observedAt { return }
            best = (observedAt, rateLimit, plan, source)
        }
        if let snapshot = usableRollout {
            prefer(observedAt: snapshot.observedAt, rateLimit: snapshot.rateLimit,
                   plan: snapshot.plan, source: "codex-rollout-snapshot")
        }
        if let live = live {
            prefer(observedAt: live.observedAt, rateLimit: live.rateLimit,
                   plan: nil,  // `accounts check` reports availability, not the plan name.
                   source: "loom-accounts-check-live")
        }
        if let quota = codexQuotaContainerReading(home: home, now: now),
           quota.accountId == login.accountId,
           Self.compareProfileIdentity(storedID: registration.id, storedEmail: registration.email,
                                       loginID: quota.accountId, email: quota.email) == .match {
            prefer(observedAt: quota.observedAt, rateLimit: quota.rateLimit,
                   plan: quota.plan, source: "codex-quota-container")
        }
        if let peer = codexPeerReading(home: home, now: now) {
            prefer(observedAt: peer.observedAt, rateLimit: peer.rateLimit,
                   plan: peer.plan, source: CodexPeerReadings.peerSourcePrefix + peer.host)
        }

        guard let chosen = best else {
            // No source has a current reading. `rolledOver` distinguishes
            // "this profile has never recorded one" from "its newest one has
            // since rolled over", because the two have different remedies.
            reportNoReading(rolledOver: rollout != nil)
            return
        }
        let observedISO = UsageRecord.preciseISO(chosen.observedAt)
        writeSnapshotToDB(accountId: accountId, snapshot: ProviderUsageSnapshot(
            provider: .openai, accountKey: accountId, httpStatus: 200,
            rateLimit: chosen.rateLimit, plan: chosen.plan,
            rawFields: ["source": chosen.source,
                        "observed_at": observedISO]
        ), observedAt: chosen.observedAt, evaluationNow: now)
        if let plan = chosen.plan, let db = try? openDatabase(dbPath) {
            try? db.run("UPDATE accounts SET plan = ? WHERE id = ?", plan, accountId)
        }
        updateCredentialLastPoll(credential, error: nil)
        updateCredentialStatus(credential, status: .valid, error: nil)
    }

    // MARK: - Loom live Codex check (#230)

    /// How often `loom-daemon accounts check --live` is run, in seconds.
    /// Matched to the usage poll: it *is* the usage reading for a pooled
    /// profile, and running it more often would spend container probes on data
    /// nothing reads any sooner.
    var loomLiveCheckInterval: TimeInterval = 600

    private var lastLoomLiveCheck: Date?
    /// The newest live report's rows, by account name. Empty until the first
    /// successful run, and deliberately **kept** across a failed one: an
    /// already-fetched reading does not become wrong because the next probe
    /// could not run, and `pollCodexSnapshot`'s newer-wins rule retires it on
    /// its own as soon as a rollout snapshot overtakes it.
    private var loomLiveReadings: [String: LoomAccountsCheck.Reading] = [:]
    /// A host that does not run Loom has no daemon binary. That is a normal
    /// steady state, not a fault, so it is said once per process.
    private var reportedLoomDaemonUnavailable = false

    /// The live reading for a profile home, or nil when none was measured or
    /// every cached window has already rolled over by `now`. A row the probe
    /// could not measure (`not_logged_in`, `session_unavailable`, …) carries no
    /// windows and is **not** a reading — it never displaces another source.
    func loomCodexLiveReading(home: String, now: Date = Date()) -> LoomAccountsCheck.Reading? {
        let profile = (home as NSString).lastPathComponent
        guard !profile.isEmpty else { return nil }
        let report = LoomAccountsCheck.Report(observedAt: .distantPast, readings: loomLiveReadings)
        return report.reading(forProfile: profile)?.current(at: now)
    }

    /// Why the last live check measured nothing for a profile home
    /// (`session_unavailable`, `not_logged_in`, …), or nil when it measured
    /// the profile or never reported on it. Display-only: the row uses it to
    /// say why it is blank, never to decide what to poll.
    func loomCodexLiveDetail(home: String) -> String? {
        let profile = (home as NSString).lastPathComponent
        guard !profile.isEmpty else { return nil }
        let report = LoomAccountsCheck.Report(observedAt: .distantPast, readings: loomLiveReadings)
        guard let reading = report.reading(forProfile: profile), !reading.hasMeasurement else { return nil }
        return reading.detail
    }

    /// Test seam: inject a live report without spawning `loom-daemon`.
    /// `SelfTest` uses it to drive `pollCodexSnapshot`'s newer-wins rule
    /// offline, the same way it drives the snapshot path directly.
    func setLoomCodexLiveReadings(_ readings: [String: LoomAccountsCheck.Reading]) {
        loomLiveReadings = readings
    }

    /// Refresh the cached live readings if the cadence has elapsed and this
    /// host actually has snapshot-mode profiles to refresh.
    ///
    /// Every failure mode — no `loom-daemon`, a disabled shared registry, a
    /// spawn error, a timeout, undecodable output — leaves the cache alone and
    /// returns silently. The rollout-snapshot path is a complete fallback, so
    /// none of them is an error worth marking an account unhealthy for.
    @discardableResult
    func refreshLoomCodexLiveReadings(
        for credentials: [OAuthCredential], force: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> Int {
        guard credentials.contains(where: { $0.isCodexSnapshotOnly }) else { return 0 }
        let now = Date()
        if !force, let last = lastLoomLiveCheck, now.timeIntervalSince(last) < loomLiveCheckInterval {
            return 0
        }
        // Stamped before the run, not after: a slow or failing probe must not
        // become a hot loop (the same rule the transcript ingest follows).
        lastLoomLiveCheck = now
        guard let workspace = LoomAccountsCheck.workspace(environment: environment),
              let binary = LoomAccountsCheck.resolveBinary(environment: environment) else {
            if !reportedLoomDaemonUnavailable {
                reportedLoomDaemonUnavailable = true
                flog.info("Loom live Codex check unavailable (no loom-daemon binary, or the shared "
                          + "account registry is disabled) — using rollout snapshots only", category: fcat)
            }
            return 0
        }
        guard let report = await LoomAccountsCheck.run(binary: binary, workspace: workspace, environment: environment) else {
            flog.warning("Loom live Codex check produced no readable report — keeping rollout snapshots",
                         category: fcat)
            return 0
        }
        loomLiveReadings = report.readings
        let measured = report.readings.values.filter { $0.hasMeasurement }.count
        // Say why, when rows went unmeasured: "0/7 measured" alone hid a
        // container runtime missing from launchd's PATH for hours.
        let reasons = Dictionary(grouping: report.readings.values.filter { !$0.hasMeasurement }) {
            $0.detail ?? "no reason given"
        }.map { "\($0.key) ×\($0.value.count)" }.sorted().joined(separator: ", ")
        let summary = "Loom live Codex check: \(measured)/\(report.readings.count) profile(s) measured"
            + (reasons.isEmpty ? "" : " — unmeasured: \(reasons)")
        if measured == 0 && !report.readings.isEmpty {
            flog.warning(summary, category: fcat)
        } else {
            flog.info(summary, category: fcat)
        }
        return measured
    }

    // MARK: - Codex peer readings (#320)

    /// How often peers are fetched, in seconds. Matched to the usage poll and
    /// to `loomLiveCheckInterval`: it *is* the usage reading for a profile
    /// whose local sources went quiet, and a peer is one ssh round trip per
    /// cycle, not per account.
    var codexPeerInterval: TimeInterval = 600

    private var lastCodexPeerCheck: Date?
    /// Keep peers in observation order per profile. A newer short window
    /// can reset while an older peer's weekly window is still current.
    private var codexPeerReadingsByProfile: [String: [CodexPeerReadings.Reading]] = [:]
    /// A host with no `ssh` binary cannot reach any peer. That is a normal
    /// steady state (and a silent fallback either way), so it is said once per
    /// process.
    private var reportedCodexPeerSSHUnavailable = false

    /// The newest peer reading for a profile home, or nil when no peer has a
    /// measurement for it. Keyed on the profile's own name — the same key
    /// `loomCodexLiveReading` matches on — and gated on `hasMeasurement`, so a
    /// peer row that measured nothing is never a reading.
    func codexPeerReading(home: String, now: Date = Date()) -> CodexPeerReadings.Reading? {
        let profile = (home as NSString).lastPathComponent
        for var reading in codexPeerReadingsByProfile[profile] ?? [] {
            reading.rateLimit = reading.rateLimit.current(at: now)
            if reading.hasMeasurement { return reading }
        }
        return nil
    }

    func setCodexPeerReadings(_ readings: [CodexPeerReadings.Reading]) {
        let newestFirst = readings.filter(\.hasMeasurement).sorted { $0.observedAt > $1.observedAt }
        codexPeerReadingsByProfile = Dictionary(grouping: newestFirst, by: \.profile)
    }

    /// Fetch every configured peer's readings once per cadence. Called beside
    /// `refreshLoomCodexLiveReadings`, never once per account.
    ///
    /// Every failure mode — an empty peer list (the default, and a no-op by
    /// design), no ssh binary, a refused connection, a timeout, undecodable
    /// output — leaves behaviour exactly as it was before peers were
    /// configured: the local sources are a complete fallback, and none of
    /// these is a fault worth marking an account unhealthy for.
    @discardableResult
    func refreshCodexPeerReadings(
        for credentials: [OAuthCredential] = [], force: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> Int {
        let hosts = CodexPeerReadings.resolveHosts(
            environment: environment,
            dbDirectory: (dbPath as NSString).deletingLastPathComponent
        )
        guard !hosts.isEmpty else {
            codexPeerReadingsByProfile = [:]
            return 0
        }
        // A host with no snapshot-mode rows has no profile to join a peer
        // reading onto — the same gate the live check applies (#230).
        guard credentials.isEmpty || credentials.contains(where: { $0.isCodexSnapshotOnly }) else {
            return 0
        }
        let now = Date()
        if !force, let last = lastCodexPeerCheck, now.timeIntervalSince(last) < codexPeerInterval {
            return 0
        }
        // Stamped before the run, not after: a slow or failing peer must not
        // become a hot loop (the same rule the live check follows).
        lastCodexPeerCheck = now
        guard let ssh = AccountSyncRemote.resolveSSHBinary(environment: environment) else {
            if !reportedCodexPeerSSHUnavailable {
                reportedCodexPeerSSHUnavailable = true
                flog.info("Codex peer readings unavailable (no ssh binary; set "
                          + "\(AccountSyncRemote.sshOverrideEnvKey) to override) — using local sources only",
                          category: fcat)
            }
            return 0
        }

        var readings: [CodexPeerReadings.Reading] = []
        for host in hosts {
            guard let document = await CodexPeerReadings.run(host: host, sshBinary: ssh) else { continue }
            readings.append(contentsOf: document.readings)
        }
        setCodexPeerReadings(readings)
        let count = codexPeerReadingsByProfile.count
        flog.info("Codex peer readings: \(count) profile(s) freshest across \(hosts.count) peer(s)",
                  category: fcat)
        return count
    }

    // MARK: - Codex quota containers

    /// A profile discovered before login has a local database key. Bind it once
    /// the current host login agrees with the ID captured during the probe and
    /// the email returned by the app server. Keep the credential and history on
    /// their original key and compare subsequent readings to the persisted ID.
    private func profileRegistration(
        accountId: String, home: String, login: (accountId: String?, email: String?)
    ) -> (id: String, email: String?)? {
        do {
            let db = try openDatabase(dbPath)
            guard let row = try db.prepare("""
                SELECT codex_profile_account_id, email FROM accounts WHERE id = ? AND codex_home = ?
                """).bind(accountId, home).next() else { return nil }
            let boundID = row[0] as? String
            let storedEmail = row[1] as? String
            guard boundID == nil, accountId.hasPrefix(CodexProfiles.accountIdPrefix),
                  let quota = codexQuotaContainerReading(home: home), quota.accountId == login.accountId,
                  let email = login.email,
                  Self.compareIdentities(reported: quota.email, stored: email) == .match,
                  !Self.identitiesConflict(email, storedEmail) else {
                return (boundID ?? accountId, storedEmail)
            }
            // Another poller may have bound the placeholder since our read.
            try db.run("""
                UPDATE accounts SET codex_profile_account_id = ?, email = ?
                WHERE id = ? AND codex_home = ? AND codex_profile_account_id IS NULL AND email IS ?
                """, quota.accountId, email, accountId, home, storedEmail)
            guard try db.scalar("SELECT changes()") as? Int64 == 1 else { return nil }
            return (quota.accountId, email)
        } catch {
            flog.error("Could not read or bind the Codex profile registration: \(error.localizedDescription)", category: fcat)
            return nil
        }
    }

    /// How often the quota containers run, in seconds — the usage cadence,
    /// for the same reason as `loomLiveCheckInterval`.
    var codexQuotaContainerInterval: TimeInterval = 600

    private var lastCodexQuotaContainerRun: Date?
    /// The newest container reading per profile home. Kept across a failed
    /// run like `loomLiveReadings`: it carries its own timestamp, so the
    /// newer-wins rule and the staleness backstop retire it.
    /// UTF-8 keys preserve distinct filesystem paths through quota attribution.
    private var codexQuotaContainerReadings: [Data: CodexQuotaContainer.Reading] = [:]
    /// The built-in image: found, being built, or waiting out a failed
    /// build's backoff (#358). Readable for the self-test.
    private(set) var codexQuotaImageBuild = CodexQuotaContainer.ImageBuildState()
    /// Last thing said about the feature as a whole and about each profile,
    /// so a steady state is logged once rather than every ten minutes.
    private var lastCodexQuotaContainerNotice: String?
    private var lastCodexQuotaProbeFailure: [String: String] = [:]

    /// Snapshot registrations can use a profile-generated or legacy key. When
    /// the native IDs cannot be compared, only matching email confirms identity.
    nonisolated static func compareProfileIdentity(
        storedID: String, storedEmail: String?, loginID: String, email: String?
    ) -> CodexIdentityComparison {
        let emailMatch = compareIdentities(reported: email, stored: storedEmail)
        if case .conflict = emailMatch { return emailMatch }
        if !storedID.hasPrefix(CodexProfiles.accountIdPrefix), accountIdsComparable(stored: storedID, reported: loginID) {
            return compareIdentities(reported: loginID, stored: storedID)
        }
        return emailMatch
    }

    func codexQuotaContainerReading(home: String, now: Date = Date()) -> CodexQuotaContainer.Reading? {
        codexQuotaContainerReadings[Data(home.utf8)]?.current(at: now)
    }

    func setCodexQuotaContainerReading(_ reading: CodexQuotaContainer.Reading, home: String) {
        codexQuotaContainerReadings[Data(home.utf8)] = reading
    }

    private func noteCodexQuotaContainer(_ notice: String, warning: Bool = false) {
        guard lastCodexQuotaContainerNotice != notice else { return }
        lastCodexQuotaContainerNotice = notice
        if warning { flog.warning(notice, category: fcat) } else { flog.info(notice, category: fcat) }
    }

    /// When enabled, maintain a quota container and read quota for each logged-in
    /// snapshot-mode profile without a Loom session container.
    /// Returns how many were measured.
    ///
    /// Called after `refreshLoomCodexLiveReadings` and throttled the same way.
    /// Every failure leaves the cache alone and the other two sources in
    /// charge. The built-in image is built in the background whenever it is
    /// found missing, so a slow build never holds up a poll; a failed build
    /// is retried on the backoff in `CodexQuotaContainer.ImageBuildState`.
    @discardableResult
    func refreshCodexQuotaContainerReadings(
        for credentials: [OAuthCredential], force: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date()
    ) async -> Int {
        let homes = credentials.filter { $0.isCodexSnapshotOnly }.compactMap { $0.codexHome }
        guard !homes.isEmpty, CodexQuotaContainer.isEnabled(environment: environment) else { return 0 }
        if !force, let last = lastCodexQuotaContainerRun,
           now.timeIntervalSince(last) < codexQuotaContainerInterval {
            return 0
        }
        lastCodexQuotaContainerRun = now
        guard let docker = CodexQuotaContainer.resolveDocker(environment: environment) else {
            noteCodexQuotaContainer("Codex quota containers unavailable: no docker binary found")
            return 0
        }
        guard let containers = await CodexQuotaContainer.listContainers(docker: docker) else {
            noteCodexQuotaContainer("Codex quota containers skipped: the container runtime is not answering",
                                    warning: true)
            return 0
        }
        let dataDirectory = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
        guard let installation = CodexQuotaContainer.installation(in: dataDirectory) else {
            noteCodexQuotaContainer("Codex quota containers skipped: installation ID unavailable", warning: true)
            return 0
        }
        let plan = installation.plan(homes: homes, containers: containers)
        let image = CodexQuotaContainer.image(environment: environment)
        if !plan.eligibleHomes.isEmpty, image.isBuiltIn, !codexQuotaImageBuild.isReady {
            let exists = await CodexQuotaContainer.imageExists(docker: docker, image: image.name)
            switch codexQuotaImageBuild.inspect(imageExists: exists, at: now) {
            case .useImage:
                break
            case .build(let attempt):
                startCodexQuotaImageBuild(docker: docker, image: image.name, attempt: attempt)
                return 0
            case .wait:
                return 0
            }
        }

        let reconciled = await installation.reconcile(
            docker: docker, image: image.name, plan: plan, containers: containers)
        for (home, reason) in reconciled.failures {
            let profile = (home as NSString).lastPathComponent
            let message = "container could not be started: \(reason)"
            if lastCodexQuotaProbeFailure[profile] != message {
                lastCodexQuotaProbeFailure[profile] = message
                flog.warning("Codex quota container for profile \(profile): \(message)", category: fcat)
            }
        }
        let ready = reconciled.ready
        guard !ready.isEmpty else { return 0 }
        let results = await installation.probeAll(docker: docker, homes: ready)
        var measured = 0
        for (home, result) in results {
            let profile = (home as NSString).lastPathComponent
            switch result {
            case .reading(let reading):
                setCodexQuotaContainerReading(reading, home: home)
                lastCodexQuotaProbeFailure[profile] = nil
                measured += 1
            case .failed(let reason):
                if lastCodexQuotaProbeFailure[profile] != reason {
                    lastCodexQuotaProbeFailure[profile] = reason
                    flog.warning("Codex quota container for profile \(profile) measured nothing: \(reason)",
                                 category: fcat)
                }
            }
        }
        noteCodexQuotaContainer("Codex quota containers: \(measured)/\(ready.count) profile(s) measured "
                                + "(profiles without a Loom session container)")
        return measured
    }

    /// Build the built-in image in the background, so a slow build never
    /// holds up a poll, and settle the retry schedule by how it ends.
    private func startCodexQuotaImageBuild(docker: String, image: String, attempt: Int) {
        let tries = attempt == 1 ? "" : " (attempt \(attempt))"
        noteCodexQuotaContainer("Codex quota container image \(image) not found — building it\(tries)")
        Task { [weak self] in
            let failure = await CodexQuotaContainer.buildImage(docker: docker)
            guard let self = self else { return }
            self.codexQuotaImageBuild.recordBuild(failed: failure != nil, at: Date())
            if let failure = failure {
                let retry = formatInterval(
                    CodexQuotaContainer.ImageBuildState.retryDelay(afterFailures: attempt))
                self.noteCodexQuotaContainer(
                    "Codex quota container image build\(tries) failed: \(failure); next retry in \(retry)",
                    warning: true)
            } else {
                self.noteCodexQuotaContainer("Codex quota container image \(image) built")
                // Do not make the first reading wait a whole cadence.
                self.lastCodexQuotaContainerRun = nil
            }
        }
    }

    /// Whether `home` lives under Loom's Codex profile root, i.e. is owned by
    /// Loom and must only be registered in snapshot mode.
    nonisolated static func isLoomCodexProfile(_ home: String, root: String? = CodexProfiles.root()) -> Bool {
        guard let root = root else { return false }
        let base = (root as NSString).standardizingPath + "/"
        return ((home as NSString).standardizingPath + "/").hasPrefix(base)
    }

    /// Register every Loom Codex profile as a snapshot-mode OpenAI account.
    /// Add-only and idempotent, on the same every-launch cadence as the z.ai
    /// key sync. A row is keyed on the profile's `tokens.account_id` when it
    /// has one (what every other OpenAI row is keyed on), else
    /// `codex-profile:<name>`.
    ///
    /// A matching native ID links the profile to its existing OpenAI row.
    /// If a home-less row has no conflicting native identity, it can also
    /// match by email or, when the login has no email claim, by the email's
    /// local part and profile name ignoring punctuation (`r.j.walters@…`
    /// matches `rjwalters`). Linking preserves the account's history.
    ///
    /// Also seeds the per-tick discovery state, so the first `pollDue` after
    /// launch costs one directory listing (see `discoverCodexProfiles`).
    @discardableResult
    func syncCodexProfiles(root: String? = CodexProfiles.root()) -> Int {
        syncCodexProfiles(CodexProfiles.listRoot(root), incremental: false)
    }

    /// Run before loading credentials so a new home can be polled on this tick.
    /// When every home is settled, only the root listing touches the filesystem.
    @discardableResult
    func discoverCodexProfiles(root: String? = CodexProfiles.root()) -> Int {
        syncCodexProfiles(CodexProfiles.listRoot(root), incremental: true)
    }

    func syncCodexProfiles(_ listing: CodexProfiles.RootListing?, incremental: Bool,
                           lookupKind: (String) -> CodexProfiles.RootEntry.Kind = CodexProfiles.lookupKind) -> Int {
        guard let listing else { return 0 }
        let listed = Set(listing.entries)
        settledCodexProfiles.formIntersection(listed)
        // A regular file or conflicting home can be replaced between listings
        // with the same name and inode. Recheck both when the root changes.
        if let previous = codexRootModificationTime, let current = listing.modificationTime,
           previous.tv_sec == current.tv_sec && previous.tv_nsec == current.tv_nsec {
            skippedCodexEntries.formIntersection(listed)
        } else {
            skippedCodexEntries.removeAll()
        }
        codexRootModificationTime = listing.modificationTime
        let pending = incremental ? listing.entries.filter {
            !settledCodexProfiles.contains($0) && !skippedCodexEntries.contains($0)
        } : listing.entries
        let profiles = pending.filter { entry in
            guard entry.kind == .needsLookup else { return entry.kind == .directory }
            let kind = lookupKind(entry.home)
            if kind == .other { skippedCodexEntries.insert(entry) }
            return kind == .directory
        }
        return registerCodexProfiles(profiles, requireLoginIdentity: incremental)
    }

    private func registerCodexProfiles(_ profiles: [CodexProfiles.RootEntry], requireLoginIdentity: Bool) -> Int {
        guard !profiles.isEmpty, FileManager.default.fileExists(atPath: dbPath),
              let db = try? openDatabase(dbPath) else { return 0 }
        func normalized(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        func identityKey(_ id: String) -> String { UUID(uuidString: id)?.uuidString ?? id }
        // A home-less row may have a local or imported key. Only a recognized
        // native key can contradict the login, and only within its own namespace.
        func allowsLegacyMatch(_ id: String, nativeId: String?) -> Bool {
            guard UUID(uuidString: id) != nil || Self.isLegacyUserId(id) else { return true }
            return !Self.accountIdsComparable(stored: id, reported: nativeId)
        }
        // Reserve native IDs across the batch before a legacy match can claim
        // the row belonging to a profile later in directory order. Only the
        // opaque account ID and email claim are used for registration.
        let logins = profiles.map { profile in
            let (nativeId, email) = CodexAuth.profileIdentity(inHome: profile.home)
            return (profile: profile, nativeId: nativeId, email: email)
        }
        let pendingNativeIDs = Set(logins.compactMap { $0.nativeId.map(identityKey) })
        var registered = 0
        for (profile, nativeId, email) in logins {
            // An incomplete login stays eligible even if its path already has an owner.
            if requireLoginIdentity && nativeId == nil && email == nil { continue }
            let nativeKey = nativeId.map(identityKey)
            do {
                try db.execute("BEGIN IMMEDIATE")
                // Holding the write lock keeps the home lookup, account and token-free
                // credential consistent across concurrent startup, CLI and tick syncs.
                // Rediscovery retains any existing binding; an unbound placeholder
                // stays indeterminate until a verified handshake identifies it.
                let owners = try db.prepare("""
                    SELECT COALESCE(codex_profile_account_id, id), email, codex_home_mode
                    FROM accounts WHERE codex_home = ?
                    """).bind(profile.home)
                if let owner = try owners.stepRow() {
                    let hasMultipleOwners = try owners.stepRow() != nil
                    let storedId = owner[0] as? String ?? ""
                    let effectiveId = storedId.hasPrefix(CodexProfiles.accountIdPrefix) ? "" : storedId
                    let identity = Self.compareCodexHomeIdentity(storedAccountId: effectiveId,
                                                                 storedEmail: owner[1] as? String,
                                                                 reportedAccountId: nativeId, reportedEmail: email)
                    let needsConversion = owner[2] as? String != CodexProfiles.snapshotMode
                    switch (hasMultipleOwners, identity) {
                    case (true, _), (_, .conflict):
                        try db.execute("COMMIT")
                        skippedCodexEntries.insert(profile)
                        flog.info("Skipped Loom Codex profile because its directory has conflicting ownership", category: fcat)
                        continue
                    case (_, .indeterminate) where needsConversion:
                        // Login may publish the email after an ID that cannot identify
                        // this legacy owner. Retry the same directory on the next tick.
                        try db.execute("COMMIT")
                        continue
                    default:
                        break
                    }
                    if needsConversion {
                        try db.run("""
                            UPDATE accounts SET codex_home_mode = ?,
                                codex_profile_account_id = COALESCE(codex_profile_account_id, ?)
                            WHERE codex_home = ?
                            """, CodexProfiles.snapshotMode, nativeId, profile.home)
                    }
                    try db.execute("COMMIT")
                    settledCodexProfiles.insert(profile)
                    continue
                }
                // Resolve existing owners before considering a home-less email
                // match. A linked legacy row keeps its historical primary key,
                // so its bound profile ID or home login can be the only record
                // of its native ID.
                var target: String?
                let candidates = try db.prepare("""
                    SELECT id, email, CASE WHEN TRIM(codex_home) != '' THEN codex_home END AS owned_home,
                           codex_profile_account_id
                    FROM accounts WHERE COALESCE(provider, 'anthropic') = 'openai'
                    ORDER BY (owned_home IS NOT NULL) DESC, sort_order, id
                """)
                for row in candidates {
                    guard let id = row[0] as? String else { continue }
                    let key = identityKey(id)
                    let boundKey = (row[3] as? String).map(identityKey)
                    if let nativeKey, key == nativeKey || boundKey == nativeKey {
                        target = id
                        break
                    }
                    if let home = row[2] as? String {
                        guard let nativeKey, CodexAuth.accountId(inHome: home).map(identityKey) == nativeKey else { continue }
                        target = id
                        break
                    }
                    // Remember the first legacy match, but keep looking for
                    // the native ID in the remaining home-less rows.
                    guard target == nil, !pendingNativeIDs.contains(key),
                          allowsLegacyMatch(id, nativeId: nativeId) else { continue }
                    let rowEmail = (row[1] as? String)?.lowercased()
                    if let email, rowEmail == email.lowercased() {
                        target = id
                    } else if email == nil, let local = rowEmail?.split(separator: "@").first,
                              normalized(String(local)) == normalized(profile.name) {
                        target = id
                    }
                }
                let accountId = target ?? nativeId ?? CodexProfiles.accountIdPrefix + profile.name
                let now = ISO8601DateFormatter().string(from: Date())
                try db.run("""
                    INSERT INTO accounts (id, account_name, email, plan, last_updated, sort_order, provider, codex_home, codex_home_mode, codex_profile_account_id)
                    VALUES (?, ?, ?, NULL, NULL, COALESCE((SELECT MAX(sort_order) + 1 FROM accounts), 0), 'openai', ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        email = COALESCE(accounts.email, excluded.email),
                        provider = 'openai',
                        codex_home = excluded.codex_home,
                        codex_home_mode = excluded.codex_home_mode,
                        codex_profile_account_id = COALESCE(accounts.codex_profile_account_id, excluded.codex_profile_account_id)
                    WHERE accounts.codex_home IS NULL OR TRIM(accounts.codex_home) = ''
                """, accountId, profile.name, email, profile.home, CodexProfiles.snapshotMode, nativeId)
                // A matched owner or a colliding fallback key leaves the
                // original account and its credential untouched.
                if try db.scalar("SELECT changes()") as? Int64 == 0 {
                    try db.execute("COMMIT")
                    skippedCodexEntries.insert(profile)
                    flog.info("Skipped Loom Codex profile because its account already owns a home", category: fcat)
                    continue
                }
                // A credential row with no token: its presence (active) is what
                // puts the account in the poll set; it never holds a secret.
                if let credId = try db.scalar(
                    "SELECT id FROM oauth_credentials WHERE account_id = ? LIMIT 1", accountId) as? Int64 {
                    try db.run("""
                        UPDATE oauth_credentials SET provider = 'openai', source = 'loom-codex-profile',
                            access_token = NULL, refresh_token = NULL, is_active = 1, updated_at = ?
                        WHERE id = ?
                    """, now, credId)
                } else {
                    try db.run("""
                        INSERT INTO oauth_credentials (account_id, label, source, provider, access_token,
                            refresh_token, token_expires_at, is_active, created_at, updated_at)
                        VALUES (?, ?, 'loom-codex-profile', 'openai', NULL, NULL, NULL, 1, ?, ?)
                    """, accountId, profile.name, now, now)
                }
                try db.execute("COMMIT")
                settledCodexProfiles.insert(profile)
                registered += 1
                flog.info("Registered Loom Codex profile in snapshot mode", category: fcat)
            } catch {
                try? db.execute("ROLLBACK")
                // SQLite error text can contain bound values (e.g. a trigger's
                // RAISE message). Only the numeric result code is safe to log.
                if let error = error as? SQLiteError {
                    flog.error("Codex profile registration failed (SQLite code \(error.code))", category: fcat)
                } else {
                    flog.error("Codex profile registration failed", category: fcat)
                }
            }
        }
        return registered
    }

    // MARK: - z.ai (GLM Coding Plan) accounts

    /// Validate a z.ai API key by reading its quota once, then create/update
    /// its account (`ZaiKeyFile.accountId`) and store the key. The response
    /// carries no identity, so `email`/`label` are what the caller registered
    /// it under; the first reading is written straight away so the account
    /// shows up with data rather than as an empty row.
    @discardableResult
    func addZaiAccount(apiKey: String, email: String?, label: String) async -> (accountId: String?, error: String?) {
        let apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { return (nil, "Empty z.ai API key") }
        let email = email.flatMap { looksLikeEmailAddress($0) ? $0 : nil }
        let accountId = ZaiKeyFile.accountId(email: email, label: label)

        let snapshot: ProviderUsageSnapshot
        do {
            snapshot = try await zaiClient.fetchUsage(apiKey: apiKey, accountKey: accountId)
        } catch {
            if case ProviderAPIError.unauthorized = error {
                return (nil, "z.ai rejected the key for \(label) — expired or incorrect")
            }
            return (nil, "Could not read z.ai quota for \(label): \(error.localizedDescription)")
        }

        saveCredentialForAccount(
            accountId: accountId, email: email, orgName: label,
            plan: snapshot.plan ?? "coding-plan", accessToken: apiKey,
            source: "zai-key", provider: .zai
        )
        writeSnapshotToDB(accountId: accountId, snapshot: snapshot)
        flog.info("Registered z.ai account \(label) (\(snapshot.plan ?? "unknown plan"))", category: fcat)
        return (accountId, nil)
    }

    /// The stored key for an existing z.ai account, if any — lets the
    /// every-launch key-file sync skip the network for an unchanged key.
    private func storedZaiKey(accountId: String) -> String? {
        guard FileManager.default.fileExists(atPath: dbPath),
              let db = try? openDatabase(dbPath, readonly: true) else { return nil }
        return (try? db.scalar(
            "SELECT access_token FROM oauth_credentials WHERE account_id = ? AND is_active = 1 LIMIT 1",
            accountId
        )) as? String
    }

    /// Register every `coding-plan-<label>.env` key in the z.ai key directory
    /// (`ZaiKeyFile.defaultDirectory`, i.e. the chezmoi-managed `~/.zai`).
    /// Runs on every launch alongside `syncFromAccountFiles`, so a rotated key
    /// is picked up without a manual re-import; an unchanged key is a no-op
    /// with no network call. Add-only: a key file that disappears never
    /// deletes its account.
    @discardableResult
    func syncZaiKeyFiles(directory: String = ZaiKeyFile.defaultDirectory) async -> [EnvImportResult] {
        var results: [EnvImportResult] = []
        for file in ZaiKeyFile.scan(directory: directory) {
            if storedZaiKey(accountId: file.accountId) == file.apiKey { continue }
            let (_, error) = await addZaiAccount(apiKey: file.apiKey, email: file.email, label: file.label)
            if let error = error {
                flog.warning("syncZaiKeyFiles: \(error)", category: fcat)
            }
            results.append(EnvImportResult(
                email: file.email ?? file.label, success: error == nil, error: error, provider: .zai
            ))
        }
        return results
    }

    // MARK: - Declared (absent) Codex identities (#135)

    /// Record that this host is *expected* to have an OpenAI/Codex identity it
    /// has not been provisioned with, as a placeholder `accounts` row:
    /// `provider = 'openai'`, `codex_home = NULL`, and **no credential row at
    /// all**. `isAbsentCodexIdentity` reads exactly that shape, so the row
    /// surfaces as **absent** in `codex list`, the popover, and `ranking.json`
    /// without any of them needing a new table or config file to consult.
    ///
    /// **Nothing here reads, stores, transfers, or logs a credential.** The
    /// only inputs are an email address and an optional bare label; the row it
    /// writes is pure bookkeeping over data the app already had.
    ///
    /// Idempotent and non-destructive in both directions:
    /// - An existing `provider = 'openai'` row for this email is **left
    ///   exactly as it is** — declaring an identity a host already has (the
    ///   normal case when the same payload is pasted twice, or pasted on the
    ///   host it was copied from) must never downgrade a working, polling
    ///   account to a placeholder.
    /// - The placeholder it does create is keyed by a locally minted
    ///   `openai-<uuid>` id and carries the declared email, so a later
    ///   `codex provision`/`codex add --home` for that identity resolves onto
    ///   this same row via `resolveOpenAIAccountId`'s email match and
    ///   *converts* it rather than creating a duplicate sibling.
    ///
    /// Returns the account id the declaration landed on (existing or new).
    @discardableResult
    func declareCodexIdentity(email: String, homeLabel: String?) -> (accountId: String?, error: String?) {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else { return (nil, "Declared identity has no email") }
        guard FileManager.default.fileExists(atPath: dbPath) else {
            return (nil, "No database at the configured path")
        }
        do {
            let db = try openDatabase(dbPath)
            if let existing = Self.lookupOpenAIAccountId(nativeId: nil, email: email, db: db) {
                // Already present — real or placeholder, either way untouched.
                return (existing, nil)
            }

            let accountId = "openai-\(UUID().uuidString.lowercased())"
            // `last_updated` stays NULL: this identity has never been read on
            // this host, and a fabricated timestamp would read as a successful
            // poll to every freshness/staleness surface.
            try db.run("""
                INSERT INTO accounts (id, account_name, email, plan, last_updated, sort_order, provider, codex_home)
                VALUES (?, ?, ?, NULL, NULL,
                        COALESCE((SELECT MAX(sort_order) + 1 FROM accounts), 0), 'openai', NULL)
            """, accountId, homeLabel ?? email, email)

            // Deliberately no oauth_credentials row: its absence *is* the
            // absent state, and it is what keeps `loadActiveCredentials` from
            // ever handing this row to the poll loop.
            flog.info(
                "declared an unprovisioned Codex identity \(accountId.prefix(8))… — run `llm-monitor codex provision <label>` on this host to fill it in",
                category: fcat
            )
            return (accountId, nil)
        } catch {
            flog.error("declareCodexIdentity failed: \(error.localizedDescription)", category: fcat)
            return (nil, "Could not record the declared identity: \(error.localizedDescription)")
        }
    }

    /// Serialize active accounts into the env format accepted by Bulk Import
    /// and account list files. Claude transfers require a seat-aware receiver.
    /// Returns nil if there is nothing to report at all
    /// (no exportable accounts and no excluded ones — so the caller can
    /// disable the Copy button). Order follows sort_order.
    ///
    /// **Every active, tokened provider round-trips (#67).** An Anthropic
    /// entry carries an email and credential. A non-Anthropic (OpenAI/Codex)
    /// entry additionally carries:
    ///   - `ACCOUNT_PROVIDER_N` — the provider tag (e.g. `openai`)
    ///   - `ACCOUNT_REFRESH_N` — its refresh token, the credential the import
    ///     path actually needs long-term, since the access token in
    ///     `ACCOUNT_KEY_N` expires in ~10 days
    ///   - `ACCOUNT_EXPIRES_N` — the access token's own expiry (ISO 8601), so
    ///     an importing host knows to renew proactively rather than waiting
    ///     for a 401
    ///
    /// If the export contains Claude credentials, every email is written to
    /// `ACCOUNT_SEAT_EMAIL_N`. The legacy importer requires `ACCOUNT_EMAIL_N`,
    /// so it skips the whole transfer, including transfers with other providers.
    /// A single Claude credential can still collide with a seat on the receiver.
    ///
    /// **A non-Anthropic account with no stored token travels as an
    /// *identity only* (#135).** #123 nulls `access_token`/`refresh_token` for
    /// every `provider = 'openai'` row at migration — the app holds no OpenAI
    /// credential — so a Codex account has no credential to carry, and #129
    /// therefore left it out of the payload entirely. That made an identity
    /// that was never provisioned on a host indistinguishable from one that
    /// does not exist. Such a row is now emitted as:
    ///   - the identity's email field, the join key
    ///   - `ACCOUNT_PROVIDER_N=openai`
    ///   - `ACCOUNT_HOME_LABEL_N` — the `<label>` half of `~/.codex-<label>`,
    ///     when the home follows that convention, so the receiving host can
    ///     print the exact `codex provision <label>` that fills the gap
    ///   - **no `ACCOUNT_KEY_N`** — there is no credential and never will be
    ///
    /// **#104's guarantee is untouched: labels cross machines, credentials
    /// never do.** The home *path* is never emitted (it names a user); only
    /// the label the operator chose is, and only when it can be derived from
    /// the `~/.codex-<label>` convention. The receiving host creates a
    /// placeholder account row (`OAuthPoller.declareCodexIdentity`) that
    /// `codex list`, the popover, and `ranking.json` all report as **absent**.
    ///
    /// A keyless entry is additive in the same sense the #67 keys are: an
    /// older build's `parseAccountPairs()` requires `ACCOUNT_KEY_N` and simply
    /// skips the entry, creating nothing.
    ///
    /// A personal-only selection returns an empty payload and the skipped count
    /// so Copy can report the exclusion without replacing the clipboard.
    func exportAccountsEnv() -> (env: String, count: Int, identityOnly: Int, skippedPersonal: Int)? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return nil }
        do {
            let (db, scopeColumn) = try AccountSync.openExportSource(dbPath: dbPath)
            // `provider`/`codex_home` (accounts) and `token_expires_at`
            // (oauth_credentials) are migrated columns (#28, #103) — select
            // them only when present so a database opened before those
            // migrations ran still exports its (necessarily all-Anthropic)
            // accounts instead of failing the query outright.
            let accountColumns = tableColumns(db, "accounts")
            let hasAcctProvider = accountColumns.contains("provider")
            let hasCodexHome = accountColumns.contains("codex_home")
            let hasTokenExpiry = tableColumns(db, "oauth_credentials").contains("token_expires_at")
            // No `access_token IS NOT NULL` filter here (unlike before #123):
            // a tokenless row still needs to be seen so a tokenless
            // non-Anthropic one can be emitted identity-only below, rather
            // than disappearing from both the export and the count.
            //
            // Driven from `accounts` with a LEFT JOIN rather than from
            // `oauth_credentials` inward (#135): a *declared* identity has no
            // credential row at all, so an inner join would drop it and a
            // declaration could never be propagated on to a third host. For
            // Anthropic this changes nothing — a row with no active credential
            // has no token, and a tokenless Anthropic entry is skipped below
            // exactly as it always was.
            let stmt = try db.prepare("""
                SELECT a.email, c.access_token,
                       \(hasAcctProvider ? "a.provider" : "NULL") AS provider,
                       c.refresh_token,
                       \(hasTokenExpiry ? "c.token_expires_at" : "NULL") AS token_expires_at,
                       \(hasCodexHome ? "a.codex_home" : "NULL") AS codex_home,
                       a.account_name, a.id, \(scopeColumn), c.label
                FROM accounts a
                LEFT JOIN oauth_credentials c ON c.account_id = a.id AND c.is_active = 1
                ORDER BY a.sort_order, a.id
            """)

            var lines: [String] = []
            var n = 0
            var credentialed = 0
            var identityOnly = 0
            var containsClaude = false
            var skippedPersonal = Set<String>()
            for row in stmt {
                if AccountScope(stored: row[8] as? String) == .personal {
                    if let id = row[7] as? String { skippedPersonal.insert(id) }
                    continue
                }
                let provider = AccountProvider(stored: row[2] as? String)
                let token = (row[1] as? String).flatMap { $0.isEmpty ? nil : $0 }
                if token == nil && provider == .anthropic {
                    // A tokenless Anthropic row is some other, unrelated
                    // inactive state — silently skipped, exactly as before.
                    continue
                }
                // An identity entry is nothing *but* a name, so a row with no
                // usable one is not worth emitting: `account-N` would be a
                // fabricated join key, and the receiving host would create a
                // placeholder nobody can match to a real account.
                let storedEmail = row[0] as? String
                let label = storedEmail ?? (row[6] as? String) ?? (row[9] as? String)
                let resolvedEmail = provider == .anthropic ? ClaudeSeat.normalizedEmail(storedEmail) : label.flatMap {
                    $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0
                }
                if token == nil && resolvedEmail == nil { continue }
                n += 1
                let email = resolvedEmail ?? (provider == .anthropic ? "" : "account-\(n)")
                lines.append("\(AccountEnv.emailPrefix)\(n)=\(email)")
                if let token = token {
                    credentialed += 1
                    lines.append("ACCOUNT_KEY_\(n)=\(token)")
                    if provider == .anthropic { containsClaude = true }
                } else {
                    identityOnly += 1
                }
                if provider != .anthropic {
                    lines.append("ACCOUNT_PROVIDER_\(n)=\(provider.rawValue)")
                    if let refresh = row[3] as? String, !refresh.isEmpty {
                        lines.append("ACCOUNT_REFRESH_\(n)=\(refresh)")
                    }
                    if let expiresISO = row[4] as? String, !expiresISO.isEmpty {
                        lines.append("ACCOUNT_EXPIRES_\(n)=\(expiresISO)")
                    }
                    // Label only, never the path this was derived from.
                    if let label = Self.codexHomeLabel(row[5] as? String)
                        ?? Self.provisionLabelCandidate(row[6] as? String) {
                        lines.append("ACCOUNT_HOME_LABEL_\(n)=\(label)")
                    }
                }
            }

            guard n > 0 else {
                return skippedPersonal.isEmpty ? nil : ("", 0, 0, skippedPersonal.count)
            }

            if containsClaude {
                lines = lines.map { line in
                    guard line.hasPrefix(AccountEnv.emailPrefix) else { return line }
                    return AccountEnv.seatEmailPrefix + line.dropFirst(AccountEnv.emailPrefix.count)
                }
            }
            let seatNotice = containsClaude ? "# Requires an LLM Monitor version with Claude seat support.\n" : ""
            let header = """
                # LLM Monitor accounts — \(credentialed) account(s)\
                \(identityOnly > 0 ? " + \(identityOnly) Codex identity/identities (no credential)" : "")
                \(seatNotice)# Use Paste Accounts in the app or save as ~/.llm-monitor/accounts.env

                """
            return (header + lines.joined(separator: "\n") + "\n", credentialed, identityOnly, skippedPersonal.count)
        } catch {
            flog.error("exportAccountsEnv failed: \(error.localizedDescription)", category: fcat)
            return nil
        }
    }

    /// The `<label>` half of a `~/.codex-<label>` home directory — the exact
    /// argument `codex provision <label>` takes — or nil for any home that
    /// doesn't follow that convention (the ambient `~/.codex`, or a custom
    /// `--home` path somewhere else entirely).
    ///
    /// **Only the label ever leaves this function.** A home path contains a
    /// username; the label is a name the operator chose, so it is the one part
    /// of a home that is safe to put on a clipboard bound for another machine.
    /// A label that would not survive `parseProvisionArgs` (empty, or
    /// containing a path separator) is rejected rather than emitted.
    nonisolated static func codexHomeLabel(_ home: String?) -> String? {
        guard let home = home?.trimmingCharacters(in: .whitespacesAndNewlines), !home.isEmpty else {
            return nil
        }
        let base = (home as NSString).lastPathComponent
        guard base.hasPrefix(".codex-") else { return nil }
        return provisionLabelCandidate(String(base.dropFirst(".codex-".count)))
    }

    /// A stored display name that is usable as a `codex provision <label>`
    /// argument: non-empty, no path separator, and not an email address (a
    /// row whose `account_name` is just its email carries no label at all).
    nonisolated static func provisionLabelCandidate(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, !value.contains("/"), !looksLikeEmailAddress(value) else { return nil }
        return value
    }

    /// One parsed clipboard/env entry. `provider`/`refreshToken`/
    /// `tokenExpiresAt` are additive (#67): an old-format entry (no
    /// `ACCOUNT_PROVIDER_N` key) parses as `.anthropic` with no refresh
    /// token, exactly as every entry parsed before this format was extended.
    ///
    /// `token` is **optional** as of #135: a Codex identity travels with no
    /// credential at all (`ACCOUNT_EMAIL_N` + `ACCOUNT_PROVIDER_N=openai`,
    /// optionally `ACCOUNT_HOME_LABEL_N`, and no `ACCOUNT_KEY_N`). A keyless
    /// *Anthropic* entry is still meaningless and is dropped at parse time, so
    /// nil here always means "a declared identity", never "a token went
    /// missing".
    // Not private: exercised directly by SelfTest (no network access needed
    // to verify parsing), same pattern as `resolveOpenAIAccountId` below.
    struct ParsedAccountEntry {
        let email: String
        let token: String?
        let provider: AccountProvider
        let refreshToken: String?
        let tokenExpiresAt: Date?
        /// The `codex provision <label>` argument for a declared identity, when
        /// the sending host could derive one. Never a path (#135).
        let homeLabel: String?
    }

    /// Parse env content into ordered entries from ACCOUNT_EMAIL_N or
    /// ACCOUNT_SEAT_EMAIL_N, plus the per-index credential and provider fields.
    /// Gaps in numbering are skipped; order follows the index N.
    ///
    /// An entry with no `ACCOUNT_KEY_N` is kept **only** for a non-Anthropic
    /// provider — that is a declared Codex identity (#135). Everything else
    /// still requires the email/key pair it always did.
    func parseAccountPairs(_ content: String) -> [ParsedAccountEntry] {
        var env: [String: String] = [:]
        for line in AccountEnv.lines(in: content) {
            if let field = AccountEnv.assignment(in: line) { env[field.name] = field.value }
        }

        let emailPrefixes = [AccountEnv.emailPrefix, AccountEnv.seatEmailPrefix]
        let indices = Set(env.keys.compactMap { key -> String? in
            guard let prefix = emailPrefixes.first(where: key.hasPrefix) else { return nil }
            let index = key.dropFirst(prefix.count)
            guard ClaudeTokenFiles.isEnvIndex(String(index)) else { return nil }
            return String(index)
        }).sorted { NaturalSort.compareDigitRuns($0, $1) == .orderedAscending }

        var pairs: [ParsedAccountEntry] = []
        for i in indices {
            guard let field = env["\(AccountEnv.seatEmailPrefix)\(i)"] ?? env["\(AccountEnv.emailPrefix)\(i)"] else {
                continue
            }
            let provider = AccountProvider(stored: env["ACCOUNT_PROVIDER_\(i)"])
            let email = provider == .anthropic ? ClaudeSeat.normalizedEmail(field) ?? "" : field
            guard provider == .anthropic || !email.isEmpty else { continue }
            let token = env["ACCOUNT_KEY_\(i)"].flatMap { $0.isEmpty ? nil : $0 }
            // Keyless is a declared identity, which only exists for a
            // non-Anthropic provider. A keyless Anthropic entry is malformed
            // input and is dropped exactly as it was before #135.
            if token == nil && provider == .anthropic { continue }
            let refreshToken = env["ACCOUNT_REFRESH_\(i)"]
            let tokenExpiresAt = env["ACCOUNT_EXPIRES_\(i)"].flatMap { UsageRecord.parseISO($0) }
            pairs.append(ParsedAccountEntry(
                email: email, token: token, provider: provider,
                refreshToken: refreshToken, tokenExpiresAt: tokenExpiresAt,
                homeLabel: Self.provisionLabelCandidate(env["ACCOUNT_HOME_LABEL_\(i)"])
            ))
        }
        return pairs
    }

    // MARK: - Account List Files (master + local override)

    /// Master account list — the shared source of truth.
    /// Beside the database, like `ranking.json` for the CLIs: for the default
    /// store that is `~/.llm-monitor/accounts.env`, and a `--db` run reads (and,
    /// after a token roll, rewrites) the lists next to *its* database — never the
    /// live ones.
    private var masterAccountsPath: String {
        ((dbPath as NSString).deletingLastPathComponent as NSString).appendingPathComponent("accounts.env")
    }

    /// Local override/additions — never shared; wins over master by email.
    private var localAccountsPath: String {
        ((dbPath as NSString).deletingLastPathComponent as NSString).appendingPathComponent("accounts.local.env")
    }

    /// Read the ordered account entries, applying unambiguous local overrides.
    func accountFileEntries(logCounts: Bool = true) -> [ParsedAccountEntry] {
        let fm = FileManager.default
        func entries(_ path: String, label: String) -> [ParsedAccountEntry] {
            guard fm.fileExists(atPath: path),
                  let content = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
            let pairs = parseAccountPairs(content)
            if logCounts { flog.info("syncFromAccountFiles: \(label) lists \(pairs.count) account(s)", category: fcat) }
            return pairs
        }

        var merged = entries(masterAccountsPath, label: "master")
        let local = entries(localAccountsPath, label: "local")
        let masterIndices = Dictionary(grouping: merged.indices, by: { merged[$0].email })
        let overrides = Dictionary(grouping: local, by: \.email)
        for pair in local {
            // A repeated or absent address cannot identify an override. Let
            // the token's verified org and seat identity resolve each entry.
            if !pair.email.isEmpty, let indices = masterIndices[pair.email], indices.count == 1,
               let index = indices.first, overrides[pair.email]?.count == 1, merged[index].provider == pair.provider {
                merged[index] = pair
            } else {
                merged.append(pair)
            }
        }
        return merged
    }

    /// Load the master account list plus the local override/additions file, merge
    /// them (local overrides master for a matching email and appends new emails),
    /// and additively import each. Accounts already in the DB but absent from the
    /// merged list are left untouched — this never removes accounts.
    ///
    /// **Tokened** entries here are Anthropic-only, unlike
    /// `importFromEnvString`: these are periodic background files, not a
    /// one-shot clipboard/file paste, and the `ACCOUNT_PROVIDER_N` key #67
    /// adds is not expected to appear here. A tokened non-Anthropic entry (if
    /// one ever did appear) is imported via `addAccountWithToken` same as
    /// before — it fails harmlessly (invalid token against the Anthropic API),
    /// matching the pre-#67 behavior for any account this format couldn't
    /// express.
    ///
    /// **Keyless entries are declared Codex identities (#135)** and *are*
    /// honored, because a headless Linux host has no popover to paste into —
    /// these files are its only env-transfer surface, so excluding them would
    /// make the intended set a macOS-only feature. That is safe on an
    /// every-launch cadence for the same reason the rest of this function is:
    /// `declareCodexIdentity` only ever *adds* a placeholder for an identity
    /// that isn't there, and is a no-op once one exists — including after the
    /// identity has been provisioned for real.
    @discardableResult
    func syncFromAccountFiles(includeCodexProfiles: Bool = true) async -> [EnvImportResult] {
        let batch = beginClaudeImport()
        let merged = accountFileEntries()
        let directories = ClaudeTokenFiles.directories()
        let files = ClaudeTokenFiles.scan(directories: directories)
        let conflicts = Self.conflictingClaudeTokens(in: merged, files: files)

        // z.ai keys live in their own chezmoi-managed directory rather than in
        // the account list files; sync them on the same launch cadence.
        let zaiResults = await syncZaiKeyFiles()
        if includeCodexProfiles {
            syncCodexProfiles()
        }

        if merged.isEmpty {
            flog.info("syncFromAccountFiles: no account list files found", category: fcat)
        } else {
            flog.info("syncFromAccountFiles: importing \(merged.count) merged account(s)", category: fcat)
        }

        var results: [EnvImportResult] = []
        for pair in merged {
            // A keyless entry is a declared Codex identity (#135). Honoring it
            // here is what makes the intended set expressible on a **headless
            // Linux host**, which has no popover to paste into — these two
            // files are its only env-transfer surface. Safe on the every-launch
            // cadence precisely because `declareCodexIdentity` is idempotent
            // and non-destructive: it creates a placeholder the first time and
            // is a no-op forever after, including once the identity has been
            // provisioned for real.
            guard let token = pair.token else {
                let (_, error) = declareCodexIdentity(email: pair.email, homeLabel: pair.homeLabel)
                results.append(EnvImportResult(
                    email: pair.email, success: error == nil, error: error,
                    provider: pair.provider, identityOnly: true
                ))
                continue
            }
            let (_, error) = await importClaudeToken(token, email: pair.email, batch: batch, conflicts: conflicts) { key in
                let claims = try currentClaudeFileClaims(for: key, directories: directories)
                guard claims.accounts.contains(where: { entry in
                    entry.provider == pair.provider && entry.email == pair.email
                        && entry.token.map(ClaudeSeat.normalizedToken) == key
                }) else { throw ClaudeSeat.IdentityError.importChanged }
            }
            results.append(EnvImportResult(email: pair.email, success: error == nil, error: error))
        }
        // Rolled Claude tokens (chezmoi / Loom pool) last, so a revoked key
        // still sitting in accounts.env cannot win, and the file is corrected
        // in the same pass.
        return results + zaiResults + (await syncClaudeTokenFiles(files, directories: directories, conflicts: conflicts))
    }

    // MARK: - Save Credential for Account

    func saveCredentialForAccount(
        accountId: String, email: String?, orgName: String?, plan: String,
        accessToken: String, source: String = "token",
        provider: AccountProvider = .anthropic,
        refreshToken: String? = nil, tokenExpiresAt: Date? = nil
    ) {
        guard FileManager.default.fileExists(atPath: dbPath) else { return }
        do {
            try withWriteTransaction { db in
                try saveCredentialForAccount(
                    in: db, accountId: accountId, email: email, orgName: orgName, plan: plan,
                    accessToken: accessToken, source: source, provider: provider,
                    refreshToken: refreshToken, tokenExpiresAt: tokenExpiresAt)
            }
        } catch {
            flog.error("Failed to save credential for account: \(error.localizedDescription)", category: fcat)
        }
    }

    private func saveCredentialForAccount(
        in db: Connection, accountId: String, email: String?, orgName: String?, plan: String,
        accessToken: String, source: String, provider: AccountProvider,
        refreshToken: String?, tokenExpiresAt: Date?
    ) throws {
        let now = ISO8601DateFormatter().string(from: Date())
        let label = orgName ?? email ?? accountId
        let providerValue = provider.rawValue
        let expiryISO = tokenExpiresAt.map { ISO8601DateFormatter().string(from: $0) }

        // When the profile/caller-supplied email is unavailable, fall back to
        // the label itself if it's a well-formed address — an account must
        // never persist indefinitely with email = NULL just because its
        // profile fetch failed (or was never attempted) while the label
        // plainly carries the address (#15).
        let emailLabel = provider == .anthropic && orgName == nil ? ClaudeSeat.org(of: label) : label
        let resolvedEmail = email ?? (looksLikeEmailAddress(emailLabel) ? emailLabel : nil)

        // Upsert account — never overwrite account_name (user may have renamed)
        try db.run("""
            INSERT INTO accounts (id, account_name, email, plan, last_updated, sort_order, provider)
            VALUES (?, ?, ?, ?, ?, COALESCE((SELECT MAX(sort_order) + 1 FROM accounts), 0), ?)
            ON CONFLICT(id) DO UPDATE SET
                email = COALESCE(excluded.email, accounts.email),
                plan = COALESCE(excluded.plan, accounts.plan),
                last_updated = excluded.last_updated,
                provider = excluded.provider
        """, accountId, label, resolvedEmail, plan, now, providerValue)

        // Look for existing credential for THIS account
        let existingCred = try db.scalar(
            "SELECT id FROM oauth_credentials WHERE account_id = ? LIMIT 1",
            accountId
        ) as? Int64
        let existingToken = try db.scalar(
            "SELECT access_token FROM oauth_credentials WHERE account_id = ? LIMIT 1",
            accountId
        ) as? String

        if let credId = existingCred {
            // Only stamp token_rolled_at when the token value actually changes,
            // so the periodic .env re-sync (same token) doesn't reset the clock.
            let tokenChanged = existingToken != accessToken
            if tokenChanged {
                try ClaudeSeat.rememberRetiredCredential(credId, in: db)
                try db.run("""
                    UPDATE oauth_credentials SET
                        access_token = ?, source = ?, provider = ?,
                        refresh_token = COALESCE(?, refresh_token),
                        token_expires_at = ?,
                        is_active = 1, updated_at = ?, token_rolled_at = ?,
                        last_error = NULL
                    WHERE id = ?
                """, accessToken, source, providerValue, refreshToken, expiryISO, now, now, credId)
                flog.info("Rolled credential for account \(accountId)", category: fcat)
            } else {
                try db.run("""
                    UPDATE oauth_credentials SET
                        source = ?, provider = ?, is_active = 1, updated_at = ?
                    WHERE id = ?
                """, source, providerValue, now, credId)
                flog.info("Updated credential for account \(accountId)", category: fcat)
            }
        } else {
            try db.run("""
                INSERT INTO oauth_credentials (
                    account_id, label, source, provider,
                    access_token, refresh_token, token_expires_at,
                    is_active, created_at, updated_at, token_rolled_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?)
            """, accountId, label, source, providerValue,
                 accessToken, refreshToken, expiryISO, now, now, now)
            flog.info("Created new credential for account \(accountId)", category: fcat)
        }
    }

    // MARK: - Database Operations

    /// Every credential the poll loop should visit this cycle.
    ///
    /// **This is the only enumeration `pollAll` / `pollDue` / `probeFableDue`
    /// use**, so anything absent here silently never updates. Two shapes
    /// qualify:
    ///
    /// 1. A row with a stored `access_token` — every account before #103.
    /// 2. A **token-free** row whose account has a registered `codex_home`
    ///    (`llm-monitor codex add --home`). Registering an account by its
    ///    home deliberately never reads or stores a token, so its credential row
    ///    carries `access_token = NULL` and, by convention, `source =
    ///    'codex-home'`; without this clause it would register fine, list fine,
    ///    and never poll.
    ///
    /// **Clause 2 keys on `accounts.codex_home`, not on `source`** (#194). The
    /// `'codex-home'` label is a descriptive tag written by
    /// `saveCodexHomeAccount`, never an input to this test — a row registered by
    /// home polls whatever its `source` says, and a legacy `source = 'codex'`
    /// row polls too whenever it still carries a token. Anyone diagnosing a
    /// stale OpenAI account from `source` alone is reading the wrong column.
    ///
    /// Clause 2 is written as narrowly as it can be — `provider = 'openai'` and
    /// a non-NULL `codex_home` — rather than relaxing the token predicate for
    /// all OpenAI rows, so a token-less row from any *other* source (e.g. an
    /// `accounts import` bundle exported from a host that had a home) is not
    /// resurrected into the poll set on a host where it has no home to read.
    ///
    /// The cost of that narrowness is a row that satisfies **neither** clause
    /// and therefore never reaches `pollOpenAI` at all — so no status, no
    /// error, and no log line is ever written for it. That is a real, reachable
    /// state (#123's migration nulls every stored OpenAI token, stranding any
    /// account added by token paste that has no home), which is why
    /// `strandedCodexCredentials` / `reportStrandedCodexIdentities` exist:
    /// this enumeration stays exactly as narrow as it is, and a *separate*
    /// pass reports the rows it deliberately drops.
    func loadActiveCredentials() -> [OAuthCredential] {
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        do {
            let db = try openDatabase(dbPath, readonly: true)
            var credentials: [OAuthCredential] = []

            // The migrated columns are selected only when present, so a
            // database opened before the migration ran still loads (every row
            // then resolves to the Anthropic fallback with no registered home).
            let columns = tableColumns(db, "oauth_credentials")
            let hasProvider = columns.contains("provider")
            let hasTokenExpiry = columns.contains("token_expires_at")
            let accountColumns = tableColumns(db, "accounts")
            let hasCodexHome = accountColumns.contains("codex_home")
            let hasCodexHomeMode = accountColumns.contains("codex_home_mode")
            let accountProvider = accountColumns.contains("provider")
                ? "COALESCE(a.provider, 'anthropic')" : "'anthropic'"
            let homeRegistered = hasCodexHome
                ? "(a.codex_home IS NOT NULL AND TRIM(a.codex_home) != '' AND \(accountProvider) = 'openai')"
                : "0"
            let stmt = try db.prepare("""
                SELECT c.id, c.account_id, c.label, c.source,
                       c.access_token, c.refresh_token, c.expires_at,
                       c.subscription_type, c.rate_limit_tier, c.is_active,
                       \(hasProvider ? "c.provider" : "NULL"),
                       \(hasTokenExpiry ? "c.token_expires_at" : "NULL"),
                       \(hasCodexHome ? "a.codex_home" : "NULL"),
                       \(hasCodexHomeMode ? "a.codex_home_mode" : "NULL")
                FROM oauth_credentials c
                LEFT JOIN accounts a ON a.id = c.account_id
                WHERE c.is_active = 1
                  AND ((c.access_token IS NOT NULL AND TRIM(c.access_token) != '') OR \(homeRegistered))
            """)

            for row in stmt {
                credentials.append(OAuthCredential(
                    id: row[0] as? Int64,
                    accountId: row[1] as? String,
                    provider: AccountProvider(stored: row[10] as? String),
                    label: (row[2] as? String) ?? "Unknown",
                    source: (row[3] as? String) ?? "token",
                    accessToken: row[4] as? String,
                    refreshToken: row[5] as? String,
                    expiresAt: row[6] as? Int64,
                    tokenExpiresAt: UsageRecord.parseISO(row[11] as? String),
                    subscriptionType: row[7] as? String,
                    rateLimitTier: row[8] as? String,
                    isActive: (row[9] as? Int64 ?? 1) == 1,
                    codexHome: (row[12] as? String).flatMap { $0.isEmpty ? nil : $0 },
                    codexHomeMode: (row[13] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ))
            }

            return credentials
        } catch {
            flog.error("Failed to load credentials: \(error.localizedDescription)", category: fcat)
            return []
        }
    }

    // MARK: - Stranded Codex identities (#194)

    /// What a stranded row's status should say. One literal, because the
    /// popover hover, `debug.log`, and `oauth_credentials.last_error` must not
    /// name this condition three different ways — and because `SelfTest` pins
    /// it. Carries no home path (there is none by construction) and no
    /// identity, so it is safe to log and to persist.
    nonisolated static let strandedCodexMessage =
        "No pollable Codex credential on this host: this account has no stored token and "
        + "no registered CODEX_HOME, so its usage stopped updating. Re-register it with "
        + "`llm-monitor codex add --home <path>` (or `llm-monitor codex provision <label>`)."

    /// What to tell someone whose freshly-imported account cannot survive the
    /// next launch (#194). Printed by `codex import`; the popover no longer
    /// offers a credential import (#226 replaced it with CODEX_HOME
    /// registration, which stores nothing and so cannot strand).
    nonisolated static let importWillStrandWarning =
        "This host has more than one OpenAI account and none of them is registered to a "
        + "CODEX_HOME of its own, so no Codex home can speak for this one. Its stored token is "
        + "cleared on the next launch (this app keeps no OpenAI credential) and it will then "
        + "stop updating. Register a home for it: `llm-monitor codex add --home <path>`."

    /// Whether the account just imported will be stranded once its stored token
    /// is cleared — i.e. no home may speak for it.
    ///
    /// That is exactly `resolveCodexHome`'s `.ambiguous`, asked of the shared
    /// rule rather than re-deriving "which home?" a second way. Called right
    /// after an import, while the token still exists, so the warning lands
    /// while the operator is at the keyboard rather than a fortnight later when
    /// the chart flatlines.
    func importWillStrand(accountId: String) -> Bool {
        let registered = codexAccounts().first { $0.accountId == accountId }?.codexHome
        if case .ambiguous = Self.resolveCodexHome(
            registered: registered, openAIAccountCount: openAIAccountCount()
        ) { return true }
        return false
    }

    /// Every OpenAI credential row `loadActiveCredentials` deliberately drops
    /// **and** that this host has a usage reading for — i.e. the rows for which
    /// `isStrandedCodexIdentity` is true.
    ///
    /// Deliberately *not* folded into `loadActiveCredentials`: these rows must
    /// stay out of the poll set (there is nothing on this host to poll them
    /// with, and #104 rules out reviving a stored credential). They only need a
    /// voice, which is what `reportStrandedCodexIdentities` gives them.
    ///
    /// The predicate is the same shared SQL every other absent/stranded surface
    /// uses (`storedTokenCountSQL`, #169) so the two states can never overlap or
    /// leave a gap between them. A *missing* `usage_history` table degrades to
    /// "no reading", i.e. nothing is reported — the opposite direction from
    /// `openAIAccountCount`'s degradation, and correct for the same reason each
    /// is: this pass fails closed toward staying silent, while that count fails
    /// closed toward withholding the ambient home.
    func strandedCodexCredentials() -> [OAuthCredential] {
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        do {
            let db = try openDatabase(dbPath, readonly: true)
            let accountColumns = tableColumns(db, "accounts")
            let credentialColumns = tableColumns(db, "oauth_credentials")
            // Nothing to strand on a database old enough to predate providers.
            guard accountColumns.contains("provider"), !credentialColumns.isEmpty else { return [] }

            let homeRegistered = accountColumns.contains("codex_home")
                ? "(a.codex_home IS NOT NULL AND TRIM(a.codex_home) != '')"
                : "0"
            let hasLocalReading = tableColumns(db, "usage_history").isEmpty
                ? "0"
                : "EXISTS (SELECT 1 FROM usage_history u WHERE u.account_id = a.id)"
            let storedToken = storedTokenCountSQL(accountRef: "a.id")

            let stmt = try db.prepare("""
                SELECT c.id, c.account_id, c.label, c.source
                FROM oauth_credentials c
                JOIN accounts a ON a.id = c.account_id
                WHERE c.is_active = 1
                  AND COALESCE(a.provider, 'anthropic') = 'openai'
                  AND NOT \(homeRegistered)
                  AND \(storedToken) = 0
                  AND \(hasLocalReading)
            """)

            return stmt.map { row in
                // Every credential field this row could carry is genuinely
                // absent — that absence *is* the condition being reported.
                OAuthCredential(
                    id: row[0] as? Int64,
                    accountId: row[1] as? String,
                    provider: .openai,
                    label: (row[2] as? String) ?? "Unknown",
                    source: (row[3] as? String) ?? "token",
                    accessToken: nil,
                    refreshToken: nil,
                    expiresAt: nil,
                    tokenExpiresAt: nil,
                    subscriptionType: nil,
                    rateLimitTier: nil,
                    isActive: true,
                    codexHome: nil
                )
            }
        } catch {
            flog.error("strandedCodexCredentials failed: \(error.localizedDescription)", category: fcat)
            return []
        }
    }

    /// Credentials already told once that they are stranded. A stranded row is
    /// an indefinite steady state, not a transient, so the log line and the
    /// persisted `last_error` are written once per process rather than every
    /// poll interval — the same dedupe discipline as
    /// `loggedAmbiguousCodexHome` / `loggedCodexCapabilityGap`.
    private var loggedStrandedCodexIdentity: Set<Int64> = []

    /// `CredentialMissingError`s already logged this process, keyed
    /// `"<credential id>:<reason>"` so a changed reason logs again. Same
    /// once-per-process discipline: a missing credential is a steady state, and
    /// a headless host's `debug.log` is its only window onto it.
    private var loggedMissingCredential: Set<String> = []

    /// Give the rows `loadActiveCredentials` drops an honest status.
    ///
    /// Called from `pollAll`/`pollDue` beside that enumeration, because those
    /// are exactly the moments the host decides what it *can* poll — reporting
    /// what it cannot belongs in the same breath. The in-memory status is
    /// refreshed every cycle (cheap, and it re-arms after a row is repaired and
    /// then broken again); only the log line and the `last_error` write are
    /// deduped.
    ///
    /// `last_poll_at` is deliberately left alone: nothing polled this account,
    /// and bumping it would make the cause-independent staleness backstop
    /// (#148) report the row as fresh — the diagnostic would erase the symptom
    /// it exists to explain.
    func reportStrandedCodexIdentities() {
        for credential in strandedCodexCredentials() {
            updateCredentialStatus(credential, status: .missing, error: Self.strandedCodexMessage)
            guard let id = credential.id, loggedStrandedCodexIdentity.insert(id).inserted else { continue }
            flog.warning("\(credential.label): \(Self.strandedCodexMessage)", category: fcat)
            persistCredentialError(id: id, error: Self.strandedCodexMessage)
        }
    }

    /// Record a diagnostic against a credential row **without** claiming it was
    /// polled. `updateCredentialLastPoll` writes `last_poll_at` alongside
    /// `last_error`; a row nothing polled must not get that timestamp — nor a
    /// row whose poll *failed*, since a fresh `last_poll_at` would make the
    /// staleness backstop (#148) read it as current. A repeat of the stored
    /// error is a no-op, so a dead credential does not rewrite its row on every
    /// cycle.
    ///
    /// A stored 401 (`ProviderAPIError.unauthorizedMessage`) is never replaced
    /// by any other diagnostic. A revoked token whose next poll merely fails to
    /// connect (a 5xx, a laptop waking offline) proves nothing about the
    /// credential, and overwriting the marker would export the dead row as
    /// `available` for that cycle. Only a successful poll
    /// (`updateCredentialLastPoll`) or a token roll clears it.
    private func persistCredentialError(id: Int64, error: String) {
        guard FileManager.default.fileExists(atPath: dbPath) else { return }
        do {
            let db = try openDatabase(dbPath)
            try persistCredentialError(in: db, id: id, error: error)
        } catch {
            flog.error("Failed to record credential diagnostic: \(error.localizedDescription)", category: fcat)
        }
    }

    private func persistCredentialError(in db: Connection, id: Int64?, error: String) throws {
        let now = ISO8601DateFormatter().string(from: Date())
        let marker = ProviderAPIError.unauthorizedMessage
        try db.run("""
            UPDATE oauth_credentials SET last_error = ?, updated_at = ?
            WHERE id = ? AND last_error IS NOT ? AND (? = ? OR last_error IS NOT ?)
            """, error, now, id, error, error, marker, marker)
    }

    // MARK: - Token Rolling Support

    func claudeRollSelection(for accountId: String) -> ClaudeSeat.Selection? {
        guard let db = try? openDatabase(dbPath, readonly: true) else { return nil }
        return try? ClaudeSeat.selections(in: db, accountId: accountId)[accountId]
    }

    /// The active access token currently stored for an account, if any.
    func currentToken(for accountId: String) -> String? {
        loadActiveCredentials().first { $0.accountId == accountId }?.accessToken
    }

    /// When this account's token was last set/rolled (token value last changed),
    /// or nil if unknown (older credential written before we tracked this).
    func tokenRolledAt(for accountId: String) -> Date? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return nil }
        do {
            let db = try openDatabase(dbPath, readonly: true)
            guard let iso = try db.scalar(
                "SELECT token_rolled_at FROM oauth_credentials WHERE account_id = ? AND token_rolled_at IS NOT NULL LIMIT 1",
                accountId
            ) as? String else { return nil }
            return ISO8601DateFormatter().date(from: iso)
        } catch {
            flog.error("tokenRolledAt failed: \(error.localizedDescription)", category: fcat)
            return nil
        }
    }

    /// Ping a token to see whether it has been revoked. Returns `true` if the API
    /// rejects it with 401 (dead), `false` if it still authenticates (200/429),
    /// and `nil` if the check itself failed (network/other) so the caller can say
    /// "couldn't verify" rather than claim success. A depleted-but-valid account
    /// answers 429, which correctly reads as "still alive."
    func verifyTokenRevoked(_ token: String) async -> Bool? {
        do {
            _ = try await apiClient.pingToken(accessToken: token)
            return false  // 200/429 → still valid
        } catch AnthropicAPIError.unauthorized {
            return true   // 401 → revoked
        } catch let error as AnthropicAPIError where error.isTransient {
            return nil    // network/5xx → indeterminate
        } catch {
            return nil
        }
    }

    // MARK: - Deactivate Credential

    func deactivateCredential(_ credential: OAuthCredential) {
        guard let credId = credential.id,
              FileManager.default.fileExists(atPath: dbPath) else { return }
        do {
            let db = try openDatabase(dbPath)
            let now = ISO8601DateFormatter().string(from: Date())
            try db.run(
                "UPDATE oauth_credentials SET is_active = 0, updated_at = ? WHERE id = ?",
                now, credId
            )
            flog.info("Deactivated credential \(credential.label)", category: fcat)
        } catch {
            flog.error("Failed to deactivate credential: \(error.localizedDescription)", category: fcat)
        }
    }

    // MARK: - Polling (each account once per interval, staggered)

    /// How often each account should be polled (seconds). Headless mode may
    /// override this via --interval; the app keeps the default.
    var pollInterval: TimeInterval = 600  // 10 minutes

    /// A credential can keep its ID when registration switches its source to
    /// profile snapshots. Only a poll in the same mode counts toward its interval.
    private var lastPolls: [Int64: (time: Date, snapshotOnly: Bool)] = [:]

    private var settledCodexProfiles: Set<CodexProfiles.RootEntry> = []
    private var skippedCodexEntries: Set<CodexProfiles.RootEntry> = []
    private var codexRootModificationTime: timespec?

    /// How often to probe the Fable tier per account (seconds). Independent of the
    /// Haiku poll — a few times an hour is enough to track Fable availability/usage
    /// without spending meaningful Fable quota.
    private let fableProbeInterval: TimeInterval = 1200  // 20 minutes → ~3×/hour
    private let fableProbeModel = "claude-fable-5"
    private var lastFableProbeTimes: [Int64: Date] = [:]

    /// Poll all accounts (startup and manual refresh). Staggers next-poll times
    /// by spacing sequential calls so they naturally spread out.
    func pollAll() async {
        let credentials = loadActiveCredentials()
        // Report what this host *cannot* poll in the same breath as deciding
        // what it can (#194) — before the early return, because a host whose
        // only OpenAI accounts are stranded has no active credentials at all
        // and would otherwise be the one host that never hears about it.
        reportStrandedCodexIdentities()
        guard !credentials.isEmpty else {
            flog.info("pollAll: no active credentials", category: fcat)
            return
        }
        flog.info("pollAll: polling \(credentials.count) credential(s)", category: fcat)
        // Warmed before the loop so every snapshot-mode row in this pass reads
        // the same report, rather than one probe per account (#230).
        await refreshLoomCodexLiveReadings(for: credentials)
        // And the peers fetched once per cycle too, not once per account (#320).
        await refreshCodexPeerReadings(for: credentials)
        await refreshCodexQuotaContainerReadings(for: credentials)

        for credential in credentials {
            await pollWithRetry(credential)
            if let credId = credential.id {
                lastPolls[credId] = (Date(), credential.isCodexSnapshotOnly)
            }
        }
    }

    /// Poll any accounts whose poll interval has elapsed. Returns count of accounts polled.
    func pollDue(environment: [String: String] = ProcessInfo.processInfo.environment) async -> Int {
        // A token rolled while the app runs is picked up within one tick; an
        // unchanged token file costs a file read and no network call.
        await syncClaudeTokenFiles(directories: ClaudeTokenFiles.directories(environment: environment))
        // Likewise a Loom Codex profile directory that appeared since the last
        // tick (#368) — an unchanged root costs one directory listing. Runs
        // before `loadActiveCredentials` so the new row joins the poll set on
        // the tick that discovers it.
        discoverCodexProfiles(root: CodexProfiles.root(environment: environment))
        let credentials = loadActiveCredentials()
        reportStrandedCodexIdentities()
        guard !credentials.isEmpty else { return 0 }
        // Self-throttling on its own cadence, so calling it every tick is cheap
        // when it is not due (#230).
        await refreshLoomCodexLiveReadings(for: credentials, environment: environment)
        await refreshCodexPeerReadings(for: credentials, environment: environment)
        await refreshCodexQuotaContainerReadings(for: credentials, environment: environment)

        let now = Date()
        var polled = 0

        for credential in credentials {
            guard let credId = credential.id else { continue }
            if let last = lastPolls[credId], last.snapshotOnly == credential.isCodexSnapshotOnly,
               now.timeIntervalSince(last.time) < pollInterval { continue }
            await pollWithRetry(credential)
            lastPolls[credId] = (Date(), credential.isCodexSnapshotOnly)
            polled += 1
        }

        return polled
    }

    /// Probe the Fable tier for any account whose Fable-probe interval has elapsed,
    /// archiving whatever the API returns (a headerless 429 today; real Fable
    /// rate-limit data once extra-usage credits are enabled). Returns count probed.
    func probeFableDue() async -> Int {
        let credentials = loadActiveCredentials()
        guard !credentials.isEmpty else { return 0 }

        let now = Date()
        var probed = 0

        for credential in credentials {
            // Fable is an Anthropic premium tier; other providers expose their
            // per-model sub-limits in the usage response itself.
            guard credential.provider == .anthropic else { continue }
            guard let id = credential.id, let accountId = credential.accountId,
                  let token = credential.accessToken else { continue }
            let last = lastFableProbeTimes[id]
            guard last == nil || now.timeIntervalSince(last!) >= fableProbeInterval else { continue }

            probed += 1
            let (status, headers) = await apiClient.rawProbe(accessToken: token, model: fableProbeModel)
            if status > 0 {
                do {
                    let archived = try withCurrentClaudeCredential(credential) { db in
                        try archiveSnapshot(in: db, accountId: accountId, probeModel: "fable",
                                            httpStatus: status, headers: headers)
                    }
                    guard archived else { continue }
                    flog.info("Fable probe \(status) — org: \(accountId.prefix(8))... (\(headers.count) header(s))", category: fcat)
                } catch {
                    flog.error("Failed to archive Fable snapshot: \(error.localizedDescription)", category: fcat)
                }
            }
            lastFableProbeTimes[id] = Date()
        }

        return probed
    }

    // MARK: - Transcript token ingest (#197)

    /// How often the Claude Code transcript importer runs, in seconds.
    /// Deliberately an order of magnitude slower than the usage poll: the
    /// usage poll asks an API "how much quota is left *now*", which is only
    /// useful fresh, whereas token counters are a historical series whose
    /// consumers (quota calibration, #196) look at hours and days. The scan
    /// also costs a stat per transcript across a five-figure tree, which is
    /// not something to repeat every ten minutes for data nobody reads that
    /// often.
    var tokenSyncInterval: TimeInterval = 3600  // 1 hour

    private var lastTokenSync: Date?
    /// A host without Claude Code installed has no transcript tree at all.
    /// That is a normal steady state, not a fault, so it is said once per
    /// process instead of every cycle.
    private var reportedMissingTranscriptRoot = false

    /// Import transcript token counters if the (slow) ingest cadence has
    /// elapsed. Returns the run's stats, or nil when it was not due or the
    /// run failed. Call it from the same loop that polls usage — it is cheap
    /// when not due, and self-throttling when it is.
    ///
    /// The import itself runs on a detached task: it is filesystem- and
    /// SQLite-bound and can take seconds on a cold host, which is exactly the
    /// kind of work that must not sit on the main actor behind a UI. Only
    /// `Sendable` values cross the boundary (a path in, counters out).
    @discardableResult
    func syncTranscriptTokensIfDue(force: Bool = false) async -> TranscriptImporter.ImportStats? {
        let now = Date()
        if !force, let last = lastTokenSync, now.timeIntervalSince(last) < tokenSyncInterval {
            return nil
        }
        // Stamped before the run, not after: a failing or slow import must not
        // turn into a hot loop that retries on every 30-second tick.
        lastTokenSync = now

        let path = dbPath
        do {
            let stats = try await Task.detached(priority: .utility) {
                try TranscriptImporter.sync(dbPath: path)
            }.value
            flog.info("Transcript token ingest — \(stats.summary)", category: fcat)
            return stats
        } catch let error as TranscriptImporter.ImportError {
            if case .rootMissing = error {
                if !reportedMissingTranscriptRoot {
                    reportedMissingTranscriptRoot = true
                    flog.info("Transcript token ingest: \(error)", category: fcat)
                }
                return nil
            }
            flog.warning("Transcript token ingest failed: \(error)", category: fcat)
            return nil
        } catch {
            // Redacted because a SQLite open failure can quote the database
            // path, and that path names a user.
            flog.warning(
                "Transcript token ingest failed: \(TranscriptImporter.redactPath("\(error)"))",
                category: fcat)
            return nil
        }
    }

    /// How often the daily quota-calibration series is recomputed, in seconds.
    ///
    /// Matches the transcript ingest cadence rather than the usage poll's: the
    /// series is bucketed per UTC *day*, so recomputing it more often than its
    /// slowest input refreshes would just rewrite identical rows.
    var calibrationInterval: TimeInterval = 3600  // 1 hour

    private var lastCalibration: Date?

    /// Recompute the trailing quota-calibration window if its (slow) cadence
    /// has elapsed. Returns the run's result, or nil when it was not due or the
    /// run failed.
    ///
    /// Deliberately **not** folded into `syncTranscriptTokensIfDue`: the points
    /// half of the series comes from `usage_history`, which this poller writes
    /// on every cycle whether or not a transcript tree exists at all. A host
    /// without Claude Code installed still has a meaningful points series, and
    /// gating its calibration on a transcript import that can never succeed
    /// there would leave the table permanently empty — the exact complaint
    /// #196 was filed about.
    ///
    /// Runs on a detached task for the same reason the importer does: it is
    /// SQLite-bound work measured in hundreds of milliseconds on a fleet-sized
    /// history, which must not sit on the main actor behind a UI.
    @discardableResult
    func recomputeQuotaCalibrationIfDue(force: Bool = false) async -> QuotaCalibration.RecomputeResult? {
        let now = Date()
        if !force, let last = lastCalibration, now.timeIntervalSince(last) < calibrationInterval {
            return nil
        }
        // Stamped before the run, not after — a slow or failing recompute must
        // not become a hot loop (same rule as the transcript ingest above).
        lastCalibration = now

        let path = dbPath
        do {
            let result = try await Task.detached(priority: .utility) {
                try QuotaCalibration.recompute(dbPath: path)
            }.value
            flog.info("Quota calibration — \(result.summary)", category: fcat)
            evaluateCalibrationAlerts(dbPath: path)
            return result
        } catch let error as QuotaCalibration.CalibrationError {
            // A host that has never launched the app has no database yet; that
            // is a normal cold-start state, not a fault worth a warning.
            if case .databaseMissing = error { return nil }
            flog.warning("Quota calibration failed: \(error)", category: fcat)
            return nil
        } catch {
            flog.warning(
                "Quota calibration failed: \(QuotaCalibration.redactPath("\(error)"))",
                category: fcat)
            return nil
        }
    }

    /// How many days of pool history to read back for step-change alert
    /// evaluation (#199). Must cover at least `recentWindowDays +
    /// baselineWindowDays` (3 + 14 by default); the extra slack absorbs a host
    /// that has not calibrated in a while, so its first post-restart baseline
    /// isn't needlessly starved of days.
    private static let calibrationAlertLookbackDays = 30

    /// How many days a detected step-change alert (#199) stays "current" for
    /// the popover footer notice, counted from the alert's own day. Roughly a
    /// work week: long enough that a notice checked once a day is never
    /// missed, short enough that a months-old, long-resolved regime does not
    /// sit there forever.
    private static let calibrationAlertVisibilityDays = 7

    /// Every step-change alert (#199) found in the last
    /// `calibrationAlertLookbackDays` of pool history, oldest first. Read by
    /// the popover footer notice (`hasActiveCalibrationAlert`) and by `SelfTest`;
    /// headless mode never reads it — see `evaluateCalibrationAlerts`, which
    /// logs unconditionally and is the entire alert surface there.
    @Published private(set) var calibrationAlerts: [QuotaCalibration.StepChangeAlert] = []

    /// The day of the last alert this poller has already logged, so an
    /// unchanged alert found on every subsequent hourly recompute is not
    /// re-logged forever.
    private var lastLoggedCalibrationAlertDay: String?

    /// Whether the most recently detected step-change alert (#199) is still
    /// "current" enough to show the popover footer notice — see
    /// `calibrationAlertVisibilityDays`.
    var hasActiveCalibrationAlert: Bool {
        guard let latest = calibrationAlerts.last,
              let alertDay = QuotaCalibration.parseUTCDay(latest.day) else { return false }
        let ageDays = Date().timeIntervalSince(alertDay) / 86_400
        return ageDays <= Double(Self.calibrationAlertVisibilityDays)
    }

    /// Re-evaluates the pool-wide step-change alert rule against the
    /// accumulated calibration history and logs any newly-found alert.
    ///
    /// This is the **entire** alert surface in headless mode (#199): headless
    /// has no UI to render a notice into, so the log line this writes is the
    /// only place the alert is ever surfaced there. On macOS, `main.swift`
    /// additionally reads `calibrationAlerts`/`hasActiveCalibrationAlert` from
    /// the same state to render the popover footer notice — one evaluation, two
    /// presentations.
    ///
    /// Called after a successful `recompute`; a failure here is logged and
    /// swallowed rather than propagated, since the calibration table itself
    /// was already written successfully by the caller.
    private func evaluateCalibrationAlerts(dbPath: String) {
        do {
            let poolRows = try QuotaCalibration.loadSeries(
                dbPath: dbPath, days: Self.calibrationAlertLookbackDays, scope: .pool)
            let alerts = QuotaCalibration.evaluateStepChangeAlerts(poolRows: poolRows)
            calibrationAlerts = alerts
            if let latest = alerts.last, latest.day != lastLoggedCalibrationAlertDay {
                lastLoggedCalibrationAlertDay = latest.day
                flog.warning(
                    "Quota calibration step-change alert: pool tokens/point on \(latest.day) fell to "
                        + "\(String(format: "%.2f", latest.ratio))x its trailing baseline "
                        + "(\(String(format: "%.1f", latest.recentTokensPerPoint)) vs. baseline "
                        + "\(String(format: "%.1f", latest.baselineTokensPerPoint)))",
                    category: fcat)
            }
        } catch {
            flog.warning(
                "Quota calibration alert evaluation failed: \(QuotaCalibration.redactPath("\(error)"))",
                category: fcat)
        }
    }

    private func pollWithRetry(_ credential: OAuthCredential, maxRetries: Int = 2) async {
        var retryDelay: UInt64 = 2_000_000_000

        for attempt in 0...maxRetries {
            do {
                try await pollSingle(credential)
                return
            } catch let error as AnthropicAPIError where error.isTransient && attempt < maxRetries {
                flog.warning("Transient error polling \(credential.label) (attempt \(attempt + 1)): \(error.localizedDescription)", category: fcat)
                updateCredentialStatus(credential, status: .refreshing, error: "Retrying...")
                try? await Task.sleep(nanoseconds: retryDelay)
                retryDelay *= 2
            } catch {
                recordPollFailure(credential, error: error)
                return
            }
        }
    }

    /// A poll's final (non-retried) failure. The in-memory status alone dies
    /// with the process, and `ranking.json` reads a stored 401 as `blocked`, so
    /// the message is persisted too: before this a revoked token kept
    /// exporting `available` with frozen utilization while `last_error` stayed
    /// blank. The next successful poll clears it (`updateCredentialLastPoll`),
    /// as does rolling the token. Synchronous and internal (not private) so
    /// `selftest` can drive every branch without a network round-trip.
    func recordPollFailure(_ credential: OAuthCredential, error: Error) {
        // The refresh path already recorded the expired credential's status.
        if error is CredentialExpiredError { return }
        let missing = error as? CredentialMissingError
        let message = missing?.reason ?? error.localizedDescription
        if credential.provider == .anthropic {
            do {
                let current = try withCurrentClaudeCredential(credential) { db in
                    try persistCredentialError(in: db, id: credential.id, error: message)
                }
                guard current else { return }
            } catch {
                flog.error("Failed to record Claude poll failure: \(error.localizedDescription)", category: fcat)
                return
            }
        } else if let id = credential.id {
            persistCredentialError(id: id, error: message)
        }

        if let missing {
            // The throwing site already set `.missing` and its message in
            // memory; persist that message, never the 401 marker.
            if loggedMissingCredential.insert("\(credential.id ?? -1):\(missing.reason)").inserted {
                flog.warning("Cannot poll \(credential.label): \(missing.reason)", category: fcat)
            }
        } else {
            let status: TokenStatus
            if case ProviderAPIError.unauthorized = error { status = .revoked } else { status = .error }
            flog.error("Poll failed for \(credential.label): \(message)", category: fcat)
            updateCredentialStatus(credential, status: status, error: message)
        }
    }

    private func pollSingle(_ credential: OAuthCredential) async throws {
        switch credential.provider {
        case .anthropic:
            try await pollAnthropic(credential)
        case .openai:
            try await pollOpenAI(credential)
        case .zai:
            try await pollZai(credential)
        }
    }

    /// Read one z.ai Coding Plan key's quota. A z.ai key is a static API key
    /// (no refresh, no expiry), so this is the Anthropic shape: the stored
    /// key is the whole credential.
    private func pollZai(_ credential: OAuthCredential) async throws {
        guard let key = credential.accessToken, !key.isEmpty else {
            updateCredentialStatus(credential, status: .missing, error: "No API key")
            throw CredentialMissingError(reason: "No API key")
        }
        guard let accountId = credential.accountId, !accountId.isEmpty else {
            flog.warning("Credential \(credential.label) has no account_id", category: fcat)
            return
        }

        let snapshot = try await zaiClient.fetchUsage(apiKey: key, accountKey: accountId)
        writeSnapshotToDB(accountId: accountId, snapshot: snapshot)
        updateCredentialLastPoll(credential, error: nil)
        updateCredentialStatus(credential, status: .valid, error: nil)
        lastError = nil
    }

    /// Account IDs can be reused after deletion, and a rotation keeps the
    /// credential row ID. Check both identities and the token under the write lock.
    private func withCurrentClaudeCredential(
        _ credential: OAuthCredential, _ write: (Connection) throws -> Void
    ) throws -> Bool {
        try withWriteTransaction { db in
            guard try db.scalar("""
                SELECT 1 FROM oauth_credentials c JOIN accounts a ON a.id = c.account_id
                WHERE c.id = ? AND c.account_id = ? AND c.access_token = ? AND c.is_active = 1
                """, credential.id, credential.accountId, credential.accessToken) != nil else { return false }
            try write(db)
            return true
        }
    }

    private func pollAnthropic(_ credential: OAuthCredential) async throws {
        guard let token = credential.accessToken else {
            updateCredentialStatus(credential, status: .missing, error: "No access token")
            throw CredentialMissingError(reason: "No access token")
        }

        let ping = try await apiClient.pingToken(accessToken: token)

        guard let accountId = credential.accountId, !accountId.isEmpty else {
            flog.warning("Credential \(credential.label) has no account_id", category: fcat)
            return
        }

        // A Claude row is keyed on the org its token reports. A mismatch means
        // either the row's id is wrong or the token belongs to another account;
        // both used to be written here silently under the row's id (agent-18
        // in the 2026-09-26 roll). Flag it instead of attributing the reading.
        let drift = Self.claudeOrgDriftMessage(rowId: accountId, reportedOrg: ping.organizationId)
        let current = try withCurrentClaudeCredential(credential) { db in
            if let drift {
                try persistCredentialError(in: db, id: credential.id, error: drift)
            } else {
                try writePing(in: db, accountId: accountId, ping: ping)
                try updateCredentialLastPoll(in: db, credential: credential, error: nil)
            }
        }
        guard current else { return }
        if let message = drift {
            if claudeDriftReported.insert(accountId).inserted {
                flog.warning("\(credential.label): \(message)", category: fcat)
            }
            updateCredentialStatus(credential, status: .drifted, error: message)
            return
        }
        claudeDriftReported.remove(accountId)

        updateCredentialStatus(credential, status: .valid, error: nil)
        lastError = nil
    }

    /// Read one OpenAI/Codex account, preferring the transport that touches the
    /// fewest credentials.
    ///
    /// OpenAI rotates the refresh token on every use and supports exactly one
    /// `auth.json` per machine, so *any* copy this app keeps is a copy that will
    /// eventually invalidate Codex CLI's — and vice versa. This app stores no
    /// OpenAI credential of its own (#104): the ladder is ordered by how little
    /// credential handling each rung needs, and there is no stored-credential
    /// fallback below it.
    ///
    /// 1. **`codex app-server`** — the Codex CLI owns the credential entirely;
    ///    we read nothing. Preferred whenever the binary resolves and the RPC
    ///    answers.
    /// 2. **`auth.json` at request time** — read the current bearer, use it once,
    ///    never write it back and never refresh it. Removes the rotation race
    ///    even without the RPC.
    ///
    /// A tier that is merely *unavailable* (no codex binary, codex too old, no
    /// `auth.json`) never marks the account unhealthy — it falls through
    /// silently. Only the last tier's own failure sets a status.
    private func pollOpenAI(_ credential: OAuthCredential) async throws {
        // A Loom-owned profile never enters the ladder below: both of its rungs
        // touch the home's credential (one by spawning `codex`, which may
        // refresh it; one by reading its bearer), and that home's refresh chain
        // belongs to its session container.
        if credential.isCodexSnapshotOnly {
            pollCodexSnapshot(credential)
            return
        }
        // The account id is not on the app-server wire at all, so the stored one
        // is what the higher tiers write against.
        let storedAccountId = credential.accountId.flatMap { $0.isEmpty ? nil : $0 }

        // Which Codex home — if any — is allowed to speak for this account.
        // Resolved once, up front, and shared by both home-reading tiers.
        let home = resolveCodexHome(for: credential)
        if case .ambiguous = home { noteAmbiguousCodexHome(credential) }

        // MARK: Tier 1 — codex app-server (no credential touched)
        if let storedAccountId = storedAccountId, home.allowsHomeRead {
            let client = CodexAppServerClient(codexHome: home.readableHome)
            do {
                // A nil `codexHome` is the `.ambient` case — the client then
                // falls back to `$CODEX_HOME`, else `~/.codex`, as before.
                let snapshot = try await client.fetchUsage()
                // Belt and braces on top of the per-account home: a registered
                // home that has since been re-logged-in as somebody else, or an
                // ambient home that never belonged to this account, still gets
                // caught here rather than overwriting the row.
                if codexHomeConflicts(with: credential, reportedEmail: snapshot.email) {
                    // Definitive for this poll cycle: the home answered, and it
                    // answered as somebody else. Report the drift and stop —
                    // falling through to tier 2/3 would either re-derive the
                    // same conflict or, worse, let the "every tier exhausted"
                    // path below bury it behind an unrelated "No access
                    // token"/"revoked" state (#146).
                    let homeAccountId = CodexAuth.accountId(inHome: home.readableHome)
                    noteCodexIdentityConflict(credential, homeAccountId: homeAccountId, homeEmail: snapshot.email)
                    // #147: the operator's `codex login` already expressed the
                    // intent — follow it. The snapshot this tier already
                    // fetched is the new identity's own reading, so it is
                    // written immediately rather than waiting a cycle.
                    adoptDriftedIdentity(
                        homeAccountId: homeAccountId, homeEmail: snapshot.email,
                        home: client.effectiveCodexHome, snapshot: snapshot
                    )
                    return
                }
                writeSnapshotToDB(accountId: storedAccountId, snapshot: snapshot)
                updateCredentialLastPoll(credential, error: nil)
                updateCredentialStatus(credential, status: .valid, error: nil)
                await MainActor.run { self.lastError = nil }
                return
            } catch let error as CodexAppServerError {
                noteCodexFallback(credential, error)
            } catch {
                flog.warning("codex app-server read failed for \(credential.label): \(error.localizedDescription) — falling back", category: fcat)
            }
        }

        // MARK: Tier 2 — bearer read from auth.json at request time
        //
        // Read, used once, and dropped: never persisted, never refreshed. That
        // alone removes the rotation race, so it is worth trying before the
        // stored copy even when the RPC is unavailable. The file read is scoped
        // to *this account's* home, not `CodexAuth.defaultAuthPath`.
        if home.allowsHomeRead,
           let live = try? CodexAuth.load(path: CodexAuth.authPath(inHome: home.readableHome)),
           let storedAccountId = storedAccountId {
            // Read alongside the bearer — same `auth.json`, no extra credential
            // touch — so a legacy-vs-workspace id mismatch (where the ids alone
            // prove nothing) still has an email to fall back to below.
            let liveEmail = CodexAuth.email(inHome: home.readableHome)
            if codexHomeConflicts(with: credential, reportedAccountId: live.accountId, homeEmail: liveEmail) {
                // Same belt-and-braces guard as tier 1, reached whenever tier 1
                // itself didn't run (capability gap, no RPC) but the local
                // `auth.json` still contradicts the registration. Reported here
                // rather than left to fall through, for the same reason as
                // tier 1's own conflict branch.
                noteCodexIdentityConflict(credential, homeAccountId: live.accountId, homeEmail: liveEmail)
                // #147: same re-attribution as tier 1. No snapshot is in hand
                // here (only the auth.json bearer was read, not used yet), so
                // the adopted row picks up fresh numbers on its own next poll
                // rather than triggering a second network round-trip inline.
                adoptDriftedIdentity(
                    homeAccountId: live.accountId, homeEmail: liveEmail,
                    home: (CodexAuth.authPath(inHome: home.readableHome) as NSString).deletingLastPathComponent,
                    snapshot: nil
                )
                return
            }
            do {
                let snapshot = try await openAIClient.fetchUsage(accessToken: live.accessToken)
                writeSnapshotToDB(accountId: storedAccountId, snapshot: snapshot)
                updateCredentialLastPoll(credential, error: nil)
                updateCredentialStatus(credential, status: .valid, error: nil)
                await MainActor.run { self.lastError = nil }
                return
            } catch {
                flog.warning("auth.json bearer read failed for \(credential.label): \(error.localizedDescription) — every tier is now exhausted; no stored-credential fallback (#104)", category: fcat)
            }
        }

        // Every tier is now exhausted for this poll cycle — there is no
        // stored-credential fallback (#104). An account registered by home
        // alone has no further fallback, so tier 1's failure *is* this
        // account's health state. Reported and returned rather than
        // rethrown: `pollWithRetry` would flatten an `unauthorized` throw to
        // `.revoked`, burying "needs login" behind a state that suggests the
        // wrong fix.
        if let codexFailure = pendingCodexFailure(credential) {
            let reason = codexFailure.localizedDescription
            updateCredentialLastPoll(credential, error: reason)
            updateCredentialStatus(credential, status: codexFailure.tokenStatus, error: reason)
            return
        }
        let reason = Self.exhaustedTiersMessage(home: home)
        updateCredentialStatus(credential, status: .missing, error: reason)
        throw CredentialMissingError(reason: reason)
    }

    /// Why every tier is exhausted, when no tier left a more specific failure
    /// behind (#194).
    ///
    /// This path used to report `"No access token"`, inherited from
    /// `pollAnthropic`. For an OpenAI row that is never true and never
    /// actionable: since #104 this app stores no OpenAI credential at all, so
    /// "no token" is the permanent, uninformative baseline rather than the
    /// thing that went wrong. What actually went wrong is which home — if any —
    /// was allowed to speak for the account, so that is what it says now.
    ///
    /// Pure and `nonisolated` so `SelfTest` can pin every shape without a
    /// database or a subprocess.
    nonisolated static func exhaustedTiersMessage(home: CodexHomeResolution) -> String {
        if case .ambiguous = home {
            return "No Codex home may speak for this account: this host has more than one "
                + "OpenAI account and none of them is registered to this one. Register it with "
                + "`llm-monitor codex add --home <path>`."
        }
        return "No Codex credential could be read for this account: `codex app-server` is "
            + "unavailable and its Codex home has no readable auth.json. Check that `codex` is "
            + "installed and logged in."
    }

    // MARK: - Codex app-server fallback bookkeeping

    /// The last tier-1 failure per credential, kept only so a *total* failure
    /// (every tier down) can report the most actionable reason — "Codex home not
    /// logged in" beats "No access token". Cleared implicitly: a later success
    /// never reads it.
    private var lastCodexFailure: [Int64: CodexAppServerError] = [:]
    /// Capability gaps are logged once per credential, not once per poll: a host
    /// without `codex` installed would otherwise write the same line every
    /// interval, forever.
    private var loggedCodexCapabilityGap: Set<Int64> = []

    /// One log line per (credential, kind-of-failure), so a *persistent* state
    /// is reported once rather than every poll. Keyed by kind rather than by
    /// credential alone so a state change (needs login → logged in again → home
    /// deleted) is still visible.
    ///
    /// This matters more with per-account homes than it did before: a
    /// registered-but-unauthenticated home is now a legitimate, indefinite
    /// steady state, not a transient. Deduping only capability gaps would write
    /// the same `[WARN]` line every interval, forever.
    private var loggedCodexFailureKind: Set<String> = []

    private func noteCodexFallback(_ credential: OAuthCredential, _ error: CodexAppServerError) {
        guard let id = credential.id else { return }
        lastCodexFailure[id] = error

        if error.isCapabilityGap {
            // Not an account failure — verified: codex 0.46.0 answers -32600
            // identically for an unsupported method and a bogus one, so this
            // signal can only ever mean "this transport is unavailable here".
            if loggedCodexCapabilityGap.insert(id).inserted {
                flog.info("codex app-server unavailable for \(credential.label): \(error.localizedDescription) — using the fallback path", category: fcat)
            }
        } else if loggedCodexFailureKind.insert("\(id):\(Self.failureKind(error))").inserted {
            flog.warning("codex app-server: \(error.localizedDescription) — falling back for \(credential.label)", category: fcat)
        }
    }

    /// A stable discriminator for the *kind* of failure, ignoring its payload
    /// (which is a home path, and must not be part of a log-dedupe key any more
    /// than it may be part of a log line).
    nonisolated static func failureKind(_ error: CodexAppServerError) -> String {
        switch error {
        case .binaryNotFound: return "binaryNotFound"
        case .launchFailed: return "launchFailed"
        case .notLoggedIn: return "notLoggedIn"
        case .homeMissing: return "homeMissing"
        case .methodUnsupported: return "methodUnsupported"
        case .timedOut: return "timedOut"
        case .protocolFailure: return "protocolFailure"
        }
    }

    private func pendingCodexFailure(_ credential: OAuthCredential) -> CodexAppServerError? {
        credential.id.flatMap { lastCodexFailure[$0] }
    }

    // MARK: - Per-account Codex home resolution

    /// Which `CODEX_HOME` — if any — may speak for one account.
    ///
    /// A single Codex home holds exactly one login, so attributing a home's
    /// reading to the wrong account overwrites that account's usage with a
    /// stranger's: plausible-looking numbers, silently wrong, and invisible to
    /// tests and review. This type makes the three cases explicit rather than
    /// leaving "which home?" implicit in the ambient environment.
    enum CodexHomeResolution: Equatable {
        /// The account's own registered `codex_home` (`codex add --home`).
        /// Correct attribution is a property of the *construction* here: the
        /// child is spawned against this account's home and can only ever
        /// report this account.
        case explicit(String)
        /// No registered home, and no sibling the ambient home could belong to
        /// instead — i.e. this is the only OpenAI account on the host. Exactly
        /// today's single-account behaviour, preserved so an existing
        /// installation needs no user action.
        case ambient
        /// No registered home, but there **are** other OpenAI accounts. The
        /// ambient home belongs to at most one of them and nothing available
        /// says which, so no home may speak for this account at all.
        ///
        /// This is what closes the hole the #111 Judge recorded: the old guard
        /// compared emails, so a row with `email IS NULL` could still be handed
        /// the ambient home's numbers. Ambiguity is now resolved by *counting
        /// candidates*, which needs no identity on either side and therefore has
        /// no NULL-email gap.
        ///
        /// **There is nothing below this to fall through to.** An earlier
        /// version of this comment said the account "falls through to its stored
        /// credential"; #104 removed that rung, so both home-reading tiers are
        /// simply skipped and the poll reports
        /// `exhaustedTiersMessage(home:)` — which names the ambiguity and the
        /// `codex add --home` that resolves it (#194).
        case ambiguous

        /// The home the read tiers should be constructed with, or nil to mean
        /// "the client's own ambient default".
        var readableHome: String? {
            switch self {
            case .explicit(let home): return home
            case .ambient, .ambiguous: return nil
            }
        }

        /// Whether a home-reading tier may run at all. Distinguishes `.ambient`
        /// (run, with the inherited home) from `.ambiguous` (do not run).
        var allowsHomeRead: Bool {
            if case .ambiguous = self { return false }
            return true
        }
    }

    /// The pure decision, split out so the self-test can pin every shape —
    /// including the NULL-email one — with no database and no subprocess.
    ///
    /// `openAIAccountCount` is the number of `provider = 'openai'` account rows
    /// on this host. One means the ambient home can only be this account's; more
    /// than one means it cannot be attributed without proof.
    nonisolated static func resolveCodexHome(
        registered: String?, openAIAccountCount: Int
    ) -> CodexHomeResolution {
        if let registered = registered?.trimmingCharacters(in: .whitespacesAndNewlines),
           !registered.isEmpty {
            return .explicit(registered)
        }
        return openAIAccountCount > 1 ? .ambiguous : .ambient
    }

    private func resolveCodexHome(for credential: OAuthCredential) -> CodexHomeResolution {
        Self.resolveCodexHome(
            registered: credential.codexHome,
            openAIAccountCount: openAIAccountCount()
        )
    }

    /// How many OpenAI accounts this host could plausibly be reading the
    /// ambient home for. Counted per poll (one scalar against a database this
    /// cycle opens anyway) rather than cached, so adding an account takes
    /// effect on the next cycle without a restart.
    ///
    /// **Absent identities (#135) are excluded.** A placeholder row — declared
    /// by a paste, never provisioned here, no stored token and no registered
    /// home — has no login on this host at all, so the ambient home cannot be
    /// its and it is not a candidate owner. Counting it would be worse than
    /// useless: declaring the identities a host is *supposed* to have would
    /// push its one genuinely-ambient account into `.ambiguous` and stop it
    /// polling, i.e. the bookkeeping layer would break the thing it is
    /// bookkeeping. The belt-and-braces identity guard
    /// (`identitiesConflict`/`codexHomeDrift`) still catches an ambient home
    /// that turns out to hold someone else's login, which is the case this
    /// count was never able to decide on its own anyway.
    // Not private: exercised directly by SelfTest, which pins that declaring
    // an intended set never pushes a working single-account host into
    // `.ambiguous`. Same pattern as `saveCodexHomeAccount`/`codexAccounts`.
    func openAIAccountCount() -> Int {
        guard FileManager.default.fileExists(atPath: dbPath) else { return 0 }
        do {
            let db = try openDatabase(dbPath, readonly: true)
            let accountColumns = tableColumns(db, "accounts")
            guard accountColumns.contains("provider") else { return 0 }
            let homeRegistered = accountColumns.contains("codex_home")
                ? "(a.codex_home IS NOT NULL AND TRIM(a.codex_home) != '')"
                : "0"
            // Third term mirrors `isAbsentCodexIdentity`'s `hasLocalReading` guard
            // (UsageStore.swift's account-loading query uses the identical
            // EXISTS-against-usage_history shape) so this count is exactly the
            // negation of "absent": a legacy row with no token and no registered
            // home, but with usage_history from before #123 nulled every OpenAI
            // access_token, must still count as a candidate owner of the ambient
            // home — only a genuine placeholder (no reading by construction) may
            // be excluded. A missing usage_history table reads as "no evidence",
            // which can only make a row look less pollable, never falsely excluded.
            let hasLocalReading = tableColumns(db, "usage_history").isEmpty
                ? "1"
                : "EXISTS (SELECT 1 FROM usage_history u WHERE u.account_id = a.id)"
            // Same shared "has a usable stored token" fragment the three
            // absent-identity consumer surfaces use (#169), so this count stays
            // exactly the negation of "absent" by construction rather than by
            // three hand-copied SQL fragments happening to agree.
            let storedToken = storedTokenCountSQL(
                accountRef: "a.id",
                credentialsTableExists: !tableColumns(db, "oauth_credentials").isEmpty
            )
            let count = try db.scalar("""
                SELECT COUNT(*) FROM accounts a
                WHERE COALESCE(a.provider, 'anthropic') = 'openai'
                  AND (\(homeRegistered)
                       OR \(storedToken) > 0
                       OR \(hasLocalReading))
            """) as? Int64
            return Int(count ?? 0)
        } catch {
            flog.error("openAIAccountCount failed: \(error.localizedDescription)", category: fcat)
            // Fail closed: an unknown count must not license the ambient home.
            return 2
        }
    }

    /// Accounts already told once that they need their own home registered.
    private var loggedAmbiguousCodexHome: Set<Int64> = []

    private func noteAmbiguousCodexHome(_ credential: OAuthCredential) {
        guard let id = credential.id else { return }
        if loggedAmbiguousCodexHome.insert(id).inserted {
            flog.info(
                "\(credential.label) has no registered CODEX_HOME and this host has more than one OpenAI account — the ambient home can speak for only one of them, so it is not used here. Register this account's own home with `llm-monitor codex add --home <path>`.",
                category: fcat
            )
        }
    }

    // MARK: - Codex home identity guard (belt and braces)

    /// Credentials whose Codex home demonstrably belongs to someone else, logged
    /// once rather than every poll.
    private var loggedCodexIdentityConflict: Set<Int64> = []

    /// True when the Codex login just read demonstrably belongs to a
    /// **different** account than this credential.
    ///
    /// Per-account homes make correct attribution structural, so this is no
    /// longer the primary defence — it is **kept deliberately** as a second line
    /// for the two cases resolution alone cannot see:
    ///
    /// - a `codex_home IS NULL` row reading the ambient home on a
    ///   single-account host, where that ambient home may belong to a ChatGPT
    ///   login this app has never registered;
    /// - a **registered** home that has since been re-logged-in as a different
    ///   account, which no amount of construction-time care can predict.
    ///
    /// Deliberately asymmetric: only a **contradiction** disqualifies a tier.
    /// Absent identity on either side proves nothing — which is precisely why it
    /// could never close the NULL-email hole on its own, and why
    /// `resolveCodexHome` (which needs no identity at all) does that instead.
    private func codexHomeConflicts(with credential: OAuthCredential, reportedEmail: String?) -> Bool {
        guard let accountId = credential.accountId, !accountId.isEmpty else { return false }
        return Self.identitiesConflict(reportedEmail, storedEmail(for: accountId))
    }

    /// Same guard for tier 2, where `auth.json` carries an account id rather
    /// than an email. `homeEmail` is read from the same `auth.json` tier 2
    /// already reads (`CodexAuth.email(inHome:)`) — no extra credential touch.
    /// The decision itself is `codexHomeConflicts(storedAccountId:...)` below;
    /// this wrapper only supplies the DB-backed `storedEmail(for:)` lookup that
    /// keeps the decision a pure function.
    private func codexHomeConflicts(
        with credential: OAuthCredential, reportedAccountId: String?, homeEmail: String?
    ) -> Bool {
        guard let stored = credential.accountId else { return false }
        return Self.codexHomeConflicts(
            storedAccountId: stored, storedEmail: storedEmail(for: stored),
            reportedAccountId: reportedAccountId, reportedEmail: homeEmail
        )
    }

    /// The pure decision `codexHomeConflicts(with:reportedAccountId:homeEmail:)`
    /// reduces to — factored out so the self-test can pin it directly without a
    /// poller or a database, the same reason `codexHomeDrift` is `static`.
    ///
    /// Both sides are the ChatGPT `account_id`, so a mismatch is as conclusive
    /// as the email one — but only when the ids are the same *kind* (see
    /// `accountIdsComparable`). When they are not — a legacy `user-…` row read
    /// against a current workspace-id home, say — the ids prove nothing either
    /// way, so this falls back to the same email check tier 1 uses, rather than
    /// declaring "no conflict" outright. Without that fallback a legacy-keyed
    /// row whose home has since been re-logged-in as a **different** person
    /// would poll straight through: the ids never match, `accountIdsComparable`
    /// says don't compare, and nothing else on this path checks identity.
    nonisolated static func codexHomeConflicts(
        storedAccountId: String, storedEmail: String?, reportedAccountId: String?, reportedEmail: String?
    ) -> Bool {
        if case .conflict = compareCodexHomeIdentity(storedAccountId: storedAccountId, storedEmail: storedEmail,
                                                     reportedAccountId: reportedAccountId, reportedEmail: reportedEmail) {
            return true
        }
        return false
    }

    /// Live polling checks for a contradiction. Converting a stored owner to
    /// snapshot mode requires a match, since rollout readings carry no identity.
    nonisolated private static func compareCodexHomeIdentity(
        storedAccountId: String, storedEmail: String?, reportedAccountId: String?, reportedEmail: String?
    ) -> CodexIdentityComparison {
        guard !storedAccountId.isEmpty else { return .indeterminate }
        if accountIdsComparable(stored: storedAccountId, reported: reportedAccountId) {
            return compareIdentities(reported: reportedAccountId, stored: storedAccountId)
        }
        return compareIdentities(reported: reportedEmail, stored: storedEmail)
    }

    /// Whether a stored account id and one a home reports are the **same kind
    /// of id**, and so may be compared at all. Two kinds exist: older
    /// `auth.json` files carried the ChatGPT *user* id (`user-…`) as
    /// `tokens.account_id`, current ones carry the *workspace* account id (a
    /// UUID). One person's row keyed on the first can never equal a current
    /// login's second, so comparing them manufactures a drift that is not
    /// there — seen after a 2.1.0 upgrade re-registered a home whose
    /// `auth.json` still carried the legacy id shape. When the kinds
    /// differ (or the stored id was minted locally) the ids prove nothing, and
    /// the email decides instead.
    nonisolated static func accountIdsComparable(stored: String, reported: String?) -> Bool {
        guard let reported = reported?.trimmingCharacters(in: .whitespacesAndNewlines), !reported.isEmpty,
              !isLocallyMintedAccountId(stored) else { return false }
        return isLegacyUserId(stored) == isLegacyUserId(reported)
    }

    nonisolated private static func isLegacyUserId(_ id: String) -> Bool {
        id.lowercased().hasPrefix("user-")
    }

    /// Two identity strings that are both known and disagree. Pure function of
    /// its arguments so the self-test can pin the asymmetry directly.
    ///
    /// Now a thin reading of `compareIdentities` — **exactly** the same answer
    /// for every input, which the self-test pins case by case. The attribution
    /// gate this feeds is deliberately untouched: widening the comparison's
    /// result was about letting `codex list` *name* a conflict, never about
    /// moving the line at which the poller refuses to attribute a reading.
    nonisolated static func identitiesConflict(_ lhs: String?, _ rhs: String?) -> Bool {
        if case .conflict = compareIdentities(reported: lhs, stored: rhs) { return true }
        return false
    }

    /// What comparing a *reported* identity with a *stored* one actually
    /// established — the same three-way answer `identitiesConflict` used to
    /// collapse into a `Bool`.
    ///
    /// The distinction that matters is between `.match` and `.indeterminate`:
    /// both mean "do not decline attribution", but only `.match` means the two
    /// sides agree. Collapsing them is what made drift invisible.
    enum CodexIdentityComparison: Equatable, Sendable {
        /// At least one side carries no identity. Proves nothing in either
        /// direction — the asymmetry the tiers rely on.
        case indeterminate
        /// Both sides known and equal.
        case match
        /// Both sides known and different. `reported` is the identity the home
        /// currently holds, carried verbatim (trimmed, original case) so a
        /// caller can display it.
        case conflict(reported: String)
    }

    /// Compare an identity a Codex home currently reports with the one an
    /// account carries. Pure function of its arguments — no IO, no database,
    /// so the self-test drives it directly.
    nonisolated static func compareIdentities(reported: String?, stored: String?) -> CodexIdentityComparison {
        func normalized(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }
        guard let lhs = normalized(reported), let rhs = normalized(stored) else { return .indeterminate }
        guard lhs != rhs else { return .match }
        let verbatim = reported?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let verbatim = verbatim, !verbatim.isEmpty { return .conflict(reported: verbatim) }
        return .conflict(reported: lhs)
    }

    /// Whether a *registered* Codex home still belongs to the account it was
    /// registered against — the operator-visible reading of the same guard.
    enum CodexHomeDrift: Equatable, Sendable {
        /// Nothing contradicts the registration. Absent identity lands here
        /// too: a home logged out after registration is "needs login", not
        /// drift.
        case stable
        /// The home now holds a different identity than the account row.
        /// `reportedAccountId` is the account id `auth.json` currently carries,
        /// when it carries one — `nil` when the drift was proven by email
        /// alone, because no caller of this may print an email.
        case drifted(reportedAccountId: String?)
    }

    /// Has a registered home been re-logged-in as somebody else?
    ///
    /// Pure: the caller does the IO (reads `auth.json`'s `tokens.account_id`
    /// and/or `account/read`'s email) and hands both observations in. Two
    /// signals, in precedence order:
    ///
    /// 1. **Account id** — the stable key `codex add` registered the home by,
    ///    and the only one that can be *named* in output. A locally minted id
    ///    (`openai-<uuid>`, minted when `auth.json` carried no `account_id`)
    ///    lives in a different namespace, so it is never compared — an
    ///    unrelated string is not evidence of drift.
    /// 2. **Email** — only consulted when the ids leave the question open. If
    ///    the ids *agree*, a disagreeing email is a stale account row, not a
    ///    different login, and reporting drift there would cry wolf.
    ///
    /// Same asymmetry as `identitiesConflict`: only a contradiction counts.
    nonisolated static func codexHomeDrift(
        registeredAccountId: String,
        registeredEmail: String?,
        homeAccountId: String?,
        homeEmail: String?
    ) -> CodexHomeDrift {
        let comparableStoredId = accountIdsComparable(stored: registeredAccountId, reported: homeAccountId)
            ? registeredAccountId : nil
        switch compareIdentities(reported: homeAccountId, stored: comparableStoredId) {
        case .conflict(let reported):
            return .drifted(reportedAccountId: reported)
        case .match:
            return .stable
        case .indeterminate:
            if case .conflict = compareIdentities(reported: homeEmail, stored: registeredEmail) {
                return .drifted(reportedAccountId: nil)
            }
            return .stable
        }
    }

    /// An id this app minted for itself because the home's `auth.json` named
    /// none (see `registerCodexHome`). It is not an OpenAI account id and must
    /// never be compared with one.
    nonisolated static func isLocallyMintedAccountId(_ accountId: String) -> Bool {
        accountId.hasPrefix("openai-")
    }

    /// The email recorded on an account row, used only to tell two OpenAI
    /// accounts apart. Never logged.
    private func storedEmail(for accountId: String) -> String? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return nil }
        do {
            let db = try openDatabase(dbPath, readonly: true)
            return try db.scalar("SELECT email FROM accounts WHERE id = ?", accountId) as? String
        } catch {
            flog.error("storedEmail failed: \(error.localizedDescription)", category: fcat)
            return nil
        }
    }

    /// Record that this credential's Codex home is currently logged in as a
    /// **different** identity than the one it is registered against — the
    /// user-visible drift state #146 introduced, replacing a signal that used
    /// to be nothing but this log line.
    ///
    /// The log line itself stays deduped once per credential lifetime (a
    /// steady drifted state would otherwise write the same `[INFO]` forever),
    /// but the *status* below is set on every call — i.e. every poll that
    /// finds the conflict still standing — so a later poll that finds it
    /// resolved (home re-registered, or the original login restored) simply
    /// never calls this again and the row reports `.valid` on its own, no
    /// restart required.
    ///
    /// `homeAccountId`/`homeEmail` are whichever identity the calling tier
    /// actually read; passed through `OAuthPoller.codexHomeDrift` — the same
    /// comparison `CodexCLI`'s `driftStatus(for:reportedEmail:)` uses for
    /// `codex list` — so the popover and the CLI describe one conflict with
    /// one vocabulary, never two.
    ///
    /// Not private: exercised directly by SelfTest, which drives the full
    /// conflict → `.drifted` → resolved → `.valid` sequence through this
    /// method rather than spawning a real `codex` subprocess (#146).
    func noteCodexIdentityConflict(
        _ credential: OAuthCredential, homeAccountId: String?, homeEmail: String?
    ) {
        guard let id = credential.id else { return }
        if loggedCodexIdentityConflict.insert(id).inserted {
            flog.info(
                "codex app-server reports a different account than \(credential.label) — the Codex home it reads belongs to another login. Register this account's own home with `llm-monitor codex add --home <path>`, or run `llm-monitor codex provision <label>`.",
                category: fcat
            )
        }

        let registeredAccountId = credential.accountId ?? ""
        let drift = Self.codexHomeDrift(
            registeredAccountId: registeredAccountId,
            registeredEmail: storedEmail(for: registeredAccountId),
            homeAccountId: homeAccountId,
            homeEmail: homeEmail
        )
        updateCredentialStatus(credential, status: .drifted, error: Self.driftDetailMessage(for: credential, drift: drift))
    }

    // MARK: - Re-attribution: follow a codex login switch (#147)

    /// Account ids already reported as adopted, logged once rather than
    /// every poll that still finds the same drift standing.
    private var loggedCodexAdoption: Set<String> = []

    /// Re-attribute a drifted Codex home to the identity actually logged in
    /// there, instead of leaving it frozen (#147): the operator's `codex
    /// login` already expressed the intent, so the app follows it rather
    /// than waiting for a second manual `codex add --home`.
    ///
    /// - An existing `provider = 'openai'` row for `homeAccountId`/
    ///   `homeEmail` is repointed — `codex_home` becomes `home` and its
    ///   credential is reactivated — so it is picked up by
    ///   `loadActiveCredentials` and resumes polling on the very next cycle.
    ///   This is "point that row at this home," never a copy: the row's
    ///   history, id, and every other column are untouched.
    /// - No existing row means one is registered here, in the exact shape
    ///   `codex add --home`/`registerCodexHome` produces — the same
    ///   `saveCodexHomeAccount` write path — so a manual and an automatic
    ///   registration can never disagree about the row's shape. Converting a
    ///   placeholder row (#135: `provider = openai`, `codex_home IS NULL`, no
    ///   credential) is exactly the "existing row" branch above, since the
    ///   email lookup does not require a credential to already exist — so
    ///   logging into a placeholder's identity lands on that one row, not a
    ///   second one.
    ///
    /// Deliberately keyed **only** by the identity the home itself just
    /// reported (`homeAccountId`/`homeEmail`) — never by `credential`, the
    /// *previous* tenant of this home. Every caller only reaches this
    /// function after `codexHomeConflicts` has already established that the
    /// reported identity disagrees with `credential`'s own, so the row this
    /// resolves to can never be `credential`'s row — the #103 safety
    /// property (never write one identity's usage onto another identity's
    /// row) holds structurally, under any polling order, because this
    /// function never has `credential`'s own account id in hand to write to.
    ///
    /// A cheap read-only check runs first so the overwhelmingly common case —
    /// a *steady* drifted state, unchanged since the last poll that already
    /// adopted it — costs one `SELECT`, not a repeated write or log line,
    /// once the matched row already agrees with `home`.
    ///
    /// Not private: exercised directly by SelfTest, which drives the two
    /// branches (adopt into an existing row / register a new one) and the
    /// #103 non-overwrite property through this exact method rather than
    /// spawning a real `codex` subprocess — same pattern as
    /// `noteCodexIdentityConflict`.
    func adoptDriftedIdentity(
        homeAccountId: String?, homeEmail: String?, home: String, snapshot: ProviderUsageSnapshot?
    ) {
        let normalizedHome = Self.normalizeCodexHome(home)
        let trimmedNativeId = homeAccountId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nativeId = (trimmedNativeId?.isEmpty == false) ? trimmedNativeId : nil
        let trimmedEmail = homeEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = (trimmedEmail?.isEmpty == false) ? trimmedEmail : nil
        // Nothing to key a row on — extremely unlikely (a conflict was only
        // just raised from one of these two), but fail closed rather than
        // mint an unattributable row.
        guard nativeId != nil || email != nil else { return }
        guard FileManager.default.fileExists(atPath: dbPath),
              let db = try? openDatabase(dbPath, readonly: true) else { return }

        let existingId = Self.lookupOpenAIAccountId(nativeId: nativeId, email: email, db: db)
        if let existingId {
            let currentHome = (try? db.scalar(
                "SELECT codex_home FROM accounts WHERE id = ?", existingId
            )) as? String
            if currentHome.map(Self.normalizeCodexHome) == normalizedHome {
                return  // already adopted — nothing has changed since the last poll
            }
        }

        let accountId = existingId ?? nativeId ?? "openai-\(UUID().uuidString.lowercased())"
        let isNewRow = existingId == nil

        saveCodexHomeAccount(accountId: accountId, email: email, plan: snapshot?.plan, codexHome: normalizedHome)
        if let snapshot {
            writeSnapshotToDB(accountId: accountId, snapshot: snapshot)
        }

        if loggedCodexAdoption.insert(accountId).inserted {
            let action = isNewRow ? "registered a new account for it" : "repointed the existing account"
            flog.info(
                "codex home re-attribution: \(redactHomePath(normalizedHome)) is now logged in as a different identity — \(action) (\(accountId.prefix(8))…). Its previous account keeps its history and no longer reads as current.",
                category: fcat
            )
        }
    }

    /// The hover/detail text for a drifted row: names the identity the home
    /// now holds (an account id, truncated like every other identifier this
    /// app prints — never an email, see `CodexCLI`'s own rule) and the exact
    /// remediation command. Pure formatting so `SelfTest` can pin it without
    /// a poll.
    nonisolated static func driftDetailMessage(for credential: OAuthCredential, drift: CodexHomeDrift) -> String {
        let home = credential.codexHome.map { " (\(redactHomePath($0)))" } ?? ""
        let identity: String
        switch drift {
        case .drifted(let reportedAccountId):
            identity = reportedAccountId.map { "\($0.prefix(8))…" } ?? "a different account"
        case .stable:
            // Reached only when the id-based comparison disagrees with the
            // email-based gate that triggered this call in the first place
            // (a stale `accounts.email`, not a different login) — a real but
            // rare edge case. Naming no specific identity here is honest:
            // `codexHomeDrift` itself found nothing conclusive.
            identity = "a different account"
        }
        return "\(credential.label)'s Codex home\(home) is now logged in as \(identity), not the account this row is registered against. Register this account's own home with `llm-monitor codex add --home <path>`, or run `llm-monitor codex provision <label>`."
    }

    // MARK: - Import-Time Token Renewal

    /// How far ahead of expiry a credential is renewed. Used only by
    /// `addOpenAIAccount`'s upfront renewal of a just-imported credential
    /// (#104 removed the proactive per-poll renewal loop this constant used
    /// to also drive, since polling no longer holds a stored OpenAI token to
    /// renew).
    let refreshLeadTime: TimeInterval = 6 * 3600

    // MARK: - Write Usage Data to DB

    private func writePing(in db: Connection, accountId: String, ping: PingResponse) throws {
        // `?? 0` preserves the long-standing Anthropic behavior of storing 0 for
        // an absent header. Anthropic always reports both windows in practice,
        // and existing history rows are all 0-filled, so keeping the coercion
        // here avoids introducing NULLs into a series that has never had them.
        let windows = ping.rateLimit
        _ = try insertUsage(
            in: db,
            accountId: accountId,
            sessionPercent: windows.session?.usedPercent ?? 0,
            weeklyPercent: windows.weekly?.usedPercent ?? 0,
            sessionReset: windows.session?.resetAtISO,
            weeklyReset: windows.weekly?.resetAtISO,
            rawFields: ping.rawHeaders,
            namedLimits: windows.named
        )
        try archiveSnapshot(in: db, accountId: accountId, probeModel: "haiku",
                            httpStatus: ping.httpStatus, headers: ping.rawHeaders)
    }

    /// Persist a provider-agnostic usage reading.
    ///
    /// Unlike the Anthropic path, an absent window is written as **NULL**, not
    /// 0 — an OpenAI account may legitimately report no session window, and
    /// storing 0 there would read downstream as "no session capacity used",
    /// inflating the account's apparent headroom.
    private func writeSnapshotToDB(
        accountId: String,
        snapshot: ProviderUsageSnapshot,
        observedAt: Date? = nil,
        evaluationNow: Date = Date()
    ) {
        let windows = snapshot.rateLimit
        writeUsageToDB(
            accountId: accountId,
            sessionPercent: windows.session?.usedPercent,
            weeklyPercent: windows.weekly?.usedPercent,
            sessionReset: windows.session?.resetAtISO,
            weeklyReset: windows.weekly?.resetAtISO,
            rawFields: snapshot.rawFields,
            probeModel: "\(snapshot.provider.rawValue)-usage",
            httpStatus: snapshot.httpStatus,
            namedLimits: windows.named,
            observedAt: observedAt,
            evaluationNow: evaluationNow
        )
    }

    /// Store a provider snapshot as a usage reading and a raw archive entry.
    /// Re-reading the same Codex observation skips both writes, so an idle
    /// rollout contributes only one raw capture.
    /// Claude imports and polls call the same inserts inside their seat transaction.
    ///
    /// `namedLimits` additionally writes one `named_limits` row per entry
    /// (OpenAI's `additional_rate_limits[]`), stamped with the same timestamp
    /// as the `usage_history` row. Empty for Anthropic pings today, so those
    /// accounts continue to produce zero `named_limits` rows.
    /// Not private: exercised directly by SelfTest, which drives a weekly
    /// reset through this exact write path (#310) rather than reimplementing
    /// the bracketing rows it emits.
    func writeUsageToDB(
        accountId: String,
        sessionPercent: Double?,
        weeklyPercent: Double?,
        sessionReset: String?,
        weeklyReset: String?,
        rawFields: [String: String],
        probeModel: String,
        httpStatus: Int,
        namedLimits: [String: RateLimitWindow] = [:],
        observedAt: Date? = nil,
        evaluationNow: Date = Date()
    ) {
        guard FileManager.default.fileExists(atPath: dbPath) else { return }

        do {
            let db = try openDatabase(dbPath)
            do {
                let inserted = try insertUsage(
                    in: db, accountId: accountId, sessionPercent: sessionPercent, weeklyPercent: weeklyPercent,
                    sessionReset: sessionReset, weeklyReset: weeklyReset, rawFields: rawFields,
                    namedLimits: namedLimits, observedAt: observedAt, evaluationNow: evaluationNow)
                guard inserted else { return }
            } catch {
                // Other providers still archive a raw capture if the curated write fails.
                flog.error("Failed to write usage to DB: \(error.localizedDescription)", category: fcat)
            }
            try archiveSnapshot(in: db, accountId: accountId, probeModel: probeModel,
                                httpStatus: httpStatus, headers: rawFields)
        } catch {
            flog.error("Failed to archive \(probeModel) snapshot: \(error.localizedDescription)", category: fcat)
        }
    }

    /// Returns false when a repeated observation should also skip the raw archive.
    private func insertUsage(
        in db: Connection, accountId: String, sessionPercent: Double?, weeklyPercent: Double?,
        sessionReset: String?, weeklyReset: String?, rawFields: [String: String],
        namedLimits: [String: RateLimitWindow], observedAt: Date? = nil, evaluationNow: Date = Date()
    ) throws -> Bool {
        // `observedAt` is set when the reading was *recorded* earlier than
        // it is being read (a Codex rollout snapshot): the row, and
        // `last_updated`, carry that instant so the staleness backstop sees
        // the reading's real age. Re-reading the same snapshot is a no-op.
        // One clock read for the whole write (#310): the reset-bracketing
        // timestamps below derive from the same `Date`, so the synthetic
        // zero row can never be *newer* than the real row — at worst they
        // tie on a whole second, and the real row (inserted last) wins the
        // `rowid DESC` tiebreak every "newest row" read now carries.
        let nowDate = observedAt ?? Date()
        // Preserve subsecond observations across every source participating
        // in the comparison. Whole-second rows keep their canonical `...Z`
        // spelling via `UsageRecord.preciseISO`.
        let now = observedAt.map { rawFields["observed_at"] ?? UsageRecord.preciseISO($0) }
            ?? ISO8601DateFormatter().string(from: nowDate)
        var supersedesAtSameInstant = false
        if observedAt != nil {
            // Repeated polls of the same winner are idempotent, and a peer
            // never displaces a usable local row at the same instant. A
            // local winner supersedes a mirrored `peer:*` row at `now`, and
            // any usable reading supersedes rows at `now` whose windows have
            // all rolled over so display, ranking, and CLI all see it.
            func hasUsableWindow(
                sessionPercent: Double?, weeklyPercent: Double?,
                sessionReset: String?, weeklyReset: String?
            ) -> Bool {
                let session = sessionPercent.map {
                    RateLimitWindow(kind: .session, usedPercent: $0, resetAt: UsageRecord.parseISO(sessionReset))
                }
                let weekly = weeklyPercent.map {
                    RateLimitWindow(kind: .weekly, usedPercent: $0, resetAt: UsageRecord.parseISO(weeklyReset))
                }
                return !RateLimitSnapshot(session: session, weekly: weekly).current(at: evaluationNow).isEmpty
            }

            let incomingIsPeer = rawFields["source"]?.hasPrefix(CodexPeerReadings.peerSourcePrefix) == true
            let incomingUsable = hasUsableWindow(
                sessionPercent: sessionPercent, weeklyPercent: weeklyPercent,
                sessionReset: sessionReset, weeklyReset: weeklyReset
            )
            let existingStmt = try db.prepare("""
                SELECT session_percent, weekly_all_percent, session_reset, weekly_reset, raw_data
                FROM usage_history
                WHERE account_id = ? AND timestamp = ? AND is_synthetic = 0
            """)
            var hasAny = false
            var hasUsablePeer = false
            var hasUsableNonPeer = false
            for row in existingStmt.bind(accountId, now) {
                hasAny = true
                guard hasUsableWindow(
                    sessionPercent: row[0] as? Double, weeklyPercent: row[1] as? Double,
                    sessionReset: row[2] as? String, weeklyReset: row[3] as? String
                ) else { continue }
                let source = OpenAIUsageResponse.storedReadingSource(row[4] as? String)
                if source?.hasPrefix(CodexPeerReadings.peerSourcePrefix) == true {
                    hasUsablePeer = true
                } else {
                    hasUsableNonPeer = true
                    break
                }
            }
            if hasAny {
                if !incomingUsable { return false }
                if hasUsableNonPeer || (incomingIsPeer && hasUsablePeer) { return false }
                supersedesAtSameInstant = true
            }
        }

        let primaryPercent = [sessionPercent, weeklyPercent].compactMap { $0 }.max()

        // Reset detection: a large drop in the weekly figure means the
        // window rolled over. Only meaningful when this provider actually
        // reports a weekly window and we are advancing in time (not
        // superseding a same-instant row or backfilling an older fallback
        // observation after a newer expired row).
        if let weeklyPercent = weeklyPercent, !supersedesAtSameInstant {
            let prevStmt = try db.prepare(
                "SELECT primary_percent, session_percent, weekly_all_percent, weekly_sonnet_percent, timestamp FROM usage_history WHERE account_id = ? ORDER BY julianday(timestamp) DESC, rowid DESC LIMIT 1"
            )
            for prev in prevStmt.bind(accountId) {
                if let prevDate = UsageRecord.parseISO(prev[4] as? String), prevDate > nowDate {
                    break
                }
                let prevWeekly = (prev[2] as? Double) ?? 0
                if prevWeekly - weeklyPercent > 5 {
                    // Bracket the real row, which carries `observedAt`
                    // when the reading predates this write. Derived from
                    // `nowDate`, never a second clock read (#310).
                    let midpointDate = nowDate
                    let midpointISO = ISO8601DateFormatter().string(from: midpointDate.addingTimeInterval(-1))

                    try db.run(
                        "INSERT INTO usage_history (account_id, timestamp, primary_percent, session_percent, weekly_all_percent, weekly_sonnet_percent, session_reset, weekly_reset, raw_data, is_synthetic) VALUES (?, ?, ?, ?, ?, ?, NULL, NULL, NULL, 1)",
                        accountId, midpointISO,
                        (prev[0] as? Double) ?? 0, (prev[1] as? Double) ?? 0,
                        prevWeekly, (prev[3] as? Double) ?? 0
                    )

                    try db.run(
                        "INSERT INTO usage_history (account_id, timestamp, primary_percent, session_percent, weekly_all_percent, weekly_sonnet_percent, session_reset, weekly_reset, raw_data, is_synthetic) VALUES (?, ?, 0, 0, 0, 0, NULL, NULL, NULL, 1)",
                        accountId, now
                    )
                }
                break
            }
        }

        // Store the full captured field set (not a hand-picked subset) so
        // the archive keeps up with new fields the provider adds.
        let rawData = headersJSON(rawFields)

        // `weekly_sonnet_percent` is dead (noticed during #196's research,
        // cleaned up here as #199's last phase): the ping-based wire this
        // poller reads from (see the project-level "Ping-based polling"
        // note) carries no per-model sub-limit, so this literal `0.0` is
        // the only value ever written here, and nothing downstream reads
        // the column back as a real percentage — `UsageStore`'s own
        // full-history SELECT keeps it only to preserve column order, and
        // this file's own reset-detection read-back above (`prev[3]`)
        // only ever carries that same `0.0` forward into the synthetic
        // rows. The column itself stays: `applySchema` only ever adds
        // columns (never drops one, see `addColumnIfMissing`), an older
        // host's rows genuinely hold pre-ping-era per-model percentages,
        // and `DROP COLUMN` is a schema migration with its own
        // blast-radius review, not a one-line cleanup bundled into an
        // unrelated feature's PR.
        try db.run("""
            INSERT INTO usage_history (
                account_id, timestamp, primary_percent, session_percent,
                weekly_all_percent, weekly_sonnet_percent, session_reset, weekly_reset, raw_data, is_synthetic
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
        """, accountId, now, primaryPercent, sessionPercent,
           weeklyPercent, 0.0, sessionReset, weeklyReset, rawData)

        UsageStore.insertNamedLimits(db, accountId: accountId, timestamp: now, named: namedLimits)

        try db.run("UPDATE accounts SET last_updated = ? WHERE id = ?", now, accountId)
        return true
    }

    // MARK: - Raw Snapshot Archive

    /// Serialize a header dictionary to a stable (sorted-key) JSON string.
    private func headersJSON(_ headers: [String: String]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(headers),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }

    /// Append one raw probe result to `probe_snapshots`. This is the "store
    /// everything" archive — every field, understood or not, per poll per model.
    private func archiveSnapshot(
        in db: Connection, accountId: String, probeModel: String, httpStatus: Int, headers: [String: String]
    ) throws {
        let now = ISO8601DateFormatter().string(from: Date())
        try db.run("""
            INSERT INTO probe_snapshots (account_id, timestamp, probe_model, http_status, headers)
            VALUES (?, ?, ?, ?, ?)
        """, accountId, now, probeModel, httpStatus, headersJSON(headers))
    }

    // MARK: - Credential Status Tracking

    // Not private: exercised directly by SelfTest, which drives the drifted ⇄
    // valid transition (#146) through this exact method rather than
    // reimplementing it. Previously wrapped its body in `Task { @MainActor in
    // ... }`, which was a redundant hop — `OAuthPoller` is already
    // `@MainActor`, so every caller (including this one) is already isolated
    // — and, worse, made the mutation's completion untestable from
    // synchronous code with no run loop to pump. Mutating `credentialStatuses`
    // directly is both simpler and immediately observable.
    func updateCredentialStatus(_ credential: OAuthCredential, status: TokenStatus, error: String?) {
        if let credId = credential.id {
            if let index = self.credentialStatuses.firstIndex(where: { $0.id == credId }) {
                self.credentialStatuses[index].status = status
                self.credentialStatuses[index].lastPoll = Date()
                self.credentialStatuses[index].lastError = error
            } else {
                self.credentialStatuses.append(CredentialStatus(
                    id: credId,
                    label: credential.label,
                    accountId: credential.accountId,
                    status: status,
                    lastPoll: Date(),
                    lastError: error
                ))
            }
        }
    }

    private func updateCredentialLastPoll(_ credential: OAuthCredential, error: String?) {
        guard credential.id != nil, FileManager.default.fileExists(atPath: dbPath) else { return }
        do {
            let db = try openDatabase(dbPath)
            try updateCredentialLastPoll(in: db, credential: credential, error: error)
        } catch {
            flog.error("Failed to update credential poll time: \(error.localizedDescription)", category: fcat)
        }
    }

    private func updateCredentialLastPoll(in db: Connection, credential: OAuthCredential, error: String?) throws {
        let now = ISO8601DateFormatter().string(from: Date())
        try db.run(
            "UPDATE oauth_credentials SET last_poll_at = ?, last_error = ?, updated_at = ? WHERE id = ?",
            now, error, now, credential.id
        )
    }
}
