import Foundation

/// Claude account ids for seats that share an organization.
///
/// A Claude account's id is the `anthropic-organization-id` its token reports.
/// Two members of one Team report the same organization, so keyed by org alone
/// the second seat's token lands on the first seat's row and their readings mix,
/// though each seat has its own limits.
///
/// The first seat of an org keeps the bare org id (every existing database stays
/// valid, no history moves). A further seat with another email gets
/// `<org>:<email>`. `org(of:)` recovers the organization from either form.
enum ClaudeSeat {
    static let separator: Character = ":"

    /// The organization part of an account id: the id itself, or what precedes `:`.
    static func org(of accountId: String) -> String {
        guard let i = accountId.firstIndex(of: separator) else { return accountId }
        return String(accountId[..<i])
    }

    /// The account id for a token that reports `org`, given the email it was
    /// declared with and the Claude rows already stored (id → lowercased email,
    /// nil when unknown). Pure, for the self-test.
    ///
    /// - A row of this org with the same email: that row (keeps its id, bare or not).
    /// - No email, or the bare org row has no email or does not exist: the bare org.
    /// - The bare org row belongs to another email: `<org>:<email>`.
    static func accountId(org: String, email: String?, existing: [String: String?]) -> String {
        guard let email = email?.lowercased().trimmingCharacters(in: .whitespaces), !email.isEmpty else { return org }
        if let hit = existing.first(where: { Self.org(of: $0.key) == org && $0.value == email }) {
            return hit.key
        }
        guard let bare = existing[org], let bareEmail = bare, bareEmail != email else { return org }
        return "\(org)\(separator)\(email)"
    }
}
