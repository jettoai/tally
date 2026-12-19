import Foundation

// The nearly-dry gate that runs in front of every account pick (the CLI's `best`, the
// supervisor's cap handoff, and the app's smart-pick badge all call it, so the badge keeps
// predicting the launch).
//
// `smartScore` ranks accounts by a RATE, remaining% divided by the hours until that window
// resets. That is the right question for "how hard can this account be pushed", but a rate has no
// floor: an almost empty window whose reset is close divides a tiny remainder by a tiny number of
// hours and outranks a healthy account whose reset is days away. Measured live on
// 2026-07-25T11:10Z with opus declared as the primary model (so the fable window was correctly
// excluded from both accounts):
//
//   Claude    session  75% resets in   1.48h -> 50.525 %/h
//             weekly   37% resets in 125.82h ->  0.294 %/h   account score 0.294
//   Claude 2  session 100% resets in   5.00h -> 20.000 %/h
//             weekly    1% resets in   0.80h ->  1.248 %/h   account score 1.248  <- chosen
//
// Claude 2 cleared both hysteresis gates with 1% of its weekly window left, and a session
// launched there caps within minutes.
//
// A plain "never pick an account below N%" floor would be wrong, though: 9% that resets in three
// minutes is a FULL window three minutes from now, and taking it IS the better launch. So the
// floor is applied to an EFFECTIVE remaining that counts an imminent reset as the refill it is
// about to become.

/// The line the shipped dry-pool alert already draws (`DryPoolLogic.lowFraction` is 0.05): one
/// definition of "nearly dry" across the product.
let nearlyDryPercent = 5.0

/// Under this, waiting the reset out costs the user less than a relaunch, which is visible and
/// reloads the conversation context, so quota arriving that soon counts as already there.
let imminentResetGrace: TimeInterval = 10 * 60

/// One window as the gate sees it. Callers build these from the windows the declared primary
/// model actually spends (`ratedWindows` on the CLI side, its mirror in the app), so the gate
/// never re-decides which windows count.
struct ComfortWindow {
    let remaining: Double
    let resetsAt: Date?
    /// Percentage points of this window its owner keeps for THEMSELVES (Tally's reserve, set per
    /// account in Settings and read by the CLI from `~/.tally/state.json`). Zero for every account
    /// nobody reserved anything on, which is every account until somebody says otherwise - so this
    /// field changes nothing at all on a fleet that does not use the feature. Zero as well on every
    /// window but the three the account shares with that browser - its weekly all-models one, its
    /// 5h session one and its flagship model's - whatever the account reserved: the builders of
    /// these (`ratedWindows` and its app mirror) apply the reserve's scope, so this gate never has
    /// to ask which window it is weighing (Tally/Core/AccountReserve.swift).
    ///
    /// A `var` with a default rather than a `let`, because the memberwise initializer only carries
    /// a default for the first kind: the app builds these too (LaunchPolicyStore) and must go on
    /// compiling against `ComfortWindow(remaining:resetsAt:)`.
    var reserve: Double = 0
}

/// What the window is worth FOR TALLY'S OWN PURPOSES: one resetting within the grace counts as
/// fully refilled, because it will be by the time it matters (a reset time already in the past
/// counts the same way - the snapshot simply has not caught up yet), and whatever its owner
/// reserved is not Tally's to spend.
///
/// THE RESERVE IS SUBTRACTED AFTER the imminent-reset reading rather than before it, which is what
/// keeps one sentence true of both: this answers "how much of this window may an automatic decision
/// spend", and a window about to refill offers its owner a full one minus the part they kept. Doing
/// it the other way round would let a reserve survive the refill it is measured against.
///
/// EVERY GATE IN THE PRODUCT READS THIS ONE FUNCTION, which is the whole of how a reserve reaches
/// them: the nearly-dry line, the spent test, the window a claim keys on, the knock's threshold.
/// Nothing that a PERSON reads comes through here - the percentages in `windowReason` and the rate
/// in `pickReason` are the provider's own numbers - so a reserve never makes Tally quote a figure
/// the provider did not publish.
func effectiveRemaining(_ window: ComfortWindow, now: Date) -> Double {
    let refilled = window.resetsAt.map { $0.timeIntervalSince(now) <= imminentResetGrace } ?? false
    return (refilled ? 100 : window.remaining) - window.reserve
}

/// An account is comfortable when its TIGHTEST counted window, effective remaining, is strictly
/// above the nearly-dry line. Reporting no counted windows is not proof of comfort, and such an
/// account stays selectable through the all-drained fallback below.
func isComfortable(_ windows: [ComfortWindow], now: Date) -> Bool {
    hasRunway(windows, floor: nearlyDryPercent, now: now)
}

/// Whether every window keeps MORE than `floor` percent once imminent resets and reserves are
/// counted: `isComfortable` is this at the nearly-dry line. Strictly above, the complement of "at
/// or under", which every threshold in this repo uses (`quotaKnockStep`): an account this answers
/// yes for is one the knock stays quiet on.
func hasRunway(_ windows: [ComfortWindow], floor: Double, now: Date) -> Bool {
    guard let tightest = windows.map({ effectiveRemaining($0, now: now) }).min() else { return false }
    return tightest > floor
}

// The gate has two policies, and the difference between them is the point: what an EMPTY result
// means depends on whether a session already exists. They are deliberately two functions rather
// than one with a flag, so neither call site can be read as the other and quietly unified.

/// The HANDOFF policy: comfortable candidates only, and no target when there are none. The session
/// already exists, so moving it to a spent account buys a few minutes and costs a visible restart
/// that reloads the conversation; waiting for a sibling to free up is strictly better. Callers are
/// expected to treat the empty result as "wait", not as "give up".
func requiringComfortable<T>(_ candidates: [T], now: Date,
                             windows: (T) -> [ComfortWindow]) -> [T] {
    candidates.filter { isComfortable(windows($0), now: now) }
}

/// The LAUNCH policy: comfortable candidates when there are any (so the rate ordering below never
/// has to compare a healthy account against a nearly dry one), and otherwise the field kept whole.
/// The fallback mirrors what the launcher already does when quarantine empties the field: there is
/// no session yet, and launching on a thin account beats stranding the user with none at all.
func preferringComfortable<T>(_ candidates: [T], now: Date,
                              windows: (T) -> [ComfortWindow]) -> [T] {
    let comfortable = requiringComfortable(candidates, now: now, windows: windows)
    return comfortable.isEmpty ? candidates : comfortable
}

// CLEARANCE: spending the last few percent of a window that is about to refill anyway (B-1360).
//
// The gate above keeps every account at or under the line out of a pick while anybody else is above
// it. That is right for a conversation being MOVED: a long context placed on an account with minutes
// of runway walls at once and pays a full cache rewrite on the next one. It is wrong for a
// conversation that does not exist yet. On 2026-10-09 an account sat at 3% of its weekly window 18
// hours before that window reset; the gate kept every launch off it, and the 3% was going to vanish
// at the reset. A fresh window carries almost no context, so its own wall costs little.
//
// So a LAUNCH (a new process, or the empty window `tally session clear` reopens) may take an account
// whose only dry windows are weekly-cycle ones resetting within `clearanceHorizon`. Every move of an
// existing conversation still goes through the strict gate and never sees this.

/// How close a reported weekly-cycle reset must be for its leftovers to count as about to be lost.
let clearanceHorizon: TimeInterval = 24 * 60 * 60

/// How many live conversations a clearance account takes at once. Its leftovers are a few
/// percent, and on 2026-10-07 nine sessions on one thin account walled mid-turn together; two is
/// the most that one clearance window should have to carry to its wall.
let clearanceMaxSessions = 2

/// One counted window as the clearance rule sees it. `resetsAt` is the reset the provider REPORTED,
/// never an inferred anchor: "about to be lost" is a claim about a real reset.
struct ClearanceWindow {
    let comfort: ComfortWindow
    let resetsAt: Date?
    let isSession: Bool
}

/// The leftovers a clearance launch would spend (the tightest dry window's effective remaining and
/// its reported reset), or nil when the account is not a clearance account: it needs at least one
/// dry window, and every dry one must be a non-session window with something above zero left
/// (a reserve that eats it all leaves nothing to clear) resetting within the horizon. A dry SESSION
/// window is a wall minutes away, not leftovers about to be lost.
func clearanceLeftover(_ windows: [ClearanceWindow], now: Date) -> (remaining: Double, resetsAt: Date)? {
    var leftover: (remaining: Double, resetsAt: Date)?
    for window in windows {
        let effective = effectiveRemaining(window.comfort, now: now)
        if effective > nearlyDryPercent { continue }
        guard !window.isSession, effective > 0, let resetsAt = window.resetsAt,
              resetsAt.timeIntervalSince(now) <= clearanceHorizon else { return nil }
        if leftover.map({ effective < $0.remaining }) ?? true { leftover = (effective, resetsAt) }
    }
    return leftover
}

/// The clearance account to take, or nil: most leftovers first, the earlier reset on a tie. One
/// already carrying `clearanceMaxSessions` live conversations (`sessions`; a new conversation's
/// callers count the working ones, B-4937) takes no more; the count
/// is asked only of accounts that qualify, so a field without one reads no state.
func clearancePick<T>(_ candidates: [T], now: Date, windows: (T) -> [ClearanceWindow],
                      sessions: (T) -> Int) -> T? {
    let qualifying: [(T, (remaining: Double, resetsAt: Date))] = candidates.compactMap { candidate in
        clearanceLeftover(windows(candidate), now: now).map { (candidate, $0) }
    }
    return qualifying.filter { sessions($0.0) < clearanceMaxSessions }.max { lhs, rhs in
        lhs.1.remaining != rhs.1.remaining ? lhs.1.remaining < rhs.1.remaining
            : lhs.1.resetsAt > rhs.1.resetsAt
    }?.0
}

// LOAD: how many live conversations a THIN account may carry when a launch could go elsewhere
// (jettoai/tally#4). The ranking divides a window's remainder by the hours to its reset, as if one
// conversation were spending it; nine sharing 7% of a week three hours from its reset wall together
// long before then, which is the pile the clearance cap above was written to stop, rebuilt through
// the ordinary ranking. So the cap the clearance lane applies reaches every account that is thin.

/// The runway line: an account whose binding window, effective remaining, is at or under this is
/// one whose sessions are already being told to plan around the wall (`quotaKnockPercent` is this
/// number). One definition, so "thin" means the same thing to the knock and to the pick.
let runwayPercent = 15.0

/// The LAUNCH-side load gate. A thin account (`hasRunway` says no at `runwayPercent`) already
/// carrying `clearanceMaxSessions` live conversations takes no new one while any candidate is
/// either above the line or below that count; when none is, the field is kept whole, so a fleet
/// that is thin and crowded everywhere still launches where the ranking says. The count is asked
/// only of thin accounts, so a healthy field reads no state. Runs AFTER `preferringComfortable`:
/// the other order hands a crowded 7% account's launch to a 3% one.
func preferringUncrowded<T>(_ candidates: [T], now: Date, windows: (T) -> [ComfortWindow],
                            sessions: (T) -> Int) -> [T] {
    let open = requiringUncrowded(candidates, now: now, windows: windows, sessions: sessions)
    return open.isEmpty ? candidates : open
}

/// The same test with no fallback: the candidates that are above the runway line or below the
/// count. For a pick that has somewhere safe to stay (the follow re-pick's incumbent), where a thin
/// crowded challenger is simply not a reason to move.
func requiringUncrowded<T>(_ candidates: [T], now: Date, windows: (T) -> [ComfortWindow],
                           sessions: (T) -> Int) -> [T] {
    candidates.filter {
        hasRunway(windows($0), floor: runwayPercent, now: now) || sessions($0) < clearanceMaxSessions
    }
}

// THE SMART PICK'S LAST STEP, ONE COPY (B-3570). The launcher (`best`) and the panel badge
// (`autoPickID`) both end here, so a tie cannot be broken one way on screen and another at launch.
//
// A quota score is coarse and refresh-lagged, so near-equal scores must not flip the pick on noise.
// An account is TIED with the top score unless the top beats it by BOTH gates: the ratio alone lies
// at the low end (2% vs 3% remaining reads as +50%), so the absolute gate keeps two nearly-drained
// accounts from deciding on one noise-level point. Sticking with a nearly-drained pick is safe:
// the cap-hit handoff is the net.
let smartPickMargin = 1.15
let smartPickMinGain = 0.05   // %/h

enum SmartPickDecider: Equatable {
    case alone          // the only candidate
    case score          // nobody else is within the margin of the top score
    case earliestReset  // tied accounts differ in their published weekly reset
    case bankedResets   // same reset (or none published), more banked resets
    case listOrder      // nothing told the tied accounts apart
}

struct SmartPickResult<T> {
    let leader: T
    let othersTied: Int
    let decidedBy: SmartPickDecider
}

/// "x is tied with the top" is the negation of the two gates above.
func smartPickTied(_ score: Double, top: Double) -> Bool {
    !(top > score * smartPickMargin && top > score + smartPickMinGain)
}

/// The leader among candidates that already passed every gate, in list order. The accounts tied
/// with the TOP score form the band (each is compared to the top, never to each other, so the band
/// has no cycles); inside it the account whose PUBLISHED weekly reset comes first wins, because that
/// is where unspent quota is lost soonest. A reset the provider never published sorts last: an
/// estimate slides with the clock, and ranking by it would flip the pick without any account being
/// used (06c8fbc). More banked resets come next (a capped wall with a redeemable reset behind it
/// is softer; the pick only reads the count, it never spends one), then list order. The reset is
/// the WEEKLY one on purpose: a session window refills itself within hours and wastes nothing.
func smartPickLeader<T>(_ candidates: [T], score: (T) -> Double, weeklyResetsAt: (T) -> Date?,
                        resetCredits: (T) -> Int) -> SmartPickResult<T>? {
    guard !candidates.isEmpty else { return nil }
    let scores = candidates.map(score)
    let top = scores.max() ?? 0
    let band = candidates.indices.filter { smartPickTied(scores[$0], top: top) }
    let resets = candidates.map { weeklyResetsAt($0) ?? .distantFuture }
    let credits = candidates.map(resetCredits)
    let ordered = band.sorted { lhs, rhs in
        if resets[lhs] != resets[rhs] { return resets[lhs] < resets[rhs] }
        if credits[lhs] != credits[rhs] { return credits[lhs] > credits[rhs] }
        return lhs < rhs
    }
    let winner = ordered[0]
    let decidedBy: SmartPickDecider
    if band.count == 1 {
        decidedBy = candidates.count == 1 ? .alone : .score
    } else if resets[ordered[1]] != resets[winner] {
        decidedBy = .earliestReset
    } else if credits[ordered[1]] != credits[winner] {
        decidedBy = .bankedResets
    } else {
        decidedBy = .listOrder
    }
    return SmartPickResult(leader: candidates[winner], othersTied: band.count - 1, decidedBy: decidedBy)
}
