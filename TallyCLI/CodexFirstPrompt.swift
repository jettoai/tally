import Darwin
import Foundation

// THE FIRST PROMPT OF A FRESH CODEX WINDOW (#33): `tally type codex --target <name> "<line>"` into a window Tally
// opened that nobody has typed in yet. Such a window has no conversation binding, so nothing proves its composer
// is empty and its own, and a plain send refuses it. What stands in for the binding is the supervisor's own
// private PTY and what it has read of the child: Codex's first idle report of a launch that never started a
// turn, a composer on screen, no key ever seen at the terminal, no binding file. The decision is Rust's
// (rust/crates/session-send/src/preflight.rs `first_prompt_open`); this file reads the facts and serves the
// request. It is asked twice, before the paste and again before the Return, and once any byte of a first
// prompt has been written the window's one first prompt is spent.

/// What the first-prompt gate reads off one window at this instant. Rebuilt on every ask: nothing is kept. A title on screen
/// is a menu: a first prompt never starts with a list number (rejected at intake), so the composer draws none.
func codexFirstPromptFacts(terminal: CodexInputRelay, child: Int32, childStart: Int64, judge: CodexWindowJudge,
                           observer: CodexSessionObserver?, launchFresh: Bool, relaunchPlanned: Bool, spent: Bool,
                           pid: String, dir: URL = supervisorStateDir) -> FfiFirstPromptFacts {
    let relay = terminal.firstPromptRelayFacts(child: child, startedAt: childStart)
    let screen = terminal.startupScreen
    // An entry of any kind at the binding's name is a binding (a dangling link included): only ENOENT is none.
    var info = stat()
    let missing = lstat(dir.appendingPathComponent(pid + ".codex-binding").path, &info) != 0 && errno == ENOENT
    let card = judge.observe(rolloutCaughtUp: observer?.rolloutCaughtUp == true,
                             permissionHookPending: observer?.pendingPermission != nil).card
    return FfiFirstPromptFacts(
        launchFresh: launchFresh, idleReady: card == .idleReady, freshIdle: judge.freshIdle,
        oscAtBoundary: judge.oscAtBoundary, composerDrawn: screen.reachedPrompt && !screen.unreliable,
        humanInputSeen: relay.humanInputSeen, inputPending: relay.inputPending,
        outerInputWaiting: relay.outerInputWaiting, canSend: relay.canSend, terminalOwned: relay.terminalOwned,
        unbound: observer == nil && missing, relaunchPlanned: relaunchPlanned, spent: spent,
        pickerUp: screen.title != nil)
}

/// How a first prompt's write ended, in the words the answer carries. `pastedWhole` is the Rust permit's own answer: a paste that went out whole and a Return that did not is `first-pasted` (the text is left in the
/// composer as a draft), any other part-way stop is the ordinary uncertain or failed ending.
func codexFirstPromptOutcome(_ result: SessionInputInjection, pastedWhole: Bool) -> (outcome: SessionInputOutcome, detail: String?)? {
    switch result {
    case .done:
        return (.firstSent, nil)
    case .held:
        return nil
    case .stale:
        return (.staleTarget, "the window this line was addressed to moved before anything was typed")
    case .expired:
        return (.refusedExpired, "its deadline passed before the first byte, so nothing was typed")
    case .failed(let code, let state) where state == .nothing && code == ENOTTY:
        return (.refusedUnsafeInput, "this window is no longer a fresh Codex composer that nobody has typed in, so nothing was typed")
    case .failed(let code, _):
        return (.failedTTY, "errno \(code): \(String(cString: strerror(code)))")
    case .uncertain:
        return pastedWhole
            ? (.firstPasted, "the text is in the composer and Return was not pressed")
            : (.unconfirmedInput, "The session may contain partially written input. Inspect the session and restart its supervisor before retrying.")
    }
}

/// Serve the window's pending first prompt, if there is one. `open(returning)` is the gate; `submit` writes the
/// paste and the Return through the permit it is given, asking the gate it is handed before each: `open` and the
/// pin, so a window whose process moved mid-write stops the Return. True only when a byte of the line was written,
/// which is what spends the window's one first prompt.
@discardableResult
func serveCodexFirstPrompt(key: String, dir: URL = sessionInputDir, log: URL = sessionInputLog, now: Date = Date(),
                           open: @escaping (Bool) -> Bool, pinStale: @escaping (SessionInputPin) -> String?,
                           submit: (String, FfiWritePermit, @escaping (Bool) -> Bool) -> SessionInputInjection,
                           gate: SessionWritePermitBox) -> Bool {
    guard let claim = sendSlotClaim(dir: dir.path, kind: .firstPrompt, supervisorKey: key),
          let request: SessionInputRequest = parseSessionInput(claim.bytes()) else { return false }
    var permit: FfiWritePermit?
    func finish(_ outcome: SessionInputOutcome, _ detail: String?) {
        let written = permit?.state() ?? .nothing
        let answer = SessionInputResult(
            epoch: request.epoch, outcome: outcome.rawValue, detail: detail, waitSeconds: request.waitSeconds,
            writeMayHaveOccurred: written != .nothing && !outcome.delivered ? true : nil,
            written: sessionInputWrittenWord(written))
        let lost = sessionInputData(answer).map { claim.report(answer: $0, wrote: permit != nil) == .failed } ?? true
        appendSessionInputLine(sessionInputLogLine(pid: key, outcome: outcome.rawValue, text: request.text, now: now,
                                                   wrote: outcome.delivered ? .nothing : written), to: log)
        if lost {
            appendSessionInputLine(sessionInputReceiptLostLine(pid: key, outcome: outcome.rawValue, epoch: request.epoch,
                                                               failure: "the answer could not be written", now: now), to: log)
        }
    }
    // The pin is read again at the claim and, through `open`, before every write that follows.
    guard let pin = request.pin else { finish(.staleTarget, "this request names no window"); return false }
    if let stale = pinStale(pin) { finish(.staleTarget, stale); return false }
    guard open(false) else {
        finish(.refusedUnsafeInput, "this window is no longer a fresh Codex composer that nobody has typed in, so nothing was typed")
        return false
    }
    let began = claim.beginWrite(deadlineMs: sessionInputWriteDeadlineMs(request), nowMs: Int64(now.timeIntervalSince1970 * 1000))
    guard let granted = began.permit else {
        if began.refusal == "expired" { finish(.refusedExpired, "its deadline passed before the first byte, so nothing was typed") }
        return false
    }
    permit = granted
    gate.permit = granted
    defer { gate.permit = nil }
    let result = submit(request.text, granted) { returning in pinStale(pin) == nil && open(returning) }
    let payload = sessionInputPasteStart.count + request.text.utf8.count + sessionInputPasteEnd.count
    guard let ending = codexFirstPromptOutcome(result, pastedWhole: granted.pastedWholeNotReturned(payload: UInt64(payload))) else {
        // Somebody's key was waiting: nothing was written, the permit goes back and the request stays queued.
        claim.abortWrite()
        return false
    }
    finish(ending.outcome, ending.detail)
    return granted.state() != .nothing
}

/// These disqualifiers hold for both paste and Return. Avoid scanning the entire PTY on every
/// output chunk once the window is ineligible. Only Rust can grant a write.
func codexFirstPromptEligible(fresh: Bool, bound: Bool, spent: Bool, relaunch: Bool, edited: Bool,
                              verify: () -> Bool) -> Bool {
    fresh && !bound && !spent && !relaunch && !edited && verify()
}

/// One tick of a Codex window's first-prompt station: say in the registration whether the composer is open to one
/// first prompt (what `tally session list` and a `--target` send read), then serve the request in the slot.
/// `spent` is set once any byte of a first prompt was written, for the rest of this launch.
func tickCodexFirstPrompt(spent: inout Bool, metadata: inout SessionMonitoring, pid: String, terminal: CodexInputRelay,
                          child: Int32, childStart: Int64, judge: CodexWindowJudge, observer: CodexSessionObserver?,
                          launchFresh: Bool, relaunchPlanned: Bool, gate: SessionWritePermitBox, stopped: () -> Bool) {
    let spentBefore = spent
    func open(_ returning: Bool) -> Bool {
        codexFirstPromptEligible(fresh: launchFresh, bound: observer != nil, spent: spentBefore,
                                 relaunch: relaunchPlanned, edited: terminal.lastHumanInputAt != nil) {
            sendFirstPromptOpen(facts: codexFirstPromptFacts(
                terminal: terminal, child: child, childStart: childStart, judge: judge, observer: observer,
                launchFresh: launchFresh, relaunchPlanned: relaunchPlanned, spent: spentBefore, pid: pid), returning: returning)
        }
    }
    func publish(_ ready: Bool) {
        guard (metadata.firstPromptReady ?? false) != ready else { return }
        let previous = metadata.firstPromptReady
        metadata.firstPromptReady = ready ? true : nil
        if (try? metadata.write(dir: supervisorStateDir)) == nil { metadata.firstPromptReady = previous }
    }
    publish(!stopped() && open(false))
    let wrote = serveCodexFirstPrompt(key: pid, open: open, pinStale: { exactPinStale($0) }, submit: { text, permit, gateOpen in
        terminal.submitFirstPrompt(text, child: child, startedAt: childStart, permit: permit,
                                   shouldContinue: { !stopped() }, open: gateOpen)
    }, gate: gate)
    if wrote {
        spent = true
        publish(false)
    }
}
