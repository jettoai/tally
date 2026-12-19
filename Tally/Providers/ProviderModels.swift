import Foundation

/// The kind of usage window a metric represents.
enum MetricKind: String, Sendable, Codable, Hashable {
    case session      // rolling short window (e.g. Claude 5h)
    case weeklyAll    // 7-day window across all models
    case weeklyModel  // 7-day window scoped to one model tier (e.g. Opus/Fable)
    case other
}

/// Provider-reported severity. Preferring the provider's own value over a local threshold means
/// the colour matches exactly what the vendor's dashboard shows.
/// The raw value is written to the last-good cache (the app's own defaults, LastGoodCache); a build older
/// than "exhausted" fails to decode it and starts from an empty cache, the same path as damaged data.
/// snapshot.json carries no severity.
enum MetricSeverity: String, Sendable, Codable, Hashable {
    case normal, warning, critical, exhausted, unknown

    init(apiValue: String?) {
        switch apiValue?.lowercased() {
        case "normal", "ok": self = .normal
        case "warning", "warn", "near_limit": self = .warning
        case "critical", "exceeded", "over": self = .critical
        default: self = .unknown
        }
    }

    /// Severity by how much is left: nothing left (100% used or more) is exhausted, under 20% remaining
    /// is critical (red), under 50% is warning (amber). Keyed on remaining so the thresholds read the
    /// way a user thinks about a quota.
    static func fromUsedPercent(_ percent: Double) -> MetricSeverity {
        if percent >= 100 { return .exhausted }
        let remaining = 100 - percent
        if remaining < 20 { return .critical }
        if remaining < 50 { return .warning }
        return .normal
    }

    /// Critical or past it: the states whose card says "Near limit" / "Limit reached".
    var isAtOrPastCritical: Bool { self == .critical || self == .exhausted }
}

/// One normalized usage window. Every provider maps its response into these so the UI is
/// provider-agnostic. `usedPercent` is the source of truth; `remainingPercent` is derived, so the
/// used/remaining display toggle never needs a recompute in the mapper.
struct UsageMetric: Identifiable, Hashable, Sendable, Codable {
    var id: String
    var kind: MetricKind
    var label: String
    var modelName: String?
    var usedPercent: Double
    var severity: MetricSeverity
    var resetsAt: Date?
    /// The provider marked this as the limit currently binding the account (Claude `is_active`).
    var isActive: Bool

    var remainingPercent: Double { max(0, 100 - usedPercent) }
    var isModelScoped: Bool { kind == .weeklyModel }

    /// The 5-hour and weekly windows by kind, each nil when the provider did not report it, so a
    /// column headed "5h" never shows the weekly figure of a plan that has only a weekly limit
    /// (a ChatGPT Plus account on Codex).
    static func columns(_ metrics: [UsageMetric]) -> (session: UsageMetric?, weekly: UsageMetric?) {
        (metrics.first { $0.kind == .session }, metrics.first { $0.kind == .weeklyAll })
    }
}

extension Array where Element == UsageMetric {
    /// Guarantee unique ids so a SwiftUI `ForEach` never sees duplicate `Identifiable` ids (which
    /// produce undefined rendering). Degenerate provider responses (e.g. two model windows with no
    /// name) can otherwise collide on a derived id.
    func uniquingIDs() -> [UsageMetric] {
        var counts: [String: Int] = [:]
        return map { metric in
            let seen = counts[metric.id, default: 0]
            counts[metric.id] = seen + 1
            guard seen > 0 else { return metric }
            var copy = metric
            copy.id = "\(metric.id)#\(seen + 1)"
            return copy
        }
    }
}

/// A discovered account of a provider. `locator` is opaque provider-specific addressing (for Claude:
/// keychain service + config dir) so the UI never needs provider internals.
struct ProviderAccount: Identifiable, Hashable, Sendable {
    var id: String
    var providerID: String
    var label: String
    var locator: [String: String]
    /// The CLI config home to launch this account with (`CLAUDE_CONFIG_DIR` / `CODEX_HOME`) -
    /// exported in the usage snapshot so the `tally` CLI can pick and launch the best account.
    var launchHome: String?
    /// Signed out, but the home is still on disk (KnownAccounts.swift). It keeps its home because
    /// that is what the login probe asks about and what "Renew login" acts on - and it must not
    /// keep the right to be LAUNCHED with, because there is no credential in there to run on.
    var isDormant: Bool = false

    /// The home a launch may use: the renewal's home, minus the accounts that have nothing to
    /// launch with. Every surface that steers a launch (the pin, the smart-pick badge, the usage
    /// snapshot the `tally` CLI reads) asks THIS rather than `launchHome`, so a signed-out account
    /// cannot be pinned into a launcher that would then exec a logged-out home.
    var launchableHome: String? { isDormant ? nil : launchHome }
}

/// The result of fetching one account's usage. Never thrown - failures are carried in `error` so one
/// dead account can't blank the whole popover.
struct AccountUsage: Identifiable, Hashable, Sendable {
    var id: String
    var providerID: String
    var accountLabel: String
    var planName: String?
    /// The provider's raw plan code when it reports one apart from the display name (Codex's
    /// `planType`: "prolite", "pro", "promax"...); the capacity weight is keyed by it. nil for a
    /// provider whose display name is already the key (`PlanWeight.key(of:)`).
    var planKey: String? = nil
    /// The signed-in email, when the provider can name it without touching a credential (Claude
    /// reads its plain config file, Codex asks its own app-server - `CodexIdentity.swift`). Shown
    /// as the account card's hover tooltip and on the face of the Settings account row, both
    /// through `LoginStatusStore.identityEmail` - never logged, never published to the snapshot.
    var accountEmail: String?
    var metrics: [UsageMetric]
    var refreshedAt: Date
    var error: String?
    /// WHY, WHERE THE PROVIDER COULD TELL, for the hover callout under the same triangle. `error`
    /// is the line the card DRAWS and its width is the card's, so a vendor's own sentence must not
    /// land in it; this is the half a reader asks for by hovering, and it is nil wherever the
    /// failure was already its own explanation (`CodexProvider.detail`).
    var errorDetail: String?
    /// True when these metrics are the last-good snapshot shown because the latest refresh failed.
    /// `error` then carries the reason (for a tooltip) while the numbers stay visible.
    ///
    /// DEBOUNCED BY TWO FAILURES so the badge does not flicker on a single missed poll, which makes
    /// it a statement about what is worth SHOWING rather than about what was fetched. Readers that
    /// need the second question ask `lastRefreshFailed` (`foldLastGood`, Core/LastGoodFold.swift).
    var isStale: Bool = false
    /// Whether this account's LATEST poll failed, set from the first failure with no debounce: the
    /// numbers beside it are then held over from an earlier round however fresh they look. The fact
    /// `isStale` cannot carry, because that one waits for a second failure on purpose.
    var lastRefreshFailed: Bool = false
    /// Whether this account's polls have gone on failing, over the same streak `isStale` waits for.
    ///
    /// THE FACT THAT DOES NOT MENTION NUMBERS, which is why it is not either field above: both of
    /// those describe the numbers on screen, so neither can speak for an account that has never had
    /// any. This one is true of a sustained failure whether or not there was ever a good round
    /// behind it, so it answers "is something wrong with this account" for both kinds at once.
    /// `foldLastGood` sets all three and says why the badge may not be reused for this.
    var pollsKeepFailing: Bool = false
    /// Set on a config home signed into the same Claude account as another one (SharedLogin.swift):
    /// the id of the account kept for that login. Such a row is never polled, never launchable and
    /// carries no numbers; this names where its quota is counted. nil on every other row.
    var sameAccountAs: String? = nil
    /// A signed-in Claude account whose own config says it has no plan and whose read carried no
    /// quota window (`claudeNoSubscription`, Rust). Not a failure: `error` stays nil and the row
    /// carries no numbers. It never enters last-good, a retry, the pools or the launch pick.
    var noSubscription: Bool = false
    /// Codex reset banking: how many banked rate-limit resets the account can still redeem
    /// (nil = the provider doesn't report the concept).
    var resetCreditsAvailable: Int?
    /// Every banked credit the provider listed, as listed (nil = no list this round: absent, null,
    /// or a failed read; never the same as an empty list).
    var resetCredits: [BankedResetCredit]?

    /// The credits that can still be spent. A credit with no status counts, since the count beside
    /// the list already says it is banked.
    var spendableResetCredits: [BankedResetCredit] {
        (resetCredits ?? []).filter { $0.status == nil || $0.status == "available" }
    }

    /// When the soonest spendable banked reset expires. Derived from the list so it can never
    /// disagree with it; nil does NOT mean "never expires" (`resetCreditsExpiryUnknown`).
    var resetCreditsNextExpiry: Date? { spendableResetCredits.compactMap(\.expiresAt).min() }

    /// True when at least one banked reset has an expiry nobody reported: a credit listed without
    /// one, or a count larger than the list that dates it. An unknown expiry is never read as none.
    var resetCreditsExpiryUnknown: Bool {
        let listed = spendableResetCredits
        return listed.contains { $0.expiresAt == nil } || (resetCreditsAvailable ?? 0) > listed.count
    }

    /// The single metric to feature at a glance: the binding model-scoped window if the provider
    /// flags one, else any model-scoped window, else the unified weekly, else session. This is the
    /// "預設顯示最高級模型" headline.
    var headline: UsageMetric? {
        if let active = metrics.first(where: { $0.isActive && $0.isModelScoped }) { return active }
        if let scoped = metrics.first(where: { $0.isModelScoped }) { return scoped }
        if let weekly = metrics.first(where: { $0.kind == .weeklyAll }) { return weekly }
        return metrics.first
    }

    /// A failed poll still carries whatever the provider could establish WITHOUT the poll (Claude
    /// reads plan and email from a local config file), so a card that never fetched still names its
    /// account and a re-signed-in dir corrects itself while showing last-good numbers.
    static func failure(account: ProviderAccount, providerID: String, message: String,
                        planName: String? = nil, accountEmail: String? = nil,
                        errorDetail: String? = nil) -> AccountUsage {
        AccountUsage(id: account.id, providerID: providerID, accountLabel: account.label,
                     planName: planName, accountEmail: accountEmail,
                     metrics: [], refreshedAt: Date(), error: message, errorDetail: errorDetail)
    }
}

/// One banked rate-limit reset as the provider reported it (Codex
/// `rateLimitResetCredits.credits[]`). `expiresAt` nil means the provider did not say.
struct BankedResetCredit: Hashable, Sendable {
    var id: String?
    var resetType: String?
    var status: String?
    var expiresAt: Date?
}

/// A usage source. Implementations live under `Providers/<Name>/`.
protocol UsageProvider: Sendable {
    var id: String { get }
    var displayName: String { get }
    /// Local, cheap, no network: which accounts of this provider exist on this machine.
    func discoverAccounts() -> [ProviderAccount]
    /// Fetch live usage for one account. Must not throw - return `AccountUsage.failure` on error.
    ///
    /// `userInitiated` is true only when the user explicitly asked (clicked refresh). Providers use it
    /// to decide whether a credential read may raise an interactive prompt: background refreshes must
    /// not re-prompt a user who already declined, so they skip credential reads that previously failed.
    func fetchUsage(for account: ProviderAccount, userInitiated: Bool) async -> AccountUsage
}
