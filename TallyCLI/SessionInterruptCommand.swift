import Foundation

// `tally interrupt --target tN [--expect-turn <id>] [--timeout 1-60] [--json]`: press Esc once in one
// Claude or Codex window and say whether the turn that was running stopped. Every decision (the command line,
// which turn, whether the transcript shows it stopped, the document, the exit code) is the Rust crate's
// (rust/crates/session-send/src/interrupt.rs); this file resolves the address, publishes the request
// in the window's interrupt slot (the supervisor presses the key), and follows the answer.
//
// WHAT THE KEY IS NOT: a signal, a Return, or a /clear. The slot has a name of its own
// (`<pid>.interrupt-v1`), so a supervisor that predates it never reads the request as a line to type.

/// The report, printed the way every `--json`-capable verb prints one.
private func finishInterrupt(_ report: FfiInterruptReport, json: Bool) -> Int32 {
    if json {
        print(report.json())
    } else if report.exitCode() == 0 {
        print(report.sentence())
    } else {
        warn(report.sentence())
    }
    return report.exitCode()
}

func runInterrupt(args: [String],
                  sessions: () -> [SessionProjectCandidate] = liveSessionProjectCandidates,
                  stateDir: URL = supervisorStateDir, inputDir: URL = sessionInputDir,
                  sleep: (TimeInterval) -> Void = { usleep(UInt32($0 * 1_000_000)) }) -> Int32 {
    let parsed = interruptParseArgs(args: args)
    let json = parsed.json || args.contains("--json")
    func fail(_ kind: FfiSendError, _ message: String, _ target: SendTarget? = nil) -> Int32 {
        finishInterrupt(interruptErrorReport(kind: kind, message: message, targetRow: target), json: json)
    }
    // A refusal the Rust crate decided, reported with the kind and exit code it carries.
    func reject(_ refusal: FfiSendRefusal) -> Int32 {
        finishInterrupt(interruptRefusalReport(refusal: refusal, targetRow: nil), json: json)
    }
    guard let address = parsed.target else {
        return fail(.usage, parsed.message + "\n" + usageSection(["interrupt"]))
    }
    let found = windowSupervisor(address: address, sessions: sessions(), dir: stateDir, acting: "pressed")
    if let refusal = found.refusal { return fail(refusal.kind, refusal.message) }
    guard let window = found.window else { return reject(sendInterruptGap(address: address, gap: .noWindow)) }
    // The pin is made from the binding the roster listed, which `windowSupervisor` just checked.
    guard let pin = window.pin(nowMs: Int64(Date().timeIntervalSince1970 * 1000), lifeMs: Int64(sessionInputQueuedLife * 1000))
        .map(SessionInputPin.init) else {
        return reject(sendInterruptGap(address: address, gap: .noPin))
    }
    let target = SendTarget(address: address, provider: pin.provider, bindingId: pin.bindingId)
    func refuse(_ state: String, _ reason: String) -> Int32 {
        finishInterrupt(interruptRefusedReport(requestId: pin.requestId, targetRow: target, state: state, reason: reason),
                        json: json)
    }
    // Which provider has a supervisor that presses, and whether this one's build does, is the Rust
    // gate's (`request_support`); a refusal there writes nothing: no slot, no Esc.
    if let no = interruptRequestSupport(provider: pin.provider, stateDir: stateDir.path,
                                        supervisorPid: pin.supervisorPid, supervisorStart: pin.supervisorStart) {
        return refuse(no.state, no.reason)
    }
    let limits = interruptLimits()
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    let bytes = interruptRequestMake(pin: pin.ffi, expectTurn: parsed.expectTurn, timeoutSecs: parsed.timeoutSecs, nowMs: nowMs)
    try? makeSessionInputDirectory(inputDir, log: sessionInputLog)
    switch sendSlotEnqueue(dir: inputDir.path, kind: .interrupt, supervisorKey: String(pin.supervisorPid), bytes: bytes,
                           nowMs: nowMs, maxAgeMs: limits.slotMaxAgeMs) {
    case .written: break
    case .busy: return refuse("unsupported_state", "interrupt_busy")
    case .failed: return refuse("unsupported_state", "slot_unwritable")
    }
    // The supervisor claims the slot, presses (or refuses) and answers in a file of its own.
    let answerFile = inputDir.appendingPathComponent(interruptResultName(requestId: pin.requestId))
    let supervisorKey = String(pin.supervisorPid)
    var deadline = Date().addingTimeInterval(TimeInterval(limits.dispatchSecs))
    var withdrawn = false
    var answer: Data?
    while answer == nil {
        answer = try? Data(contentsOf: answerFile)
        if answer != nil { break }
        if sessionInputAbandonment(sessionKey: supervisorKey) != nil {
            return refuse("session_ended", "window_closed")
        }
        if Date() >= deadline {
            // Taken back while nobody had claimed it: nothing was pressed. Claimed already: the answer is
            // on its way, so wait it out once more before saying it was lost.
            if withdrawn {
                return finishInterrupt(interruptNoAnswerReport(requestId: pin.requestId, targetRow: target), json: json)
            }
            if sendSlotWithdraw(dir: inputDir.path, kind: .interrupt, supervisorKey: String(pin.supervisorPid), expected: bytes) {
                return refuse("unsupported_state", "not_claimed")
            }
            withdrawn = true
            deadline = Date().addingTimeInterval(TimeInterval(limits.dispatchSecs))
        }
        sleep(0.1)
    }
    try? FileManager.default.removeItem(at: answerFile)
    let record = sendWaitRecordPath(provider: pin.provider, sessionKey: supervisorKey, pin: pin, dir: stateDir)
    let run = interruptBegin(requestId: pin.requestId, answer: answer ?? Data(), targetRow: target,
                             recordPath: record.path, timeoutSecs: parsed.timeoutSecs)
    while true {
        let alive = sessionInputAbandonment(sessionKey: supervisorKey) == nil
        if let done = run.poll(alive: alive) { return finishInterrupt(done, json: json) }
        sleep(0.2)
    }
}
