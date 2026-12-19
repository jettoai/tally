import Darwin
import Foundation

// TYPING INTO A SESSION ON ITS OWN BEHALF: whether a pending request may be carried out, and the
// terminal write that carries it out. The channel is SessionInputRequest.swift and the command that
// writes one is SessionInputCommand.swift; this is the supervisor's half, the way
// SessionSwitch.swift is `tally account`'s. The tick that acts on this decision is
// SessionInputTick.swift and the audit trail it leaves is SessionInputLog.swift.
//
// WHY THE SUPERVISOR CAN DO THIS AT ALL. It is started by the user's shell and spawns its child with
// null file actions (`spawnChild`, SupervisorRuntime.swift), so the two share one controlling
// terminal - the same fact `KeyboardIdle.swift` reads keystroke timing off. `TIOCSTI` pushes a byte
// into that terminal's input queue as though it had been typed, and the kernel allows it for the
// caller's OWN controlling terminal (any other terminal is EPERM). So the boundary of this feature
// is not the kernel's, it is the one drawn below.
//
// IT PRODUCES NO `RelaunchPlan`. Every other consumer in the poll loop decides whether to restart
// the child; this one writes bytes and returns. It is deliberately not on that path: there is
// nothing to stand down, nothing to hand back, and a relaunch mid-injection would type half a line
// into a child that is about to be killed.
//
// SYNCHRONOUS, ON THE POLL LOOP'S OWN THREAD, and that is a considered trade. The worst case is the
// stash rounds that move the draft out of the way (SessionInputDraft.swift) plus the submit pause,
// about 1.1s, during which this supervisor's 2s tick does not run: the child is unaffected (it is a
// separate process reading its own terminal), so what is delayed is the state file, the badge and
// the next relaunch decision. The alternative is a thread writing to a terminal while the tick that
// could kill the child runs beside it, and that is a concurrency bug waiting for a cap hit to land
// at the wrong moment. Delay, once, on a rare path, is the cheaper half.
//
// THAT WORST CASE NO LONGER DEPENDS ON HOW LONG A LINE INTO A COMPOSER IS, which is the 2026-09-05
// change and the reason the number above fell from 7.1s. The payload used to be typed one byte at a
// time at `sessionInputByteGap`, so a 148-byte resume line held this thread for 4.4s and looked, to
// the person watching that terminal, exactly like a session that had hung. It is now delivered as
// one bracketed paste (`sessionInputPasteStart`): one paste edit for the composer, with no waits
// inside the payload, though the bytes still go one ioctl each. A line to a session on a DIALOG is
// still typed key by key, deliberately (`sessionInputInjectionPlan`), and those payloads are option
// numbers, so the arithmetic above is what a supervisor actually spends.
//
// A NOTE ON WHAT INJECTION LOOKS LIKE TO THE REST OF THE TICK: the bytes land on the terminal's
// input queue, so the child's read stamps the device node's atime, and `KeyboardActivity` sees them
// on the next tick exactly as it sees a person typing. A non-urgent relaunch queued behind the
// keyboard gate therefore waits out one burst window after an injection. That is the honest reading
// (something WAS typed into that terminal) and it is why nothing here tries to suppress it. The one
// reader that must tell the two apart is the draft guard, since its whole question is "did a PERSON
// type recently", and it is told when this supervisor last typed rather than left to guess
// (`sessionInputDraftSuspected`, SessionInputDraft.swift).

/// How long to wait between the keys that clear the composer.
///
/// MEASURED, 2026-08-13, on the spike that proved this feature possible (`openpty` + `setsid` +
/// `TIOCSTI`, three stages green): at 2ms per byte a `/help` typed into Claude Code's composer
/// reached Return before the slash-command menu had settled, and the menu ate it. 30ms is inside
/// human typing speed and left every stage of that spike green.
///
/// IT NO LONGER SPACES A PAYLOAD BOUND FOR A COMPOSER, since 2026-09-05. That text is delivered as
/// one bracketed paste (`sessionInputPasteStart`), which a TUI reads as a single edit rather than as
/// a run of keystrokes, so there is no per-keystroke redraw for an interval to stay in step with.
/// What is still pressed one key at a time is the stash, whose keys ARE keystrokes, and a payload
/// answering a DIALOG, whose chooser reads keys and ignores a paste outright
/// (`sessionInputInjectionPlan` carries that measurement and the incident behind it).
let sessionInputByteGap: TimeInterval = 0.030

/// How long to wait after the last byte before pressing Return, for the same reason and from the
/// same measurement: a TUI redraws and re-filters between keystrokes, and Return has to arrive after
/// it has settled rather than during.
///
/// MEASURED ON CLAUDE CODE'S COMPOSER, AND ON NOTHING ELSE, which is worth saying because the other
/// CLI this app supervises has now been measured too and does not agree: Codex CLI's slash popup
/// was still on an earlier filter state when Return arrived at 400ms AND at 1200ms, so the send
/// picked the wrong menu entry, while the same text with Return four seconds later ran the command
/// it named (2026-08-13, section 3.3 of the design document, with the method and the six
/// combinations tried). Nothing is retuned for it here: a Codex session is reached through its
/// monitor's own relay (`CodexInputRelay.submit`), which sends the text as one bracketed paste and
/// waits this same pause before Return, and whether that paste meets the popup measured above has
/// not been measured. If it does, the shape this measurement points at is a pause per provider
/// rather than one number raised until the slowest CLI is happy, since that would slow every
/// Claude Code send to pay for it.
let sessionInputSubmitPause: TimeInterval = 0.400

/// How still the keyboard has to be before anything is typed on the session's behalf.
///
/// The bar `KeyboardActivity` is asked at, not a rule of this feature's own: a burst holds the full
/// bar, a lone stamp only until the burst window closes (KeyboardIdle.swift carries the
/// measurements). Five seconds is what the other non-urgent gates use for their smallest question,
/// and what it buys here is that injected bytes never interleave with a half-typed line.
let sessionInputKeyboardQuietSeconds: TimeInterval = 5

/// The ioctl that puts one byte on a terminal's input queue: `_IOW('t', 114, char)`.
///
/// Named rather than used bare so the suite can assert it against that expansion. `TIOCSTI` imports
/// from Darwin on this platform (checked, not assumed), and the assertion is what would catch a
/// header that stopped exporting it or a value that moved: this is a legacy interface - Linux 6.2
/// removed it outright - so the day it goes away here, a test naming the number is a clearer failure
/// than an ioctl that quietly returns EINVAL.
let sessionInputInjectRequest: UInt = TIOCSTI

/// The byte a Return is.
///
/// CR (13), NOT LF. A terminal sends CR when the user presses Return and the line discipline's
/// ICRNL translates it; a raw-mode TUI reads the CR itself. Measured on the same spike: LF typed
/// into Claude Code's composer did not submit, CR did.
let sessionInputReturnByte: UInt8 = 13

/// What a terminal puts around text somebody pasted, once the program has asked it to (`ESC[?2004h`,
/// bracketed paste), and what this supervisor therefore puts around a payload it delivers.
///
/// WHAT IT BUYS IS THE 4.4 SECONDS A LINE USED TO COST. The payload was typed one byte at a time so
/// that a menu filtering between keystrokes would keep up (`sessionInputByteGap`); a paste is not a
/// run of keystrokes, so there is nothing to keep up with and the whole line arrives as one paste
/// edit with no waits inside the payload. The DELIVERY is still one `TIOCSTI` per byte, which that
/// ioctl's own signature makes unavoidable: what the markers save is the wait between bytes and the
/// composer's redraw per key, not the number of syscalls. The submit pause after it stays, because
/// what has to settle before the Return is the composer's reaction to the text, not the text
/// itself.
///
/// AND ONLY WHERE THE COMPOSER IS THE TARGET. A session waiting on a PERSON (a hard wait: a
/// permission request, a plan approval, an open question, and never the soft `idle_prompt` the
/// board also calls blocked) is typed at instead, because a chooser reads keys and drops a paste on
/// the floor: `sessionInputInjectionPlan` carries that branch, the measurement, and the reason it
/// is an authorisation boundary.
///
/// CLAUDE CODE ASKS FOR THIS MODE, which is why the markers are the delivery rather than an
/// optimisation this file hopes for: its TUI turns bracketed paste on, and this repo already knows
/// it does, since `WorktreeKill.swift` has to send `ESC[?2004l` to turn it back off for a terminal
/// whose full-screen program died without cleaning up. A session supervised by this build is a
/// Claude Code session by construction (`runLaunch` starts a supervisor for that provider alone).
///
/// MEASURED 2026-09-05, in a pty sandbox on a real supervised session, judged on that session's own
/// transcript rather than on what the injector reported: a pasted `/clear` opened the slash menu and
/// ran on the Return (a new transcript, 0.64s end to end, against 0.76s typed); the 148-byte
/// auto-resume line became one user turn carrying the sentence whole (0.53s, against 5.04s typed);
/// neither became a `[Pasted text #1]` placeholder, and nor did a payload at the channel's own
/// 200-byte limit. A CR inside a pasted payload becomes a NEWLINE in that composer rather than a
/// submit, which is a shape the typed path could not deliver at all.
let sessionInputPasteStart: [UInt8] = Array("\u{1B}[200~".utf8)

/// The end of that wrapper. Split from the start rather than being one pair, because the payload
/// goes between them and a suite asserts each side of it.
let sessionInputPasteEnd: [UInt8] = Array("\u{1B}[201~".utf8)

// MARK: - The decision

/// What this tick does about a pending request. Pure to decide, so the whole gate table is
/// assertable without a terminal, a supervisor or a file.
enum SessionInputDecision: Equatable {
    /// Nothing pending, or nothing new: this tick does nothing and says nothing.
    case ignore
    /// There IS a request and something is standing in its way for now. Deliberately distinct from a
    /// refusal: the request stays on disk, and the next tick decides again from scratch. It carries
    /// WHAT stood, because that is the sentence a refusal at the end of the wait has to print.
    case wait(SessionInputHold)
    /// Type it.
    case inject(SessionInputRequest)
    /// Consume it and say why.
    case refuse(SessionInputOutcome, String)
}

/// Whether a request is past its life. Its own function because two answers depend on it and the
/// boundary is asserted: `at` exactly `sessionInputQueuedLife` old is still live, so a caller who
/// wrote one at the limit is not refused by a rounding.
func sessionInputExpired(epoch: Int, now: Date, ttl: TimeInterval = sessionInputQueuedLife) -> Bool {
    sendInputExpired(epochMs: Int64(epoch), now: now.timeIntervalSince1970, ttl: ttl)
}

/// The gate table, in order.
///
/// `working` AND `unknown` ARE A WAIT RATHER THAN A REFUSAL, which is the one decision here that
/// looks wrong until the caller is pictured. The design document proposed refusing both, and the
/// commonest caller by far is an agent INSIDE the session running this as a tool call: at the
/// instant its request lands, that session is `working` by construction, because the tool call is
/// itself a turn that has not closed. Refusing on sight would mean the feature never fires on its
/// main path. So the request waits, tick by tick, for the state to become one it can be served from,
/// and what ends that wait is a ceiling on staleness rather than a deadline the session is racing
/// (`sessionInputQueuedLife` carries the reasoning and the measurement). The precedent is
/// `manualMoveIdleSeconds`: an instruction typed inside a turn is served at the end of that turn
/// rather than argued with.
///
/// QUEUED IS NOT LATE, which is the 2026-08-18 rework and the reason the clock below is fifteen
/// minutes rather than two. A request waiting for a turn to end is waiting for exactly the thing it
/// was written for, and charging that wait against a two-minute life made the ordinary hand-over
/// fail: the caller was told `queued`, the supervisor refused the line 120 seconds later, and the
/// window it meant to close stayed open (measured across two thirds of every send on this machine,
/// 2026-08-16/17). Nothing here distinguishes one hold from another for the purposes of that clock,
/// deliberately: a per-hold life would refuse a line that had waited out a long turn because
/// somebody happened to touch the keyboard on the tick the wait ended, which is an arbitrary
/// ending dressed up as a rule.
///
/// EXPIRY IS CHECKED BEFORE THE STATE GATES, and it has to be: those gates are the reason a request
/// waits at all, so a life evaluated after them could only fire on a request that was already being
/// served. What the expiry then reports is WHY it never became injectable - `unknown` gets its own
/// word, because a session that cannot say what it is doing will not become injectable by waiting,
/// while a busy one would have.
///
/// `relaunchPlanned` IS THE GATE THAT CANNOT BE READ OFF THE STATE, and it is the one this tick is
/// most likely to be wrong without. The poll loop decides on a relaunch (a `tally model`, a reload,
/// a self-update, a cap handoff) BEFORE it reaches this, and performs it a few lines AFTER: a
/// session that has just gone quiet enough to be typed into is exactly the session those planners
/// were waiting for, so the two fire on the same tick. Typing into a child that is about to be
/// SIGTERMed loses an unsent composer outright, and the caller is told `submitted` for a line that
/// no conversation ever saw (codex review of 18b3174). So a planned relaunch is a WAIT: nothing is
/// injected, nothing is consumed, no answer is written, and the next tick decides again against the
/// new child. The life keeps running through it, deliberately - whether that line still belongs in a
/// conversation whose child has been replaced is the caller's judgement, not this gate's.
///
/// It has no default value. A gate that can be forgotten at a call site is one that will be, and the
/// symptom here is invisible: the injection succeeds, and only the terminal knows it went nowhere.
///
/// A SESSION WHOSE SUBAGENTS ARE STILL WRITING IS TYPED INTO, which is the 2026-08-17 correction and
/// the one gate here that was removed rather than added. `working` covers two situations and this
/// gate used to refuse both: a conversation mid-turn, and a conversation that has finished speaking
/// while the agents it dispatched work on. Only the first is a reason not to type - the second is
/// precisely the head that has written its hand-over and wants its context cleared, and the agents
/// it is waiting on are not answered by a `/clear` either way. The cost of getting this wrong was
/// measured rather than argued: over 24 hours of real use, two thirds of every send on this machine
/// expired unserved (`~/.tally/logs/input.log`, 2026-08-16/17), and the ones that got through did so
/// on a retry. Albert's rule, in his words: an agent running is not a reason a window cannot be
/// cleared, because the hand-over file already says what to dispatch again.
///
/// AND IN EVERY SHAPE, which is the 2026-08-18 half of that rule and lives one file over. The
/// exemption below only ever reached the reading `subagentsWriting`, and which reading a session got
/// depended on what else lay in its transcript: dispatched work beside an over-age unmatched
/// `tool_use` came out `busy`, so the same hand-over was held after all - not refused any more (a
/// queued request outlives that window) but late by up to `subagentIdleSeconds`. That distinction is
/// gone from `boundFileQuietness`, where it belonged: what holds a line here is the head's OWN turn.
///
/// A TURN THAT SAID IT ENDED IS THE OTHER WAY PAST `working`, and it is what makes this gate act at
/// the moment the turn ends rather than 30 seconds later. `turnEnded` is the fact channel Claude
/// Code's own `Stop` hook leaves (SessionTurnEnd.swift): it is checked for the conversation it names
/// and for anything written since, and it is false on every machine that has not registered those
/// hooks, where the silence bar decides alone exactly as it did.
func sessionInputDecision(request: SessionInputRequest?, servedEpoch: Int, state: SupervisedState,
                          quiet: SessionQuiet, turnEnded: Bool, keyboardIdle: Bool,
                          relaunchPlanned: Bool, now: Date = Date(),
                          menuOpen: () -> Bool = { false }) -> SessionInputDecision {
    // Strictly newer than what this supervisor has served, the rule every request file on this
    // track follows: pids are reused and a served request is not unlinked until after it is served,
    // so "newer" is the only thing that makes a decision idempotent.
    guard let request, request.epoch > servedEpoch else { return .ignore }
    // Checked here as well as in the command, because this directory is writable by anything running
    // as this user: the command's limit is a courtesy to the person typing, this one is the bound
    // the poll loop's own stall depends on (see the header).
    let bytes = request.text.utf8.count
    guard bytes <= sessionInputMaxBytes else {
        return .refuse(.refusedTooLong, "\(bytes) bytes, limit \(sessionInputMaxBytes)")
    }
    // The screen is asked only once nothing else holds, because asking it spawns a process.
    let hold = sessionInputHold(state: state, quiet: quiet, turnEnded: turnEnded,
                                keyboardIdle: keyboardIdle, relaunchPlanned: relaunchPlanned)
        ?? (menuOpen() ? .menu : nil)
    // A `--no-queue` line carries its own, short life (`SessionInputRequest.life`), and past it
    // this refuses even a session that is ready now: its caller has left, and the moment it was
    // aimed at has gone with it.
    let life = request.life.map(TimeInterval.init) ?? sessionInputQueuedLife
    // A `--wait` line also carries the instant its caller stops waiting; `now >= deadline` is past it.
    let deadlinePassed = request.deadlineMs.map { Int64(now.timeIntervalSince1970 * 1000) >= $0 } ?? false
    guard !sessionInputExpired(epoch: request.epoch, now: now, ttl: life), !deadlinePassed else {
        // WHAT STOOD AT THE END, named rather than summarised as the state word. A session that
        // never reported anything gets its own outcome, because that hold is the one that would
        // never have lifted by waiting; every other refusal is the clock running out on a hold
        // that might have.
        let noQueue = request.life == nil ? "" : " (--no-queue: never held for later)"
        guard let hold else {
            return .refuse(.refusedExpired, deadlinePassed
                ? "it reached a moment this could be typed at only after its caller's wait had ended\(noQueue)"
                : "it reached a moment this could be typed at only after "
                + "its \(Int(life))s life had run out\(noQueue)")
        }
        return .refuse(hold == .notReporting ? .refusedNotReporting : .refusedExpired,
                       hold.sentence(ttl: life) + noQueue)
    }
    guard let hold else { return .inject(request) }
    return .wait(hold)
}

/// What is standing in the way right now, or nil when nothing is and the line may be typed.
///
/// ONE TABLE FOR BOTH READERS: the tick asks it to decide whether to wait, and the refusal at the
/// end of a request's life asks it to say what the waiting was for. Two copies of this order would
/// let a request wait on one gate and be refused in the name of another.
///
/// THE ORDER IS THE PRECEDENCE. A planned relaunch leads because it outranks what the state can
/// see: `idle` is precisely the reading those planners were waiting for, so the ready-looking
/// session is the dangerous one, and typing into a child that is about to be SIGTERMed loses the
/// line while reporting it delivered (codex review of 18b3174). The keyboard comes last because it
/// is the most transient of the four: it is asked about the instant this tick runs.
///
/// `turnEnded` REACHES EXACTLY ONE ROW, the `working` one, and nothing else here bends to it. It
/// says the turn is over; it says nothing about somebody typing in that terminal, about a restart
/// this tick is going to perform, or about a session that has never reported what it is doing - and
/// a fact that let a line past all four would be a way around the gate rather than a faster route
/// through it.
func sessionInputHold(state: SupervisedState, quiet: SessionQuiet, turnEnded: Bool,
                      keyboardIdle: Bool, relaunchPlanned: Bool) -> SessionInputHold? {
    if relaunchPlanned { return .restart }
    switch state {
    case .unknown, .sleeping:   // pack C refines the sleeping answer (no child to type into)
        return .notReporting
    case .working:
        // The one state that depends on WHY it is working: dispatched work writing in the
        // background is not this conversation being mid-turn (see the note above the decision, and
        // `boundFileQuietness` for the reading that no longer lets anything lying beside that work
        // change the answer), and neither is a turn Claude Code has told us it finished - the board
        // is still right to call the session working, and its own 30s bar is untouched by this.
        guard quiet == .subagentsWriting || turnEnded else { return .turn }
    case .blocked, .idle:
        break
    }
    // Somebody is typing in that terminal: their keystrokes and these bytes would interleave into
    // one line. Waiting costs a tick; interleaving costs whatever the mixture happens to spell.
    return keyboardIdle ? nil : .keyboard
}

// MARK: - What the supervisor carries between ticks

/// What one supervised session remembers about the input it has been asked to type. In memory and
/// per session, like `ManualMoveState` beside it and on the same terms.
struct SessionInputState: Codable {
    /// This session's address: the supervisor's own pid, the name the request file carries.
    let sessionKey: String
    /// The newest PLAIN stamp this supervisor has served.
    var servedEpoch: Int
    /// The `requestId` of the last PINNED request served. A pinned request is its own stream: it is
    /// told apart by id, never by epoch, so an old one left in its slot cannot advance the plain
    /// stamp and hide the plain request behind it (2026-12-08, a Codex handoff left one).
    var servedExactId: String? = nil
    /// The epoch of the last PINNED request this supervisor answered, whose answer a plain line must
    /// not overwrite while its caller can still collect it (`applySessionInput`).
    var pinnedAnswerEpoch: Int? = nil
    /// The request already logged as held by a menu, so a wait of minutes leaves one line.
    var menuHeldEpoch: Int? = nil

    /// `servedEpoch` defaults to whatever is pending right now, so a request written before this
    /// supervisor existed is never replayed - the file is addressed by pid and pids come round
    /// again, which for this feature means typing a stranger's line into a fresh conversation.
    ///
    /// The ONE caller for which that default is wrong is the same one `ManualMoveState` names: a
    /// self-update exec keeps the pid and IS the same session, so a request written moments before
    /// it belongs to this conversation and would be swallowed by the seed (`resumed`,
    /// Supervisor.swift passes 0 there).
    init(sessionKey: String, servedEpoch: Int? = nil, dir: URL = sessionInputDir) {
        self.sessionKey = sessionKey
        // Seeded from the plain slot ONLY: a pinned request carries a pin that a new image judges on
        // its own, and counting its epoch here would make a stale one outrank every later plain line.
        self.servedEpoch = servedEpoch
            ?? ((try? Data(contentsOf: sessionInputFile(sessionKey: sessionKey, dir: dir)))
                .flatMap { parseSessionInput($0) as SessionInputRequest? }?.epoch ?? 0)
    }

    /// The bar `request` must be newer than to be served: the plain stamp, or for a pinned request
    /// "everything" until its id has been served and "nothing" after.
    func servedBar(for request: SessionInputRequest) -> Int {
        guard let pin = request.pin else { return servedEpoch }
        return servedExactId == pin.requestId ? Int.max : Int.min
    }
}

// MARK: - The terminal write

/// What one injection came to.
///
/// TWO ANSWERS SINCE THE RETURN ENDS THE SEQUENCE, which is the 2026-08-20 removal of the automatic
/// restore (SessionInputDraft.swift carries the incident). There was a third, `restoreFailed`: a
/// Ctrl-Y refused AFTER the Return, which is a delivery whose draft stayed in the kill buffer, and
/// telling it apart from a failure mattered because reporting it as one had a caller send the same
/// line into the same conversation twice (codex review of 1f69cf9). Nothing is pressed after the
/// Return in the Claude plan. The Codex relay separately reports pre-write holds and uncertain
/// partial submissions, then requires a native prompt receipt before reporting delivery.
enum SessionInputInjection: Equatable {
    case done
    /// No bytes were written; preserve the queued request for the next safe tick.
    case held
    /// A private PTY accepted some bytes, but submission could not be established; carries the permit's
    /// state (`.partial` or `.whole`, never `.nothing`).
    case uncertain(FfiWriteState)
    /// The terminal refused a write under this errno, with what the permit had accepted before it:
    /// `.nothing` when the very first byte was refused, otherwise the composer holds part of the line.
    /// ENXIO means no controlling terminal; EINVAL on a future macOS, a retired ioctl (the header's risk).
    case failed(Int32, FfiWriteState)
    /// A pinned line whose window moved before Return. Nothing was typed when the pin failed at the
    /// first byte; otherwise bytes are already in the composer and the answer is `.uncertain`.
    case stale
    /// The request's deadline passed before the first byte: nothing was typed (`FfiWritePermit.check`).
    /// Past the first byte the same expiry is `.uncertain`, with the Return left unpressed.
    case expired

    /// Whether the line reached the conversation.
    ///
    /// THE ONE QUESTION EVERY CALLER ASKS, spelled once here rather than as a pattern match at each
    /// of them: what a landing reports, what arms the window repick, what counts the agents a
    /// `/clear` ended, and what the knock returns are all this. It is kept as a name rather than
    /// collapsed into `== .done` because it is the question, and the answer to it has changed shape
    /// once already.
    var sent: Bool {
        switch self {
        case .done: return true
        case .failed, .held, .uncertain, .stale, .expired: return false
        }
    }

    /// What this ending left in the terminal, as the permit reported it: a transcription, not an inference.
    var written: FfiWriteState {
        switch self {
        case .done: return .whole
        case .held, .stale, .expired: return .nothing
        case .uncertain(let state), .failed(_, let state): return state
        }
    }
}

/// Type `text` into this process's controlling terminal and press Return, moving whatever was in
/// that composer out of the way first when `draft` says the composer is reachable at all.
///
/// RETURN IS NOT OPTIONAL, and that is the shape of the whole feature rather than a detail of this
/// function: what it exists to do is trigger what a session cannot trigger for itself, and text
/// left in a composer triggers nothing (SessionInputRequest.swift argues it where the record is
/// defined). An empty `text` is therefore a legitimate request: press Return alone, which is how a
/// prompt sitting on its default gets answered.
///
/// THE PAYLOAD GOES AS ONE PASTE WHERE THE COMPOSER IS ITS TARGET, wrapped in the markers a terminal
/// would have put around it (`sessionInputPasteStart`), with no interval between its bytes; the keys
/// that clear the composer ahead of it are still pressed one at a time, since those are keystrokes a
/// composer redraws for (`sessionInputByteGap`), and so is a payload answering a dialog.
///
/// STOPS AT THE FIRST FAILURE rather than pressing on: a terminal that refused byte three will
/// refuse byte four, and continuing would leave a partial line in a composer with a Return still to
/// come. A failure part-way through a stash therefore leaves the draft in the
/// kill buffer, which is where every stash leaves it and where Claude Code's own on-screen hint says
/// to look.
///
/// `draft` HAS NO DEFAULT, on the same terms as `relaunchPlanned` next door: a call site that forgot
/// it would type over somebody's half-written prompt and report the line delivered, which is the
/// exact defect this parameter exists to end. `SessionInputDraftGuard.none` is how a caller says it
/// has no reading to offer, in words.
///
/// `tty` and the two intervals are injectable so a suite can exercise the loop without a terminal
/// and without waiting six seconds for it.
///
/// Every call is recorded in `automaticInputLedger` (AutomaticInput.swift), whatever it returns.
func injectSessionInput(_ text: String, draft: SessionInputDraftGuard, tty: String = "/dev/tty",
                        gap: TimeInterval = sessionInputByteGap,
                        pause: TimeInterval = sessionInputSubmitPause,
                        pinCurrent: () -> Bool = { true },
                        permit: FfiWritePermit)
    -> SessionInputInjection {
    let start = Date()
    // Declared before the close below so it runs after it: the write's end is the last byte. A
    // refusal before the first byte wrote nothing, so there is no automatic input to account for.
    var wrote = true
    defer { if wrote { automaticInputLedger.note(start: start, end: Date()) } }
    let fd = open(tty, O_RDWR)
    guard fd >= 0 else { return .failed(errno, .nothing) }
    defer { close(fd) }
    let result = withoutActuallyEscaping(pinCurrent) { bound in
        runSessionInputPlan(sessionInputInjectionPlan(text: text, draft: draft, gap: gap, pause: pause),
                            sink: TtyInjectSink(fd: fd, bound: bound), permit: permit)
    }
    wrote = result != .stale && result != .expired
    return result
}

/// Perform one plan against an already-open terminal.
///
/// SPLIT OUT OF THE FUNCTION ABOVE SO THE LOOP HAS AN ORACLE (a surviving mutant, 2026-08-19): inside
/// `injectSessionInput` a suite could only fail the FIRST byte, since a path that is not a terminal
/// refuses everything. Here a fake sink can refuse the byte of its choosing and record what reached the
/// terminal before it, so "it stops at the first refusal" and "it waits out every pause the plan
/// carries" are checked rules instead of comments.
///
/// `sink` holds the one syscall and the proof the target is still the bound one; `permit.write` runs
/// the gate before every byte (deadline, `sink.bound`, deadline) and takes the Return's lower bound; a
/// stop is read by `sessionInputInjection(after:)`. `sleep` is injectable so a suite runs in microseconds.
func runSessionInputPlan(_ plan: [SessionInputStep], sink: FfiWriteSink, permit: FfiWritePermit,
                         sleep: (TimeInterval) -> Void = {
                             usleep(useconds_t($0 * 1_000_000))
                         }) -> SessionInputInjection {
    for step in plan {
        switch step {
        case .press(let byte):
            let wrote = permit.write(op: byte == sessionInputReturnByte ? .return : .key, bytes: Data([byte]), sink: sink)
            if let stopped = sessionInputInjection(after: wrote) { return stopped }
        case .wait(let seconds):
            sleep(seconds)
        }
    }
    return .done
}

/// THE ONE READING OF A PERMIT WRITE, for the plan above, the interrupt's Esc and the Codex paste and
/// Return; nil means go on. It is the permit's own `wrote.state`, never a count kept here: only with
/// nothing accepted is a stop `.expired`, `.stale` or a first-byte `.failed`, otherwise `.uncertain` or
/// a `.failed` that carries the state.
func sessionInputInjection(after wrote: FfiWrote) -> SessionInputInjection? {
    switch wrote.end {
    case .complete: return nil
    case .expired: return wrote.state == .nothing ? .expired : .uncertain(wrote.state)
    case .unbound: return wrote.state == .nothing ? .stale : .uncertain(wrote.state)
    case .failed(let errno): return .failed(errno, wrote.state)
    }
}
