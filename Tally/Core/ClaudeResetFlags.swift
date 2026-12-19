import Foundation

// Reading the two `/limit-reset` feature flags out of a Claude login's `.claude.json`. Its own
// file because the supervisor needs it too (CapLimitReset.swift stops before a reset menu), and
// ResetOffer.swift is app-only.

// MARK: - Claude's CLI flag cache (zero-credential)

/// The two feature flags that gate Claude Code's `/limit-reset` (`tengu_nifty_lemur`, the weekly
/// session reset, and `tengu_cedar_ember`, the granted-resets one). Obfuscated names that any CLI
/// release may rename, which is why a missing flag answers "cannot tell", never "off".
let claudeLimitResetFlags = ["tengu_nifty_lemur", "tengu_cedar_ember"]

/// The `cachedGrowthBookFeatures` object of a `.claude.json`, or nil when the file is not JSON or
/// the object is missing or not a dictionary. Both flag readers below take its result, so a caller
/// that wants both parses once.
func claudeCachedFeatures(inState raw: Data) -> [String: Any]? {
    claudeCachedFeatures(root: claudeStateRoot(raw))
}

/// The same object from an already parsed root (`claudeStateRoot`).
func claudeCachedFeatures(root: [String: Any]?) -> [String: Any]? {
    root?["cachedGrowthBookFeatures"] as? [String: Any]
}

/// The top-level object of a `.claude.json`, so one parse can feed the flags and the facts below.
func claudeStateRoot(_ raw: Data) -> [String: Any]? {
    try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
}

/// Whether a Claude login's cached flags say its CLI reset path is off, read from the account's
/// `.claude.json` (`cachedGrowthBookFeatures`). Only these two keys are looked at.
///
/// true: at least one flag present and none enabled. false: one is enabled. nil: neither present
/// (renamed, or never evaluated) or a shape this cannot read, which must stay `unknown`.
func claudeLimitResetFlagsOff(features: [String: Any]?) -> Bool? {
    guard let features else { return nil }
    let present = claudeLimitResetFlags.compactMap { features[$0] }
    guard !present.isEmpty else { return nil }
    for flag in present {
        guard let enabled = (flag as? [String: Any])?["enabled"] as? Bool else { return nil }
        if enabled { return false }
    }
    return true
}

/// Whether a Claude login's cached flags open the path a press takes: `tengu_nifty_lemur` enabled
/// and `tengu_cedar_ember` not. With cedar on, the CLI asks its own confirmation before spending,
/// and Tally never types into a dialog, so that login goes to claude.ai instead.
///
/// FAIL-CLOSED: a missing flag, a renamed one or an unreadable file answers false, which draws the
/// claude.ai pointer rather than a button that would type an unknown command into a session.
func claudeLimitResetPressPathOpen(features: [String: Any]?) -> Bool {
    claudeLimitResetPath(features: features) == .open
}

/// Where a typed `/limit-reset` would land on this login.
enum ClaudeLimitResetPath: Equatable {
    /// nifty on, cedar not: the command spends the weekly reset with no question asked.
    case open
    /// cedar on: 2.1.332 opens its own confirm or choose dialog before spending anything, and Tally
    /// never answers a dialog. Measured in the 2.1.332 binary: the command checks cedar first and
    /// only falls back to the no-question path when cedar is off.
    case menu
    /// The command is absent, or the flags cannot be read (fail-closed).
    case closed
}

/// The path, from the same two cached flags. A missing cedar key reads as not on, because on
/// 2026-11-27 none of the thirteen `.claude.json` files here carries one while six have nifty on:
/// reading "missing" as menu would switch the feature off everywhere. The residue (cedar turned on
/// remotely after the cache was written) is caught after typing (`capLimitResetMenuSuspected`).
func claudeLimitResetPath(features: [String: Any]?) -> ClaudeLimitResetPath {
    guard let features else { return .closed }
    func enabled(_ key: String) -> Bool? { (features[key] as? [String: Any])?["enabled"] as? Bool }
    if enabled("tengu_cedar_ember") == true { return .menu }
    return enabled("tengu_nifty_lemur") == true ? .open : .closed
}

// MARK: - What Claude Code saved about a login's resets (display only, B-5647)

/// How long Claude Code itself trusts its "unused reset" check (`H` in 2.1.332, three days); the
/// usage cache below is held to the same window.
let claudeLocalResetFactsMaxAge: TimeInterval = 3 * 86_400

/// What a login's `.claude.json` says about its resets beyond the press-path flags, for the list
/// row's mark. DISPLAY ONLY: none of it reaches `LimitResetRecord`, `LimitResetStore.state`,
/// `claudeLimitResetPath` or the supervisor. A block that is stale, written for another account
/// (`accountUuid`, compared in memory and never kept) or of the wrong shape reads as absent.
struct ClaudeLocalResetFacts: Equatable {
    /// When Tally read the file: what "seen in saved settings" quotes.
    var readAt: Date = .distantPast
    var cedarOn: Bool?
    var niftyOn: Bool?
    /// Claude Code's own check for an unused free reset (`unusedLimitResetStatusCache`).
    var holdsUnused: Bool?
    var unusedCheckedAt: Date?
    /// Granted resets in Claude Code's usage cache (`utilization.cedar_ember`), should the server
    /// ever send them on the plain usage call; nil today.
    var cachedGrants: LimitResetGrants?
}

/// The facts, from an already parsed root. Mirrors Claude Code's own reader (`$Na`): the cache
/// counts only for the signed-in account, while `checkedAt` is under three days old and
/// `validUntil` is still ahead.
func claudeLocalResetFacts(root: [String: Any]?, now: Date) -> ClaudeLocalResetFacts {
    var facts = ClaudeLocalResetFacts(readAt: now)
    guard let root else { return facts }
    let features = claudeCachedFeatures(root: root)
    func flag(_ key: String) -> Bool? { jsonBool((features?[key] as? [String: Any])?["enabled"]) }
    facts.cedarOn = flag("tengu_cedar_ember")
    facts.niftyOn = flag("tengu_nifty_lemur")
    guard let account = (root["oauthAccount"] as? [String: Any])?["accountUuid"] as? String,
          !account.isEmpty else { return facts }
    func fresh(_ ms: Double?) -> Date? {
        guard let ms else { return nil }
        let date = Date(timeIntervalSince1970: ms / 1000)
        return date <= now && now.timeIntervalSince(date) < claudeLocalResetFactsMaxAge ? date : nil
    }
    if let cache = root["unusedLimitResetStatusCache"] as? [String: Any],
       cache["accountUuid"] as? String == account,
       let holds = jsonBool(cache["holdsUnusedReset"]),
       let checked = fresh(jsonNumber(cache["checkedAt"])),
       let validUntil = jsonNumber(cache["validUntil"]), now.timeIntervalSince1970 * 1000 < validUntil {
        (facts.holdsUnused, facts.unusedCheckedAt) = (holds, checked)
    }
    if let usage = root["cachedUsageUtilization"] as? [String: Any],
       usage["accountUuid"] as? String == account,
       let fetched = fresh(jsonNumber(usage["fetchedAtMs"])),
       let cedar = (usage["utilization"] as? [String: Any])?["cedar_ember"] as? [String: Any] {
        facts.cachedGrants = claudeCachedGrants(cedar, fetchedAt: fetched, now: now)
    }
    return facts
}

/// The `cedar_ember` block as a reading: unpaused `resets_left` summed, the first future `ends_at`
/// of a grant that still has one. A grant whose `ends_at` has passed counts for nothing, ended
/// before the fetch or after it. Any grant of the wrong shape (a count that is not a whole number
/// from 0 to 10,000 included) drops the whole block.
func claudeCachedGrants(_ cedar: [String: Any], fetchedAt: Date, now: Date) -> LimitResetGrants? {
    guard let grants = cedar["grants"] as? [Any] else { return nil }
    var left = 0
    var expiries: [Date] = []
    for item in grants {
        guard let grant = item as? [String: Any], let number = jsonNumber(grant["resets_left"]),
              let count = Int(exactly: number), (0...10_000).contains(count) else { return nil }
        let paused: Bool
        switch grant["paused"] {
        case nil, is NSNull: paused = false
        case let value: guard let flag = jsonBool(value) else { return nil }; paused = flag
        }
        var end: Date?
        switch grant["ends_at"] {
        case nil, is NSNull: end = nil
        case let value:
            guard let text = value as? String, let date = claudeISODate(text) else { return nil }
            end = date
        }
        guard !paused else { continue }
        if let end, end <= now { continue }
        let (sum, overflow) = left.addingReportingOverflow(count)
        guard !overflow else { return nil }
        left = sum
        if count > 0, let end { expiries.append(end) }
    }
    return LimitResetGrants(left: left, leftIsKindOnly: false, kind: nil, held: left > 0,
                            firstExpiry: expiries.min(), observedAt: fetchedAt)
}

private func claudeISODate(_ text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: text) { return date }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: text)
}

/// JSON booleans and numbers both bridge to NSNumber, and `as? Bool` accepts a 1; these do not.
private func jsonBool(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}

private func jsonNumber(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number.doubleValue
}
