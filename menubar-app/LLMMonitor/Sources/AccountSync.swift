import Foundation

/// Headless-safe account export/import for multi-host sync (issue #16). Reads
/// and writes `~/.llm-monitor/usage.db` directly through `SQLiteDB.swift` —
/// no AppKit/SwiftUI/Combine — so it works identically on macOS and Linux.
///
/// Export serializes account identity records plus their OAuth credentials
/// (excluding host-local operational state: keychain refs, last_poll_at,
/// last_error). Import resolves Claude seats within their organization,
/// and never regresses a local record whose `last_updated` is newer
/// than the imported one.
///
/// The exported bundle contains plaintext OAuth tokens — callers (see
/// `AccountSyncCLI`) must treat it as a secret.
enum AccountSync {
    static let legacyFormatVersion = 1
    static let formatVersion = 2

    /// New optional fields (`provider`, `tokenExpiresAt`) decode as nil from a
    /// pre-multi-provider bundle and resolve to Anthropic on import.
    struct ExportedCredential: Codable {
        var label: String
        var source: String
        var provider: String?
        var accessToken: String?
        var refreshToken: String?
        var expiresAt: Int64?
        var tokenExpiresAt: String?
        var scopes: String?
        var subscriptionType: String?
        var rateLimitTier: String?
        var isActive: Bool
        var createdAt: String?
        var updatedAt: String?
        var tokenRolledAt: String?
    }

    struct ExportedAccount: Codable {
        var id: String
        var provider: String?
        var accountName: String?
        var email: String?
        var plan: String?
        var lastUpdated: String?
        var sortOrder: Int
        var credentials: [ExportedCredential]
    }

    struct ExportBundle: Codable {
        var formatVersion: Int
        var exportedAt: String
        var sourceHost: String
        var accounts: [ExportedAccount]
    }

    enum SyncError: Error, LocalizedError {
        /// Carries the path that was actually looked at — with `--db <path>` the
        /// default location is not the one that mattered (issue #105).
        case databaseMissing(String)
        /// `import` creates the store when it is absent (#188); this is the
        /// narrower failure of not being *able* to — an unwritable or
        /// non-existent parent directory it could not create.
        case storeUnwritable(String, Error)
        case unsupportedFormat(Int)
        case sqlite(Error)

        var errorDescription: String? {
            switch self {
            case .databaseMissing(let path):
                return "No database found at \(path)"
            case .storeUnwritable(let path, let error):
                return "Could not create a database at \(path): \(error.localizedDescription)"
            case .unsupportedFormat(let version):
                return "Unsupported accounts bundle format \(version). Upgrade LLM Monitor and retry."
            case .sqlite(let error):
                return "Database error: \(error.localizedDescription)"
            }
        }
    }

    /// `~/.llm-monitor/usage.db`, resolved the same way as
    /// `UsageStore`/`OAuthPoller`. Every entry point below takes an explicit
    /// `dbPath` (defaulting to this) so callers — including tests — can point
    /// at an isolated database instead.
    static var defaultDBPath: String {
        AppPaths.databasePath
    }

    // MARK: - Export

    /// Pin schema discovery and credential reads to one SQLite snapshot. A failed
    /// scope lookup must abort an export, since only a truly old schema implies work.
    static func openExportSource(dbPath: String) throws -> (db: Connection, scopeColumn: String) {
        let db = try openDatabase(dbPath, readonly: true)
        try db.execute("BEGIN")
        let scope = try db.scalar("SELECT name FROM pragma_table_info('accounts') WHERE name = 'scope'")
        return (db, scope == nil ? "NULL" : "a.scope")
    }

    static func exportBundle(
        dbPath: String = defaultDBPath, includePersonal: Bool = false,
        reportSkipped: (String) -> Void = { _ in }
    ) throws -> ExportBundle {
        guard FileManager.default.fileExists(atPath: dbPath) else { throw SyncError.databaseMissing(dbPath) }
        do {
            let (db, scopeColumn) = try openExportSource(dbPath: dbPath)
            var accounts: [ExportedAccount] = []

            // Provider columns are selected only when present, so exporting
            // from a database that predates the migration still works.
            let hasAcctProvider = tableColumns(db, "accounts").contains("provider")
            let credColumns = tableColumns(db, "oauth_credentials")
            let hasCredProvider = credColumns.contains("provider")
            let hasTokenExpiry = credColumns.contains("token_expires_at")

            let acctStmt = try db.prepare("""
                SELECT id, account_name, email, plan, last_updated, sort_order,
                       \(hasAcctProvider ? "provider" : "NULL"), \(scopeColumn)
                FROM accounts a ORDER BY sort_order, id
            """)
            for row in acctStmt {
                guard let id = row[0] as? String else { continue }
                if !includePersonal, AccountScope(stored: row[7] as? String) == .personal {
                    let name = row[2] as? String ?? row[1] as? String ?? id
                    reportSkipped("Skipped personal account: \(name)")
                    continue
                }
                let provider = AccountProvider(stored: row[6] as? String)

                // Codex/OpenAI accounts are host-local (#104): `codex_home`
                // names a local `~/.codex` directory that means nothing on
                // another machine, and any bearer this app still held would
                // be a copy of a secret OpenAI rotates on every use — a copy
                // this export is guaranteed to invalidate the moment it's
                // imported and refreshed elsewhere. Register a Codex account
                // per host instead (`llm-monitor codex add --home`).
                guard provider != .openai else { continue }

                let credStmt = try db.prepare("""
                    SELECT label, source, access_token, refresh_token, expires_at,
                           scopes, subscription_type, rate_limit_tier, is_active,
                           created_at, updated_at, \(credColumns.contains("token_rolled_at") ? "token_rolled_at" : "NULL"),
                           \(hasCredProvider ? "provider" : "NULL"),
                           \(hasTokenExpiry ? "token_expires_at" : "NULL")
                    FROM oauth_credentials WHERE account_id = ?
                """)
                var credentials: [ExportedCredential] = []
                for c in credStmt.bind(id) {
                    credentials.append(ExportedCredential(
                        label: (c[0] as? String) ?? id,
                        source: (c[1] as? String) ?? "token",
                        provider: AccountProvider(stored: c[12] as? String).rawValue,
                        accessToken: c[2] as? String,
                        refreshToken: c[3] as? String,
                        expiresAt: c[4] as? Int64,
                        tokenExpiresAt: c[13] as? String,
                        scopes: c[5] as? String,
                        subscriptionType: c[6] as? String,
                        rateLimitTier: c[7] as? String,
                        isActive: ((c[8] as? Int64) ?? 1) == 1,
                        createdAt: c[9] as? String,
                        updatedAt: c[10] as? String,
                        tokenRolledAt: c[11] as? String
                    ))
                }

                accounts.append(ExportedAccount(
                    id: id,
                    provider: provider.rawValue,
                    accountName: row[1] as? String,
                    email: row[2] as? String,
                    plan: row[3] as? String,
                    lastUpdated: row[4] as? String,
                    sortOrder: Int((row[5] as? Int64) ?? 0),
                    credentials: credentials
                ))
            }

            let now = ISO8601DateFormatter().string(from: Date())
            // Even one Claude account can carry a bare org ID that belongs
            // to a different first seat on the receiving host.
            let containsClaude = accounts.contains { AccountProvider(stored: $0.provider) == .anthropic }
            return ExportBundle(
                formatVersion: containsClaude ? formatVersion : legacyFormatVersion,
                exportedAt: now,
                sourceHost: ProcessInfo.processInfo.hostName,
                accounts: accounts
            )
        } catch let error as SyncError {
            throw error
        } catch {
            throw SyncError.sqlite(error)
        }
    }

    static func exportJSON(
        pretty: Bool = true, dbPath: String = defaultDBPath, includePersonal: Bool = false,
        reportSkipped: (String) -> Void = { _ in }
    ) throws -> Data {
        let bundle = try exportBundle(dbPath: dbPath, includePersonal: includePersonal, reportSkipped: reportSkipped)
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(bundle)
    }

    // MARK: - Import

    struct ImportOutcome {
        let email: String?
        let id: String
        let action: Action

        enum Action: Equatable {
            case created
            case updated
            case skippedNewer  // local record's last_updated is >= the imported one
            case excludedProvider  // provider (e.g. openai/Codex) is host-local; never imported (#104)
            case rejectedIdentity(String)
        }

        var report: String {
            let name = email ?? id
            switch action {
            case .created: return "\(name): created"
            case .updated: return "\(name): updated"
            case .skippedNewer: return "\(name): skippedNewer"
            case .excludedProvider: return "\(name): excludedProvider"
            case .rejectedIdentity(let reason):
                let record = email.map { "\(id) (\($0))" } ?? id
                return "\(record): rejected — \(reason)"
            }
        }
    }

    struct ImportSummary {
        var outcomes: [ImportOutcome] = []
        var created: Int { outcomes.filter { $0.action == .created }.count }
        var updated: Int { outcomes.filter { $0.action == .updated }.count }
        var skipped: Int { outcomes.filter { $0.action == .skippedNewer }.count }
        var excluded: Int { outcomes.filter { $0.action == .excludedProvider }.count }
        var rejected: Int {
            outcomes.filter { outcome in
                if case .rejectedIdentity = outcome.action { return true }
                return false
            }.count
        }

        func report(_ writeLine: (String) -> Void) {
            for outcome in outcomes { writeLine(outcome.report) }
            let rejections = rejected == 0 ? "" : ", \(rejected) rejected (unresolved identity)"
            writeLine("""
                Done: \(created) created, \(updated) updated, \
                \(skipped) skipped (local record was newer or equal), \
                \(excluded) excluded (host-local Codex/OpenAI account)\(rejections).
                """)
        }
    }

    /// Upserts each account on its local row, skipping a local record newer
    /// than or equal to the imported record. Existing local ids are preserved
    /// on match so `usage_history` / `probe_snapshots` rows stay attached.
    @discardableResult
    static func importBundle(_ bundle: ExportBundle, dbPath: String = defaultDBPath) throws -> ImportSummary {
        guard bundle.formatVersion == legacyFormatVersion || bundle.formatVersion == formatVersion else {
            throw SyncError.unsupportedFormat(bundle.formatVersion)
        }
        // A fresh worker has no store yet — that is the *normal* state of the
        // host an import is most needed on (#188). Creating it here is not a
        // new capability: `openDatabase` already opens read-write with
        // `SQLITE_OPEN_CREATE`, and `applySchema` below already exists to bring
        // a pre-migration database up to date. Only the parent directory has to
        // be materialized first, exactly as `UsageStore.ensureDatabase` does,
        // or SQLite answers `SQLITE_CANTOPEN` for a missing `~/.llm-monitor`.
        // Note `exportBundle` keeps its own `databaseMissing` guard: exporting
        // from a host that has never run the app has nothing to read, and
        // conjuring an empty database there would emit an empty bundle that
        // looks like a successful export.
        let isNewDatabase = !FileManager.default.fileExists(atPath: dbPath)
        if isNewDatabase {
            let directory = (dbPath as NSString).deletingLastPathComponent
            if !directory.isEmpty, !FileManager.default.fileExists(atPath: directory) {
                do {
                    try FileManager.default.createDirectory(
                        atPath: directory, withIntermediateDirectories: true
                    )
                } catch {
                    throw SyncError.storeUnwritable(dbPath, error)
                }
            }
        }
        do {
            let db = try openDatabase(dbPath)
            // Match what the app itself creates, so the store this import just
            // materialized behaves identically to one the daemon made: WAL, so
            // a concurrent poll loop reads without blocking the writer.
            if isNewDatabase { try? db.execute("PRAGMA journal_mode=WAL") }
            // Bring the target database up to the current schema first — a host
            // that has never launched the app still has a pre-migration
            // database, and the upserts below write the provider columns.
            try UsageStore.applySchema(db)
            try db.execute("BEGIN IMMEDIATE")
            let conflicts = conflictingClaudeTokens(in: bundle.accounts)
            var summary = ImportSummary()
            for account in bundle.accounts {
                let outcome: ImportOutcome
                if AccountProvider(stored: account.provider) == .anthropic,
                   account.credentials.contains(where: { $0.accessToken.map(conflicts.contains) == true }) {
                    outcome = ImportOutcome(email: account.email, id: account.id, action: .rejectedIdentity(
                        ClaudeSeat.IdentityError.conflictingBatchClaims.localizedDescription))
                } else {
                    outcome = try importAccount(account, db: db)
                }
                summary.outcomes.append(outcome)
            }
            try db.execute("COMMIT")
            return summary
        } catch let error as SyncError {
            throw error
        } catch {
            throw SyncError.sqlite(error)
        }
    }

    private static func conflictingClaudeTokens(in accounts: [ExportedAccount]) -> Set<String> {
        enum Seat: Hashable {
            case named(org: String, email: String)
            case unnamed(id: String)
        }
        let claims = accounts.filter { AccountProvider(stored: $0.provider) == .anthropic }.flatMap { account in
            let seat = ClaudeSeat.normalizedEmail(account.email).map {
                Seat.named(org: ClaudeSeat.org(of: account.id), email: $0)
            } ?? .unnamed(id: account.id)
            return account.credentials.compactMap { credential in credential.accessToken.map { ($0, seat) } }
        }
        return ClaudeSeat.conflictingTokens(in: claims)
    }

    private static func importAccount(_ account: ExportedAccount, db: Connection) throws -> ImportOutcome {
        // A bundle exported before multi-provider support carries no provider;
        // it resolves to Anthropic, which is what those hosts were polling.
        let resolvedProvider = AccountProvider(stored: account.provider)

        // Codex/OpenAI accounts are host-local (#104) and current exports never
        // emit one, but an *older* bundle produced before this change may still
        // carry one. Skip it rather than failing the whole import — importing
        // it would be pointless (`codex_home` is never exported, so there is
        // nothing on this host for the account to read) and any bearer it
        // carries is a copy of a secret this host must not hold.
        guard resolvedProvider != .openai else {
            return ImportOutcome(email: account.email, id: account.id, action: .excludedProvider)
        }
        let provider = resolvedProvider.rawValue

        var targetId = account.id
        var email = account.email
        if resolvedProvider == .anthropic {
            email = ClaudeSeat.normalizedEmail(email)
            let org = ClaudeSeat.org(of: account.id)
            let seats = try ClaudeSeat.stored(in: db)
            do {
                // Current credentials can identify the seat. Retired keys
                // still constrain ownership, including on a later retry.
                let tokens = Set(account.credentials.compactMap(\.accessToken).filter { !$0.isEmpty })
                var commonOwners: Set<String>?
                for token in tokens {
                    let owners = Set(try ClaudeSeat.stored(in: db, matchingToken: token).keys)
                    guard !owners.isEmpty else { continue }
                    let overlap = commonOwners?.intersection(owners) ?? owners
                    guard !overlap.isEmpty else { throw ClaudeSeat.IdentityError.conflictingIdentity }
                    commonOwners = overlap
                }
                targetId = try ClaudeSeat.accountId(
                    org: org, email: email, existing: seats, tokenMatches: commonOwners ?? [], importedId: account.id)
                for token in tokens {
                    try ClaudeSeat.checkRetiredTokenOwner(token, accountId: targetId, in: db)
                }
            } catch let error as ClaudeSeat.IdentityError {
                // Skipping a stale source record requires no writes, even
                // when its bare organization ID does not identify a seat.
                if case .emailRequired = error, account.id == org, seats.keys.contains(org),
                   isLocalAuthoritative(try db.scalar("SELECT last_updated FROM accounts WHERE id = ?", org) as? String,
                                        incoming: account.lastUpdated) {
                    return ImportOutcome(email: email, id: org, action: .skippedNewer)
                }
                return ImportOutcome(email: account.email, id: account.id, action: .rejectedIdentity(error.localizedDescription))
            }
        } else if let email, !email.isEmpty {
            targetId = try db.scalar("""
                SELECT id FROM accounts WHERE email = ? AND COALESCE(provider, 'anthropic') = ? LIMIT 1
                """, email, provider) as? String ?? account.id
        }

        let existing = try db.prepare("SELECT provider, last_updated FROM accounts WHERE id = ?").bind(targetId).stepRow()
        if let existing {
            let localProvider = AccountProvider(stored: existing[0] as? String)
            guard localProvider == resolvedProvider else {
                return ImportOutcome(email: account.email, id: account.id, action: .rejectedIdentity(
                    "The local account belongs to \(localProvider.rawValue). The imported record specifies \(provider)."))
            }
            if isLocalAuthoritative(existing[1] as? String, incoming: account.lastUpdated) {
                return ImportOutcome(email: email, id: targetId, action: .skippedNewer)
            }
        }

        let now = ISO8601DateFormatter().string(from: Date())
        let lastUpdated = account.lastUpdated ?? now

        try db.run("""
            INSERT INTO accounts (id, account_name, email, plan, last_updated, sort_order, provider)
            VALUES (?, ?, ?, ?, ?, COALESCE((SELECT MAX(sort_order) + 1 FROM accounts), 0), ?)
            ON CONFLICT(id) DO UPDATE SET
                account_name = COALESCE(excluded.account_name, accounts.account_name),
                email = COALESCE(excluded.email, accounts.email),
                plan = COALESCE(excluded.plan, accounts.plan),
                last_updated = excluded.last_updated,
                provider = excluded.provider
        """, targetId, account.accountName, email, account.plan, lastUpdated, provider)

        for credential in account.credentials {
            try importCredential(credential, accountId: targetId, db: db)
        }

        return ImportOutcome(email: email, id: targetId, action: existing == nil ? .created : .updated)
    }

    private static func importCredential(_ credential: ExportedCredential, accountId: String, db: Connection) throws {
        let now = ISO8601DateFormatter().string(from: Date())
        let existingId = try db.scalar(
            "SELECT id FROM oauth_credentials WHERE account_id = ? LIMIT 1", accountId
        ) as? Int64
        let existingToken = try db.scalar(
            "SELECT access_token FROM oauth_credentials WHERE account_id = ? LIMIT 1", accountId
        ) as? String

        let provider = AccountProvider(stored: credential.provider).rawValue

        if let credId = existingId {
            // Only bump token_rolled_at when the token value actually changes,
            // mirroring saveCredentialForAccount's roll-clock semantics.
            let tokenChanged = existingToken != credential.accessToken
            if tokenChanged || provider != AccountProvider.anthropic.rawValue {
                try ClaudeSeat.rememberRetiredCredential(credId, in: db)
            }
            try db.run("""
                UPDATE oauth_credentials SET
                    label = ?, source = ?, provider = ?, access_token = ?, refresh_token = ?,
                    expires_at = ?, token_expires_at = ?,
                    scopes = ?, subscription_type = ?, rate_limit_tier = ?,
                    is_active = ?, updated_at = ?,
                    token_rolled_at = CASE WHEN ? THEN ? ELSE token_rolled_at END,
                    last_error = CASE WHEN ? THEN NULL ELSE last_error END
                WHERE id = ?
            """, credential.label, credential.source, provider, credential.accessToken, credential.refreshToken,
                 credential.expiresAt, credential.tokenExpiresAt,
                 credential.scopes, credential.subscriptionType, credential.rateLimitTier,
                 credential.isActive, now, tokenChanged, credential.tokenRolledAt ?? now, tokenChanged, credId)
        } else {
            try db.run("""
                INSERT INTO oauth_credentials (
                    account_id, label, source, provider, access_token, refresh_token,
                    expires_at, token_expires_at, scopes, subscription_type, rate_limit_tier,
                    is_active, created_at, updated_at, token_rolled_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, accountId, credential.label, credential.source, provider,
                 credential.accessToken, credential.refreshToken,
                 credential.expiresAt, credential.tokenExpiresAt,
                 credential.scopes, credential.subscriptionType, credential.rateLimitTier,
                 credential.isActive, credential.createdAt ?? now, now, credential.tokenRolledAt)
        }
    }

    /// True if the local record should win: it has a timestamp at least as
    /// recent as the incoming one, or the incoming record carries no
    /// timestamp to compare against. False (incoming wins) when the local
    /// record has no timestamp but the incoming one does.
    private static func isLocalAuthoritative(_ existing: String?, incoming: String?) -> Bool {
        guard let incoming = incoming, let incomingDate = UsageRecord.parseISO(incoming) else { return true }
        guard let existing = existing, let existingDate = UsageRecord.parseISO(existing) else { return false }
        return existingDate >= incomingDate
    }
}

extension AccountSync.ExportBundle {
    private enum CodingKeys: String, CodingKey {
        case formatVersion, exportedAt, sourceHost, accounts, seatAccounts

        static func accountList(for version: Int) throws -> Self {
            switch version {
            case AccountSync.legacyFormatVersion: return .accounts
            // Old decoders ignore the version number but require `accounts`.
            case AccountSync.formatVersion: return .seatAccounts
            default: throw AccountSync.SyncError.unsupportedFormat(version)
            }
        }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try values.decode(Int.self, forKey: .formatVersion)
        exportedAt = try values.decode(String.self, forKey: .exportedAt)
        sourceHost = try values.decode(String.self, forKey: .sourceHost)
        accounts = try values.decode([AccountSync.ExportedAccount].self, forKey: .accountList(for: formatVersion))
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(formatVersion, forKey: .formatVersion)
        try values.encode(exportedAt, forKey: .exportedAt)
        try values.encode(sourceHost, forKey: .sourceHost)
        try values.encode(accounts, forKey: .accountList(for: formatVersion))
    }
}
