import Foundation

// THE CAP RESUME'S OWN READINESS RULES (B-5936, 2026-12-11) and its station, split out of CapResume.swift.
//
// TWO CASES where the work a wall cut off sat until a person typed (12-08 03:45Z, 60 minutes; 12-11
// 01:36Z, 33 minutes): the child came up on an empty composer and never reported what it was doing
// (`notReporting`, which never lifts by waiting), and the offer's 30-minute life ran out under it.
// Both are changed for a WALL's offer only (`Offer.capWall`) and only when the caller passes
// `wallRules`; the restart wake, a self-switch's offer and every other writer keep the shared table
// and the drop at the end of the life exactly as they were.
//
//   - `notReporting` is lifted by evidence off the screen: a whole frame whose composer is an empty
//     prompt (`claudeComposerRead`), the same screen twice `sessionScreenSettleGap` apart, on a child
//     that is at least `sessionStateQuietSeconds` old. Keyboard, restart, dialog and draft rows are
//     untouched, so a draft, a permission box or a half-drawn frame still holds.
//   - Past its life the offer is PENDING, not dropped: one `cap-resume-pending` line says what stood in
//     the way, the offer is bound to that child, and it is typed at the first tick after that on which
//     every gate is open. Ends: a person's prompt, another conversation, another child, the
//     conversation answering on its own.
//   - A write that put no byte on the terminal (`.held`) keeps the offer. `.uncertain`, `.failed`,
//     `.stale` and `.expired` stay spent: something may be in the composer, and a second line is worse.

/// What a screen has shown of the composer, across ticks. Not carried across an exec.
struct ComposerEvidence: Codable, Equatable {
    private(set) var text: String?
    private(set) var child: Int32?
    /// The first tick that read exactly this empty-composer screen.
    private(set) var since: Date?

    /// What stands typed in the composer, and since when: the text changing starts the count over.
    private(set) var draft: String?
    /// The child that screen was read from: the same words under another child are timed again.
    private(set) var draftChild: Int32?
    private(set) var draftSince: Date?

    /// One reading: anything but an empty composer on a whole screen clears it.
    mutating func note(screen: String?, child: Int32, now: Date) {
        // The key is the screen down to the lower rule (Rust): the footer clock changes every second.
        guard let screen, let frame = claudeComposerFrame(text: screen) else { dropFrame(); return }
        if text == frame, self.child == child { return }
        text = frame; self.child = child; since = now
    }

    mutating func dropFrame() { text = nil; child = nil; since = nil }

    /// One reading of what is typed. Only a composer that plainly reads `Draft` counts; no screen, an empty
    /// prompt, a running turn and a menu all clear it, so a screen that cannot say never holds the line.
    mutating func noteDraft(screen: String?, child: Int32, now: Date) {
        guard let screen, let typed = claudeComposerDraft(text: screen) else { draft = nil; draftChild = nil; draftSince = nil; return }
        if typed != draft || draftChild != child { draft = typed; draftChild = child; draftSince = now }
    }

    /// A draft read on this tick that has not stood longer than `sessionInputDraftLife`, the shared bound;
    /// past it the line goes through the injection's own draft stash.
    func draftStands(now: Date) -> Bool {
        guard draft != nil, let draftSince else { return false }
        return now.timeIntervalSince(draftSince) < sessionInputDraftLife
    }

    func stable(child: Int32, age: TimeInterval, now: Date) -> Bool {
        guard self.child == child, age >= sessionStateQuietSeconds, let since else { return false }
        return now.timeIntervalSince(since) >= sessionScreenSettleGap
    }
}

/// How long after launch a window whose screen cannot be read may still be standing on the ownership
/// dialog (the first-look window of owner-dialog `look.rs`). In it a wall's line is held as `blocked`:
/// typed blind, it would go into the dialog and Enter would pick a row.
let capResumeBlindWindow: TimeInterval = 120

func capResumeBlind(pane: Bool, childAge: TimeInterval) -> Bool { !pane && childAge <= capResumeBlindWindow }

/// What the wall rules need to know about this tick's child.
struct CapReadiness: Equatable {
    var child: Int32?
    var answeredAt: Date?
    var composerStable: Bool
    /// A draft plainly read on the screen, inside its bound (D18).
    var draftOnScreen = false
}

extension CapResumeState {
    /// What a wall's offer is now: past its life, pending, answered or bound elsewhere (Rust `wall_offer`).
    func wallOffer(_ offer: Offer, _ readiness: CapReadiness, now: Date) -> FfiWallOffer {
        claudeWallOffer(at: offer.at.timeIntervalSince1970, dialogAt: dialogAt?.timeIntervalSince1970,
                        pendingAt: offer.pendingAt?.timeIntervalSince1970, bound: pendingChild,
                        child: readiness.child ?? -1, answeredAt: readiness.answeredAt?.timeIntervalSince1970,
                        now: now.timeIntervalSince1970, life: capResumeLife)
    }

    /// `notReporting` is the one row the screen evidence lifts; `.sleeping` is a child asleep on purpose.
    func wallState(_ state: SupervisedState, _ readiness: CapReadiness?) -> SupervisedState {
        readiness?.composerStable == true && state == .unknown ? .idle : state
    }
}

/// `input=cap-resume-pending reason=<hold or none>`: an offer outlived its life and is kept.
func capResumePendingLine(pid: String, why: CapResumeHold?, now: Date = Date()) -> String {
    restartWakeLogLine(pid: pid, outcome: "cap-resume-pending",
                       fields: "reason=\(why.map(restartWakeHoldWord) ?? "none")", now: now)
}

// MARK: - The tick's station

/// One poll tick's automatic resume: nil on almost every tick, and otherwise the line that was
/// typed.
///
/// `typedAlready` is whether this tick has already written into this composer, and it leads for the
/// reason the knock's own copy of it leads: two lines typed into one composer in one tick is one
/// prompt with two instructions in it. This station is asked BEFORE the advisory knock and after
/// the request station, which is the priority those three have - a line somebody asked for, then
/// work this session lost, then news about an account.
///
/// `turnEnded` is a closure because it reads a file and a transcript tail, and it is asked only
/// while an arm stands.
///
/// `log` and `inject` are injectable for the reason every writer on this track keeps them so: a
/// suite that reaches this decision must not type into the terminal it is running in, nor append
/// invented records to the user's own input log.
///
/// `stamped` is the clock read AFTER the write, and it is separate from `now` because they are
/// genuinely different instants: `now` is when this tick decided, and an injection spends seconds on
/// the terminal between the two (`automaticTurnLag` states what depends on the difference).
///
/// `blind` is `capResumeBlind`: no readable pane in the child's first two minutes, held as a dialog.
/// `wallRules` turns the rules at the head of this file on for a wall's offer; `child` and `childAge`
/// are this tick's child, `answeredAt` the conversation's newest main-chain event, `composerScreen`
/// the whole screen when the shared probe read one (nil when it did not or could not).
@discardableResult
func applyCapResume(_ state: inout CapResumeState, pid: String, typedAlready: Bool,
                    session: SupervisedState, quiet: SessionQuiet, turnEnded: () -> Bool,
                    keyboardIdle: Bool, relaunchPlanned: Bool, draftSuspected: Bool,
                    waitingOnPerson: @autoclosure () -> Bool, seen: SessionInputSeen? = nil, caughtUp: Bool,
                    userTurnAt: Date?, conversation: String?, now: Date = Date(),
                    ownerDialogStanding: Bool = false,
                    wallRules: Bool = false, blind: Bool = false, child: Int32? = nil, childAge: TimeInterval = 0,
                    answeredAt: Date? = nil, composerScreen: () -> String? = { nil },
                    outcomes: CapResumeOutcomes = .cap, log: URL = sessionInputLog,
                    stamped: () -> Date = { Date() },
                    held: (CapResumeHold) -> Void = { _ in },
                    inject: (String, SessionInputDraftGuard) -> SessionInputInjection = {
                        injectSessionInput($0, draft: $1, permit: unrequestedWritePermit())
                    }) -> String? {
    guard !typedAlready, state.isArmed else { return nil }
    state.noteOwnerDialog(standing: ownerDialogStanding, now: now)
    let wall = wallRules && state.offer?.capWall == true
    var readiness: CapReadiness?
    if wall, let child {
        if state.offer?.pendingAt != nil, state.pendingChild == nil { state.pendingChild = child }
        // One screen per tick, shared with the other readers (`ScreenMenuProbe` caches it); the draft is
        // read in every state, the frame evidence only for a child that never reported.
        let screen = composerScreen()
        state.composer.noteDraft(screen: screen, child: child, now: now)
        if session == .unknown { state.composer.note(screen: screen, child: child, now: now) }
        else { state.composer.dropFrame() }
        readiness = CapReadiness(child: child, answeredAt: answeredAt,
                                 composerStable: state.composer.stable(child: child, age: childAge, now: now),
                                 draftOnScreen: state.composer.draftStands(now: now))
    }
    let decision = state.decide(state: session, quiet: quiet, turnEnded: turnEnded(),
                                keyboardIdle: keyboardIdle, relaunchPlanned: relaunchPlanned,
                                dialogPossible: (wall && blind) || waitingOnPerson(),
                                draftSuspected: draftSuspected, caughtUp: caughtUp,
                                userTurnAt: userTurnAt, conversation: conversation,
                                readiness: readiness, now: now)
    switch decision {
    case .idle:
        return nil
    case .hold(let why):
        held(why)
        return nil
    case .pend(let why):
        state.markPending(at: now, child: child)
        appendSessionInputLine(capResumePendingLine(pid: pid, why: why, now: now), to: log)
        return nil
    case .drop(let why):
        // SAID OUT LOUD, because the whole of what happens here is that nothing happens: a resume
        // that was abandoned leaves no keystroke and no transcript event, so this line is the only
        // way the record can tell somebody taking over from this feature failing.
        state.drop()
        appendSessionInputLine(capResumeDropLine(pid: pid, why: why, outcome: outcomes.dropped,
                                                 now: now), to: log)
        return nil
    case .type(let line):
        let offered = state.offer
        state.spend()
        // The same protection the requested line gets. `suspected` is false by construction on this
        // branch (a suspected draft is a hold, one gate up), and the stash still runs: it is what
        // covers the draft this supervisor CANNOT see, since a paste is a single stamp and reads as
        // terminal chatter (SessionInputDraft.swift names it as the blind spot).
        let draft = sessionInputDraftGuard(dialog: waitingOnPerson(), suspected: draftSuspected)
        let written = inject(line, draft)
        // A wall's line that put no byte on the terminal goes back; it is said once per half minute.
        if wall, written == .held {
            state.unspend(offered)
            if state.heldLoggedAt.map({ now.timeIntervalSince($0) >= 30 }) ?? true {
                state.heldLoggedAt = now
                appendUnsentSessionInputLine(written, pid: pid, text: line, now: now, to: log, seen: seen)
            }
            return nil
        }
        // The moment the bytes stopped arriving, which is what the anti-recursion gate has to
        // discount. Stamped whether or not the write succeeded: a refusal part-way through still
        // leaves keystrokes on that terminal, and suppressing a re-arm is the safe direction.
        state.noteTyped(at: stamped())
        switch written {
        case .held, .uncertain, .stale, .expired:
            appendUnsentSessionInputLine(written, pid: pid, text: line, now: now, to: log, seen: seen)
        case .done:
            appendSessionInputLine(sessionInputLogLine(pid: pid, outcome: outcomes.typed,
                                                       text: line, now: now, seen: seen), to: log)
        case .failed(let code, let state):
            appendSessionInputLine(quotaKnockFailureLine(pid: pid, code: code, wrote: state,
                                                         outcome: outcomes.failed,
                                                         now: now), to: log)
        }
        // AFTER the line that says what was typed, the order both other writers use: what was
        // typed, and then where what was already there has gone.
        appendSessionInputDraftLines(pid: pid, draft: draft, now: now, to: log)
        return written.sent ? line : nil
    }
}
