import Foundation

// THE CODEX SUPERVISOR'S HALF OF `tally interrupt` (SessionInterruptServe.swift is the Claude one, and
// the caller's half, SessionInterruptCommand.swift, is shared). Same slot, same claim (Rust `store::claim`), same
// answer file; what differs is who is asked and where the key goes:
//
//  * the record is the rollout this launch's observer verified, judged for THIS thread by Rust
//    (`interruptPrepareCodex`: top-level rollout, head written by Codex 0.174.x, one root turn with its
//    prompt proved);
//  * the Codex that is RUNNING must be 0.174.x too (`codexRunningVersion`, CodexImageVersion.swift): a
//    rollout head keeps the build that created the conversation, so a `resume` under a newer build still
//    reads 0.174 there;
//  * the key goes into the relay's PTY master, one nonblocking write through the request's permit
//    (`CodexInputRelay.pressEscape`), which re-checks the child's terminal identity, pending input and
//    waiting outer input at the write; the deadline and the pinned window are the permit's gate.
//
// ONE BYTE, NOTHING ELSE. A refusal writes nothing. EAGAIN and a zero write end the request there and
// then (`terminal_write_failed`; the sink never waits for the master); an EINTR wrote nothing and goes
// back to the permit's gate, so a key is never pressed twice.

/// What this tick knows about the window, gathered by the supervisor before the request is served.
struct CodexInterruptReading {
    /// The conversation this launch's observer is bound to, and the rollout it verified (nil: none yet,
    /// or the observer gave up on it).
    var thread: String?
    var rollout: String?
    /// The record says the turn is moving (the observer's own state), the second look beside the rollout.
    var working: Bool
    /// A permission request or a structured question is waiting for a person.
    var dialogPending: Bool
    /// The relay still owns this child's terminal and no earlier write left its state uncertain.
    var terminalReady: Bool
    var inputPending: Bool
    var draftSuspected: Bool
    /// The last key a person typed (the launch time when none was seen).
    var lastHumanInput: Date
    /// A hand-off, reopen or clear is queued or under way.
    var relaunchPlanned: Bool
    /// The version of the live executable image of this child process (`codexRunningVersion`), nil
    /// when it cannot be established.
    var codexVersion: String?
}

/// The config files Codex reads from outside the account and the project: the system file and the
/// legacy managed file that is laid over everything (codex-rs/config/src/loader/mod.rs, rust-v0.174.0).
let codexSystemConfigFiles = ["/etc/codex/config.toml", "/etc/codex/managed_config.toml"].map { URL(fileURLWithPath: $0) }

/// The macOS managed-preference files Codex would read for its own domain. One that exists cannot be
/// read here, so the Esc is refused (`codex_keymap_customized`).
let codexManagedPreferenceMarkers = ["/Library/Managed Preferences/com.openai.codex.plist",
                                     "/Library/Managed Preferences/\(NSUserName())/com.openai.codex.plist"].map { URL(fileURLWithPath: $0) }

/// Whether this launch's Esc may not be the interrupt key. The key is `tui.keymap.chat.interrupt_turn`
/// (default plain Esc) and every remap or unbind lives under `tui.keymap` in a config file or a `-c`
/// override (https://github.com/openai/codex/blob/rust-v0.174.0/codex-rs/tui/src/keymap.rs#L1951 and
/// #L4351). Everything about it is read in Rust (claude-state `codex::launch_facts`): `args` is the
/// argument vector the child was ACTUALLY started with, `directories` the window's real working
/// directory and the checkout root (Codex walks up from its cwd), `system` the system config files.
/// A source that exists and cannot be read or parsed refuses like a remapped one. NAMED BLIND SPOT: the
/// cloud enterprise bundle is not readable here.
func codexKeymapCustomized(home: String, directories: [String], args: [String],
                           system: [URL] = codexSystemConfigFiles,
                           managed: [URL] = codexManagedPreferenceMarkers) -> Bool {
    codexKeymapState(argv: args, home: home, directories: directories, systemFiles: system.map(\.path),
                     managedMarkers: managed.map(\.path)) != .default
}

/// Serve the interrupt request waiting for this Codex supervisor, if any. True when an Esc was written.
/// `reading` is taken only when a request was claimed; `keymapCustomized` and `press` are called only after
/// every other gate passed, `press` last.
@discardableResult
func serveCodexInterrupt(supervisorKey: String, reading readNow: @autoclosure () -> CodexInterruptReading,
                         keymapCustomized: () -> Bool,
                         dir: URL = sessionInputDir,
                         stale: (SessionInputPin) -> String? = { exactPinStale($0) },
                         press: (FfiWritePermit, @escaping () -> Bool) -> SessionInputInjection,
                         now: () -> Date = { Date() }) -> Bool {
    // Read once as a claim (Rust `store::claim`), the same contract as the Claude side.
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
    // Read only once there is a request: the reading walks the child's terminal, which a tick without one skips.
    let reading = readNow()
    // Which gate refuses first, and with what code, is Rust's (`interrupt_gate`); this reads the one fact it asks for.
    var facts = FfiGateFacts(pinSupervisor: pin.supervisorPid, supervisorKey: supervisorKey, pinProvider: pin.provider,
                             pinConversation: pin.conversationId, recordPath: reading.rollout, recordId: reading.thread,
                             windowMoved: nil, relaunch: nil, dialog: nil, draft: nil, typing: nil, lastInput: nil,
                             terminalReady: nil, prepared: nil, working: nil, versionOk: nil, keymapCustom: nil)
    var turn = ""
    gates: while true {
        switch interruptGateNext(providerOf: .codex, facts: facts) {
        case .refuse(let state, let reason, let turnId): return refuse(state, reason, turn: turnId)
        case .go(let turnId): turn = turnId; break gates
        case .need(let fact):
            switch fact {
            case .windowMoved: facts.windowMoved = stale(pin) != nil
            case .relaunch: facts.relaunch = reading.relaunchPlanned
            case .dialog: facts.dialog = reading.dialogPending
            case .terminal: facts.terminalReady = reading.terminalReady
            case .draft: facts.draft = reading.draftSuspected
            case .typing: facts.typing = reading.inputPending
            case .lastInput:
                facts.lastInput = FfiGateInput(at: reading.lastHumanInput.timeIntervalSinceReferenceDate,
                                               now: now().timeIntervalSinceReferenceDate)
            case .prepared:
                facts.prepared = interruptPrepareCodex(recordPath: reading.rollout ?? "", expectTurn: request.expectTurn,
                                                       thread: reading.thread ?? "")
            case .working: facts.working = reading.working
            // The rollout head is the build that created the conversation; this is the build running it now.
            case .version: facts.versionOk = reading.codexVersion.map(codexRunningVersionPermitsInterrupt) ?? false
            case .keymap: facts.keymapCustom = keymapCustomized()
            }
        }
    }
    let cursor = facts.prepared?.cursor ?? 0, thread = reading.thread ?? ""
    // END WITHDRAWAL; the last look (deadline, the pinned window, deadline) is the permit's gate inside the write.
    let began = claim.beginWrite(deadlineMs: request.deadlineMs, nowMs: Int64(now().timeIntervalSince1970 * 1000))
    guard let permit = began.permit else {
        guard let r = interruptGateAfterBegin(refusalOf: began.refusal ?? "") else { return false }
        return refuse(r.state, r.reason, turn: turn)
    }
    wrote = true
    // `stale` is lent for this one synchronous write: the sink dies with the call. The gate's own answer
    // is kept: the refusal below is about THAT look, not about a fresh one taken afterwards.
    var pinRefused = false
    let pressed = withoutActuallyEscaping(stale) { stale in
        press(permit, { pinRefused = stale(pin) != nil; return !pinRefused })
    }
    if let r = interruptGateAfterPress(providerOf: .codex, pressed: gatePressed(pressed), pinRefused: pinRefused) {
        return refuse(r.state, r.reason, turn: turn)
    }
    answer(interruptDispatchSentCodex(requestId: id, turnId: turn, cursor: cursor, thread: thread))
    return true
}
