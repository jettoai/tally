import Foundation

// `tally account --handoff`: "move this session to an account that has quota", asked without naming
// one. The person (or the agent running the command for them) states the intent; THE SUPERVISOR picks
// the account, with the rules a hard cap already uses (`capHandoffPick`: reserve, quarantine, fresh
// readings, the model this window runs, runway before thin accounts, the recovery fuse). Naming an
// account stays a different instruction with a different promise: it pins (SessionSwitch.swift). This
// one never pins, and it ends the pin the session carries, so automatic selection owns the session
// again after the move.
//
// THE REQUEST rides the switch request file as the reserved id `switchHandoffRequest`, beside
// `--auto`, so it is addressed, written and swept exactly like every other switch request.
//
// WHEN IT WAITS, it keeps the request: no account with quota to spare, a stale snapshot, a cooling
// fuse. The moment one exists the session moves once. Two requests cannot be served by a launch
// policy that says Tally may not choose (observe only, or a project/app pin holding the session):
// those are cancelled with a badge, because holding them would fire a surprise move months later.

/// Everything the supervisor tick knows that the pick needs, handed down from the poll loop so the
/// request is judged by the same readings as the cap handoff next to it (one reserve reading, one
/// steering reading, one fuse reading per tick).
struct HandoffInputs {
    var primaryModel: String?
    var quarantine: [String: (model: String?, until: Date)] = [:]
    var reserves: AccountReserves = .none
    var steering = true
    /// The fleet's launch-policy mode (the app's, with this project's profile over it).
    var fleetMode = "auto"
    var fuseAllows = true
    var quarantineIn: URL = quarantineDir
}

/// What one tick decides about a handoff request that is ready to act.
enum HandoffOutcome {
    case move(Snapshot.Account)
    case wait(CapAction)
}

/// Pure over the snapshot reading: the target is `capHandoffPick` over the same field the movers
/// share (`moveCandidates`: this provider, eligible for the running model, not this account, nothing
/// quarantined), and whether to act is `capRecoveryAction`, the cap's own priority order.
func handoffOutcome(account: Snapshot.Account, providerID: String, inputs: HandoffInputs,
                    loaded: (Snapshot?, String?), now: Date) -> HandoffOutcome {
    // STALE IS ABOUT THE READING, NOT ABOUT THIS ACCOUNT'S ROW: the pick never reads the row of the
    // account being left, so one the app no longer publishes (disabled in Settings, signed out)
    // must not hold the request forever. The cap handoff judges staleness the same way.
    let (snapshot, problem) = loaded
    let stale = problem != nil || snapshot == nil
    var candidates: [Snapshot.Account] = []
    if !stale, let snapshot {
        candidates = moveCandidates(provider: providerID, excluding: account.id,
                                    primaryModel: inputs.primaryModel, quarantine: inputs.quarantine,
                                    snapshot: snapshot, now: now, dir: inputs.quarantineIn)
    }
    let target = capHandoffPick(candidates, primaryModel: inputs.primaryModel,
                                reserves: inputs.reserves, now: now)
    let action = capRecoveryAction(steering: inputs.steering, mode: inputs.fleetMode,
                                   fuseAllows: inputs.fuseAllows, snapshotStale: stale,
                                   hasTarget: target != nil)
    if action == .handoff, let target { return .move(target) }
    return .wait(action)
}

/// The status-line wording of a wait that keeps the request.
func handoffWaitBadge(_ action: CapAction, staying: String) -> PendingBadge {
    let (badge, why): (String, String)
    switch action {
    case .waitFuse: (badge, why) = ("handoff: cooling down", "too many handoffs recently")
    case .waitStale: (badge, why) = ("handoff: no fresh snapshot", "Tally has no fresh fleet snapshot to pick from")
    default: (badge, why) = ("handoff: no quota yet", "no other account has quota to spare")
    }
    return PendingBadge(badge, detail: "\(why), so the handoff waits and runs on its own once it can; "
        + "staying on \(staying) until then")
}

/// The two requests that are cancelled rather than held (see the header).
func handoffCancelBadge(_ action: CapAction) -> PendingBadge {
    switch action {
    case .waitSteeringOff:
        return PendingBadge("handoff: observe only",
                            detail: "launches are set to observe only, so Tally does not choose an "
                                + "account for a running session; name one with `tally account <account>`",
                            kind: cancellationNoticeKind)
    default:
        return PendingBadge("handoff: pinned",
                            detail: "a project or app pin holds this session on its account, so "
                                + "Tally does not pick another; name one with `tally account <account>`",
                            kind: cancellationNoticeKind)
    }
}

/// The `tally account --handoff` half of one poll tick. Called from `applySwitchRequest` once the
/// request is known to be unserved and its transcript adopted; consumes nothing on the branch that
/// plans a relaunch (`PendingSwitchConsumption`), like every other move there.
func applyHandoffRequest(plan: inout RelaunchPlan?, state: inout ManualMoveState,
                         record: inout PendingSwitchConsumption?, account: Snapshot.Account,
                         providerID: String, watcher: inout TranscriptWatcher, childAge: TimeInterval,
                         keyboardIdle: (TimeInterval) -> Bool, dir: URL, request: SwitchRequest,
                         inputs: HandoffInputs, loaded: () -> (Snapshot?, String?), now: Date,
                         heldElsewhere: (String) -> ConversationHolder?) {
    func consume(pin: String?, clearsOverride: Bool) {
        consumeHandoff(&state, request: request, pin: pin, clearsOverride: clearsOverride, dir: dir)
    }
    // WHICH ACCOUNT THE SESSION WAS ON WHEN THIS WAS FIRST SEEN. If it is on another one by the time
    // the request can act, something else (a hard cap) already moved it off the account the person
    // was running out of, and moving it a second time would be the restart nobody asked for. The
    // pin is the half of the instruction left to do.
    if state.handoffBound?.epoch != request.epoch {
        state.handoffBound = (request.epoch, account.id)
        state.handoffRetryAt = nil
    } else if state.handoffBound?.accountID != account.id {
        consume(pin: nil, clearsOverride: true)
        return
    }
    // THE POLICY IS JUDGED BEFORE THE SESSION IS: a request the launch policy forbids can never be
    // served, so it is cancelled on the first tick, not after the turn ends or the retry backoff
    // runs out. Left waiting, it would queue a promise that cannot be kept and fire if the policy
    // were turned back to auto in the meantime. Cancelling restarts nothing, so mid-turn is safe.
    let policy = capRecoveryAction(steering: inputs.steering, mode: inputs.fleetMode,
                                   fuseAllows: true, snapshotStale: false, hasTarget: true)
    if policy == .waitSteeringOff || policy == .waitPinned {
        state.waiting = nil
        consume(pin: state.sessionPin, clearsOverride: false)
        state.cancelledAt = now
        state.cancelled = handoffCancelBadge(policy)
        return
    }
    let transcriptQuiet = watcher.isQuiet(manualMoveIdleSeconds, moving: true)
    let hasTranscript = watcher.hasOwnTranscript
    let keyboardQuiet = keyboardIdle(manualMoveIdleSeconds)
    guard reloadQuiet(transcriptQuiet: transcriptQuiet, hasTranscript: hasTranscript,
                      childAge: childAge, bar: manualMoveIdleSeconds,
                      keyboardQuiet: keyboardQuiet) else {
        state.waiting = switchQueuedWait(
            gate: quietGate(transcriptQuiet: transcriptQuiet, keyboardQuiet: keyboardQuiet,
                            hasTranscript: hasTranscript, childAge: childAge,
                            bar: manualMoveIdleSeconds),
            target: "an account with quota", staying: account.label)
        return
    }
    if let at = state.handoffRetryAt, now < at { return }
    switch handoffOutcome(account: account, providerID: providerID, inputs: inputs,
                          loaded: loaded(), now: now) {
    case .wait(let action):
        // Never a policy wait here: those were cancelled above from the same inputs.
        state.waiting = handoffWaitBadge(action, staying: account.label)
        state.handoffRetryAt = now.addingTimeInterval(capRetryBackoff)
    case .move(let target):
        state.handoffRetryAt = nil
        if let conversation = watcher.transcriptSessionID, let holder = heldElsewhere(conversation) {
            state.waiting = switchSecondHeadHoldBadge(conversation: conversation, holder: holder,
                                                      target: target.label, staying: account.label)
            return
        }
        state.waiting = nil
        warn("handing off to \(target.label) as asked (\(pickReason(target, primaryModel: inputs.primaryModel)))")
        plan = RelaunchPlan(target: target, reason: "switch", countsFuse: true)
        record = PendingSwitchConsumption(
            epoch: request.epoch, sessionPin: nil, dir: dir, origin: request.origin,
            clearsOverride: true,
            keeping: PinKeeping(provider: providerID, conversation: watcher.pinConversation(requested: request.transcriptID),
                                accountHome: nil, sessionKey: state.sessionKey, epoch: request.epoch, requests: dir))
    }
}

/// Serve the request without moving anyone: the epoch is recorded, the file unlinked if it still holds
/// this request, and the per-request bookkeeping dropped.
private func consumeHandoff(_ state: inout ManualMoveState, request: SwitchRequest, pin: String?,
                            clearsOverride: Bool, dir: URL) {
    PendingSwitchConsumption(epoch: request.epoch, sessionPin: pin, dir: dir,
                             origin: request.origin, clearsOverride: clearsOverride).commit(&state)
    state.handoffBound = nil
    state.handoffRetryAt = nil
}

/// A relaunch that moves the session off `leaving` (a hard cap, a rebalance) is the answer to a
/// handoff request still waiting: consumed at the relaunch point, before the exec. The binding that
/// would otherwise say "someone already moved it" lives in memory only, so a relaunch folded into a
/// self-update starts the next image with nothing to bind, which then picks a SECOND account for the
/// same request. A same-account restart (`leaving == target`) answers nothing, and only a request
/// the supervisor has not served (epoch past `servedEpoch`) is touched.
func handoffAnsweredByRelaunch(_ state: inout ManualMoveState, request: SwitchRequest?,
                               leaving: String, target: String, dir: URL = switchRequestDir) {
    guard let request, request.isHandoff, request.epoch > state.servedEpoch,
          target != leaving else { return }
    consumeHandoff(&state, request: request, pin: nil, clearsOverride: true, dir: dir)
}
