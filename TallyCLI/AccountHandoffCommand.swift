import Foundation

// `tally account --handoff` against a supervisor too old to know it. The CLI and the skill update
// with the app, a supervisor only at an idle moment and often days later (SelfUpdate.swift), so for
// a while every window runs a supervisor that reads the reserved id as an account that does not
// exist. Writing it there would report success and move nothing.
//
// SO THE CLI CHOOSES, with the same rules the supervisor would (`handoffOutcome`: reserves, the
// cross-supervisor quarantine, a fresh snapshot, the model the project runs) and sends the result as
// the NAMED request every supervisor has always served. The difference is said out loud: a named
// move pins the session until the window is reopened, which the new path never does.
//
// KNOWN NARROWER THAN THE SUPERVISOR'S PICK: the session-local quarantine and the recovery fuse
// live in the supervisor's memory, so this side reads only what is on disk.

/// The first release whose supervisor serves the `--handoff` request itself. Set to the version this
/// change ships in; a supervisor older than this (or one that publishes no version) gets the named
/// fallback below.
let accountHandoffSince = "0.85.146"

/// FAIL-CLOSED on an unreadable version, like every other `*Since` gate (SessionSendWait.swift): the
/// supervisor that would misread the request is an old one, and "unknown" includes it.
func accountHandoffNeedsNamed(supervisorVersion: String?) -> Bool {
    !versionAtLeast(supervisorVersion, accountHandoffSince)
}

/// The model the pick has to serve, derived the way the supervisor derives it for the same window
/// (`sessionPrimaryModel`: the session's pin, then the `--model` its child runs, then the fleet
/// default) from what that supervisor publishes. Asking only the fleet default would pick an
/// account that has nothing left on the model this session actually runs. The running model is
/// wrapped back into an argv so `launchPrimaryModel`'s "a flag is not a model" guard applies.
func handoffNamedPrimaryModel(reading: SupervisedSession?, fleet: LaunchPolicy,
                              providerID: String) -> String? {
    sessionPrimaryModel(pin: SessionModelPin(model: reading?.sessionModel, effort: nil),
                        launchArgs: reading?.runningModel.map { ["--model", $0] } ?? [],
                        providerID: providerID, policy: fleet)
}

/// What the CLI does for a handoff request addressed to an older supervisor. `named` queues the
/// named move to the account the pick chose (the ordinary path, so every gate that path has still
/// applies), and `current` is the account the session runs on, nil when nothing can say.
func attemptHandoffNamed(current: Snapshot.Account?, loaded: (Snapshot?, String?),
                         inputs: HandoffInputs, notes: [String],
                         named: (Snapshot.Account) -> SwitchAttempt,
                         now: Date = Date()) -> SwitchAttempt {
    guard let current else {
        return .refusal("cannot tell which account this session is on yet, so nothing was queued - "
                            + "name one with `tally account <account>`", notes: notes)
    }
    switch handoffOutcome(account: current, providerID: current.provider, inputs: inputs,
                          loaded: loaded, now: now) {
    case .move(let target):
        let attempt = named(target)
        guard attempt.result == .queued else { return attempt }
        return SwitchAttempt(
            result: .queued,
            message: "this window runs an older Tally supervisor, so this is a named move to "
                + "\(target.label), picked with the handoff rules: it moves there when the current "
                + "turn ends and pins this session there until the window is reopened; "
                + "`tally account --auto` releases the pin",
            notes: attempt.notes)
    case .wait(let action):
        switch action {
        case .waitSteeringOff, .waitPinned:
            return .refusal(handoffCancelBadge(action).detail ?? "", notes: notes)
        default:
            // Exit 0 with a reason, as the new path does for "nothing to go to yet" - but this
            // supervisor cannot keep the request and act when quota returns, so the person has to.
            var refusal = SwitchAttempt.refusal(
                "no other account has quota to spare right now (or Tally has no fresh snapshot), and "
                    + "this window runs an older Tally supervisor that cannot wait for one, so nothing "
                    + "was queued: run `tally account --handoff` again once quota is back",
                notes: notes)
            refusal.refusalExit = 0
            return refusal
        }
    }
}
