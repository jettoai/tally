import Foundation

// Following the launch default: changing "Default model & effort" in Settings re-points a RUNNING
// session at the next quiet moment.
//
// Lifted out of the poll loop (Supervisor.swift is at the repo's file-size cap) in the shape the
// tick's other deferred decisions already use: the state it owns comes in as one `inout` value, the
// plan it may write comes in as another, and everything else it consults is injected, so the whole
// decision is reachable in a test without spawning a child. `applyReloadRequest` (Reload.swift) and
// `applySafeguardRestore` (SafeguardDrift.swift) are the same shape.
//
// One structural gain from being a function rather than a labeled block: the dead-end path leaves
// the adoption with a plain `return`, and the loop-skipping statement that once caused a real defect
// here cannot compile outside a loop at all (2026-07-25: a session waiting on an unservable model
// never even acknowledged a `tally reload`). That invariant used to rest on a label being used
// correctly; a test still asserts it, by a word search that cannot tell prose from code, which is
// why the statement is described rather than named anywhere in this file.

/// Follow debounce: a short floor now that Settings writes the model+effort pair atomically on
/// Apply (it used to arrive as two writes seconds apart, needing a 10s window to coalesce). The
/// floor only guards against adopting a transient mid-write; the atomic write means one Apply is
/// one relaunch regardless.
let followDebounce: TimeInterval = 2

/// Everything the follow adoption remembers between ticks. Held by the supervisor across relaunches
/// (like the fuse and the quarantine), because the question "has the configured default changed
/// since this session adopted one" outlives any single child.
struct FollowState: Codable {
    /// The launch-default pair (model, effort) this session currently runs on. A Settings change
    /// is adopted only when the desired pair differs from this one, and this updates on adopt, so
    /// each change fires exactly once and an unchanged policy never churns. The fallback profile
    /// rewrites launchArgs without touching these, so a fallback in effect does not retrigger.
    var followedModel: String?
    var followedEffort: String?
    var pendingModel: String?
    var pendingEffort: String?
    var pendingSince: Date?
    /// True once the "will adopt when idle" note has been shown for the current pending pair, so a
    /// session that is being used does not repeat it every tick.
    var queuedNotice = false
    /// True while a follow adoption has nowhere to land (no account can serve the new model), so
    /// the "waiting" note is shown once, not every tick. Cleared when an account frees up.
    var deadEnd = false
    // A profile WRITTEN again (#623) is not kept here: `ModelGapLedger.restatedAt` is the one record
    // of it, and the follow reads it as the attributed cause `declarationMoved`. It used to be a flag
    // on this struct mirrored into the ledger, and the two parted whenever the follow was off
    // (35a6de18). Each adoption below spends it (`spendDeclaration`), so each restatement is
    // honoured exactly once.

    /// Seeded from the command line this session launched with: a hand-typed `--model` IS the pair
    /// the session runs, so a Settings default that already matches it is not a change to adopt.
    init(launchArgs: [String]) {
        followedModel = flagValue(launchArgs, "--model")?.lowercased()
        followedEffort = flagValue(launchArgs, "--effort")?.lowercased()
    }

    /// This session now runs `model`/`effort`, whoever decided that: re-point the baseline and drop
    /// any adoption that was queued against the old one.
    ///
    /// Its own method because a SECOND writer appeared (`applySessionModel`, SessionModel.swift) and
    /// the three fields have to move together: a baseline updated without clearing `pendingSince`
    /// leaves a debounce running for a pair nobody is waiting for any more, and the queued note
    /// beside it would go on describing it.
    mutating func adopt(model: String?, effort: String?) {
        followedModel = model?.lowercased()
        followedEffort = effort?.lowercased()
        pendingSince = nil
        queuedNotice = false
    }
}

/// The pair a session should run once its following axes take the policy's value. A held axis (a
/// typed flag, #14) keeps what the args carry, so a pair built from it never moves that axis. An axis
/// held by the session's PIN keeps the pin's value instead: a native `/model` changes the pin and not
/// the args, so the args still carry the value the child launched with (B-6067).
private func followTarget(_ axes: FollowAxes, policy: LaunchPolicy, launchArgs: [String],
                          pin: SessionModelPin?) -> (model: String?, effort: String?) {
    (axes.model ? policy.model : pin?.model ?? flagValue(launchArgs, "--model"),
     axes.effort ? policy.effort : pin?.effort ?? flagValue(launchArgs, "--effort"))
}

/// Whether the policy moved on an axis that is FOLLOWING. A held axis is excluded: `followTarget`
/// fills it from the args, so comparing it against the baseline would read a fallback or restore
/// rewrite (which leaves the baseline alone on purpose) as a Settings change and undo it (#14).
private func followMoved(_ axes: FollowAxes, desired: (String?, String?), state: FollowState) -> Bool {
    (axes.model && desired.0 != state.followedModel) || (axes.effort && desired.1 != state.followedEffort)
}

/// One tick's follow decision. Deliberate, so no fuse. Adoption waits until the desired pair holds
/// steady for `followDebounce` (model and effort are picked one after the other), UNLESS a relaunch
/// is already planned this tick - then it folds in for free (one SIGTERM). In auto mode the session
/// re-picks its account for the NEW model (incumbent-seeded, so a still-serviceable account never
/// churns; the 02:22 storm relaunched onto an account with no room for the new model).
/// Manual/pinned never switches account, and a dead end (no account can serve the new model) waits
/// instead of relaunching onto a wall.
///
/// `following` names the axes that follow the default: a typed `--model` or `--effort` holds its own
/// axis at the typed value, and `--no-follow` holds both. With no axis following there is no default
/// to follow, and the state is left untouched.
/// `snapshot` is injected for the same reason the keyboard is: the auto-mode re-pick is the one
/// branch that reads the fleet, and a test that cannot decide what the fleet looks like cannot reach
/// the dead end deliberately. It defaults to the real read, so the tick calls this unchanged.
func applyFollowAdoption(plan: inout RelaunchPlan?, state: inout FollowState,
                         gap: inout ModelGapLedger, following: FollowAxes,
                         policy: LaunchPolicy, account: Snapshot.Account, providerID: String,
                         steering: Bool, launchArgs: [String],
                         quarantine: [String: (model: String?, until: Date)],
                         reserves: AccountReserves = .none,
                         watcher: inout TranscriptWatcher,
                         keyboardIdle: (TimeInterval) -> Bool, pin: SessionModelPin? = nil,
                         snapshot loadSnapshotting: () -> (Snapshot?, String?) = loadSnapshot) {
    guard following.any else { return }
    let target = followTarget(following, policy: policy, launchArgs: launchArgs, pin: pin)
    let desired = (target.model?.lowercased(), target.effort?.lowercased())
    // Nothing to adopt: the pair follow last set, or one that another rewrite already
    // put on the command line while leaving this baseline stale (the reasoning lives
    // with `followAlreadySatisfied` in SupervisorRuntime.swift). Re-point the baseline
    // and say nothing - queueing here promises a relaunch that would change nothing.
    if !(gap.declarationMoved || followMoved(following, desired: desired, state: state))
        || followAlreadySatisfied(desiredModel: desired.0, desiredEffort: desired.1,
                                  launchArgs: launchArgs) {
        state.adopt(model: desired.0, effort: desired.1)
        gap.spendDeclaration(ifRead: true)
    } else if state.pendingSince == nil || desired != (state.pendingModel, state.pendingEffort) {
        (state.pendingModel, state.pendingEffort) = desired
        state.pendingSince = Date()
        state.queuedNotice = false
    } else if let since = state.pendingSince,
              // A relaunch already planned this tick carries the new pair for free, so
              // it never waits: the SIGTERM is happening either way. A follow standing
              // on its own is the only one that interrupts, so it waits for genuine
              // idleness: file AND keyboard, since a typed prompt reaches neither yet.
              plan != nil || (Date().timeIntervalSince(since) >= followDebounce
                              && watcher.isQuiet(followIdleSeconds)
                              && keyboardIdle(followIdleSeconds)) {
        if var existing = plan, !existing.followFolded {
            // A held axis keeps what the plan names or the args carry: the rewrite below strips
            // both flags, so leaving it nil would drop the typed one.
            existing.model = following.model ? target.model : existing.model ?? target.model
            existing.effort = following.effort ? target.effort : existing.effort ?? target.effort
            existing.followFolded = true
            plan = existing
            warn("also adopting launch default \(target.model ?? "default")/" +
                 "\(target.effort ?? "default")")
            state.adopt(model: desired.0, effort: desired.1)
            gap.spendDeclaration(ifRead: true)
        } else if plan == nil {
            let repick: Snapshot.Account?
            // A FLEET SET TO OBSERVE ONLY READS EXACTLY LIKE A PIN HERE, and that is the whole of
            // what `off` does to this station: the Settings change is still adopted, on the account
            // this session is already on, because the change is the user's instruction and only the
            // account re-pick is Tally's own choice (AutoSteering.swift). Folded into this branch
            // rather than added as a refusal above, because "adopt without moving" is a behaviour
            // this file already has and a dead end here would silently do nothing - the defect this
            // file exists to have fixed.
            if !steering || policy.mode == "manual" {
                repick = account
            } else {
                let (snapshot, problem) = loadSnapshotting()
                let excluded = quarantinedAccounts(forPrimary: target.model,
                                                   sessionLocal: quarantine)
                // Numbers too old to trust move nobody, the rule the cap handoff and the idle
                // rebalance both follow: a pick made on hours-old quota is how a session lands
                // somewhere worse than it started. Staying is not the same as refusing, though -
                // the adoption still happens, on this account, because a Settings change that
                // silently does nothing is the defect this file exists to have fixed.
                repick = problem == nil
                    ? snapshot.flatMap {
                        incumbentSeededBest(providerID: providerID, in: $0,
                                            incumbentID: account.id, primaryModel: target.model,
                                            excluding: excluded, reserves: reserves)
                    }
                    : account
            }
            guard let repick else {
                state.deadEnd = true
                return
            }
            state.deadEnd = false
            warn("launch default changed to \(target.model ?? "default")/" +
                 "\(target.effort ?? "default") → adopting it" +
                 (repick.id != account.id ? " on \(repick.label)" : ""))
            plan = RelaunchPlan(target: repick, reason: "follow", countsFuse: false,
                                model: target.model, effort: target.effort)
            state.adopt(model: desired.0, effort: desired.1)
            gap.spendDeclaration(ifRead: true)
        }
    } else {
        // Queued behind an in-use session: the badge carries it, so the change never
        // looks lost and nothing is printed over the prompt being typed.
        state.queuedNotice = true
    }
}

/// A relaunch that names no model or effort of its own runs the pair this session is following
/// NOW, rather than the pair the previous child happened to be started with (B-1091). Every
/// relaunch reason (a cap handoff, a switch, a reload, a self-update) used to carry the old child's
/// args forward untouched, so a profile changed since the launch only landed if a SECOND restart,
/// the follow's own, came after it. Folding here makes the restart already happening the only one.
///
/// Judged against the follow's own baseline, not against the args: the fallback profile and the
/// safeguard restore rewrite the args on purpose without moving that baseline, and a relaunch must
/// not quietly undo them. The one exception is a declaration that moved (`gap.declarationMoved`: a
/// profile written again, #623), which is judged against the args. A plan that already names a pair
/// (a `tally model`, a fallback, a rescue) or releases one (`clearsAxes`) is more specific and is
/// left alone, and so is a session that is not following at all (`--no-follow`, or a live model pin,
/// which the caller folds into `following`). A hand-typed flag holds its own axis only: the fold
/// keeps that value and moves the other axis (#14). Returns whether it folded.
@discardableResult
func foldFollowIntoRelaunch(_ plan: inout RelaunchPlan, state: inout FollowState,
                            gap: inout ModelGapLedger, following: FollowAxes, policy: LaunchPolicy,
                            launchArgs: [String], pin: SessionModelPin? = nil) -> Bool {
    guard following.any, plan.model == nil, plan.effort == nil, !plan.clearsAxes, !plan.followFolded
    else { return false }
    let target = followTarget(following, policy: policy, launchArgs: launchArgs, pin: pin)
    let desired = (target.model?.lowercased(), target.effort?.lowercased())
    guard gap.declarationMoved || followMoved(following, desired: desired, state: state) else { return false }
    if followAlreadySatisfied(desiredModel: desired.0, desiredEffort: desired.1,
                              launchArgs: launchArgs) {
        state.adopt(model: desired.0, effort: desired.1)
        gap.spendDeclaration(ifRead: true)
        return false
    }
    plan.model = target.model
    plan.effort = target.effort
    // A nil axis means REMOVE the flag: the effective setting declares none, so the child must not
    // keep one the old args carried.
    plan.clearsAxes = true
    plan.followFolded = true
    state.adopt(model: desired.0, effort: desired.1)
    gap.spendDeclaration(ifRead: true)
    return true
}

/// The relaunch point's half of the fold, kept here so the poll loop calls it in one line. It now
/// returns the child's args as well (`relaunchChildArgs`), so the fold and the rewrite cannot be split. The
/// profile's model and effort are re-read first, into the loop's own copy, so every tick after this
/// one follows the same reading and nothing flips the fold back. The account it pins keeps the
/// reading the supervisor started with: that decides where the session runs, not what it runs.
func effectiveRelaunchArgs(_ args: [String], plan: inout RelaunchPlan, state: inout FollowState,
                           gap: inout ModelGapLedger, project: inout ProjectPolicy, follow: FollowAxes,
                           providerID: String, pin: SessionModelPin?) -> [String] {
    let fresh = projectPolicy(providerID)
    (project.model, project.effort) = (fresh.model, fresh.effort)
    return relaunchChildArgs(args, plan: &plan, pin: pin, state: &state, gap: &gap, follow: follow,
                             policy: effectivePolicy(launchPolicy(providerID), project: project))
}

/// The args the FIRST child of a self-update exec runs with. That image inherits the old child's
/// args, and a build older than B-1091 passed them through without re-deriving the pair, so the
/// fold above happens once more here, before the spawn, rather than on the first tick, where the
/// follow would spend a second restart on it.
func resumedLaunchArgs(_ args: [String], state: inout FollowState, following: FollowAxes,
                       policy: LaunchPolicy, target: Snapshot.Account, pin: SessionModelPin?) -> [String] {
    var plan = RelaunchPlan(target: target, reason: "self-update", countsFuse: false)
    // Nothing is restated in a fresh image, and `state` here is as fresh as the ledger.
    var gap = ModelGapLedger()
    return relaunchChildArgs(args, plan: &plan, pin: pin, state: &state, gap: &gap, follow: following,
                             policy: policy)
}

// MARK: - A pin the system carried in (B-6067)

/// What a resumed supervisor (the self-update exec) keeps of the pin it was handed, by two rules
/// whose union decides each axis. (1) Source: an axis the system put there (`adopted`, `inherited`)
/// was never a person's instruction and is let go. (2) Order of instructions: an axis chosen BEFORE
/// the project's entry was last written (`projectWrittenAt` strictly after the axis's `setAt`) is let
/// go whoever chose it, because the later instruction wins. Equal times, an unknown `setAt` or an
/// unknown `projectWrittenAt` keep the axis, so a pin from a build that predates either field
/// behaves exactly as before. KNOWN SIDE EFFECT: any write of that project entry (an account pin, a
/// Chrome flag, the same values again) moves `writtenAt`, and ends an older explicit pin early.
/// `released` names the axes let go.
func releasingSystemPins(_ pin: SessionModelPin?, projectWrittenAt: Double? = nil)
    -> (pin: SessionModelPin?, released: FollowAxes) {
    guard var pin, !pin.isEmpty else { return (pin, .none) }
    func letGo(_ source: PinSource?, _ setAt: Double?) -> Bool {
        if let source, source != .explicit { return true }
        guard let setAt, let projectWrittenAt else { return false }
        return projectWrittenAt > setAt
    }
    var released = FollowAxes.none
    if pin.model != nil, letGo(pin.modelSource, pin.modelSetAt) {
        (pin.model, pin.modelSource, pin.modelSetAt, released.model) = (nil, nil, nil, true)
    }
    if pin.effort != nil, letGo(pin.effortSource, pin.effortSetAt) {
        (pin.effort, pin.effortSource, pin.effortSetAt, released.effort) = (nil, nil, nil, true)
    }
    return (pin.isEmpty ? nil : pin, released)
}

/// The args of a resumed child with a released axis's flag taken off, and put back only as the
/// launch itself had it (`launched`: the launch record's args, which keep a hand-typed flag and the
/// flag of an axis that never followed). Without a launch value the axis is left to the follow fold,
/// which lands the project's setting, then the app default.
func argsReleasingPins(_ args: [String], released: FollowAxes, launched: [String]) -> [String] {
    var flags: Set<String> = []
    if released.model { flags.insert("--model") }
    if released.effort { flags.insert("--effort") }
    guard !flags.isEmpty else { return args }
    let restored = flags.sorted().flatMap { flag in flagValue(launched, flag).map { [flag, $0] } ?? [] }
    return injectingOptions(removingFlagPairs(args, flags), restored)
}

/// Everything a self-update image decides about its first child before it spawns: the pin it keeps,
/// the args it starts with, and the follow baseline those args seed. ONE function so `runSupervised`
/// and its tests run the same decision. `launched` is the launch record's args (`argsReleasingPins`).
func resumedLaunch(args: [String], carriedPin: SessionModelPin?, follow: FollowAxes,
                   launched: [String], policy: LaunchPolicy, projectWrittenAt: Double? = nil,
                   target: Snapshot.Account)
    -> (pin: SessionModelPin?, args: [String], state: FollowState) {
    let (kept, released) = releasingSystemPins(carriedPin, projectWrittenAt: projectWrittenAt)
    // THE CARRIED PIN OUTRANKS THE ARGV (B-6067): the build on the other side of the exec is one this
    // image cannot see, so whatever pair it handed over, a kept axis runs the pin's value.
    let base = argsHoldingPin(argsReleasingPins(args, released: released, launched: launched), kept)
    var state = FollowState(launchArgs: base)
    let next = resumedLaunchArgs(base, state: &state, following: follow, policy: policy, target: target,
                                 pin: kept)
    return (kept, next, state)
}

/// The args as the session's pin holds them: each axis the pin names carries the pin's value. A
/// native `/model` moves the pin and not the args, and the build on the other side of a self-update
/// may hand over args that disagree with the pin it carried, so every restart starts from here. Args
/// that already agree come back untouched.
func argsHoldingPin(_ args: [String], _ pin: SessionModelPin?) -> [String] {
    guard let pin, !pin.isEmpty else { return args }
    var flags: Set<String> = []
    var held: [String] = []
    if let model = pin.model, flagValue(args, "--model") != model {
        flags.insert("--model"); held += ["--model", model]
    }
    if let effort = pin.effort, flagValue(args, "--effort") != effort {
        flags.insert("--effort"); held += ["--effort", effort]
    }
    guard !flags.isEmpty else { return args }
    return injectingOptions(removingFlagPairs(args, flags), held)
}

/// The args the next child runs with. THE ONE PLACE a restart's args are decided: the plain relaunch
/// and the first child of a self-update both come through here, so neither can skip the pin or the
/// follow fold (B-6067). The args are normalised FIRST (`argsHoldingPin`), so every branch below sees
/// the pin already in place and none has to add it; a plan that names an axis, or releases them, still
/// outranks the pin. `follow` is the session's own axes (the pin's stand-down is applied here, not by
/// the caller). `pin` has no default on purpose: a caller that forgets it must not compile.
func relaunchChildArgs(_ args: [String], plan: inout RelaunchPlan, pin: SessionModelPin?,
                       state: inout FollowState, gap: inout ModelGapLedger, follow: FollowAxes,
                       policy: LaunchPolicy) -> [String] {
    let held = argsHoldingPin(args, pin)
    foldFollowIntoRelaunch(&plan, state: &state, gap: &gap, following: followBeyondPin(follow, pin),
                           policy: policy, launchArgs: held, pin: pin)
    return planLaunchArgs(held, plan: plan, sessionPin: pin ?? SessionModelPin())
}

/// The axes of `follow` that a session's pin leaves to the default. A pin holds only the axes it
/// names: the other axis keeps following the project's setting and then the app default. ONE
/// function for every place that decides this (the resumed first child, the poll tick, a plain
/// restart, the next self-update), so no site can fall back to "any pin stands both axes down".
func followBeyondPin(_ follow: FollowAxes, _ pin: SessionModelPin?) -> FollowAxes {
    FollowAxes(model: follow.model && pin?.model == nil, effort: follow.effort && pin?.effort == nil)
}

// MARK: - A profile written again (#623)

/// When `project-policies.json` last changed, as the supervisor saw it. A write replaces the file
/// atomically, so its modification time moves on every `tally project set`, whether or not a value
/// did. One stamp per supervisor, read each tick: a `stat`, no git probe.
struct ProjectPolicyStamp: Codable {
    private var stamp: Date?

    init(url: URL = projectPoliciesURL) { stamp = Self.modified(url) }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// True once per change of the file, including its appearing or disappearing.
    mutating func written(url: URL = projectPoliciesURL) -> Bool {
        let now = Self.modified(url)
        defer { stamp = now }
        return now != stamp
    }
}

/// The tick's half of the restatement: when the file changed, re-read this project's model and
/// effort into the loop's copy (the account it pins keeps the reading the supervisor started with,
/// like `effectiveRelaunchArgs`) and note the restatement in the ledger, but only when THIS session's
/// entry (its project and provider) was written: the file is shared by every project and provider on
/// the machine, so a change elsewhere in it says nothing about this session. A write counts when the
/// entry's `writtenAt` moved (a same-value rewrite included) or its model or effort differs (a write
/// by a build that predates `writtenAt`). A file that exists but does not parse is left alone:
/// failing open there would read as "the profile was cleared".
/// `key` is the project key resolved once at startup, so no tick runs the git probe behind it.
func noteProjectReasserted(stamp: inout ProjectPolicyStamp, project: inout ProjectPolicy,
                           gap: inout ModelGapLedger, providerID: String, key: String,
                           url: URL = projectPoliciesURL) {
    guard stamp.written(url: url), let file = try? loadProjectPoliciesForWrite(url) else { return }
    let fresh = launchableProfile(file.policy(providerID, for: key), providerID: providerID)
    let restated = fresh.writtenAt != project.writtenAt
        || fresh.model != project.model || fresh.effort != project.effort
    (project.model, project.effort, project.writtenAt) = (fresh.model, fresh.effort, fresh.writtenAt)
    if restated { gap.noteRestated(at: Date()) }
}

/// The launch args worth reopening a session with: the axes that FOLLOW the profile are dropped,
/// because their `--model`/`--effort` were injected by the launch default (or rewritten by a
/// fallback), not typed. Recorded, they come back after a reboot as a typed flag that holds the axis
/// and ignores every later change to the profile. A typed flag holds its axis, so it is kept.
func typedLaunchArgs(_ args: [String], following: FollowAxes) -> [String] {
    var flags: Set<String> = []
    if following.model { flags.insert("--model") }
    if following.effort { flags.insert("--effort") }
    return removingFlagPairs(args, flags)
}
