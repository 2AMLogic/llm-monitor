import Foundation

/// Claude tokens identify their organization, which can contain several
/// seats with independent quotas. Keep the first seat's legacy org id and
/// give additional seats stable ids derived from their configured emails.
enum ClaudeSeat {
    private static let separator: Character = ":"

    enum IdentityError: LocalizedError {
        case emailRequired
        case conflictingIdentity
        case conflictingBatchClaims
        case selectionChanged
        case importChanged

        var errorDescription: String? {
            switch self {
            case .emailRequired:
                return "This organization already has an account. Enter the seat’s email, or use Roll Token for the existing account."
            case .conflictingIdentity:
                return "This token or email conflicts with an existing Claude seat. Check the seat and its email before importing."
            case .conflictingBatchClaims:
                return "Multiple Claude seats claim this token in the same import. Check the seat assignments and retry."
            case .selectionChanged:
                return "This Claude seat or its credential changed. Close Roll Token and reopen it for the current seat."
            case .importChanged:
                return "The Claude seat or its credential changed during validation. Retry with the current token."
            }
        }
    }

    /// The organization part of either a bare or a compound account id.
    static func org(of accountId: String) -> String {
        guard let i = accountId.firstIndex(of: separator) else { return accountId }
        return String(accountId[..<i])
    }

    static func normalizedEmail(_ email: String?) -> String? {
        guard let value = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.contains(separator), looksLikeEmailAddress(value) else { return nil }
        return value
    }

    /// A pasted or wrapped token can contain whitespace around or between its characters.
    static func normalizedToken(_ token: String) -> String {
        token.filter { !$0.isWhitespace }
    }

    /// Detect competing assignments before any one entry can claim the token.
    static func conflictingTokens<Seat: Hashable>(in claims: [(token: String, seat: Seat)]) -> Set<String> {
        var claimsByToken: [String: Seat] = [:]
        var conflicts = Set<String>()
        for (token, seat) in claims where !token.isEmpty {
            if let prior = claimsByToken.updateValue(seat, forKey: token), prior != seat {
                conflicts.insert(token)
            }
        }
        return conflicts
    }

    /// Seat and credential identity at the start of a rotation.
    struct Selection: Equatable {
        struct Credential: Equatable {
            let id: Int64
            let token: String?
            let active: Bool
        }

        let accountId: String
        let email: String?
        var credentials: [Credential] = []

        var activeToken: String? { credentials.first(where: \.active)?.token }
    }

    /// Read the entire selection in one SQLite snapshot, including tokenless rows.
    static func selections(in db: Connection, accountId: String? = nil) throws -> [String: Selection] {
        let rows = try db.prepare("""
            SELECT a.id, a.email, c.id, c.access_token, c.is_active FROM accounts a
            LEFT JOIN oauth_credentials c ON c.account_id = a.id
            WHERE COALESCE(a.provider, 'anthropic') = 'anthropic' AND (? IS NULL OR a.id = ?)
            ORDER BY c.id
            """).bind(accountId, accountId)
        var selections: [String: Selection] = [:]
        while let row = try rows.stepRow() {
            guard let id = row[0] as? String else { continue }
            let seat = Selection(accountId: id, email: normalizedEmail(row[1] as? String))
            if let credentialId = row[2] as? Int64 {
                selections[id, default: seat].credentials.append(
                    Selection.Credential(id: credentialId, token: row[3] as? String, active: row[4] as? Int64 == 1))
            } else {
                selections[id] = seat
            }
        }
        return selections
    }

    static func matchingToken(_ token: String, in selections: [String: Selection]) -> Set<String> {
        Set(selections.values.filter { seat in
            seat.credentials.contains { $0.token == token }
        }.map(\.accountId))
    }

    /// Local Claude seats, optionally restricted to those holding a particular credential.
    static func stored(in db: Connection, matchingToken token: String? = nil) throws -> [String: String?] {
        let query = "SELECT id, email FROM accounts WHERE COALESCE(provider, 'anthropic') = 'anthropic'"
        let rows: Statement
        if let token {
            rows = try db.prepare(query + """
                 AND id IN (SELECT account_id FROM oauth_credentials
                            WHERE access_token = ? AND COALESCE(provider, 'anthropic') = 'anthropic')
                """).bind(token)
        } else {
            rows = try db.prepare(query)
        }
        var seats: [String: String?] = [:]
        while let row = try rows.stepRow() {
            if let id = row[0] as? String { seats.updateValue(row[1] as? String, forKey: id) }
        }
        return seats
    }

    /// Keep a fingerprint when a credential is replaced. The caller holds
    /// the same write transaction through recording it and changing the row.
    static func rememberRetiredCredential(_ credentialId: Int64, in db: Connection) throws {
        let rows = try db.prepare("""
            SELECT account_id, access_token FROM oauth_credentials
            WHERE id = ? AND COALESCE(provider, 'anthropic') = 'anthropic'
            """).bind(credentialId)
        guard let row = try rows.stepRow(), let id = row[0] as? String,
              let token = row[1] as? String, !token.isEmpty else { return }
        try db.run("""
            INSERT OR IGNORE INTO claude_retired_tokens (fingerprint, account_id) VALUES (?, ?)
            """, SHA256.hex(Data(token.utf8)), id)
    }

    /// A retired key can disqualify an otherwise resolved seat. Only a
    /// current credential can identify a seat when the input has no email.
    static func checkRetiredTokenOwner(_ token: String, accountId: String, in db: Connection) throws {
        let rows = try db.prepare("SELECT account_id FROM claude_retired_tokens WHERE fingerprint = ?")
            .bind(SHA256.hex(Data(token.utf8)))
        guard let first = try rows.stepRow() else { return }
        if first[0] as? String == accountId { return }
        while let row = try rows.stepRow() {
            if row[0] as? String == accountId { return }
        }
        throw IdentityError.conflictingIdentity
    }

    /// Resolve a single destination before writing credentials or usage. An
    /// exact credential match or an explicit seat selection can identify a
    /// seat without an email. A new token alone identifies only its org.
    static func accountId(
        org: String, email: String?, existing: [String: String?],
        tokenMatches: Set<String> = [], selectedId: String? = nil, importedId: String? = nil
    ) throws -> String {
        let seats = existing.filter { Self.org(of: $0.key) == org }
        if let selectedId {
            guard seats.keys.contains(selectedId),
                  tokenMatches.isEmpty || tokenMatches.contains(selectedId) else {
                throw IdentityError.conflictingIdentity
            }
            return selectedId
        }

        let email = normalizedEmail(email)
        let namedSeats = email.map { email in
            seats.keys.filter { normalizedEmail(seats[$0] ?? nil) == email }
        } ?? []
        if !tokenMatches.isEmpty {
            let namedMatches = namedSeats.filter { tokenMatches.contains($0) }
            if namedMatches.count == 1, let id = namedMatches.first { return id }
            guard tokenMatches.count == 1, let id = tokenMatches.first, seats.keys.contains(id),
                  email == nil || (namedSeats.isEmpty && normalizedEmail(seats[id] ?? nil) == nil) else {
                throw IdentityError.conflictingIdentity
            }
            return id
        }

        if namedSeats.count == 1, let id = namedSeats.first { return id }
        guard namedSeats.isEmpty else { throw IdentityError.conflictingIdentity }

        // Bundles carry the source host's ID. Keep it when available. An
        // occupied bare org ID can belong to a different first seat on this host.
        if let importedId {
            if !seats.keys.contains(importedId) { return importedId }
            if email == nil, importedId != org { return importedId }
        }
        if seats.isEmpty { return org }
        guard let email else { throw IdentityError.emailRequired }

        // Keep an unnamed legacy seat's history with its current credential.
        let id = "\(org)\(separator)seat-\(SHA256.hex(Data(email.utf8)))"
        guard !seats.keys.contains(id) else { throw IdentityError.conflictingIdentity }
        return id
    }
}
