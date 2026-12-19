import Foundation

// Standing a planned relaunch down at the execution point, and giving back what planning it cost.
//
// The hold itself is in TranscriptFork.swift: while a transcript newer than the bound one cannot yet
// be told apart from the file the conversation moved to, restarting would resume the id from before
// the move. A planner that decides on its own asks that question through its own quiet gate, and the
// fork scan behind it is unthrottled, so under a live hold it never gets as far as planning. Two
// things still reach here: the `/clear` that lands in the microseconds BETWEEN a planner's gate and
// the moment the tick executes, and the follow adoption, which folds its pair onto a plan somebody
// else made and so asks no gate of its own. The forced scan in front of the execution catches both.
//
// Catching it is not free, and the first version of this check made it worse rather than better.
// Planning is not a pure decision: by the time a plan exists its owner has already written the
// bookkeeping that says "this is handled", so dropping the plan without dropping the bookkeeping
// loses the work outright. A `tally reload` was the case that proved it - `applyReloadRequest`
// records the served epoch as it plans, so a stood-down tick left the epoch consumed and the request
// was never planned again, for the life of the session. Silently: nothing is queued any more, so
// nothing says it is waiting either.
//
// Hence the shape below: capture what the planners may commit BEFORE any of them runs, put it back
// if the tick stands down. Only value state belongs here, and only state a planner writes while
// planning. Deliberately NOT captured:
//
//   - the transcript scan (`watcher.offset`, the cap it consumed): reading is not a commitment and
//     it cannot be un-read. A cap event is drained from the byte stream exactly once, so rolling
//     `pendingCap` back would DELETE a cap hit rather than defer it. Cap plans are exempt from the
//     hold for the same reason and never reach this path.
//   - the idle rebalance's cross-supervisor cycle claim (Rebalance.swift): it is a file another
//     process reads, so handing it back means deleting a claim under other supervisors mid-decision.
//     Left as it is, knowingly: reaching it needs the sub-tick race AND a drought AND a target, and
//     the cost when it happens is one preventive move deferred to the next cycle. Every other entry
//     here is the loss of something a user asked for; this one is a delay in something nobody did.
//
// The safeguard restore's handled-record used to belong on that list and no longer does, which is
// the better answer wherever it is available: it is a FILE, so no value snapshot here could have
// given it back, and a stood-down tick that left it behind burned that flag event for good - the
// session stayed at the wrong depth until the API happened to flag it again, if it ever did. It is
// now carried from the decision to the execution point and written only
// once the relaunch is certain (`PendingSafeguardRecord`, SafeguardDrift.swift). Anything new that
// commits while planning should go the same way: not writing until the act is certain leaves the
// cancel path with nothing to undo, and the next way to cancel a relaunch is safe by construction.
/// Built at the top of a tick, before the first planner runs.
struct TickCommitments {
    let reloadEpoch: Int
    let reloadNotice: ReloadWait
    let followState: FollowState
    let fallbackApplied: Bool
    /// The restatement lives in the ledger, not in `followState`, and the follow spends it as it
    /// adopts, so it has to be handed back with the adoption it went with.
    var restatedAt: Date?

    /// Put every one of them back, so the next tick plans from where this one started.
    ///
    /// Whole-value restores rather than per-field ones: `FollowState` and `ReloadWait` also carry
    /// what has been SAID about a wait (the queued badge, the five-minute reminder), and a tick that
    /// did not happen should not have spoken either. The debounce clocks inside them restart, which
    /// costs one more debounce window and never loses a request.
    func restore(reloadEpoch: inout Int, reloadNotice: inout ReloadWait,
                 followState: inout FollowState, fallbackApplied: inout Bool,
                 gap: inout ModelGapLedger) {
        reloadEpoch = self.reloadEpoch
        reloadNotice = self.reloadNotice
        followState = self.followState
        fallbackApplied = self.fallbackApplied
        gap.restoreRestated(restatedAt)
    }
}

/// Whether a relaunch this tick has already planned must stand down, asked at the execution point
/// against a FORCED fork scan - the sub-tick residue described above.
///
/// A cap answer is exempt, for the same reason it never waits for quiet: a session with no turn in
/// it cannot have hit a cap, so the conversation the cap belongs to is the bound file, and that is
/// what the relaunch has to resume. Holding it back would strand a capped session on a dry account
/// for as long as somebody leaves a fresh tab open.
///
/// BOTH of the cap's answers, which is what the prefix says: the handoff to a sibling (`cap`) and
/// the fallback pairing that keeps a hand-pinned session where it is (`cap-fallback`,
/// CapDetection.swift). They differ in what they change about the session and not at all in the
/// urgency of changing it.
func relaunchHeldByUnresolvedFork(reason: String, unresolvedFork: Bool) -> Bool {
    unresolvedFork && !reason.hasPrefix("cap")
}

/// The last look, and the tick's ONE answer to "is this child about to be replaced".
///
/// It exists because a second reader appeared for that answer, and the difference between the
/// question it asks and the one it is tempting to ask instead cost a whole feature: a PLANNED
/// relaunch is not a relaunch, because the hold above can stand it down and leave the child running.
/// The input gate (SessionInput.swift) was first wired to `plan != nil`, which reads a stood-down
/// tick as a relaunch and refuses to type - every tick, for as long as the fork stays unresolved.
/// And an unresolved fork is resolved by a TURN, which is the very thing `tally session send` is
/// asked to start: the gate closed the only door out of the state it was waiting on (codex review of
/// 1615990).
///
/// So the forced scan and the hold are asked ONCE, here, before either reader acts. Asking it early
/// costs the relaunch nothing: the two readers are mutually exclusive by construction (a tick that
/// relaunches types nothing, and a tick that types is not relaunching), so the gap this opens
/// between the scan and the tear-down is one file read rather than an injection's worth of seconds.
///
/// `watcher` is inout because the scan is forced: a `/clear` can land in the microseconds since the
/// planners each asked their own gate, and restarting then resumes the id from before it
/// (TranscriptFork.swift). It may also adopt a fork that has just stamped its marker, which is the
/// same insurance seen from the other side.
///
/// A CHILD STILL ON THE CONVERSATION PICKER gets one more look first (`lastLook`, jettoai/tally#30):
/// the plan was made while nobody had chosen, and a choice the status line reports between the
/// plan and this point is a conversation that move must not be done to. It is the same stand-down
/// the fork hold uses - nothing is consumed, and the next tick judges the chosen conversation by
/// the ordinary quiet and holder gates.
func relaunchIsHappening(plan: RelaunchPlan?, watcher: inout TranscriptWatcher,
                         lastLook: ((inout TranscriptWatcher) -> Void)? = nil) -> Bool {
    guard let plan else { return false }
    if watcher.bareResumePicker, watcher.sessionID(for: "pin") == nil, let lastLook {
        lastLook(&watcher)
        if watcher.sessionID(for: "pin") != nil { return false }
    }
    watcher.locateFile(forceForkCheck: true)
    return !relaunchHeldByUnresolvedFork(reason: plan.reason,
                                         unresolvedFork: watcher.hasUnresolvedFork)
}

// MARK: - The user's pre-spawn check (issue #7)

/// The check's context for a spawn onto `account`, its home variable exactly as the launch sets it:
/// `launchEnv`'s rule (the default home UNSETS it), without the `unsetenv` that would change this
/// process's own environment for a spawn the check may still refuse.
func preSpawnContext(_ provider: Provider, _ account: Snapshot.Account,
                     reason: String) -> PreSpawnContext {
    let home = account.launchHome ?? ""
    return PreSpawnContext(provider: provider.id, homePath: home,
                           homeVariable: (provider.envKey, home == defaultHome(provider) ? nil : home),
                           label: account.label, accountID: account.id, reason: reason)
}

/// Whether the user's check lets a relaunch onto `plan.target` happen. Part of the tick's ONE
/// answer above, and asked before anything reads it, for the reason the fork hold is: a rejection
/// leaves the child running, and a reader told "replacing" holds a `tally session send` for a
/// restart that never comes until it expires (codex review of 858d2ef). A `tally session clear`
/// landing asks it too, before it tells its caller the window moved.
///
/// A verdict is logged; a rejection holds the target and puts a badge up, a pass takes this check's
/// badge down. Nothing goes to the terminal, which belongs to the child.
func preSpawnAdmits(_ plan: RelaunchPlan, provider: Provider, from: Snapshot.Account,
                    hold: inout PreSpawnHold, pid: String, log: URL = handoffLog,
                    stateDir: URL = supervisorStateDir,
                    check: (PreSpawnContext) -> PreSpawnVerdict = { preSpawnVerdict($0).verdict })
    -> Bool {
    guard let verdict = hold.ask(preSpawnContext(provider, plan.target, reason: plan.reason),
                                 check: check) else { return false }
    if let line = preSpawnLogLine(verdict, pid: pid, from: from.label, to: plan.target.label,
                                  reason: plan.reason) {
        appendHandoffLine(line, to: log)
    }
    if case .rejected(_, let firstLine) = verdict {
        // A verdict is new only once per hold, so this is said once per held target.
        emitAutomationEvent("session.relaunch-refused", fields: relaunchRefusedFields(
            provider: provider.id, session: pid, kind: "pre-spawn", planReason: plan.reason,
            from: from.id, to: plan.target.id))
        if readPendingNotice(pid: pid, dir: stateDir) == nil {   // one badge at a time
            writePendingNotice(PendingNotice(
                badge: "pre-spawn check held \(plan.target.label)",
                detail: firstLine.isEmpty ? nil : firstLine, since: Date(),
                kind: preSpawnNoticeKind), pid: pid, dir: stateDir)
        }
        return false
    }
    if readPendingNotice(pid: pid, dir: stateDir)?.kind == preSpawnNoticeKind {
        clearPendingNotice(pid: pid, dir: stateDir)
    }
    return true
}

// MARK: - c11: no trusted identity, no end of a child (package 1)

/// What the supervisor may do with this window's conversation when `plan` would stop its child: one
/// of `carry`, `picker`, `fresh`, `wait` (Rust, `terminal-host` identity.rs `decide`). Asked at the
/// execution point, before the child is touched, for every door that ends one: a switch, a handoff,
/// a cap, a preventive move, a model rescue, a reload, a self-update, a fallback. A reason printed
/// beside a blank window is not an answer to it.
///
/// `typedSinceLaunch` is the keyboard's own word that somebody has used this window: it is the only
/// evidence that a bare `--resume` menu is STILL open, because a conversation chosen from it writes
/// nothing and reports nothing until something is typed. Silence of the status line proves no such
/// thing, so it is never read as "not chosen yet".
func resumeDecision(plan: RelaunchPlan, watcher: TranscriptWatcher, from: Snapshot.Account,
                    launchArgs: [String], typedSinceLaunch: Bool, identityBlocked: Bool = false) -> String {
    let readable = watcher.file.map { FileManager.default.isReadableFile(atPath: $0.path) } ?? false
    return terminalHostResumeDecision(facts: FfiResumeFacts(
        fresh: plan.fresh,
        flagsKeepConversation: plan.target.id == from.id && launchResumesConversation(launchArgs),
        pickerLaunch: watcher.bareResumePicker,
        pickerUntouched: !typedSinceLaunch,
        carryVouched: watcher.sessionID(for: "carry") != nil,
        fileReadable: readable,
        identityBlocked: identityBlocked))
}

/// The one log line a held relaunch leaves (grep `wait=identity`): said once per plan, to the log
/// and a status badge, never to the terminal, which belongs to the child (PendingNotice.swift).
func identityWaitLine(pid: String, reason: String, from: String, to: String, cwd: String,
                      now: Date = Date()) -> String {
    "\(ISO8601DateFormatter().string(from: now)) pid=\(pid) wait=identity reason=\(reason) "
        + "\(from)->\(to) cwd=\(cwd) kept=child,request,pin\n"
}

func identityWaitBadge(to: String) -> PendingBadge {
    PendingBadge("waiting for this window's conversation",
                 detail: "the move to \(to) is kept: it happens once the conversation in this window is confirmed; until then the window stays where it is")
}

/// The held move as a file beside the other supervisor state (`<pid>.identity-wait`): which plan waits
/// and how many times the supervisor has looked again since it began, so a wait is something a
/// reader (and a test) can see being re-decided and not only a log line said once. Removed when the
/// move happens or is withdrawn.
func identityWaitFile(pid: String, dir: URL = supervisorStateDir) -> URL {
    dir.appendingPathComponent(pid + ".identity-wait")
}

func writeIdentityWait(pid: String, reason: String, to: String, checks: Int, dir: URL = supervisorStateDir) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let body = "{\"reason\":\"\(reason)\",\"to\":\"\(to)\",\"checks\":\(checks)}\n"
    try? body.write(to: identityWaitFile(pid: pid, dir: dir), atomically: true, encoding: .utf8)
}

func clearIdentityWait(pid: String, dir: URL = supervisorStateDir) {
    try? FileManager.default.removeItem(at: identityWaitFile(pid: pid, dir: dir))
}
