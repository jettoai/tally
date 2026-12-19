import Foundation

/// The account a RUNNING session should adopt when its launch-default model changes, with the
/// current account SEEDED as the incumbent leader: a challenger only takes over by clearing BOTH
/// gates (1.15x rate AND an absolute gain) and being eligible for the new model. So a session
/// stays put whenever its account can still serve the new model, and switches only when the
/// incumbent genuinely can't (the 02:22 storm relaunched five sessions onto an account with no
/// room for the new model) or a sibling is decisively healthier. Returns nil only when nothing,
/// incumbent included, is eligible - a dead end the caller must not relaunch into. No banked-reset
/// tie-breaker here: this pick is about NOT churning a serviceable session, not launch economics.
///
/// A CHALLENGER must also clear the nearly-dry gate, which is the one thing this pick was missing:
/// `best` has applied it since it was written, the cap handoff and the idle rebalance both apply it,
/// and this was the last account pick in the repo deciding on a bare rate. A rate has no floor, so a
/// nearly empty window whose reset is close beats a full one whose reset is days away - which is how
/// two sessions moved onto an account with 4% of its week left and 1.2h until it refilled, while a
/// sibling sat at 98% (2026-08-02T06:47Z, reason=follow; measured 3.33 %/h against 0.67 %/h).
///
/// The INCUMBENT is deliberately not gated. Seeding it is the whole design, and dropping a dry
/// incumbent would turn every Settings change into a fleet-wide evacuation of a spent account, with
/// no claim to serialize it - five sessions adopting at once would all land on the one healthy
/// sibling, which is the storm above wearing a different hat. Moving a session off a dying account
/// is the idle rebalance's job (Rebalance.swift), where it happens once per account per drought.
///
/// A RESERVE BINDS THE CHALLENGERS AND NOT THE INCUMBENT, which falls out of the seeding rather than
/// being a rule of its own and is the right answer either way: a session already ON the personal
/// account is not moved by this station (that is the idle rebalance's job, once per drought), and
/// nothing may be moved onto an account under its line.
///
/// A CHALLENGER MUST ALSO NOT BE THIN AND CROWDED (jettoai/tally#4): the strict half of the load
/// gate (`requiringUncrowded`), with no fallback, because staying on the incumbent costs nothing.
/// The incumbent is not load-gated for the same reason it is not comfort-gated.
func incumbentSeededBest(providerID: String, in snapshot: Snapshot, incumbentID: String,
                         primaryModel: String?, excluding: Set<String> = [],
                         reserves: AccountReserves = .none,
                         now: Date = Date()) -> Snapshot.Account? {
    let candidates = pickField(providerID: providerID, in: snapshot, primaryModel: primaryModel,
                               excluding: excluding)
    // The incumbent can't serve the new model (or was quarantined): no incumbent to stabilize, so
    // fall back to the plain best of what remains.
    guard var leader = candidates.first(where: { $0.id == incumbentID }) else {
        return best(providerID: providerID, in: snapshot, primaryModel: primaryModel,
                    excluding: excluding, reserves: reserves, now: now)
    }
    var leaderScore = smartScore(leader, primaryModel: primaryModel, reserves: reserves, now: now)
    // A challenger must also not be a thin account already carrying two conversations (#4): the
    // incumbent is a safe place to stay, so this is the strict half, never a fallback.
    let challengers = requiringUncrowded(
        requiringComfortable(candidates.filter { $0.id != incumbentID },
                             primaryModel: primaryModel, reserves: reserves, now: now),
        primaryModel: primaryModel, reserves: reserves, now: now)
    for candidate in challengers {
        let score = smartScore(candidate, primaryModel: primaryModel, reserves: reserves, now: now)
        if score > leaderScore * smartPickMargin, score > leaderScore + smartPickMinGain {
            leader = candidate
            leaderScore = score
        }
    }
    return leader
}

/// The account a CAP HANDOFF moves a running session to, or nil to keep waiting on the capped one.
/// Takes the field the supervisor has already narrowed (right provider, eligible for the running
/// model, not the current account, not quarantined) and applies the STRICT half of the nearly-dry
/// gate: unlike a launch, this has a live session to lose, and a thin account is not worth the
/// restart it costs, so an empty field means wait rather than move. Waiting is not giving up: the
/// supervisor keeps polling and hands off the moment a sibling is genuinely usable.
///
/// THE ONE TARGET-CHOOSER EVERY AUTOMATIC MOVE SHARES (cap handoff, idle rebalance, turn boundary,
/// window repick), which is also where "a reserve is never crossed by a move" is enforced for all
/// four at once: the strict gate drops an account under its line, and no target means wait.
///
/// The LOAD GATE applies here in its preferring half (jettoai/tally#4, `preferringUncrowded`): among
/// the comfortable targets, a thin account already carrying `clearanceMaxSessions` live sessions is
/// passed over while another exists. When it is the only one, the move still goes there: whether
/// to move or wait stays the strict comfort gate's call, not the load gate's.
func capHandoffTarget(_ eligibleAccounts: [Snapshot.Account], primaryModel: String?,
                      reserves: AccountReserves = .none,
                      now: Date = Date()) -> Snapshot.Account? {
    // The load gate's preferring half (#4): a move avoids a thin crowded target when another
    // comfortable one exists, and never turns a move into a wait.
    preferringUncrowded(requiringComfortable(eligibleAccounts, primaryModel: primaryModel,
                                             reserves: reserves, now: now),
                        primaryModel: primaryModel, reserves: reserves, now: now)
        .max { smartScore($0, primaryModel: primaryModel, reserves: reserves, now: now)
            < smartScore($1, primaryModel: primaryModel, reserves: reserves, now: now) }
}

/// The account a CAP handoff moves to. Prefers a sibling with a full runway (every counted window
/// above the running-low line the knock uses, `runwayPercent`, which `quotaKnockPercent` is), and only when none has one falls
/// back to the shared chooser and its nearly-dry gate. A cap handoff already costs a restart;
/// landing on an account its own knock calls running low three seconds later buys the next wall and
/// the next restart (2026-09-26: moved to 7% weekly while a 100% sibling was idle).
/// When nobody is even nearly-dry comfortable, the thin field is spent down rather than waited on
/// (`capLastResortPick`): a session sitting on "no account with quota to spare" while `tally claude`
/// launches fine wastes every sibling's remainder (B-5634, 2026-10-05).
/// Cap only: rebalance, turn boundary and window repick keep `capHandoffTarget` as it is.
func capHandoffPick(_ candidates: [Snapshot.Account], primaryModel: String?,
                    reserves: AccountReserves, now: Date) -> Snapshot.Account? {
    let roomy = requiringRunway(candidates, floor: runwayPercent, primaryModel: primaryModel,
                                reserves: reserves, now: now)
    return capHandoffTarget(roomy, primaryModel: primaryModel, reserves: reserves, now: now)
        ?? capHandoffTarget(candidates, primaryModel: primaryModel, reserves: reserves, now: now)
        ?? capLastResortPick(candidates, primaryModel: primaryModel, reserves: reserves, now: now)
}

/// The cap's last tier: every candidate is thin, so the session will drain whichever it lands on and
/// cap again onto the next. In that sequence the order decides waste, and earliest weekly reset
/// first loses the least (a remainder that resets before it is reached is gone). Ties fall to
/// `smartScore`, the launch ranking, which already weighs every counted window by hours to reset.
///
/// Two filters: the reserve, never dropped here (a launch may spend into one, a move may not,
/// B-1213); and the 5h window, which must be above the nearly-dry line (a refill inside the grace
/// counts as full). A 5h window at 2% would cap the session within minutes for a restart's cost, so
/// it is skipped and comes back once that window resets. `candidates` are already `eligible`, so
/// any account with a window at 0 is not here: an empty answer means wait.
func capLastResortPick(_ candidates: [Snapshot.Account], primaryModel: String?,
                       reserves: AccountReserves, now: Date) -> Snapshot.Account? {
    let pool = aboveReserve(candidates, primaryModel: primaryModel, reserves: reserves, now: now)
        .filter { account in
            account.sessionRemaining.map {
                effectiveRemaining(ComfortWindow(remaining: $0, resetsAt: account.sessionResetsAt),
                                   now: now) > nearlyDryPercent
            } ?? true
        }
    func key(_ account: Snapshot.Account) -> (Date, Double) {
        (account.weeklyResetsAt ?? .distantFuture,
         -smartScore(account, primaryModel: primaryModel, now: now))
    }
    return pool.min { key($0) < key($1) }
}

/// What to do about a pending cap this tick, given the live launch policy and account picture.
/// Pure so the priority order (observe-only > pinned > fuse > stale snapshot > no target > handoff)
/// is testable without spawning a child.
///
/// `steering` leads because it is the only answer that is not about this cap: a fleet set to
/// observe only has said Tally may not choose an account, and the cap is a reason to move rather
/// than a licence to (AutoSteering.swift). The session then behaves exactly as `--no-handoff`
/// leaves it - capped, supervised, waiting for the user - which is what "a dashboard, nothing more"
/// promises.
enum CapAction: Equatable {
    case handoff          // fuse has room, a fresh snapshot, and an eligible sibling: move now
    case waitSteeringOff  // the fleet is set to observe only: Tally may not pick an account at all
    case waitPinned       // a pin naming another account that cannot take this session yet
    case waitFuse         // too many recent handoffs: cool down before burning another login
    case waitStale        // snapshot too old to trust a target pick
    case waitNoTarget     // no other account worth moving to right now

    /// The waiting-state note shown to the user (state-change-only); nil for `.handoff`.
    var waitingNote: String? {
        switch self {
        case .handoff: return nil
        // The one wait that will not lift by itself, so the sentence names the two things that end
        // it rather than describing a situation: this is the mode saying Tally never picks an
        // account (AutoSteering.swift), and the session stays exactly where `--no-handoff` would
        // have left it.
        case .waitSteeringOff:
            return "staying put (launches are set to observe only; move it with `tally account`)"
        case .waitPinned:
            return "staying put (pinned in Tally; the pinned account cannot take this session yet)"
        case .waitFuse: return "too many handoffs recently, cooling down before another"
        case .waitStale: return "waiting for a fresh snapshot before handing off"
        // Since the handoff started requiring a comfortable target, the usual reason is not that
        // there is no sibling but that every sibling is nearly dry too, so the note names quota
        // rather than eligibility: "no other account" would read as a lie to someone looking at a
        // second account in the panel, and hide that the wait ends when quota returns.
        case .waitNoTarget: return "no account with quota to spare, waiting for one to free up"
        }
    }
}

func capRecoveryAction(steering: Bool, mode: String, fuseAllows: Bool, snapshotStale: Bool,
                       hasTarget: Bool) -> CapAction {
    if !steering { return .waitSteeringOff }
    if mode == "manual" { return .waitPinned }
    if !fuseAllows { return .waitFuse }
    if snapshotStale { return .waitStale }
    if !hasTarget { return .waitNoTarget }
    return .handoff
}

/// How often a blocked cap recovery re-attempts the handoff. The poll loop already ticks every 2s,
/// but the recovery attempt re-reads the snapshot and re-scores, so it backs off to avoid churn;
/// short enough that a sibling freeing up (snapshots refresh far slower than this) is adopted
/// promptly, which is the whole point of not giving up.
let capRetryBackoff: TimeInterval = 15
