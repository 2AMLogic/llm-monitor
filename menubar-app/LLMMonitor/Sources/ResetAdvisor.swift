import Foundation

/// Flags which account should spend a stored limit reset, read-only (#303).
/// The operator spends resets by hand (operator, 2026-11-17: "it is probably
/// fine for us to manually trigger resets; for now we just want to flag when
/// resets should be used") — nothing in this file or its callers makes any
/// network call at all; every input is a value already stored by the poller.
///
/// The policy is the one approved for Z.ai on 2026-11-16, generalised. Flag
/// "use a reset" for an account holding an unused reset that is usable now,
/// and either:
///
/// 1. **Spent and far from recovery** — the weekly window is at least 97%
///    used, the natural reset is more than 24 h away, and the provider's pool
///    is short (fewer than 75% of that provider's accounts usable); or
/// 2. **Expiring** — the reset expires within 14 days and the weekly window
///    is at least 97% used (pool shortage not required).
///
/// Never a flag to clear only a 5-hour block: every rule gates on the weekly
/// window, and a full session window alone enters no rule. Separately, a
/// quieter "expires soon, unused" notice fires for a reset within 48 h of its
/// expiry regardless of usage, so nothing lapses unseen.
///
/// Unknown stays unknown: a nil input means "this reading did not report it",
/// never 0 — an account whose credential cannot read reset data (e.g. a
/// Claude token rejected on scope, #285) advises nothing and surfaces read
/// "resets: unknown". Of the Codex shapes, `wham/usage` carries no expiry
/// (#298), so only rule 1 fires from it; `codex app-server` carries each
/// credit's own expiry (#392), so rules 2 and the notice fire from it too.
/// Pasted Claude readings report each grant's own balance, usability and expiry.
///
/// Portable core: Foundation only, no AppKit / SwiftUI / Combine / os.Logger
/// — builds and tests on Linux.
enum ResetAdvisor {
    /// The thresholds, in one place — the operator tuned these once, so no
    /// surface may restate them as literals.
    enum ResetPolicy {
        /// Rule gate: the weekly window is at least this used (percent, 0–100).
        static let weeklyUsedPercent: Double = 97.0
        /// Rule 1: the natural weekly reset is strictly more than this far away.
        static let recoveryHorizon: TimeInterval = 24 * 3600
        /// Rule 1: the provider pool is short when strictly fewer than this
        /// fraction of its accounts are usable (`ProviderPoolSummary.Tally`).
        static let poolShortFraction: Double = 0.75
        /// Rule 2: the reset expires within this horizon.
        static let expiringHorizon: TimeInterval = 14 * 86400
        /// The quiet notice: a held reset expires within this horizon.
        static let noticeHorizon: TimeInterval = 48 * 3600
    }

    /// The reset state one account's latest reading reports. Every field nil
    /// means **unknown** — the reading carried no reset data — never 0. The
    /// Codex shapes fill it: `wham/usage` (#298) gives `usableNow`/`count`
    /// and no expiry, `codex app-server` (#392) gives `count` plus the
    /// per-credit expiry that makes `endsAt` known. For Claude these fields
    /// summarize the import, and the grants carry the inputs for advice.
    struct Resets: Sendable, Equatable {
        /// An unused reset could be spent right now: `wham`'s
        /// `applicable_available_count > 0`, or — for the app-server shape,
        /// which reports no applicable count — an `available` credit whose
        /// expiry is still in the future (see `resets(from:now:)`).
        var usableNow: Bool?
        /// How many unused resets the account holds (`available_count`).
        var count: Int?
        /// When the stored reset lapses: the earliest unexpired `available`
        /// credit's `expiresAt` for the app-server shape; nil for the `wham`
        /// shape, which reports no expiry. For Claude this is the earliest
        /// expiry among grants with a positive reported balance.
        var endsAt: Date?
        /// Claude reports usability and expiry per grant. Its account summary
        /// can combine values from different grants, so advice uses these rows.
        var claudeGrants: [ClaudeResetCredits.Grant]?

        /// False only when the reading reported *nothing* about resets at
        /// all — the "resets: unknown" case.
        var isKnown: Bool { usableNow != nil || count != nil }

        /// Whether at least one unused reset is held: a known positive count,
        /// or usability implying at least one exists.
        var holdsUnused: Bool { (count ?? 0) > 0 || usableNow == true }
    }

    /// The window state the rules gate on, from one account's latest reading.
    /// Percents are 0–100, as stored in `usage_history`.
    struct Usage: Sendable, Equatable {
        /// The weekly window's used percent. The gate for both rules.
        var weeklyUsedPercent: Double?
        /// When the weekly window recovers on its own (rule 1's horizon).
        var weeklyResetsAt: Date?
        /// The 5-hour window's used percent, carried **only** so the exclusion
        /// is expressible: a full 5h block never justifies a reset, and no
        /// rule below consults this field. The unit test pins that.
        var sessionUsedPercent: Double?
    }

    /// The provider pool's state: what fraction of that provider's accounts
    /// are usable right now (`ProviderPoolSummary.Tally` — reused, never
    /// recounted). nil when the pool is empty or unmeasured.
    struct Pool: Sendable, Equatable {
        var usableFraction: Double?

        init(usableFraction: Double?) {
            self.usableFraction = usableFraction
        }

        /// From the shared pool tally (#297). A tally with no accounts yields
        /// nil — an unmeasured pool never reads as "not short".
        init(tally: ProviderPoolSummary.Tally?) {
            guard let tally = tally, tally.total > 0 else {
                self.usableFraction = nil
                return
            }
            self.usableFraction = Double(tally.usable) / Double(tally.total)
        }
    }

    /// In policy order, most urgent first.
    enum State: Int, Sendable, Equatable {
        /// Rule 2: spend one because it lapses soon.
        case expiring
        /// Rule 1: spend one because the pool is short and the window is far
        /// from recovering.
        case useNow
        /// The quiet 48 h notice — nothing lapses unseen.
        case expiresSoon
        case none

        /// `ranking.json`'s `reset_advice.state` spelling.
        var jsonKey: String {
            switch self {
            case .none: return "none"
            case .useNow: return "use_now"
            case .expiring: return "expiring"
            case .expiresSoon: return "expires_soon"
            }
        }
    }

    struct Advice: Sendable, Equatable {
        let state: State
        /// Operator-readable cause; nil only for `.none`.
        let reason: String?
        /// The reset's own expiry when the reading reports one (a `codex
        /// app-server` credit, #392; the Claude feed, #285); nil for the
        /// `wham/usage` shape, which reports none.
        let expiresAt: Date?

        static let none = Advice(state: .none, reason: nil, expiresAt: nil)

        /// Among grants with the same advice, prefer the earliest known deadline.
        fileprivate var priority: (Int, TimeInterval) {
            (state.rawValue, expiresAt?.timeIntervalSinceReferenceDate ?? .infinity)
        }
    }

    /// The Codex mapping (#298, #392), spelled once so the usability rule
    /// cannot drift between surfaces. nil credits (a rollout / loom-live
    /// reading, a non-OpenAI account) map to the all-unknown struct.
    ///
    /// Which rule applies is decided by the reading's **shape**, which the
    /// archive keeps distinguishable:
    ///
    /// - `wham/usage` reports an applicable count and no per-credit expiry:
    ///   `usableNow` is `applicable_available_count > 0` (unknown when that
    ///   count is absent), and `endsAt` stays nil.
    /// - `codex app-server` (codex-cli 0.171) reports each credit's own
    ///   `status` and `expiresAt` and **no** applicable count, so usability
    ///   is **inferred**: it needs a reported `availableCount` > 0 **and** an
    ///   `available` credit whose expiry is strictly after `now`; `endsAt` is
    ///   the earliest such expiry. A zero count reports nothing usable, a
    ///   missing count is unknown (`usableNow` nil), and a reading whose
    ///   credits have all lapsed keeps its count, reports nothing usable, and
    ///   advises nothing.
    ///
    /// That inference is this app's reading of the provider's own `status`
    /// word — no reset has been spent to confirm it — so it gates advice
    /// only; nothing here or in any caller spends one. `now` is passed in
    /// for the same reason `advise` takes it: pure, and testable at a fixed
    /// instant.
    static func resets(from credits: OpenAIUsageResponse.ResetCredits?, now: Date) -> Resets {
        guard let credits else {
            return Resets(usableNow: nil, count: nil, endsAt: nil)
        }
        if let expiries = credits.availableExpiresAt {
            // Usable needs BOTH inputs (#392): a positive reported count and
            // an unexpired `available` credit. A zero count reports nothing
            // usable whatever the entries say; a missing count is unknown,
            // never "usable" — the same absent-is-unknown rule as `wham`.
            guard let count = credits.availableCount else {
                return Resets(usableNow: nil, count: nil, endsAt: nil)
            }
            let unexpired = expiries.filter { $0 > now }
            guard count > 0 else {
                return Resets(usableNow: false, count: count, endsAt: nil)
            }
            return Resets(
                usableNow: !unexpired.isEmpty,
                count: count,
                endsAt: unexpired.min()
            )
        }
        return Resets(
            usableNow: credits.applicableAvailableCount.map { $0 > 0 },
            count: credits.availableCount,
            endsAt: nil
        )
    }

    /// The resets for one stored reading, whichever provider fed it: a pasted
    /// Claude `cedar_ember` reading (#285) if present, else the Codex credits.
    static func resets(
        claudeResets: ClaudeResetCredits.Reading?,
        codexCredits: OpenAIUsageResponse.ResetCredits?,
        now: Date
    ) -> Resets {
        if let claude = claudeResets { return ClaudeResetCredits.resets(from: claude) }
        return resets(from: codexCredits, now: now)
    }

    /// Convenience over a `UsageRecord` carrying both provider fields.
    static func resets(for record: UsageRecord, now: Date) -> Resets {
        resets(claudeResets: record.claudeResets, codexCredits: record.resetCredits, now: now)
    }

    static func advise(usage: Usage, resets: Resets, pool: Pool, now: Date) -> Advice {
        guard let grants = resets.claudeGrants else {
            return evaluate(usage: usage, resets: resets, pool: pool, now: now)
        }
        return grants.lazy.filter { ($0.resetsLeft ?? 0) > 0 }.map { grant in
            let held = Resets(usableNow: grant.usableNow, count: grant.resetsLeft, endsAt: grant.endsAtDate)
            return evaluate(usage: usage, resets: held, pool: pool, now: now)
        }.min { $0.priority < $1.priority } ?? .none
    }

    /// Apply the rules to a single Claude grant or a Codex credit reading.
    private static func evaluate(usage: Usage, resets: Resets, pool: Pool, now: Date) -> Advice {
        guard resets.isKnown else { return .none }

        // A reset whose expiry has already passed is gone — it cannot be
        // spent, and it is not "expiring soon" either. Advise nothing.
        if let endsAt = resets.endsAt, endsAt <= now { return .none }

        // Rule 2 — expiring (checked before rule 1: when both hold, the
        // expiry is the binding urgency, since the reset is gone entirely
        // after `ends_at`).
        if let endsAt = resets.endsAt {
            let until = endsAt.timeIntervalSince(now)
            if until > 0, until <= ResetPolicy.expiringHorizon,
               resets.usableNow == true,
               let weekly = usage.weeklyUsedPercent,
               weekly >= ResetPolicy.weeklyUsedPercent {
                return Advice(
                    state: .expiring,
                    reason: "weekly \(percentText(weekly))% used — stored reset expires in \(formatInterval(until))",
                    expiresAt: endsAt
                )
            }
        }

        // Rule 1 — spent, far from recovery, pool short.
        if resets.usableNow == true,
           let weekly = usage.weeklyUsedPercent,
           weekly >= ResetPolicy.weeklyUsedPercent,
           let resetAt = usage.weeklyResetsAt,
           resetAt.timeIntervalSince(now) > ResetPolicy.recoveryHorizon,
           let fraction = pool.usableFraction,
           fraction < ResetPolicy.poolShortFraction {
            return Advice(
                state: .useNow,
                reason: "weekly \(percentText(weekly))% used, window recovers in \(formatInterval(resetAt.timeIntervalSince(now))), pool \(poolPercentText(fraction))% usable — spend a stored reset",
                expiresAt: resets.endsAt
            )
        }

        // The quiet notice — regardless of usage, so a held reset never
        // lapses unseen. Fires only when no rule above already said "use it":
        // a flagged reset is by definition not lapsing silently.
        if let endsAt = resets.endsAt {
            let until = endsAt.timeIntervalSince(now)
            if until > 0, until <= ResetPolicy.noticeHorizon, resets.holdsUnused {
                return Advice(
                    state: .expiresSoon,
                    reason: "unused stored reset expires in \(formatInterval(until))",
                    expiresAt: endsAt
                )
            }
        }

        return .none
    }

    /// What a surface should say about one account's resets, or nil for
    /// nothing at all. The shared wording for the CLI column and the popover
    /// tooltip; surfaces that render state (badge colour, marker) switch on
    /// `advise` directly.
    static func displayLine(usage: Usage, resets: Resets, pool: Pool, now: Date) -> String? {
        guard resets.isKnown else { return "resets: unknown" }
        let advice = advise(usage: usage, resets: resets, pool: pool, now: now)
        return advice.state == .none ? nil : advice.reason
    }

    /// The record-aware line. A Claude row with a pasted reading says what it
    /// holds (count, scope, expiry, age — labelled stale when old, #285)
    /// unless the advisor has something actionable to say, in which case the
    /// advice leads and a stale reading is flagged after it.
    static func displayLine(record: UsageRecord, poolTally: ProviderPoolSummary.Tally?, now: Date) -> String? {
        let inputs = recordInputs(record, poolTally: poolTally, now: now)
        let base = displayLine(usage: inputs.usage, resets: inputs.resets, pool: inputs.pool, now: now)
        guard let claude = record.claudeResets else { return base }
        let summary = ClaudeResetCredits.summaryLine(claude, now: now)
        guard let advice = base else { return summary }
        return ClaudeResetCredits.isStale(claude, now: now) ? advice + " [stale reading]" : advice
    }

    /// Advisor inputs from one stored reading plus its provider's tally — the
    /// wiring every surface repeats otherwise (#303).
    static func advise(record: UsageRecord, poolTally: ProviderPoolSummary.Tally?, now: Date) -> Advice {
        let inputs = recordInputs(record, poolTally: poolTally, now: now)
        return advise(usage: inputs.usage, resets: inputs.resets, pool: inputs.pool, now: now)
    }

    private static func recordInputs(
        _ record: UsageRecord,
        poolTally: ProviderPoolSummary.Tally?,
        now: Date
    ) -> (usage: Usage, resets: Resets, pool: Pool) {
        (
            usage: Usage(
                weeklyUsedPercent: record.weeklyAllPercent,
                weeklyResetsAt: UsageRecord.parseISO(record.weeklyReset),
                sessionUsedPercent: record.sessionPercent
            ),
            resets: resets(for: record, now: now),
            pool: Pool(tally: poolTally)
        )
    }

    private static func percentText(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    private static func poolPercentText(_ fraction: Double) -> String {
        String(Int((fraction * 100).rounded()))
    }
}
