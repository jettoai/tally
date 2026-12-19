import Foundation

// THE SUPERVISOR'S HALF OF `tally interrupt` (SessionInterruptCommand.swift is the caller's). A request
// sits in the window's interrupt slot (the Rust crate names it); this reads it once as a claim and ends the
// caller's right to withdraw at `beginWrite`, so exactly one of the two wins; it runs every gate the other terminal writers run, asks
// Rust which turn to stop (`interruptPrepare` reads the transcript NOW), presses ONE Esc, and answers
// in `<requestId>.interrupt-result`. Whether the turn stopped is not decided here: the caller follows the
// transcript from the cursor this hands over.
//
// ONE BYTE, NOTHING ELSE: no Return, no signal, no paste, no stash. A refusal writes nothing to the terminal.
// `lastKeyboardInput` is read afresh at the write because the tick's own reading is up to two seconds old;
// no reading at all refuses (a window with no terminal to ask is not one to press into).

/// Press Esc into this process's controlling terminal: one byte through `TIOCSTI` (`TtyInjectSink`), the
/// same primitive every other writer here uses, through the request's permit (`pressEscapeThroughPermit`).
/// The write is noted in the automatic-input ledger so the next keyboard reading does not take this
/// footprint for a person typing.
func pressSessionEscape(permit: FfiWritePermit, bound: @escaping () -> Bool, tty: String = "/dev/tty") -> SessionInputInjection {
    let start = Date()
    let fd = open(tty, O_RDWR)
    guard fd >= 0 else { return .failed(errno, .nothing) }
    defer { close(fd) }
    let result = pressEscapeThroughPermit(permit, sink: TtyInjectSink(fd: fd, bound: bound))
    if result == .done { automaticInputLedger.note(start: start, end: Date()) }
    return result
}

/// Serve the interrupt request waiting for this supervisor, if any. True when an Esc was pressed (the
/// caller counts it as a composer write). Every parameter is the tick's own reading, taken before this
/// is called; `dialog` is lazy because answering it may read the screen.
@discardableResult
func serveSessionInterrupt(supervisorKey: String, relaunchPlanned: Bool, dialog: @autoclosure () -> Bool,
                           draftSuspected: Bool, composerIdle: Bool, working: Bool,
                           transcript: String?, transcriptSession: String?,
                           dir: URL = sessionInputDir,
                           lastInput: () -> Date? = { lastKeyboardInput() },
                           stale: (SessionInputPin) -> String? = { exactPinStale($0) },
                           press: (FfiWritePermit, @escaping () -> Bool) -> SessionInputInjection = { pressSessionEscape(permit: $0, bound: $1) },
                           now: () -> Date = { Date() }) -> Bool {
    // The request is READ ONCE, as a claim (Rust `store::claim`): nothing is renamed, so the sender can
    // still take it back until `beginWrite`, and everything below answers and removes exactly this one.
    guard let claim = sendSlotClaim(dir: dir.path, kind: .interrupt, supervisorKey: supervisorKey),
          let request = interruptRequestParse(bytes: Data(claim.bytes())) else { return false }
    let id = request.pin.requestId
    var wrote = false
    func answer(_ bytes: Data) { _ = claim.report(answer: bytes, wrote: wrote) }
    func refuse(_ state: String, _ reason: String, turn: String? = nil) -> Bool {
        answer(interruptDispatchRefused(requestId: id, state: state, reason: reason, turnId: turn))
        return false
    }
    let pin = SessionInputPin(request.pin)
    // Which gate refuses first, and with what code, is Rust's (`interrupt_gate`): it asks for one fact at a
    // time and this reads only that one, so a window that is refused early is never asked the later questions.
    var facts = FfiGateFacts(pinSupervisor: pin.supervisorPid, supervisorKey: supervisorKey, pinProvider: pin.provider,
                             pinConversation: pin.conversationId, recordPath: transcript, recordId: transcriptSession,
                             windowMoved: nil, relaunch: nil, dialog: nil, draft: nil, typing: nil, lastInput: nil,
                             terminalReady: nil, prepared: nil, working: nil, versionOk: nil, keymapCustom: nil)
    var turn = ""
    gates: while true {
        switch interruptGateNext(providerOf: .claude, facts: facts) {
        case .refuse(let state, let reason, let turnId): return refuse(state, reason, turn: turnId)
        case .go(let turnId): turn = turnId; break gates
        case .need(let fact):
            switch fact {
            case .windowMoved: facts.windowMoved = stale(pin) != nil
            case .relaunch: facts.relaunch = relaunchPlanned
            case .dialog: facts.dialog = dialog()
            case .draft: facts.draft = draftSuspected
            case .typing: facts.typing = !composerIdle
            case .lastInput:
                let last = lastInput(), at = now()
                facts.lastInput = FfiGateInput(at: last?.timeIntervalSinceReferenceDate, now: at.timeIntervalSinceReferenceDate)
            case .prepared: facts.prepared = interruptPrepare(recordPath: transcript ?? "", expectTurn: request.expectTurn)
            case .working: facts.working = working
            case .terminal, .version, .keymap: return false // not a Claude gate
            }
        }
    }
    let cursor = facts.prepared?.cursor ?? 0
    // END WITHDRAWAL; the last look (deadline, the pinned window, deadline) is the permit's gate inside the write.
    let began = claim.beginWrite(deadlineMs: request.deadlineMs, nowMs: Int64(now().timeIntervalSince1970 * 1000))
    guard let permit = began.permit else {
        // Withdrawn by its sender: nobody is owed an answer. Expired: nothing was pressed.
        guard let r = interruptGateAfterBegin(refusalOf: began.refusal ?? "") else { return false }
        return refuse(r.state, r.reason, turn: turn)
    }
    wrote = true
    // `stale` is lent for this one synchronous write: the sink dies with the call.
    let pressed = withoutActuallyEscaping(stale) { stale in press(permit, { stale(pin) == nil }) }
    if let r = interruptGateAfterPress(providerOf: .claude, pressed: gatePressed(pressed), pinRefused: false) {
        return refuse(r.state, r.reason, turn: turn)
    }
    answer(interruptDispatchSent(requestId: id, turnId: turn, cursor: cursor))
    return true
}

/// How a key press ended, as the gate order reads it.
func gatePressed(_ r: SessionInputInjection) -> FfiGatePressed {
    switch r {
    case .done: return .done
    case .expired: return .expired
    case .stale: return .stale
    default: return .failed
    }
}
