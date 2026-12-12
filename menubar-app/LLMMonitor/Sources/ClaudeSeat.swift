import Foundation

/// Claude tokens identify their organization, which can contain several
/// seats with independent quotas. Keep the first seat's legacy org id and
/// give additional seats stable ids derived from their configured emails.
enum ClaudeSeat {
    private static let separator: Character = ":"

    enum IdentityError: LocalizedError {
        case emailRequired
        case conflictingIdentity

        var errorDescription: String? {
            switch self {
            case .emailRequired:
                return "This organization already has an account. Enter the seat’s email, or use Roll Token for the existing account."
            case .conflictingIdentity:
                return "This token or email conflicts with an existing Claude seat. Check the seat and its email before importing."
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

    /// Roll Token names a row before it validates the new token over the network.
    /// Capture the selection even for a seat that has no credential yet.
    struct SelectedCredential: Equatable {
        let email: String?
        let id: Int64?
        let token: String?
    }

    static func selection(in db: Connection, accountId: String) throws -> [SelectedCredential] {
        let rows = try db.prepare("""
            SELECT a.email, c.id, c.access_token FROM accounts a
            LEFT JOIN oauth_credentials c ON c.account_id = a.id
            WHERE a.id = ? AND COALESCE(a.provider, 'anthropic') = 'anthropic'
            ORDER BY c.id
            """).bind(accountId)
        var selection: [SelectedCredential] = []
        while let row = try rows.stepRow() {
            selection.append(SelectedCredential(email: normalizedEmail(row[0] as? String),
                                                id: row[1] as? Int64, token: row[2] as? String))
        }
        guard !selection.isEmpty else { throw IdentityError.conflictingIdentity }
        return selection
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
