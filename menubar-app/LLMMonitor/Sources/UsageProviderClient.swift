import Foundation

/// The types every provider client shares: the usage reading each one returns
/// (`ProviderUsageSnapshot`) and the errors each one raises
/// (`ProviderAPIError`).
///
/// There is no shared client protocol. `OAuthPoller` holds each client as its
/// concrete type, and each client's fetch takes what its own transport needs:
/// a bearer for Anthropic and `wham/usage`, a key for z.ai, nothing at all for
/// `codex app-server`.
///
/// Portable core: no AppKit / SwiftUI / Combine / os.Logger — builds on Linux.

// MARK: - Usage snapshot

/// One provider-agnostic usage reading for one account.
struct ProviderUsageSnapshot {
    let provider: AccountProvider
    /// Stable per-provider account key — Anthropic's organization id, OpenAI's
    /// `account_id`. This is what the `accounts.id` column holds.
    let accountKey: String
    let httpStatus: Int
    let rateLimit: RateLimitSnapshot
    /// Identity the provider volunteered alongside usage. OpenAI's usage
    /// response carries `email` / `plan_type`; Anthropic's headers carry
    /// neither, so both are nil there.
    let email: String?
    let plan: String?
    /// Verbatim wire fields (Anthropic: every `anthropic-*` response header;
    /// OpenAI: the flattened JSON body). Archived per poll so fields the
    /// provider adds are captured even before we interpret them.
    let rawFields: [String: String]

    init(
        provider: AccountProvider,
        accountKey: String,
        httpStatus: Int,
        rateLimit: RateLimitSnapshot,
        email: String? = nil,
        plan: String? = nil,
        rawFields: [String: String] = [:]
    ) {
        self.provider = provider
        self.accountKey = accountKey
        self.httpStatus = httpStatus
        self.rateLimit = rateLimit
        self.email = email
        self.plan = plan
        self.rawFields = rawFields
    }
}

// MARK: - Errors

/// Errors any provider client can raise. Historically named
/// `AnthropicAPIError`; that name survives as a typealias (see
/// `AnthropicAPI.swift`) so existing `catch AnthropicAPIError.unauthorized`
/// sites keep working unchanged.
///
/// Not `Equatable` — match with `if case .unauthorized = error`.
enum ProviderAPIError: Error, LocalizedError {
    case unauthorized
    case httpError(Int)
    case invalidResponse
    case networkError(Error)

    /// `.unauthorized`'s description, spelled once because it is also a stored
    /// marker: a failed poll persists it to `oauth_credentials.last_error`, and
    /// `RankingExporter` reads that exact value back as "this credential is
    /// rejected" (`blocked`). Change the wording here and both sides move.
    static let unauthorizedMessage = "Unauthorized — token may be expired or revoked"

    var errorDescription: String? {
        switch self {
        case .unauthorized:
            return Self.unauthorizedMessage
        case .httpError(let code):
            return "HTTP error \(code)"
        case .invalidResponse:
            return "Invalid response from API"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        }
    }

    var isTransient: Bool {
        switch self {
        case .httpError(let code):
            return (500...599).contains(code)
        case .networkError:
            return true
        case .unauthorized, .invalidResponse:
            return false
        }
    }
}
