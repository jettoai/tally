import Foundation

// `tally send … --wait` AS A COMMAND: its grammar, the window's one wait slot, where it finds the
// provider's own record, and the refusals that happen before anything is queued. What a wait DECIDES
// (which turn, whether it ended) is the Rust crate's and is asserted there (rust/crates/session-send/
// tests/wait.rs); nothing here types into a session or touches `~/.tally`.

func runSessionSendWaitChecks() {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-sendwait-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    // MARK: - The grammar
    check("--wait asks for the default deadline and leaves the text exactly as typed",
          sessionSendIntent(["do it", "--wait"])
              == SessionSendIntent(text: "do it", session: nil, waitSeconds: 180))
    check("--timeout sets it, in either order", sessionSendIntent(["--wait", "--timeout", "30", "x"])?.waitSeconds == 30
              && sessionSendIntent(["x", "--timeout", "900", "--wait"])?.waitSeconds == 900)
    check("--timeout means nothing without --wait", sessionSendIntent(["--timeout", "30", "x"]) == nil)
    check("--timeout outside 1...900, or not a number, is a usage error",
          sessionSendIntent(["--wait", "--timeout", "0"]) == nil
              && sessionSendIntent(["--wait", "--timeout", "901"]) == nil
              && sessionSendIntent(["--wait", "--timeout", "soon"]) == nil
              && sessionSendIntent(["--wait", "--timeout"]) == nil)
    check("…and so is a flag given twice, or --wait beside --no-queue (the wait withdraws on its own deadline)",
          sessionSendIntent(["--wait", "--wait"]) == nil
              && sessionSendIntent(["--wait", "--timeout", "5", "--timeout", "6"]) == nil
              && sessionSendIntent(["--wait", "--no-queue"]) == nil)
    check("a send without --wait is the intent it always was",
          sessionSendIntent(["y", "--target", "t7", "--json"])
              == SessionSendIntent(text: "y", session: nil, target: "t7", json: true)
              && sessionSendIntent(["y"])?.waitSeconds == nil)
    check("the provider-first spelling carries --wait too",
          sendVerbRequest(["claude", "--target", "t3", "--wait", "--timeout", "60", "run it"])?.intent.waitSeconds == 60)
    check("--wait is still not something `tally message` accepts, so native messages refuse it before writing",
          messageAddressRequest(["claude", "--target", "t3", "--wait", "hi"]) == nil)

    // MARK: - The window's one wait slot
    guard case .held(let first) = SendWaitSlot.take(sessionKey: "4242", dir: dir) else {
        check("the first --wait at a window takes its slot", false)
        return
    }
    check("the first --wait at a window takes its slot", true)
    var second = ""
    switch SendWaitSlot.take(sessionKey: "4242", dir: dir) {
    case .busy: second = "busy"
    case .held: second = "held"
    case .failed: second = "failed"
    }
    check("a second one at the same window is told it is busy", second == "busy")
    if case .held = SendWaitSlot.take(sessionKey: "4243", dir: dir) {
        check("…and another window is not affected", true)
    } else {
        check("…and another window is not affected", false)
    }
    _ = first
    check("the slot is a file the sweeper knows by suffix", supervisorStateSuffixes.contains(sendWaitLockSuffix)
              && supervisorStatePid(ofFile: "4242" + sendWaitLockSuffix) == 4242)

    // MARK: - Where the record is
    let id = "0b1116de-a6be-4d98-aa00-ed7a9871b461"
    let record = dir.appendingPathComponent("projects/-work/\(id).jsonl")
    let pin = SessionInputPin(FfiSendPin(requestId: "r", address: "t7", provider: "claude", supervisorPid: 4242,
                                         supervisorStart: "1", childPid: 1, childStart: "1",
                                         conversationId: id, bindingId: "b", deadlineMs: 0))
    check("a window that reported no transcript cannot be waited on",
          sendWaitRecordPath(provider: "claude", sessionKey: "4242", pin: pin, dir: dir).path == nil)
    writeTranscriptIdentity(TranscriptIdentity(id: id, claudeCode: ProcessStamp(pid: 1, startedAt: 1),
                                               path: record.path), pid: "4242", dir: dir)
    check("…one that did is followed through the path its own status line gave",
          sendWaitRecordPath(provider: "claude", sessionKey: "4242", pin: pin, dir: dir).path == record.path)
    var other = pin
    other.conversationId = "ffffffff-a6be-4d98-aa00-ed7a9871b461"
    check("…but only when that is the conversation the address was resolved against",
          sendWaitRecordPath(provider: "claude", sessionKey: "4242", pin: other, dir: dir).path == nil)
    writeTranscriptIdentity(TranscriptIdentity(id: id, claudeCode: ProcessStamp(pid: 1, startedAt: 1),
                                               path: dir.appendingPathComponent("elsewhere.jsonl").path),
                            pid: "4242", dir: dir)
    check("…and a path whose file is not named for the conversation is refused",
          sendWaitRecordPath(provider: "claude", sessionKey: "4242", pin: pin, dir: dir).path == nil)
    check("a Codex window with no binding has no record either",
          sendWaitRecordPath(provider: "codex", sessionKey: "4242", pin: pin, dir: dir).path == nil)

    // MARK: - Refused before anything is queued
    func run(_ intent: SessionSendIntent) -> (rc: Int32, json: [String: Any]) {
        let (rc, out, _, _) = captureSendOutput {
            runSendWaitingForTurn(intent, target: nil, requiredProvider: nil, stateDir: dir)
        }
        let object = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any]
        return (rc, object ?? [:])
    }
    func kind(_ j: [String: Any]) -> String? { (j["error"] as? [String: Any])?["kind"] as? String }
    func completion(_ j: [String: Any]) -> String? { (j["completion"] as? [String: Any])?["state"] as? String }
    var intent = SessionSendIntent(text: "do it", session: "4242", json: true, waitSeconds: 5)
    let result = run(intent)
    check("a wait with no pinned window is a usage refusal, nothing sent, completion not requested",
          result.rc == 2 && kind(result.json) == "usage" && completion(result.json) == "not_requested")
    intent.pin = pin
    check("a pin without the window the resolver chose is still a usage refusal: the pin alone names no slot",
          run(intent).rc == 2)

    // MARK: - W5: `--target` and `--project` reach the same supervisor slot; no pid is looked up again
    // The provider's own pid (8181) differs from the supervisor's (4242): comparing them was the defect.
    let fixture = resolverFixture(dir: dir, supervisor: 4242, child: 8181)
    let selectors: [(String, SessionSendIntent)] = [
        ("--target", SessionSendIntent(text: "do it", target: fixture.row.address, json: true, waitSeconds: 5)),
        ("--project", SessionSendIntent(text: "do it", project: "/work/one", json: true, waitSeconds: 5)),
    ]
    for (label, selector) in selectors {
        guard let chosen = resolvedIntent(selector, fixture: fixture, dir: dir) else {
            check("\(label) resolves the fixture window", false)
            continue
        }
        check("\(label): the intent names the supervisor 4242 (not the provider pid 8181), reports the listed window and binding",
              chosen.intent.session == "4242" && chosen.intent.window != nil
                  && chosen.target?.address == fixture.binding.address
                  && chosen.target?.bindingId == fixture.binding.bindingID
                  && chosen.intent.pin?.bindingId == fixture.binding.bindingID)
        let lookups = namedSessionLookups
        withExtendedLifetime(first) {
            let held = run(chosen.intent)
            check("\(label): with the supervisor's slot held it is target_busy (exit 3), nothing queued, and no alias lookup was made",
                  held.rc == 3 && kind(held.json) == "target_busy" && completion(held.json) == "not_requested"
                      && (held.json["transport"] as? [String: Any])?["state"] as? String == "not_sent"
                      && namedSessionLookups == lookups)
        }
        let childSlot = dir.appendingPathComponent("8181" + sendWaitLockSuffix).path
        check("\(label): no wait slot was ever opened under the provider's pid",
              !FileManager.default.fileExists(atPath: childSlot))
    }
    let queuedFiles = (try? FileManager.default.contentsOfDirectory(atPath: sessionInputDir.path))?
        .filter { $0.hasPrefix("4242") } ?? []
    check("…and no request file was written for it", queuedFiles.isEmpty)
    if let chosen = resolvedIntent(selectors[0].1, fixture: fixture, dir: dir) {
        var tooLong = chosen.intent
        tooLong.text = String(repeating: "a", count: sessionInputMaxBytes + 1)
        check("an over-long line is refused as usage before the slot is looked at", run(tooLong).rc == 2)
    }

    // MARK: - A line not typed because its time ran out ends one way, whoever noticed first
    func answer(_ outcome: String, written: String? = nil) -> SessionInputResult {
        var r = SessionInputResult(epoch: 0, outcome: outcome)
        r.written = written
        return r
    }
    // S2: caller withdrawal (a fact on the trace, not exit 5) and both expiry answers are one ending: nothing written.
    for (label, run) in [
        ("withdrawn by the caller", queuedWaitJson(rc: 5, withdrew: true)),
        ("refused-expired (no written, an older supervisor)", queuedWaitJson(rc: 3, answer: answer("refused-expired"))),
        ("refused-expired written=nothing", queuedWaitJson(rc: 3, answer: answer("refused-expired", written: "nothing"))),
        ("refused-not-reporting", queuedWaitJson(rc: 3, answer: answer("refused-not-reporting", written: "nothing"))),
    ] {
        let t = run.json["transport"] as? [String: Any], r = run.json["receipt"] as? [String: Any]
        let c = run.json["completion"] as? [String: Any]
        check("S2 \(label): withdrawn, nothing written, receipt none, timed_out/not_typed, exit 124, the pin's request id",
              run.rc == 124 && t?["state"] as? String == "withdrawn" && t?["written"] as? String == "nothing"
                  && r?["state"] as? String == "none" && r?["evidence"] is NSNull
                  && c?["state"] as? String == "timed_out" && c?["reason"] as? String == "not_typed"
                  && run.json["error"] is NSNull && run.json["requestId"] as? String == run.pinId && run.pinId != nil)
    }
    // S3: an expiry answer that says it wrote part of the line is not "never typed".
    let contradiction = queuedWaitJson(rc: 3, answer: answer("refused-expired", written: "partial"))
    let s3t = contradiction.json["transport"] as? [String: Any], s3r = contradiction.json["receipt"] as? [String: Any]
    let s3c = contradiction.json["completion"] as? [String: Any]
    check("S3 refused-expired with written=partial: unconfirmed, partial, receipt unconfirmed, no_wait_evidence, exit 1, the pin's id",
          contradiction.rc == 1 && s3t?["state"] as? String == "unconfirmed" && s3t?["written"] as? String == "partial"
              && s3r?["state"] as? String == "unconfirmed" && s3r?["evidence"] is NSNull
              && s3c?["state"] as? String == "unconfirmed" && s3c?["reason"] as? String == "no_wait_evidence"
              && contradiction.json["requestId"] as? String == contradiction.pinId && contradiction.pinId != nil)
    // Exit 5 with no ending recorded is neither a withdrawal nor a refusal: it is `unknown` (S6), never `nothing`.
    let busy = queuedWaitJson(rc: 5, answer: nil)
    check("exit 5 with no ending on the trace is unknown (completion not requested), not a withdrawn line and not a guessed target_busy; it names the pin",
          busy.rc == 5 && (busy.json["completion"] as? [String: Any])?["state"] as? String == "not_requested"
              && (busy.json["error"] as? [String: Any])?["kind"] as? String == "target_unavailable"
              && (busy.json["transport"] as? [String: Any])?["written"] as? String == "unknown"
              && busy.json["requestId"] as? String == busy.pinId && busy.pinId != nil)
    check("…and a dialog, an unsafe-input refusal and an unconfirmed line are not expiries either",
          ["refused-dialog", "refused-unsafe-input", "unconfirmed-input"].allSatisfy {
              (queuedWaitJson(rc: 3, answer: answer($0)).json["completion"] as? [String: Any])?["state"] as? String == "not_requested"
          })
    let dialog = captureSendOutput {
        reportSendRefusal(SendRefusal(kind: .dialogOpen, message: "refused"),
                          json: true, transport: "type")
    }
    let dialogDoc = (try? JSONSerialization.jsonObject(with: Data(dialog.out.utf8))) as? [String: Any]
    check("a --composer-only line kept out of a dialog keeps exit 6 and says so: kind dialog_open",
          dialog.rc == 6 && kind(dialogDoc ?? [:]) == "dialog_open")

    // MARK: - Order of business, locked at the source
    let source = (try? String(contentsOfFile: "TallyCLI/SessionSendTurnWait.swift", encoding: .utf8)) ?? ""
    if let open = source.range(of: "sendWaitOpen("), let queue = source.range(of: "queueLine(queued"),
       let poll = source.range(of: "awaitTypedTurn(wait") {
        check("the wait is opened (history read, clock started) before the line is queued, and polled only after",
              open.lowerBound < queue.lowerBound && queue.lowerBound < poll.lowerBound)
    } else {
        check("the wait is opened (history read, clock started) before the line is queued, and polled only after", false)
    }
    check("the line is queued with the wait's own deadline instant (never a count of rounded seconds) and withdrawn at it",
          source.contains("queued.noQueue = true") && source.contains("wait.deadlineMs()")
              && !source.contains("remainingSecs") && source.contains("wait.lineEnd(end: end)")
              && !source.contains("sessionInputWithdrawnExitCode"))
    // The real withdrawal (`queueSessionLine`) writes the shared queue, so it is locked at the source: the fact
    // the wait reads is recorded only inside the branch where `sessionInputWithdraw` succeeded.
    let command = (try? String(contentsOfFile: "TallyCLI/SessionInputCommand.swift", encoding: .utf8)) ?? ""
    if let won = command.range(of: "if sessionInputWithdraw(sessionKey: sessionKey, request: request) {"),
       let end = command.range(of: "// Gone from disk with no answer read", range: won.upperBound..<command.endIndex) {
        check("the caller's withdrawal is recorded on the trace exactly where sessionInputWithdraw succeeded",
              command[won.upperBound..<end.lowerBound].contains("reportLineEnding(.withdrawn(waited: wait)"))
    } else {
        check("the caller's withdrawal is recorded on the trace exactly where sessionInputWithdraw succeeded", false)
    }
    check("the typed text is the intent's own: no marker is added to it",
          !source.contains("text: intent.text +") && !source.contains("queued.text ="))
    // What happens once the line is queued (clock, delivered or not, native prompt) is `wait_run::after_line`'s, asserted
    // in rust/crates/session-send/tests/wait_run.rs; the CLI only carries the facts in and acts on the answer.
    check("after queueing, the CLI asks Rust what comes next and decides none of it: no rc test, no `delivered`, no prompt test",
          source.contains("sendAfterLine(end: end, rc: rc, answeredOutcome: trace.answered?.outcome)")
              && !source.contains("rc == 0") && !source.contains(".delivered") && !source.contains("resolved == .submitted"))
    let verdictSource = (try? String(contentsOfFile: "TallyCLI/SessionLineVerdict.swift", encoding: .utf8)) ?? ""
    check("a line's sentence, stream and exit code come from `sendProjectLineEnd` (line_end.rs): no wording, code or `delivered` here",
          verdictSource.contains("sendProjectLineEnd(input: input, sessionKey: sessionKey)")
              && !verdictSource.contains("sent to session") && !verdictSource.contains("exitCode: 4") && !verdictSource.contains(".delivered"))
    try? FileManager.default.removeItem(at: dir)
    runSessionSendReceiptChecks()
    runDialogReadingChecks()
}

// MARK: - A wait ends 0 only on a receipt a supervisor wrote

// The supervisor's tick (`applySessionInput` / `applyCodexSessionInput`, real) writes the receipt for a
// pinned `--wait` line into a scratch queue directory, and `runSendWaitingForTurn` (real, with the
// real Rust wait) reads that receipt back off disk. Only the terminal and the provider are fixtures:
// the injection runs the real plan against a fake terminal, and the provider's record is appended by
// the fixture after "Return". Nothing hands the Rust judge an evidence value directly.

private let stampFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

private func jsonLine(_ object: [String: Any]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return String(decoding: data, as: UTF8.self) + "\n"
}

private func claudeLine(_ type: String, _ uuid: String, _ parent: String?, at: Date, extra: [String: Any] = [:]) -> String {
    var o: [String: Any] = ["type": type, "uuid": uuid, "parentUuid": parent ?? NSNull(), "isSidechain": false,
                            "sessionId": "s1", "timestamp": stampFormatter.string(from: at)]
    o.merge(extra) { $1 }
    return jsonLine(o)
}

private func claudeHistory() -> String {
    let t = Date().addingTimeInterval(-60)
    return claudeLine("user", "P0", nil, at: t, extra: ["message": ["role": "user", "content": "first"]])
        + claudeLine("assistant", "A0", "P0", at: t, extra: ["message": ["role": "assistant", "content": [["type": "text", "text": "ok"]]]])
        + claudeLine("system", "D0", "A0", at: t, extra: ["subtype": "turn_duration"])
}

private func codexLine(_ type: String, _ payload: [String: Any], at: Date) -> String {
    jsonLine(["type": type, "payload": payload, "timestamp": stampFormatter.string(from: at)])
}

/// `runSendWaitingForTurn` (real, with its real Rust wait) over a line whose ending the fixture dictates:
/// `queueLine` only fills the trace the way `queueSessionLine` would. The document is the one printed.
private func queuedWaitJson(rc: Int32, withdrew: Bool = false, answer: SessionInputResult? = nil)
    -> (rc: Int32, json: [String: Any], pinId: String?) {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tally-queuedwait-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let record = root.appendingPathComponent("conversation.jsonl")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try? claudeHistory().write(to: record, atomically: true, encoding: .utf8)
    let fixture = resolverFixture(dir: root, supervisor: 4242, child: 77)
    guard let chosen = resolvedIntent(SessionSendIntent(text: "do it", target: fixture.row.address, json: true, waitSeconds: 5),
                                      fixture: fixture, dir: root) else { fatalError("fixture window did not resolve") }
    let (code, out, _, _) = captureSendOutput {
        runSendWaitingForTurn(chosen.intent, target: chosen.target, requiredProvider: nil, stateDir: root,
                              recordPath: { _, _, _, _ in (record.path, "") },
                              queueLine: { _, _, _, trace in
                                  if withdrew {
                                      _ = reportLineEnding(.withdrawn(waited: 5), sessionKey: "4242", trace: trace)
                                  } else if let answer {
                                      _ = reportLineEnding(.answered(answer), sessionKey: "4242", trace: trace)
                                  }
                                  return rc
                              })
    }
    let json = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any] ?? [:]
    return (code, json, chosen.intent.pin?.requestId)
}

/// What one fixture run did, and how the shipped command ended.
private struct WaitedRun {
    /// The document printed, and the request id the pin carried.
    var doc: [String: Any] = [:]
    var pinId: String?
    var rc: Int32
    var completion: String?
    var reason: String?
    var typed: Int
    /// `target.address` and `target.bindingId` of the document, and the address and binding the fixture published.
    var reported: [String?] = []
    var published: [String?] = []
    /// What the request carried as `life` and `waitSeconds` once written.
    var life: Int?
    var waitSeconds: Int?
    /// The window's look-at file (`4242.seen-v1`) as the wait left it; nil when nothing was written.
    var seenFile: String?
}

/// `strip`: an old supervisor, whose receipt has no evidence. `offset`: where the provider stamps the
/// prompt against the Return (seconds). `tamper`: rewrites the receipt on disk before the CLI reads it.
private func runWaited(codex: Bool, project: Bool, strip: Bool = false, offset: TimeInterval = 0.05,
                       staleMark: Bool = false, timeout: Int = 5, tamper: ((inout SessionInputResult) -> Void)? = nil) -> WaitedRun {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tally-waited-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = root.appendingPathComponent("state"), queue = root.appendingPathComponent("queue")
    let home = root.appendingPathComponent("home"), log = root.appendingPathComponent("input.log")
    let record = codex ? home.appendingPathComponent("sessions/rollout.jsonl") : root.appendingPathComponent("conversation.jsonl")
    try? FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
    func append(_ text: String) {
        guard let h = try? FileHandle(forWritingTo: record) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data(text.utf8))
    }
    let launch = Date().addingTimeInterval(-120), thread = UUID().uuidString, turn = UUID().uuidString
    let first = UUID().uuidString
    var observer: CodexSessionObserver?
    if codex {
        let t = Date().addingTimeInterval(-60)
        let meta = codexLine("session_meta", ["id": thread, "session_id": thread, "source": "cli"], at: launch)
        let body = codexLine("event_msg", ["type": "task_started", "turn_id": first], at: t)
            + codexLine("event_msg", ["type": "user_message", "message": "first prompt"], at: t)
            + codexLine("event_msg", ["type": "task_complete", "turn_id": first], at: t.addingTimeInterval(1))
        try? (meta + body).write(to: record, atomically: true, encoding: .utf8)
        var o = CodexSessionObserver(binding: CodexSessionBinding(nonce: "fixture", sessionID: thread, transcriptPath: record.path), launchedAt: launch)
        o.poll(home: home.path)
        observer = o
    } else {
        try? claudeHistory().write(to: record, atomically: true, encoding: .utf8)
    }
    let fixture = resolverFixture(dir: state, supervisor: 4242, child: 77, provider: codex ? "codex" : "claude")
    let asked = project
        ? SessionSendIntent(text: "do it", project: "/work/one", json: true, waitSeconds: timeout)
        : SessionSendIntent(text: "do it", target: fixture.row.address, json: true, waitSeconds: timeout)
    guard let chosen = resolvedIntent(asked, fixture: fixture, dir: state) else {
        fatalError("fixture window did not resolve")
    }
    let intent = chosen.intent
    var typed = 0
    var seenLife: Int?, seenWait: Int?
    var submittedAt = Date(), confirmedTurn: String?, sentText = ""
    var keyboard = KeyboardActivity()
    keyboard.observe(stamp: Date().addingTimeInterval(-61))  // before the last turn: no draft
    let gateBox = SessionWritePermitBox()
    func queueLine(_ queued: SessionSendIntent, _ required: String?, _ deadlineMs: Int64, _ trace: SessionLineTrace) -> Int32 {
        // The pinned request as `queueSessionLine` writes it, then one supervisor tick over it.
        // The seconds are the production function's, handed what `runSendWaitingForTurn`'s own default hands
        // `queueSessionLine`: the fraction of a second left to the wait's deadline.
        let seconds = sessionInputRequestSeconds(waitFor: max(0, Double(deadlineMs) / 1000 - Date().timeIntervalSince1970),
                                                 noQueue: queued.noQueue)
        seenLife = seconds.lifeSeconds; seenWait = seconds.waitSeconds
        let request = SessionInputRequest(epoch: Int(Date().timeIntervalSince1970 * 1000), text: queued.text,
                                          waitSeconds: seconds.waitSeconds, life: seconds.lifeSeconds, pin: queued.pin,
                                          waitTurn: queued.awaitsTurn ? true : nil, deadlineMs: deadlineMs)
        guard (try? writeSessionInputExact(request, sessionKey: "4242", dir: queue))?.result == .written else { return 1 }
        var input = SessionInputState(sessionKey: "4242", servedEpoch: 0, dir: queue)
        // `staleMark`: this line's injection never presses a Return, so its permit holds no lower bound.
        func prompt(_ at: Date) {
            if codex {
                append(codexLine("event_msg", ["type": "task_started", "turn_id": turn], at: at))
                append(codexLine("event_msg", ["type": "item_completed", "thread_id": thread, "turn_id": turn,
                    "item": ["type": "UserMessage", "id": "i1", "content": [["type": "text", "text": queued.text, "text_elements": [Any]()]]]], at: at))
            } else {
                append(claudeLine("user", "R", "D0", at: at, extra: ["message": ["role": "user", "content": queued.text]]))
            }
        }
        if codex {
            _ = applyCodexSessionInput(&input, observer: observer, keyboard: keyboard, launchedAt: launch, terminalReady: true,
                dir: queue, log: log, now: Date(),
                exact: { _ in nil }, gate: gateBox,
                injectExact: { text, current in
                    guard current() else { return .stale }
                    // The relay's Return write (CodexInputRelay.submit asks the permit before it and marks it
                    // done after), then Codex records the prompt.
                    submittedAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 * 1000) / 1000)
                    _ = gateBox.permit?.write(op: .return, bytes: Data([sessionInputReturnByte]),
                                              sink: TtyInjectSink(push: { _ in true }))
                    prompt(Date().addingTimeInterval(offset))
                    sentText = text; typed += 1
                    return .done
                },
                inject: { _ in .failed(EIO, .nothing) },
                confirm: {
                    observer?.poll(home: home.path)
                    let seen = observer?.receivedInput(sentText, after: submittedAt) == true
                    if seen { confirmedTurn = observer?.receivedTurn(sentText, after: submittedAt) }
                    return seen
                },
                confirmedTurn: { confirmedTurn })
        } else {
            _ = applySessionInput(&input, session: .idle, quiet: .quiet, turnEnded: { false }, keyboardIdle: true,
                relaunchPlanned: false, draftSuspected: false, waitingOnPerson: false, stashComposer: false,
                exact: { _ in nil },
                injectExact: { text, draft, current in
                    if staleMark { typed += 1; prompt(Date().addingTimeInterval(offset)); return .done }
                    let result = withoutActuallyEscaping(current) { bound in
                        runSessionInputPlan(sessionInputInjectionPlan(text: text, draft: draft, gap: 0, pause: 0),
                                            sink: TtyInjectSink(push: { _ in true }, bound: bound),
                                            permit: gateBox.permit!, sleep: { _ in })
                    }
                    if result == .done { typed += 1; prompt(Date().addingTimeInterval(offset)) }
                    return result
                },
                gate: gateBox, dir: queue, log: log, now: Date())
        }
        // The turn's own end, written after the receipt as a real turn's would be.
        if codex {
            append(codexLine("event_msg", ["type": "task_complete", "turn_id": turn], at: Date().addingTimeInterval(offset)))
        } else {
            append(claudeLine("assistant", "A1", "R", at: Date(), extra: ["message": ["role": "assistant", "content": [["type": "text", "text": "done"]]]]))
            append(claudeLine("system", "D1", "A1", at: Date(), extra: ["subtype": "turn_duration"]))
        }
        guard var answered = readSessionInputResult(sessionKey: "4242", dir: queue) else { return 1 }
        if strip { answered.waitEvidence = nil }
        tamper?(&answered)
        _ = reportLineEnding(.answered(answered), sessionKey: "4242", trace: trace)
        return 0
    }
    // In a pool of its own: the process lookups under the command leave pipes only a drain frees, and
    // fdleakchecks.swift counts pipes later (twenty-odd runs here outlast the one pool in main.swift).
    let (rc, out, _, _) = autoreleasepool {
        captureSendOutput {
            runSendWaitingForTurn(intent, target: chosen.target, requiredProvider: nil, stateDir: state,
                                  recordPath: { _, _, _, _ in (record.path, "") }, queueLine: queueLine)
        }
    }
    let doc = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any]
    let completion = doc?["completion"] as? [String: Any]
    let target = doc?["target"] as? [String: Any]
    return WaitedRun(doc: doc ?? [:], pinId: intent.pin?.requestId,
                     rc: rc, completion: completion?["state"] as? String, reason: completion?["reason"] as? String,
                     typed: typed, reported: [target?["address"] as? String, target?["bindingId"] as? String],
                     published: [fixture.binding.address, fixture.binding.bindingID], life: seenLife, waitSeconds: seenWait,
                     seenFile: try? String(contentsOf: state.appendingPathComponent("4242.seen-v1"), encoding: .utf8))
}

func runSessionSendReceiptChecks() {
    for (codex, project) in [(false, false), (false, true), (true, false), (true, true)] {
        let name = "\(codex ? "Codex" : "Claude") \(project ? "--project" : "--target")"
        let ok = runWaited(codex: codex, project: project)
        check("\(name): the supervisor's own receipt carries the evidence, and the wait completes with exit 0",
              ok.typed == 1 && ok.rc == 0 && ok.completion == "completed")
        check("\(name): …and the document reports the window that was chosen: its address and binding",
              ok.reported == ok.published && ok.reported.allSatisfy { $0 != nil })
        // S1: the supervisor answered `submitted` after the wait began; the line is whole, and the document is the pin's.
        let transport = ok.doc["transport"] as? [String: Any], receipt = ok.doc["receipt"] as? [String: Any]
        check("\(name): S1 submitted, written whole, request id equals the pin's, receipt \(codex ? "received" : "unconfirmed")",
              transport?["state"] as? String == "submitted" && transport?["written"] as? String == "whole"
                  && ok.doc["requestId"] as? String == ok.pinId && ok.pinId != nil
                  && receipt?["state"] as? String == (codex ? "received" : "unconfirmed")
                  && receipt?["evidence"] as? String == (codex ? "codex_native_prompt" : nil))
        // S8: a wait that ended `completed` is recorded as taking that turn (conversation and turn id); `unconfirmed` is not.
        let taken = (ok.doc["completion"] as? [String: Any])?["turnId"] as? String
        check("\(name): S8 the completed wait's turn is in the look-at file, keyed by the pinned conversation",
              taken != nil && ok.seenFile?.contains("\"U1\"") == true && ok.seenFile?.contains("\"\(taken ?? "-")\"") == true)
        let old = runWaited(codex: codex, project: project, strip: true)
        check("\(name): S8 an unconfirmed wait leaves no look-at file", old.completion == "unconfirmed" && old.seenFile == nil)
        check("\(name): the same turn with a bare .submitted receipt (an older supervisor) is unconfirmed, exit 1",
              old.typed == 1 && old.rc == 1 && old.completion == "unconfirmed" && old.reason == "no_wait_evidence")
        let late = runWaited(codex: codex, project: project, offset: 5)
        check("\(name): the only prompt of the text written 5 s after the Return is not this line's, exit 1",
              late.rc == 1 && late.completion == "unconfirmed" && late.reason == "prompt_after_window")
        let other = runWaited(codex: codex, project: project, tamper: { $0.waitEvidence?.requestId = "another-request" })
        check("\(name): a receipt that names another request is refused, exit 1",
              other.rc == 1 && other.completion == "unconfirmed" && other.reason == "no_wait_evidence")
        let moved = runWaited(codex: codex, project: project, tamper: { $0.waitEvidence?.childPid = 78 })
        check("\(name): a receipt from another child process is refused, exit 1", moved.rc == 1 && moved.completion == "unconfirmed")
        // `--timeout 1`: less than a second is left when the line is queued, and it must still be typed.
        let short = runWaited(codex: codex, project: project, timeout: 1)
        check("\(name): --timeout 1 queues life >= 1 and waitSeconds rounded up, and the line is typed, exit 0",
              (short.life ?? 0) >= 1 && (short.waitSeconds ?? 0) >= 5 && short.typed == 1 && short.rc == 0 && short.completion == "completed")
    }
    let stale = runWaited(codex: false, project: false, staleMark: true)
    check("Claude: a Return mark left by an earlier landing is not this line's: no evidence, exit 1",
          stale.typed == 1 && stale.rc == 1 && stale.reason == "no_wait_evidence")
    let before = runWaited(codex: false, project: false, offset: -5)
    check("Claude: the only prompt of the text written before the Return was typed by someone else, exit 1",
          before.rc == 1 && before.reason == "prompt_before_return")
    let wrongTurn = runWaited(codex: true, project: false, tamper: { $0.waitEvidence?.turnId = "00000000-0000-4000-8000-000000000000" })
    check("Codex: a receipt that confirms another turn than the one that ended is exit 1",
          wrongTurn.rc == 1 && wrongTurn.reason == "turn_id_mismatch")
    let noTurn = runWaited(codex: true, project: false, tamper: { $0.waitEvidence?.turnId = nil })
    check("Codex: a receipt without the confirmed native turn is exit 1", noTurn.rc == 1 && noTurn.reason == "no_wait_evidence")

    let fractional = sessionInputRequestSeconds(waitFor: 0.4, noQueue: true)
    let whole = sessionInputRequestSeconds(waitFor: 5, noQueue: true)
    let none = sessionInputRequestSeconds(waitFor: 0, noQueue: true)
    let plain = sessionInputRequestSeconds(waitFor: nil, noQueue: false)
    check("request seconds round up: 0.4 s is life 1 and wait 5, whole seconds are unchanged, 0 stays 0, a plain send keeps the grace",
          fractional.lifeSeconds == 1 && fractional.waitSeconds == 5 && whole.lifeSeconds == 5 && whole.waitSeconds == 9
              && none.lifeSeconds == 0 && none.waitSeconds == 4 && plain.lifeSeconds == nil
              && plain.waitSeconds == Int(sessionInputGraceSeconds))

    // Which release row the receipt names, and when no evidence is written at all.
    check("the release row is the one the hold table used",
          sessionInputReleasedBy(codex: false, state: .idle, turnEnded: false) == "claudeQuietComposer"
              && sessionInputReleasedBy(codex: false, state: .blocked, turnEnded: false) == "claudeQuietComposer"
              && sessionInputReleasedBy(codex: false, state: .working, turnEnded: true) == "claudeStopSettled"
              && sessionInputReleasedBy(codex: false, state: .working, turnEnded: false) == "claudeQuietWithSubagents"
              && sessionInputReleasedBy(codex: true, state: .idle, turnEnded: false) == "codexObserverIdle")
    let pin = SessionInputPin(FfiSendPin(requestId: "r", address: "t1", provider: "claude", supervisorPid: 1, supervisorStart: "1",
                                         childPid: 2, childStart: "3", conversationId: nil, bindingId: "b", deadlineMs: 0))
    let waitRequest = SessionInputRequest(epoch: 1, text: "x", pin: pin, waitTurn: true)
    check("evidence needs a pinned wait request, an observed Return and, on Codex, the confirmed turn",
          sessionWaitEvidence(for: waitRequest, releasedBy: "claudeQuietComposer", returnAtMs: 1, turnId: nil, codex: false) != nil
              && sessionWaitEvidence(for: waitRequest, releasedBy: "claudeQuietComposer", returnAtMs: nil, turnId: nil, codex: false) == nil
              && sessionWaitEvidence(for: waitRequest, releasedBy: "codexObserverIdle", returnAtMs: 1, turnId: nil, codex: true) == nil
              && sessionWaitEvidence(for: SessionInputRequest(epoch: 1, text: "x", pin: pin), releasedBy: "claudeQuietComposer",
                                     returnAtMs: 1, turnId: nil, codex: false) == nil
              && sessionWaitEvidence(for: SessionInputRequest(epoch: 1, text: "x", waitTurn: true), releasedBy: "claudeQuietComposer",
                                     returnAtMs: 1, turnId: nil, codex: false) == nil)
    let supervisors = [supervisorAllFiles(), (try? String(contentsOfFile: "TallyCLI/CodexSupervisor.swift", encoding: .utf8)) ?? ""]
    check("both supervisors hand the tick the wall clock the write deadline is judged on",
          supervisors.allSatisfy { $0.contains("clock: Date.init") })
    let relay = (try? String(contentsOfFile: "TallyCLI/CodexInputRelay.swift", encoding: .utf8)) ?? ""
    let writes = (try? String(contentsOfFile: "TallyCLI/CodexSubmitWrites.swift", encoding: .utf8)) ?? ""
    check("the Codex Return is written only through the permit, which reads the lower bound before the write and publishes it after, never by the relay",
          writes.contains("permit.write(op: .return") && !relay.contains("beginReturn") && !relay.contains("returnDone")
              && !relay.contains("sessionReturnMark"))
}
