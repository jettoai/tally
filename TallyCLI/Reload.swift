import Darwin
import Foundation

// `tally reload` - restart supervised Claude sessions so it comes back on edited configuration
// (Claude Code hooks, SessionStart, CLAUDE.md, skills), without visiting each terminal.
//
// Only the CHILD needs restarting: the supervisor itself reads none of that, and the conversation
// survives because the relaunch goes through the same resume path a cap handoff uses. The request
// is one file (~/.tally/reload) rather than a signal, so it needs no process list and no
// permissions: each supervisor reads it on its 2s poll tick and acts when the stamp is newer than
// the one it captured at startup. A session launched AFTER the request already runs the new
// configuration, and its captured stamp makes it ignore that request for good.
//
// The request file itself and the live-supervisor count live in ReloadRequest.swift: the app's
// Settings row performs the same action, and both targets compile that one implementation.

/// The short quiet bar `--now` asks for: the same 5s "no turn is streaming" proxy the urgent
/// recoveries use. Enough not to cut a response mid-stream, but it can land while the user is
/// typing the next prompt.
let reloadNowIdleSeconds: TimeInterval = 5

/// The quiet bar a request asks for: the follow adoption's 120s "this session has been left alone"
/// bar by default, the 5s streaming check with `--now`.
func reloadIdleBar(immediate: Bool) -> TimeInterval {
    immediate ? reloadNowIdleSeconds : followIdleSeconds
}

/// Whether the session is still enough for a request to take it. `isQuiet` answers TRUE when no
/// transcript has been located yet, which on its own would hand a request every session that has not
/// written a turn: a terminal opened moments ago, with the first prompt half typed into it, and the
/// bar the caller asked for never applied. Until a transcript exists the only evidence of "left
/// alone" is how long the child has been up, so the same bar is held against that instead.
///
/// `keyboardQuiet` is the same bar asked of the terminal rather than the file (KeyboardIdle.swift):
/// a prompt being typed writes nothing anywhere until it is submitted, so the transcript alone
/// calls a user mid-sentence idle and the relaunch takes the half-typed text. It defaults to TRUE,
/// which is both what a machine with no terminal reports and exactly the rule that stood before it
/// existed, so every caller that has no keyboard to consult keeps its old behaviour untouched.
func reloadQuiet(transcriptQuiet: Bool, hasTranscript: Bool, childAge: TimeInterval,
                 bar: TimeInterval, keyboardQuiet: Bool = true) -> Bool {
    transcriptQuiet && keyboardQuiet && (hasTranscript || childAge >= bar)
}

// MARK: - Saying that a queued request is still queued

/// How long a queued request waits before it says so a second time.
///
/// The badge says "reload at idle" the moment a request is held back, and for a session genuinely
/// in use that is the whole story a minute later. A wait that outlives five minutes is a different
/// thing: either the session really has been busy that long, or a gate is stuck open-ended, which is
/// what the keyboard gate did on a chattering terminal for as long as such sessions ran
/// (KeyboardIdle.swift). So past this line the badge names what is holding it, and the answer to
/// "did my reload get lost" is on screen rather than in a debugging session.
let reloadStillWaitingAfter: TimeInterval = 300

/// What is currently being said about a queued request. Per request: a newer stamp starts it over,
/// so a second `tally reload` gets its own badge and its own five minute line.
///
/// The badge lives here rather than in the poll loop because this is the only place that knows both
/// that the request is still waiting AND which gate is holding it; the loop reads `badge` at the end
/// of the tick and ranks it against everything else pending (PendingNotice.swift). An empty state
/// (`epoch == nil`) is the whole signal for "nothing is queued", so it is reset the moment the
/// request is served, folded, or found to be stale.
struct ReloadWait: Codable, Equatable {
    /// The stamp being waited on, nil when nothing is queued.
    var epoch: Int?
    var since: Date?
    var reminded = false
    /// What the status line shows while this request waits, and the long form beside it.
    var pending: PendingBadge?
}

/// How the badge for a queued request reads, and how that changes once the wait grows long.
enum ReloadWaitNote: Equatable {
    case silent
    /// This request is being held back: raised the first tick it happens.
    case queued
    /// The wait has crossed `reloadStillWaitingAfter`: from then on EVERY tick, so the badge names
    /// the gate holding it now rather than the one that held it at the five minute mark (the
    /// 2026-09-23 badge said "keyboard" for a wait the keyboard had held for 19 seconds of).
    case stillWaiting
}

func reloadWaitNote(state: inout ReloadWait, epoch: Int, now: Date = Date()) -> ReloadWaitNote {
    guard state.epoch == epoch else {
        state = ReloadWait(epoch: epoch, since: now)
        return .queued
    }
    guard let since = state.since, now.timeIntervalSince(since) >= reloadStillWaitingAfter else {
        return .silent
    }
    state.reminded = true
    return .stillWaiting
}

/// WHICH TERM OF `reloadQuiet` SAID NO. Takes the components that gate was just given rather than
/// recomputing any of them, and tests them in that same order, so the answer names the gate that
/// actually decided.
///
/// ONE RESOLVER FOR EVERY AXIS THAT WAITS ON THIS BAR. The reload's badge (`reloadWaitReason`, just
/// below) and the switch's queued badge (`switchQueuedWait`, SessionSwitch.swift) word it for their
/// own surfaces, because the two are answering different questions of the reader; WHICH gate it is
/// must be one answer, or the two would come to give different accounts of the same wait.
///
/// `CaseIterable` for the tests rather than for the code: a term added here has to be worded on
/// every axis that names one, and the suites walk this list to insist on it.
enum QuietGate: Equatable, CaseIterable {
    /// A live turn, an unanswered tool call, or a subagent still writing: one Bool covers all three
    /// (TranscriptWatcher.isQuiet), so a wording for this arm names all of what it might be rather
    /// than picking one.
    case transcript
    /// A prompt being typed, which writes nothing anywhere until it is submitted (KeyboardIdle).
    case keyboard
    /// No transcript yet and a child younger than the bar: a terminal opened moments ago.
    case startup
    /// None of the three. Unreachable from a caller that asks only where `reloadQuiet` said no - the
    /// arms above are that expression negated, term for term - and deliberately not a crash: this is
    /// what a fourth term added to the gate and not to this list would show.
    case unknown
}

func quietGate(transcriptQuiet: Bool, keyboardQuiet: Bool, hasTranscript: Bool,
               childAge: TimeInterval, bar: TimeInterval) -> QuietGate {
    if !transcriptQuiet { return .transcript }
    if !keyboardQuiet { return .keyboard }
    if !hasTranscript, childAge < bar { return .startup }
    return .unknown
}

/// WHAT IS HOLDING THIS BAR RIGHT NOW, as the state it is rather than as a promise about when it
/// lifts. The clause the waiting axes build their long form around.
///
/// THE DEFECT IT REFUSES (codex review of 1f0c1a6): this gate names the FIRST term that said no,
/// and the terms are not exclusive - a session that has written no turn yet can also have somebody
/// typing into it. Worded as "it takes effect once the keyboard is quiet", the long form promised
/// something the gate never said: the keyboard goes quiet, the startup term is still holding the
/// move, and nothing happens at the moment a person was told it would. A description of the present
/// cannot come apart from the facts that way. It also keeps up on its own, because every tick
/// re-derives the badge from the gate as it is then.
///
/// ONE PHRASING FOR EVERY AXIS, for the reason the gate itself is shared: two accounts of one wait,
/// in one row of one status line, is the defect this family keeps producing. What each axis words
/// for itself is the CONSEQUENCE (a move, a model change), which really is different per axis.
///
/// The reload axis words the same gate in its own two lengths (`reloadWaitReason`), which were
/// descriptive already and are left exactly as they are.
func quietGateHolding(_ gate: QuietGate) -> String {
    switch gate {
    // NAMING ALL OF WHAT IT MIGHT BE, which is the rule this arm's own definition states: one Bool
    // covers a live turn, an unanswered tool call, an unresolved fork and a subagent still writing
    // (`TranscriptWatcher.isQuiet`), and a fork that nobody has typed into has no turn running at
    // all - so "a turn is still running here" was a description that could be flatly untrue, in the
    // one clause this family rewrote to stop making claims it cannot support (codex review of
    // fe4462d). Deliberately vague, on the same terms as the reload axis's own wording for this arm
    // (`reloadWaitReason`), because the vagueness is what makes it true of all four.
    case .transcript: return "this session or a subagent is still writing"
    case .keyboard: return "a prompt is being typed here"
    case .startup: return "this session has only just started and has written no turn yet"
    case .unknown: return "this session is in use"
    }
}

/// How the reload names that gate, in the two lengths its two homes need: a couple of words for the
/// status line, which shares its row with the quota meters, and the full phrase for the notice
/// file's `detail`. One function rather than two so the short and long forms cannot come to describe
/// different gates.
struct ReloadWaitReason: Equatable {
    let short: String
    let full: String
}

func reloadWaitReason(transcriptQuiet: Bool, keyboardQuiet: Bool, hasTranscript: Bool,
                      childAge: TimeInterval, bar: TimeInterval) -> ReloadWaitReason {
    switch quietGate(transcriptQuiet: transcriptQuiet, keyboardQuiet: keyboardQuiet,
                     hasTranscript: hasTranscript, childAge: childAge, bar: bar) {
    case .transcript:
        return ReloadWaitReason(short: "session busy", full: "session or a subagent still writing")
    case .keyboard:
        return ReloadWaitReason(short: "keyboard", full: "keyboard active")
    case .startup:
        return ReloadWaitReason(short: "starting up", full: "no transcript yet")
    case .unknown:
        return ReloadWaitReason(short: "in use", full: "session in use")
    }
}

/// How long ago, in whole tens of seconds, for a detail line that is rewritten when it changes:
/// ten second steps keep that to one write in five ticks.
func reloadWaitAge(_ date: Date?, now: Date) -> Int? {
    date.map { max(0, Int(now.timeIntervalSince($0)) / 10 * 10) }
}

/// The detail line of an escalated wait: the gate's full name, and for the keyboard gate what it
/// is holding on (a burst, or a lone stamp's short hold). Pure.
func reloadWaitDetail(_ reason: ReloadWaitReason, keyboardHeld: Bool, burstAt: Date?,
                      stampAt: Date?, bar: TimeInterval, now: Date) -> String {
    var clause = reason.full
    if keyboardHeld {
        if let burstAt, now.timeIntervalSince(burstAt) < bar, let age = reloadWaitAge(burstAt, now: now) {
            clause += ", last burst \(age)s ago"
        } else if let age = reloadWaitAge(stampAt, now: now) {
            clause += ", last input \(age)s ago"
        }
    }
    return "reload still waiting after 5m (\(clause))"
}

// MARK: - Supervisor-side decision

/// What one poll tick does about the reload request it just read.
enum ReloadDecision: Equatable {
    case none        // no request, or this supervisor already served this one
    case fold        // a relaunch is planned anyway: adopt the stamp and add nothing
    case relaunch    // restart the child now
    case queued      // requested, but the session is in use: wait for it to go idle
}

/// Pure decision so the bookkeeping is testable without a child: a request fires exactly once (it
/// must be strictly newer than the stamp this supervisor captured, and the caller records it when
/// the plan is made), an older or equal stamp is ignored, and a session mid-turn queues the request
/// instead of losing it.
///
/// ORDER IS PART OF THE CONTRACT: `relaunchPlanned` is answered BEFORE `isQuiet`, so a tick that is
/// already relaunching folds the request in (and the caller consumes the stamp) no matter how busy
/// the session is. Reversing that would return `.queued` for a mid-turn tick that is restarting the
/// child anyway, leaving the stamp unconsumed and buying a second restart minutes later.
func reloadDecision(captured: Int, requested: Int?, relaunchPlanned: Bool,
                    isQuiet: Bool) -> ReloadDecision {
    guard let requested, requested > captured else { return .none }
    if relaunchPlanned { return .fold }
    return isQuiet ? .relaunch : .queued
}

/// One poll tick's reload handling, applied to the supervisor's state: read the pending request and
/// either plan the relaunch, fold into a relaunch the tick already planned, or say once that the
/// request is waiting for this session to go idle.
///
/// The user edited hooks / skills / instructions and wants every supervised session to come back on
/// them. Restarting the CHILD is enough (the supervisor reads none of that), so this is a plain
/// same-account relaunch through the usual resume path: same conversation, no model or effort
/// change, and no fuse (a deliberate request, not a recovery). It waits on the same idle bar a
/// follow adoption uses, so a running turn is never interrupted. The supervisor calls it LAST on
/// purpose: any relaunch already planned this tick restarts the child anyway, so the request rides
/// along instead of queueing a second one.
/// `keyboardIdle` is the keyboard half of the bar, injected rather than read here: the supervisor
/// holds a `KeyboardActivity` fed on every tick (a burst is only visible across readings), and a
/// closure keeps this testable without manufacturing atimes on a real terminal.
/// `keyboardBurstAt` and `keyboardStampAt` are the same tracker's last burst and last stamp, read
/// only to word the escalated badge's detail; they take no part in the decision.
///
/// `repick` offers the account this session should come back on instead, or nil to keep the one it
/// is on. The supervisor wires it to the idle rebalance, so a restart that is happening anyway also
/// carries a session off an account that is nearly dry - the same move, at the one moment it is
/// free. It is a CLOSURE and not a value because asking is not free and not idempotent: it reads the
/// snapshot and, when it answers, has already taken the account's one claim for this drought. Asking
/// on a tick that then does not relaunch would spend that claim on nothing, which is why the
/// rebalance asks it last (Rebalance.swift) and why this asks it only on the branch that restarts.
///
/// `carryable` travels with it (`carryableSession`, SupervisorRuntime.swift): whether moving this
/// session can lose a conversation, which needs the child's launch args and so cannot be answered
/// here. It defaults to false to pair with `repick`'s own default of never moving - a caller that
/// supplies neither has no re-pick to gate - and because the failure it guards is unrecoverable
/// while the failure it causes is a delay.
func applyReloadRequest(plan: inout RelaunchPlan?, epoch: inout Int, notice: inout ReloadWait,
                        account: Snapshot.Account, watcher: inout TranscriptWatcher,
                        childAge: TimeInterval, keyboardIdle: (TimeInterval) -> Bool,
                        keyboardBurstAt: Date? = nil, keyboardStampAt: Date? = nil,
                        carryable: Bool = false,
                        request requested: ReloadRequest? = readReloadRequest(),
                        repick: () -> Snapshot.Account? = { nil },
                        now: Date = Date()) {
    guard let request = requested else {
        // The request file went away (deleted by hand, or a home that got cleaned out) while one was
        // queued against it. Nothing is pending any more, and a badge saying otherwise would outlive
        // the thing it describes.
        notice = ReloadWait()
        return
    }
    let bar = reloadIdleBar(immediate: request.immediate)
    // Held apart rather than folded into one expression so the note below can name the gate that
    // actually decided, without asking any of them a second time. Only read when a request could
    // act on them: `isQuiet` locates and tails the transcript, which is not free per tick.
    let pending = plan == nil && request.epoch > epoch
    // `watcher.file` is only meaningful after `isQuiet` has run its locate, hence the order here;
    // the child's age covers the pre-transcript window.
    let transcriptQuiet = pending && watcher.isQuiet(bar)
    let hasTranscript = watcher.hasOwnTranscript
    let keyboardQuiet = pending && keyboardIdle(bar)
    let quiet = pending && reloadQuiet(transcriptQuiet: transcriptQuiet,
                                       hasTranscript: hasTranscript,
                                       childAge: childAge, bar: bar, keyboardQuiet: keyboardQuiet)
    switch reloadDecision(captured: epoch, requested: request.epoch,
                          relaunchPlanned: plan != nil, isQuiet: quiet) {
    // Served, absorbed, or nothing to do: whichever it is, nothing is queued now, so the badge goes.
    // `.relaunch` still speaks on the terminal, and only it: the child is about to be terminated, so
    // there is no TUI left for the line to land in the middle of (PendingNotice.swift).
    case .none:
        notice = ReloadWait()
    case .fold:
        notice = ReloadWait()
        epoch = request.epoch
    case .relaunch:
        notice = ReloadWait()
        epoch = request.epoch
        // Reaching here means the session is idle by the reload's own bar and the child is about
        // to be terminated regardless, which makes this the cheapest moment in a session's life
        // to also leave a dying account: the restart the idle rebalance normally has to justify
        // on its own is already paid for. That holds for `--now`'s short bar too - the 120s bar
        // the rebalance waits for exists to avoid CAUSING a restart, and there is none to cause
        // here, only one to aim.
        //
        // Crossing accounts costs a resume id. `performHandoff` strips `--continue` on a move by
        // design - the flag means "the newest conversation in this project", which on the TARGET
        // account is somebody else's - so a session that was told to resume something, before its
        // transcript is bound, would come back BLANK. Staying is free: same account, `--continue`
        // intact, and the rebalance makes this move later once there is a transcript to carry. A
        // session that never asked to resume anything is carried by definition and moves now
        // (`carryableSession`, which is what the caller passes here).
        //
        // The cap handoff has no gate to borrow for this, only an accident of what triggers it: its
        // evidence is a LINE IN the transcript (`sawCapHit` binds the file or reports nothing), so
        // it cannot run before the session is locatable. A reload is triggered by a file in ~/.tally
        // that knows nothing about any conversation, which is what put this state in reach.
        //
        // Asked of the CALLER rather than recomputed here, because the answer needs the child's
        // launch args, which this function has no business knowing. `rebalanceMove` gates on the
        // same value again; that is not a duplicate but a division: this one decides whether to ASK
        // (an answer costs the account its one claim for the drought), that one is the decision's
        // own precondition.
        //
        // Conservative rather than exact: `performHandoff` locates again and may well find the file,
        // so a refusal here can be one the id would have survived. That costs a delay; being wrong
        // the other way costs the conversation.
        //
        // Branching on whether the account actually CHANGED rather than on whether `repick`
        // answered, because the reason is not just a log tag: a pending cap recovery is carried
        // across a relaunch only for "reload" (`capCarriedAcrossRelaunch`), on the grounds that a
        // reload comes back on the same account and the cap is therefore still this session's
        // problem. Tag a move as a reload and the next child inherits a cap belonging to an
        // account it is no longer on.
        if carryable, let moveTo = repick(), moveTo.id != account.id {
            warn("reload requested → restarting on \(moveTo.label), " +
                 "leaving \(account.label) before the wall")
            plan = RelaunchPlan(target: moveTo, reason: "rebalance", countsFuse: true)
        } else {
            warn("reload requested → restarting this session")
            plan = RelaunchPlan(target: account, reason: "reload", countsFuse: false)
        }
    case .queued:
        switch reloadWaitNote(state: &notice, epoch: request.epoch, now: now) {
        case .silent:
            break
        case .queued:
            notice.pending = PendingBadge("reload at idle")
        case .stillWaiting:
            let reason = reloadWaitReason(transcriptQuiet: transcriptQuiet,
                                          keyboardQuiet: keyboardQuiet,
                                          hasTranscript: hasTranscript, childAge: childAge, bar: bar)
            let keyboardHeld = transcriptQuiet && !keyboardQuiet
            notice.pending = PendingBadge("reload waiting (\(reason.short))",
                                          detail: reloadWaitDetail(reason, keyboardHeld: keyboardHeld,
                                                                   burstAt: keyboardBurstAt,
                                                                   stampAt: keyboardStampAt,
                                                                   bar: bar, now: now))
        }
    }
}

// MARK: - CLI entry

/// `tally reload [--now]`: stamp the request and report how many sessions will act on it. Touches
/// no session directly (the supervisors do the work), so it returns at once and exits 0 even with
/// nothing running - an editor hook must not fail because no session is open. Unconfirmed on
/// purpose: typing the command IS the intent, where a button click is not (the app asks first).
/// `--self` never reaches here: main.swift routes it to `runReloadSelf` (ReloadSelf.swift).
func runReload(args: [String]) -> Int32 {
    var immediate = false
    for arg in args {
        guard arg == "--now" else {
            warn("unknown argument \(arg) - usage: tally reload [--now] | tally reload --self")
            return 2
        }
        immediate = true
    }
    do {
        try writeReloadRequest(immediate: immediate)
    } catch {
        warn("cannot write \(reloadFile.path): \(error.localizedDescription)")
        return 1
    }
    switch currentReloadReadiness() {
    case .ready(let live):
        warn("reload requested: \(live) supervised session\(live == 1 ? "" : "s") "
            + "will restart when idle")
    case .nothingRunning:
        warn("no supervised Claude sessions are available to reload")
    case .legacyOnly(let count):
        // Sessions are running, they just cannot hear the request: say so rather than report the
        // literally-true zero, which reads as "nothing is running" to the person watching five.
        warn(reloadLegacyNotice(count))
    }
    return 0
}
