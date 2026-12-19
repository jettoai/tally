import Foundation

// `tally send <provider> --target tN --wait`: send one line, then hold until the turn THAT line
// started has ended. Every decision (which turn, whether it ended, how) is the Rust crate's
// (rust/crates/session-send/src/wait.rs, judged by claude-state's ClaudeTurn / CodexTurn); this file
// only finds the provider's own record, takes the window's one wait slot, queues the line the way
// every send does, and lets the Rust wait hold the typed line to its end (wait_run.rs).
//
// NOTHING IS ADDED TO THE TYPED TEXT. The turn is recognised by the ONE main-conversation prompt after
// the send whose text is exactly this line (a second one leaves the answer ambiguous), and only when
// the supervisor's receipt says its Return opened it (`SessionWaitEvidence`); that is why a window holds
// ONE wait at a time: two waits for the same text could not tell their prompts apart.
//
// WHERE A TIMEOUT STOOD. Before every poll the Rust loop asks for the window's own state record and
// hands its card and child pid to the wait, which alone decides `phase`; nothing here reads a dialog
// out of silence.
//
// ONE DEADLINE. The wait is opened (history read, cursor marked, clock started) BEFORE the line is
// queued, and the queueing is given the same seconds with `--no-queue`'s withdrawal, so a line still
// untyped at the deadline is taken back rather than left to land on a later turn nobody is waiting for.

/// The window's wait slot: the Rust crate's exclusive `flock` on `<supervisor pid>.send-wait-lock`
/// (session-send/src/wait_run.rs). The kernel drops it when this process ends however it ends, so a
/// killed waiter never leaves the window blocked; it is held for as long as this object lives.
final class SendWaitSlot {
    enum Take {
        case held(SendWaitSlot)
        case busy
        case failed
    }

    private let slot: FfiWaitSlot

    private init(slot: FfiWaitSlot) { self.slot = slot }

    static func take(sessionKey: String, dir: URL = supervisorStateDir) -> Take {
        switch sendWaitSlotTake(dir: dir.path, sessionKey: sessionKey) {
        case .held(let slot): return .held(SendWaitSlot(slot: slot))
        case .busy: return .busy
        case .failed: return .failed
        }
    }
}

/// Where the provider writes this window's conversation, or why it cannot be said. This reads the
/// facts (the status line's report, the SessionStart binding, the rollout's place under the launch home);
/// which of them may be followed is the Rust crate's (`send_wait_record_path`). Neither is guessed from a
/// directory listing.
func sendWaitRecordPath(provider: String, sessionKey: String, pin: SessionInputPin,
                        dir: URL = supervisorStateDir) -> (path: String?, why: String) {
    var facts = FfiRecordFacts(provider: provider, claudeId: nil, claudePath: nil, pinnedConversation: pin.conversationId,
                               codexThread: nil, codexBinding: nil, codexRollout: nil)
    if provider == "codex" {
        let address = codexStatusAddress(pid: sessionKey, dir: dir)
        let binding = (try? Data(contentsOf: dir.appendingPathComponent(sessionKey + ".codex-binding")))
            .flatMap { try? JSONDecoder().decode(CodexSessionBinding.self, from: $0) }
        facts.codexThread = address?.thread
        facts.codexBinding = binding?.sessionID
        facts.codexRollout = address.flatMap { home in binding.flatMap { codexTranscriptURL(path: $0.transcriptPath, home: home.home) } }?.path
    } else if let identity = readTrustedTranscriptIdentity(pid: sessionKey, dir: dir) {
        (facts.claudeId, facts.claudePath) = (identity.id, identity.path)
    }
    let record = sendWaitRecordPath(facts: facts)
    return (record.path, record.why)
}

/// `--wait` seconds as the Rust wait takes them.
private func ffiSeconds(_ s: Int) -> UInt32 { UInt32(clamping: s) }

private func printWaitRefusal(_ intent: SessionSendIntent, _ kind: FfiSendError, _ message: String,
                              target: SendTarget?) -> Int32 {
    let refusal = SendRefusal(kind: kind, message: message)
    if intent.json { printSendRefusal(refusal, transport: "type", target: target, requestId: intent.pin?.requestId) } else { warn(message) }
    return refusal.exitCode
}

/// What the Rust wait reads while it holds a typed line to its end: the window's state record, whether
/// the window's supervisor is gone, and a sleep. The order of those reads is the Rust loop's.
private final class TurnAround: FfiTurnAround, @unchecked Sendable {
    let read: () -> SessionStateRecord?
    let gone: () -> Bool
    let rest: () -> Void

    init(read: @escaping () -> SessionStateRecord?, gone: @escaping () -> Bool, rest: @escaping () -> Void) {
        (self.read, self.gone, self.rest) = (read, gone, rest)
    }

    func window() -> FfiWindowCard {
        let record = read()
        return FfiWindowCard(card: record?.card, childPid: record?.childPid.map { UInt32(clamping: $0) })
    }

    func abandoned() -> Bool { gone() }
    func sleep() { rest() }
}

/// The typed half of a wait: hand the receipt's evidence to the Rust wait, which holds until the record
/// (or the window going away) ends it (`FfiSendWait.awaitTyped`). A receipt without evidence, or evidence
/// that does not name this request and window, ends `unconfirmed` AT ONCE: whatever the record says,
/// nothing ties it to this line, and `unconfirmed` may mean the line WAS typed (see `sessionSendUsage`).
func awaitTypedTurn(_ wait: FfiSendWait, pin: SessionInputPin, answered: SessionInputResult?,
                    abandoned: @escaping () -> Bool,
                    window: @escaping () -> SessionStateRecord? = { nil },
                    sleep: @escaping () -> Void = { usleep(UInt32(sessionInputPollInterval * 1_000_000)) }) -> FfiSendCompletion {
    wait.awaitTyped(pin: pin.ffi, receipt: answered?.waitEvidence?.ffi,
                    around: TurnAround(read: window, gone: abandoned, rest: sleep))
}

/// The whole of a send that waits. Called with the intent already addressed (`--target` and
/// `--project` spent into a session key and a pin).
///
/// `queueLine` and `recordPath` are the two seams a suite replaces (the real ones write `~/.tally` and
/// read the window's status files); everything else, the Rust wait included, runs as shipped.
func runSendWaitingForTurn(_ intent: SessionSendIntent, target: SendTarget?, requiredProvider: String?,
                           stateDir: URL = supervisorStateDir,
                           recordPath: (String, String, SessionInputPin, URL) -> (path: String?, why: String) = {
                               sendWaitRecordPath(provider: $0, sessionKey: $1, pin: $2, dir: $3)
                           },
                           // The third argument is the wait's own deadline, wall-clock ms (`FfiSendWait.deadlineMs`):
                           // the line carries that instant, not a count of rounded seconds.
                           queueLine: (SessionSendIntent, String?, Int64, SessionLineTrace) -> Int32 = {
                               queueSessionLine($0, requestIntent: nil, requiredProvider: $1,
                                                waitFor: max(0, Double($2) / 1000 - Date().timeIntervalSince1970),
                                                deadlineMs: $2, trace: $3)
                           },
                           windowState: @escaping (String, URL) -> SessionStateRecord? = { readSessionState(pid: $0, dir: $1) },
                           supervisorIsAlive: @escaping (pid_t) -> Bool = { supervisorAlive($0) }) -> Int32 {
    func refuse(_ kind: FfiSendError, _ message: String) -> Int32 {
        printWaitRefusal(intent, kind, message, target: target)
    }
    // The wait slot is the chosen window's supervisor, by its key: the same one `--target` and `--project`
    // both reach, so the provider's own pid is never compared with it. What may start a wait, in what
    // order it is refused and in which words, is Rust's (session-send/preflight.rs); this reads the facts.
    let sessionKey = intent.window.map { String($0.handle.supervisorPid()) } ?? ""
    if let refused = sendWaitPreflight(facts: FfiWaitFacts(
        hasSeconds: intent.waitSeconds != nil, hasPin: intent.pin != nil, hasWindow: intent.window != nil,
        text: intent.text, maxBytes: UInt32(sessionInputMaxBytes),
        insideWaitedWindow: !sessionKey.isEmpty
            && SessionMarkerTrust.trusted(liveSessionMarker()).adopted(sessionKey) != nil,
        address: intent.pin?.address ?? "")) {
        return refuse(refused.kind, refused.message)
    }
    guard let seconds = intent.waitSeconds, let pin = intent.pin else { return refuse(.usage, "nothing was queued") }
    let slot: SendWaitSlot
    switch SendWaitSlot.take(sessionKey: sessionKey, dir: stateDir) {
    case .held(let held): slot = held
    case .busy:
        let r = sendWaitSlotRefusal(busy: true, address: pin.address)
        return refuse(r.kind, r.message)
    case .failed:
        let r = sendWaitSlotRefusal(busy: false, address: pin.address)
        return refuse(r.kind, r.message)
    }
    defer { _ = slot }
    let record = recordPath(pin.provider, sessionKey, pin, stateDir)
    guard let path = record.path,
          let wait = sendWaitOpen(provider: pin.provider, path: path, text: intent.text,
                                  timeoutSecs: ffiSeconds(seconds)) else {
        return refuse(.unsupportedTransport, record.path == nil ? record.why
            : "the conversation record of \(pin.address) cannot be read, so nothing was queued")
    }
    if intent.resultText { wait.wantResultText() }
    // The line is queued as a `--no-queue` one with the wait's own seconds: untyped at the deadline it is
    // withdrawn (exit 5), never left queued behind a turn nobody is waiting for any more.
    var queued = intent
    queued.session = sessionKey
    queued.noQueue = true
    queued.waitSeconds = nil
    queued.awaitsTurn = true
    let trace = SessionLineTrace()
    trace.stdout = .drop
    let rc = queueLine(queued, requiredProvider, wait.deadlineMs(), trace)
    // The provider the pin was made for: the one the wait record was opened with, so the receipt names it.
    let provider = pin.provider
    // How the line ended is what its exit recorded (Rust reads it: a wait that ended on a clock still says
    // what the line left); one that recorded nothing reads `unknown`.
    let end = trace.end ?? .unrecorded(exitCode: rc)
    // What happens next is Rust's (`wait_run::after_line`): the clock first, then whether the supervisor's
    // answer (not the exit code alone) says the line was typed, and whether the native prompt was read back.
    let after = sendAfterLine(end: end, rc: rc, answeredOutcome: trace.answered?.outcome)
    func report(_ completion: FfiSendCompletion) -> Int32 {
        if intent.json {
            print(sendLineEndWaitedJson(end: end, requestId: pin.requestId, targetRow: target, transportKind: "type",
                                        provider: provider, nativePromptSeen: after.nativePromptSeen, completion: completion))
        } else if completion.exitCode() == 0 {
            print(completion.sentence())
        } else {
            warn(completion.sentence())
        }
        return completion.exitCode()
    }
    switch after.next {
    case .expired:
        // Taken back by the caller, or refused by the supervisor past its life: one ending (Rust's), so which
        // side noticed the clock first does not show, and an answer that says it WROTE something is not "not typed".
        return report(wait.lineEnd(end: end))
    case .finish(let exitCode):
        // Refused, abandoned or unconfirmed on the way in: the sentence was already said at the exit, and
        // the document is the one a plain send gives, under the pin's id.
        if intent.json {
            print(sendLineEndJson(end: end, targetRow: target, transportKind: "type", provider: provider,
                                  nativePromptSeen: after.nativePromptSeen, requestId: pin.requestId))
        }
        return exitCode
    case .await:
        // TYPED. From here only the record, read through the receipt's evidence, can end the wait, or the
        // window going away.
        let completion = awaitTypedTurn(wait, pin: pin, answered: trace.answered,
                                        abandoned: { sessionInputAbandonment(sessionKey: sessionKey, alive: supervisorIsAlive) != nil },
                                        window: { windowState(sessionKey, stateDir) })
        // Whether this end counts as taking the turn is Rust's call; Swift hands over the window and the pinned conversation.
        _ = completion.markConsumed(stateDir: stateDir.path, supervisorPid: pin.supervisorPid,
                                    supervisorStart: pin.supervisorStart, conversationId: pin.conversationId)
        return report(completion)
    }
}
