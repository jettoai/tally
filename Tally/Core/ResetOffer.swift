import Foundation

/// What one account has to spend, answered for EVERY account. Foundation only, so the redeem
/// suite compiles it standalone; `RedeemAction.Offer` is this type.
///
/// Four states per account (available / used / not supported / unknown), and unknown is drawn
/// rather than hidden: an account nobody has observed must not read as an account with nothing.
enum ResetOffer: Equatable {
    /// Codex: `n` banked resets, spent soonest-expiry-first.
    case codexCredits(Int)
    /// Codex read fine and reports zero banked. Worded "no banked resets", never "used": zero
    /// cannot tell a spent credit from one never granted.
    case codexNone
    /// Codex read fine and the response has no reset-banking key at all for this login.
    case codexNotReported
    /// Codex could not say this round: the read failed with nothing held over, or a credit is
    /// still mid-redeem.
    case codexUnknown
    /// Claude's session-limit reset, in all four of its states, `unknown` included.
    case claudeSessionLimit(LimitResetState)

    /// The one decision. `claudeState` is what the Claude record (and its flag cache) says; the
    /// Codex side reads only the usage.
    static func of(_ usage: AccountUsage, claudeState: LimitResetState) -> ResetOffer {
        if usage.providerID == "claude" { return .claudeSessionLimit(claudeState) }
        if let count = usage.resetCreditsAvailable {
            if count > 0 { return .codexCredits(count) }
            if usage.resetCredits?.contains(where: { $0.status == "redeeming" }) == true {
                return .codexUnknown
            }
            return .codexNone
        }
        // A missing count is "not reported" only on a read that worked. A failed one, or one with
        // no windows, cannot tell an absent key from a lost answer.
        let readWorked = usage.error == nil && !usage.lastRefreshFailed && !usage.metrics.isEmpty
        return readWorked ? .codexNotReported : .codexUnknown
    }

    /// The state's name in the snapshot and `tally status`: available, used, notSupported, unknown.
    var stateName: String {
        switch self {
        case .codexCredits: return "available"
        case .codexNone: return "used"
        case .codexNotReported: return "notSupported"
        case .codexUnknown: return "unknown"
        case .claudeSessionLimit(let state):
            switch state {
            case .available: return "available"
            case .used: return "used"
            case .notEnabled: return "notSupported"
            case .unknown: return "unknown"
            }
        }
    }
}

/// How close a banked reset's expiry is, for the card's colour. Unknown is its own answer.
enum ResetExpiryUrgency: Equatable {
    case unknown, distant, thisWeek, soon, final

    static func of(_ expiry: Date?, now: Date) -> ResetExpiryUrgency {
        guard let expiry else { return .unknown }
        let left = expiry.timeIntervalSince(now)
        if left <= 6 * 3_600 { return .final }
        if left <= 48 * 3_600 { return .soon }
        if left < 7 * 86_400 { return .thisWeek }
        return .distant
    }
}

/// The Claude state a card shows: an unobserved account whose CLI path is off is "not supported
/// here" (redeemable on claude.ai only). The flag never overrides a state a sentence settled.
func claudeResetState(observed: LimitResetState, flagsOff: Bool?) -> LimitResetState {
    observed == .unknown && flagsOff == true ? .notEnabled : observed
}
