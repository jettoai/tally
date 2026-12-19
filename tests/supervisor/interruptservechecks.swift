import Foundation

// `tally interrupt`, the supervisor's half (SessionInterruptServe.swift): one Esc, and only when every
// gate agrees. Each refusal is asserted twice, by the answer the caller reads and by the press count
// staying at zero, because "refused" with a key pressed anyway is the one wrong outcome. What the key
// stopped is the Rust crate's verdict (rust/crates/session-send/tests/interrupt.rs), not asserted here.

/// The sink a serve harness presses through: `outcome` is what the terminal does with the byte (`.held` is a
/// window the relay no longer owns at the gate); `pushed` is called for every byte that reaches it.
func escapeTestSink(_ outcome: SessionInputInjection, bound: @escaping () -> Bool, pushed: @escaping () -> Void) -> TtyInjectSink {
    TtyInjectSink(push: { _ in pushed(); return outcome == .done }, bound: { outcome == .held ? false : bound() },
                  code: { if case .failed(let errno, _) = outcome { return errno }; return EIO })
}

func runInterruptServeChecks() {
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-interruptserve-\(getpid())-\(UUID().uuidString)")
    let state = scratch.appendingPathComponent("state")
    let queue = scratch.appendingPathComponent("queue")
    for dir in [state, queue] { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    defer { try? FileManager.default.removeItem(at: scratch) }
    let start: (pid_t) -> String? = { "S\($0)" }
    let session = "sess-1"
    let transcript = scratch.appendingPathComponent("\(session).jsonl")
    func record(_ type: String, _ uuid: String, parent: String?, extra: String = "") -> String {
        let p = parent.map { "\"\($0)\"" } ?? "null"
        return "{\"type\":\"\(type)\",\"uuid\":\"\(uuid)\",\"parentUuid\":\(p),\"isSidechain\":false,"
            + "\"sessionId\":\"\(session)\"\(extra)}\n"
    }
    let prompt = record("user", "A", parent: nil, extra: ",\"message\":{\"role\":\"user\",\"content\":\"go\"}")
    let assistant = record("assistant", "a1", parent: "A",
                           extra: ",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}")
    let closed = record("system", "a2", parent: "a1", extra: ",\"subtype\":\"turn_duration\"")
    func write(_ text: String) { try? Data(text.utf8).write(to: transcript) }

    publishSendAddress(pid: "4242", provider: "claude", checkout: "/work/repo", phase: "idle", childPid: 77,
                       conversationID: session, dir: state, start: start)
    guard let pin = exactPin(supervisorPid: 4242, dir: state, start: start) else { fatalError("no pin") }
    let current: (SessionInputPin) -> String? = { exactPinStale($0, dir: state, start: start) }
    let now = Date()

    /// One request, served with the gates `g` says; returns (pressed, answer).
    struct Gates {
        var relaunch = false, dialog = false, draft = false, idle = true, working = true
        var lastInput: Date? = Date().addingTimeInterval(-60)
        var path: String? = nil
        var conversation: String? = "sess-1"
        var stale: ((SessionInputPin) -> String?)?
        var press: SessionInputInjection = .done
    }
    func serve(_ g: Gates, expect: String? = nil, pinned: SessionInputPin? = nil) -> (pressed: Int, answer: [String: Any]?, slotLeft: Bool) {
        let target = pinned ?? pin
        let bytes = interruptRequestMake(pin: target.ffi, expectTurn: expect, timeoutSecs: 10,
                                         nowMs: Int64(now.timeIntervalSince1970 * 1000))
        let slot = queue.appendingPathComponent(sendSlotName(kind: .interrupt, supervisorKey: "4242"))
        try? bytes.write(to: slot)
        var pressed = 0
        let sent = serveSessionInterrupt(
            supervisorKey: "4242", relaunchPlanned: g.relaunch, dialog: g.dialog, draftSuspected: g.draft,
            composerIdle: g.idle, working: g.working, transcript: g.path ?? transcript.path,
            transcriptSession: g.conversation, dir: queue, lastInput: { g.lastInput },
            stale: g.stale ?? current,
            press: { permit, bound in pressEscapeThroughPermit(permit, sink: escapeTestSink(g.press, bound: bound) { pressed += 1 }) },
            now: { now })
        let answerFile = queue.appendingPathComponent(interruptResultName(requestId: target.requestId))
        let answer = (try? Data(contentsOf: answerFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        try? FileManager.default.removeItem(at: answerFile)
        check("a serve answers true exactly when the key reached the terminal (\(pressed) attempt)", sent == (pressed == 1 && g.press == .done))
        return (pressed, answer, FileManager.default.fileExists(atPath: slot.path))
    }
    func refused(_ r: (pressed: Int, answer: [String: Any]?, slotLeft: Bool), _ state: String, _ reason: String) -> Bool {
        r.pressed == 0 && r.answer?["state"] as? String == state && r.answer?["reason"] as? String == reason && !r.slotLeft
    }

    write(prompt + assistant)
    let ok = serve(Gates())
    check("every gate open: exactly one Esc, the slot claimed, the answer names the turn and the cursor",
          ok.pressed == 1 && ok.answer?["state"] is NSNull && ok.answer?["requestedTurnId"] as? String == "A"
              && (ok.answer?["cursor"] as? Int) == (prompt + assistant).utf8.count && !ok.slotLeft)

    check("a dialog that may be open: nothing pressed", refused(serve(Gates(dialog: true)), "unsupported_state", "dialog_open"))
    check("a suspected draft: nothing pressed", refused(serve(Gates(draft: true)), "unsupported_state", "draft_suspected"))
    check("a composer that is not idle: nothing pressed",
          refused(serve(Gates(idle: false)), "unsupported_state", "keyboard_active"))
    check("a key read a second ago: nothing pressed",
          refused(serve(Gates(lastInput: now.addingTimeInterval(-1))), "unsupported_state", "keyboard_active"))
    check("no reading of the keyboard at all is not idle: nothing pressed",
          refused(serve(Gates(lastInput: nil)), "unsupported_state", "keyboard_active"))
    check("a window about to be replaced: nothing pressed",
          refused(serve(Gates(relaunch: true)), "unsupported_state", "window_changing"))
    check("a window the pin no longer names: nothing pressed",
          refused(serve(Gates(stale: { _ in "moved" })), "stale_target", "window_changed"))
    check("a supervisor that reports idle while the record shows an open turn: nothing pressed",
          refused(serve(Gates(working: false)), "unsupported_state", "window_not_working"))
    check("no transcript the window reported: nothing pressed",
          refused(serve(Gates(conversation: nil)), "unsupported_state", "record_unknown"))
    check("a transcript of another conversation than the pin's: nothing pressed",
          refused(serve(Gates(conversation: "sess-2")), "unsupported_state", "record_unknown"))
    // The file name agrees with the session it reports, so only the pin's own conversation can refuse it.
    let otherTranscript = scratch.appendingPathComponent("sess-2.jsonl")
    try? FileManager.default.removeItem(at: otherTranscript)
    try? FileManager.default.copyItem(at: transcript, to: otherTranscript)
    check("a transcript that names itself as another conversation than the pin's: nothing pressed",
          refused(serve(Gates(path: otherTranscript.path, conversation: "sess-2")), "unsupported_state", "record_unknown"))
    check("a transcript that cannot be read: nothing pressed",
          refused(serve(Gates(path: scratch.appendingPathComponent("gone/\(session).jsonl").path)), "unsupported_state", "record_unreadable"))
    check("--expect-turn naming another turn: nothing pressed",
          refused(serve(Gates(), expect: "B"), "stale_target", "expect_turn_mismatch"))
    check("--expect-turn naming the running turn presses once", serve(Gates(), expect: "A").pressed == 1)
    let failedWrite = serve(Gates(press: .failed(ENXIO, .nothing)))
    check("a terminal that refuses the byte is a refusal, not a send",
          failedWrite.pressed == 1 && failedWrite.answer?["state"] as? String == "unsupported_state"
              && failedWrite.answer?["reason"] as? String == "terminal_write_failed" && !failedWrite.slotLeft)

    write(prompt + assistant + closed)
    check("nothing open: not_running, nothing pressed", refused(serve(Gates()), "not_running", "no_open_turn"))
    write(prompt + assistant + record("user", "B", parent: nil, extra: ",\"message\":{\"role\":\"user\",\"content\":\"x\"}")
          + record("assistant", "b1", parent: "B"))
    check("two turns open: nothing pressed", refused(serve(Gates()), "unsupported_state", "ambiguous_open_turns"))

    // The deadline passes inside the last window check (the 2nd `stale` look, made inside the permit's gate):
    // nothing may be pressed, and the answer is the expiry, not a send.
    write(prompt + assistant)
    let lateBytes = interruptRequestMake(pin: pin.ffi, expectTurn: nil, timeoutSecs: 10, nowMs: Int64(now.timeIntervalSince1970 * 1000))
    let lateDeadline = interruptRequestParse(bytes: lateBytes)!.deadlineMs
    try? lateBytes.write(to: queue.appendingPathComponent(sendSlotName(kind: .interrupt, supervisorKey: "4242")))
    var asked = 0, pressedLate = 0
    let lateSent = serveSessionInterrupt(
        supervisorKey: "4242", relaunchPlanned: false, dialog: false, draftSuspected: false, composerIdle: true, working: true,
        transcript: transcript.path, transcriptSession: session, dir: queue, lastInput: { now.addingTimeInterval(-60) },
        stale: { _ in asked += 1; if asked == 2 { usleep(600_000) }; return nil },
        press: { permit, bound in pressEscapeThroughPermit(permit, sink: escapeTestSink(.done, bound: bound) { pressedLate += 1 }) },
        now: { Date(timeIntervalSince1970: Double(lateDeadline - 300) / 1000) })
    let lateFile = queue.appendingPathComponent(interruptResultName(requestId: pin.requestId))
    let lateAnswer = (try? Data(contentsOf: lateFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    try? FileManager.default.removeItem(at: lateFile)
    check("an interrupt whose deadline passes inside the last window check answers dispatch_expired and presses nothing",
          !lateSent && pressedLate == 0 && asked == 2 && lateAnswer?["reason"] as? String == "dispatch_expired")

    // A request that was withdrawn (no slot) is never answered or pressed.
    var pressedWithoutSlot = 0
    let served = serveSessionInterrupt(supervisorKey: "4242", relaunchPlanned: false, dialog: false, draftSuspected: false,
                                       composerIdle: true, working: true, transcript: transcript.path,
                                       transcriptSession: session, dir: queue, lastInput: { now.addingTimeInterval(-60) },
                                       stale: current, press: { _, _ in pressedWithoutSlot += 1; return .done }, now: { now })
    check("no request waiting: nothing pressed and nothing answered", !served && pressedWithoutSlot == 0)

    // A request for another supervisor's window is refused, never pressed here.
    publishSendAddress(pid: "5252", provider: "claude", checkout: "/work/other", phase: "idle", childPid: 88,
                       conversationID: session, dir: state, start: start)
    if let other = exactPin(supervisorPid: 5252, dir: state, start: start) {
        write(prompt + assistant)
        check("a pin of another supervisor: stale, nothing pressed",
              refused(serve(Gates(), pinned: other), "stale_target", "other_supervisor"))
    }
    // The rule itself is Rust's (`interrupt_gate`); here it is seen through a served request.
    write(prompt + assistant)
    check("the keyboard rule: a read three seconds old is quiet, a fresher one or none is not",
          serve(Gates(lastInput: now.addingTimeInterval(-3))).pressed == 1
              && refused(serve(Gates(lastInput: now.addingTimeInterval(-1))), "unsupported_state", "keyboard_active")
              && refused(serve(Gates(lastInput: nil)), "unsupported_state", "keyboard_active"))
}
