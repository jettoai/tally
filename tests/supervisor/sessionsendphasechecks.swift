import Foundation

// `tally send --wait` ending `timed_out`: the JSON's `completion.phase` comes from the window's own
// state record (its `card` and `childPid`), which the CLI reads before every poll and hands to the
// Rust wait (`noteWindow`). What phase MEANS is asserted in rust/crates/session-send/tests/wait_phase.rs;
// this suite runs the shipped command with the real Rust wait, and replaces only the queueing (a
// stub writes the answered receipt and the provider's records) and the state-record read.

private let phaseStamp: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

private func phaseLine(_ object: [String: Any]) -> String {
    String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self) + "\n"
}

private func claudeRecord(_ type: String, _ uuid: String, _ parent: String?, at: Date, extra: [String: Any]) -> String {
    var o: [String: Any] = ["type": type, "uuid": uuid, "parentUuid": parent ?? NSNull(), "isSidechain": false,
                            "sessionId": "s1", "timestamp": phaseStamp.string(from: at)]
    o.merge(extra) { $1 }
    return phaseLine(o)
}

private func codexRecord(_ type: String, _ payload: [String: Any], at: Date) -> String {
    phaseLine(["type": type, "payload": payload, "timestamp": phaseStamp.string(from: at)])
}

/// What one run of the shipped command printed.
private struct PhaseRun {
    var rc: Int32
    var state: String?
    var phase: String?
    var blockedOn: String?
    var resultText: [String: Any]?
}

/// A typed `--wait 1` whose turn opens and never closes; `window` is what the state record reads as.
///
/// With `answer` the turn instead closes after writing it, and the run asks for `--result-text`.
private func runTimedOut(codex: Bool, window: SessionStateRecord?, answer: String? = nil) -> PhaseRun {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tally-waitphase-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let record = root.appendingPathComponent("record.jsonl")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let old = Date().addingTimeInterval(-60)
    let history: String
    if codex {
        history = codexRecord("session_meta", ["id": "thread-1", "session_id": "thread-1", "source": "cli"], at: old)
            + codexRecord("event_msg", ["type": "task_started", "turn_id": "S0"], at: old)
            + codexRecord("event_msg", ["type": "task_complete", "turn_id": "S0"], at: old)
    } else {
        history = claudeRecord("user", "P0", nil, at: old, extra: ["message": ["role": "user", "content": "first"]])
            + claudeRecord("assistant", "A0", "P0", at: old, extra: ["message": ["role": "assistant", "content": [["type": "text", "text": "ok"]]]])
            + claudeRecord("system", "D0", "A0", at: old, extra: ["subtype": "turn_duration"])
    }
    try? history.write(to: record, atomically: true, encoding: .utf8)
    let fixture = resolverFixture(dir: root, supervisor: 4242, child: 77, provider: codex ? "codex" : "claude")
    guard var intent = resolvedIntent(SessionSendIntent(text: "do it", target: fixture.row.address, json: true, waitSeconds: 1),
                                      fixture: fixture, dir: root)?.intent else { fatalError("fixture window did not resolve") }
    intent.resultText = answer != nil
    func queueLine(_ queued: SessionSendIntent, _ required: String?, _ deadlineMs: Int64, _ trace: SessionLineTrace) -> Int32 {
        let at = Date().addingTimeInterval(0.05)
        let more: String
        if codex {
            more = codexRecord("event_msg", ["type": "task_started", "turn_id": "T"], at: at)
                + codexRecord("event_msg", ["type": "item_completed", "thread_id": "thread-1", "turn_id": "T",
                    "item": ["type": "UserMessage", "id": "i1", "content": [["type": "text", "text": queued.text, "text_elements": [Any]()]]]], at: at)
                + (answer.map { codexRecord("event_msg", ["type": "task_complete", "turn_id": "T", "last_agent_message": $0], at: at) } ?? "")
        } else {
            more = claudeRecord("user", "R", "D0", at: at, extra: ["message": ["role": "user", "content": queued.text]])
                + claudeRecord("assistant", "T1", "R", at: at, extra: ["message": ["role": "assistant", "stop_reason": "tool_use",
                    "content": [["type": answer == nil ? "tool_use" : "text", "id": "tu1", "name": "Bash", "input": [String: Any](),
                                 "text": answer ?? ""]]]])
                + (answer == nil ? "" : claudeRecord("system", "D1", "R", at: at, extra: ["subtype": "turn_duration"]))
        }
        guard let h = try? FileHandle(forWritingTo: record) else { return 1 }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data(more.utf8))
        var answered = SessionInputResult(epoch: 0, outcome: "submitted")
        answered.waitEvidence = SessionWaitEvidence(requestId: queued.pin?.requestId ?? "req-phase", childPid: 77, childStart: "S77",
                                                    releasedBy: codex ? "codexObserverIdle" : "claudeQuietComposer",
                                                    returnAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                                                    turnId: codex ? "T" : nil)
        _ = reportLineEnding(.answered(answered), sessionKey: "4242", trace: trace)
        return 0
    }
    let (rc, out, _, _) = autoreleasepool {
        captureSendOutput {
            runSendWaitingForTurn(intent, target: nil, requiredProvider: nil, stateDir: root,
                                  recordPath: { _, _, _, _ in (record.path, "") }, queueLine: queueLine,
                                  windowState: { _, _ in window }, supervisorIsAlive: { _ in true })
        }
    }
    let doc = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any]
    let completion = doc?["completion"] as? [String: Any]
    return PhaseRun(rc: rc, state: completion?["state"] as? String, phase: completion?["phase"] as? String,
                    blockedOn: completion?["blockedOn"] as? String, resultText: completion?["resultText"] as? [String: Any])
}

private func card(_ key: String?, child: Int?) -> SessionStateRecord {
    SessionStateRecord(state: "blocked", since: Date(), updatedAt: Date(), childPid: child, card: key)
}

/// A `--wait --json` line that ended as `queue` says (it fills the trace and returns the exit code): the
/// document the shipped entry prints for it.
func runQueuedWaitJson(queue: @escaping (SessionLineTrace) -> Int32) -> (rc: Int32, doc: [String: Any]?) {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tally-waitfailed-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let record = root.appendingPathComponent("record.jsonl")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let old = Date().addingTimeInterval(-60)
    let history = claudeRecord("user", "P0", nil, at: old, extra: ["message": ["role": "user", "content": "first"]])
        + claudeRecord("assistant", "A0", "P0", at: old, extra: ["message": ["role": "assistant", "content": [["type": "text", "text": "ok"]]]])
        + claudeRecord("system", "D0", "A0", at: old, extra: ["subtype": "turn_duration"])
    try? history.write(to: record, atomically: true, encoding: .utf8)
    let fixture = resolverFixture(dir: root, supervisor: 4242, child: 77, provider: "claude")
    guard let intent = resolvedIntent(SessionSendIntent(text: "do it", target: fixture.row.address, json: true, waitSeconds: 1),
                                      fixture: fixture, dir: root)?.intent else { fatalError("fixture window did not resolve") }
    let (rc, out, _, _) = autoreleasepool {
        captureSendOutput {
            runSendWaitingForTurn(intent, target: nil, requiredProvider: nil, stateDir: root,
                                  recordPath: { _, _, _, _ in (record.path, "") },
                                  queueLine: { _, _, _, trace in queue(trace) },
                                  windowState: { _, _ in nil }, supervisorIsAlive: { _ in true })
        }
    }
    return (rc, (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any])
}

/// A `--wait --json` line whose write the terminal refused (`failed-tty`) after the answer was given, with or
/// without the supervisor's `writeMayHaveOccurred`: the document the shipped entry prints for it.
private func runFailedTTYWait(mayHaveWritten: Bool, written: String? = nil)
    -> (rc: Int32, transport: String?, receipt: String?, hasError: Bool, written: String?) {
    let run = runQueuedWaitJson { trace in
        var answered = SessionInputResult(epoch: 0, outcome: "failed-tty", detail: "errno 5")
        answered.writeMayHaveOccurred = mayHaveWritten ? true : nil
        answered.written = written
        return reportLineEnding(.answered(answered), sessionKey: "4242", trace: trace)
    }
    let transport = run.doc?["transport"] as? [String: Any]
    return (run.rc, transport?["state"] as? String, (run.doc?["receipt"] as? [String: Any])?["state"] as? String,
            !(run.doc?["error"] is NSNull), transport?["written"] as? String)
}

func runSessionSendPhaseChecks() {
    let partial = runFailedTTYWait(mayHaveWritten: true)
    check("--wait --json: a failed-tty line the terminal may hold part of is sent and unconfirmed, not not_sent (exit 3 kept)",
          partial.rc == 3 && partial.transport == "failed-tty" && partial.receipt == "unconfirmed" && partial.hasError
              && partial.written == "partial")
    let clean = runFailedTTYWait(mayHaveWritten: false, written: "nothing")
    check("--wait --json CONTROL: a failed-tty line the supervisor says wrote nothing stays not_sent with its error",
          clean.rc == 3 && clean.transport == "not_sent" && clean.receipt == "none" && clean.hasError && clean.written == "nothing")
    let oldSupervisor = runFailedTTYWait(mayHaveWritten: false)
    check("--wait --json: a failed-tty line from a supervisor that predates `written`, with no flag, is unknown and unconfirmed",
          oldSupervisor.rc == 3 && oldSupervisor.transport == "unconfirmed" && oldSupervisor.written == "unknown"
              && oldSupervisor.receipt == "unconfirmed")
    for codex in [false, true] {
        let name = codex ? "Codex" : "Claude"
        let blocked = runTimedOut(codex: codex, window: card("permission", child: 77))
        check("\(name): a confirmed permission dialog on the pinned child at the deadline prints phase blocked, blockedOn permission, exit 124",
              blocked.rc == 124 && blocked.state == "timed_out" && blocked.phase == "blocked" && blocked.blockedOn == "permission")
        let asking = runTimedOut(codex: codex, window: card("question", child: 77))
        check("\(name): a question dialog says blockedOn question", asking.phase == "blocked" && asking.blockedOn == "question")
        let silent = runTimedOut(codex: codex, window: card("idleReady", child: 77))
        check("\(name): a quiet window with no dialog card is running, never blocked",
              silent.rc == 124 && silent.phase == "running" && silent.blockedOn == nil)
        let unread = runTimedOut(codex: codex, window: nil)
        check("\(name): a state record that cannot be read is running, never blocked", unread.phase == "running" && unread.blockedOn == nil)
        let other = runTimedOut(codex: codex, window: card("permission", child: 78))
        check("\(name): a dialog on another child process is not this window's", other.phase == "running" && other.blockedOn == nil)
    }
    for codex in [false, true] {
        let name = codex ? "Codex" : "Claude"
        let done = runTimedOut(codex: codex, window: nil, answer: "the answer")
        check("\(name): --result-text on a completed wait prints the turn's own answer and where it came from, exit 0",
              done.rc == 0 && done.state == "completed" && done.phase == nil
                  && done.resultText?["text"] as? String == "the answer"
                  && done.resultText?["source"] as? String == (codex ? "codex_rollout" : "claude_transcript")
                  && done.resultText?["truncated"] as? Bool == false)
    }
    check("--result-text is accepted only beside --wait, once",
          sessionSendIntent(["--target", "t3", "--wait", "--result-text", "hi"])?.resultText == true
              && sessionSendIntent(["--target", "t3", "--result-text", "hi"]) == nil
              && sessionSendIntent(["--wait", "--result-text", "--result-text", "hi"]) == nil
              && sessionSendIntent(["--target", "t3", "--wait", "hi"])?.resultText == false)
    let source = (try? String(contentsOfFile: "TallyCLI/SessionSendTurnWait.swift", encoding: .utf8)) ?? ""
    // The order (window handed over, then the record's verdict, then the supervisor's absence) is the Rust
    // loop's, asserted in rust/crates/session-send/tests/wait_run.rs; the CLI only has to hand the loop over.
    check("the typed wait's loop is Rust's: the CLI neither polls nor reads the window between polls itself",
          source.contains("wait.awaitTyped(pin: pin.ffi") && !source.contains("wait.poll()") && !source.contains("wait.noteWindow("))
}

/// W6 and the no-queue grace: what a composer-only wait does with a dialog reading, and which instant
/// ends the write.
func runDialogReadingChecks() {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tally-w6-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    // W6: BOTH dialog readings refuse before a byte, through the real tick, and the waiting entry says so.
    for (label, possible, open, said) in [("a dialog that may be open", true, false, "cannot be ruled out"),
                                          ("a dialog known to be open", true, true, "a dialog is open")] {
        let queue = root.appendingPathComponent(label.replacingOccurrences(of: " ", with: "-"))
        try? FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let pinned = SessionInputPin(FfiSendPin(requestId: "w6-\(possible)-\(open)", address: "t1", provider: "claude",
                                                supervisorPid: 4242, supervisorStart: "S", childPid: 77, childStart: "S77",
                                                conversationId: nil, bindingId: "b", deadlineMs: now + 60_000))
        let asked = SessionInputRequest(epoch: Int(now), text: "do it", waitSeconds: 5, life: 5, composerOnly: true,
                                        pin: pinned, deadlineMs: now + 5000)
        _ = try? writeSessionInputExact(asked, sessionKey: "4242", dir: queue)
        var input = SessionInputState(sessionKey: "4242", servedEpoch: 0, dir: queue)
        var writers = 0
        _ = applySessionInput(&input, session: .idle, quiet: .quiet, turnEnded: { true }, keyboardIdle: true,
                              relaunchPlanned: false, draftSuspected: false, waitingOnPerson: open,
                              composerOnlyDialog: possible, exact: { _ in nil },
                              injectExact: { _, _, _ in writers += 1; return .done },
                              dir: queue, log: queue.appendingPathComponent("input.log"), now: Date())
        let answer = readSessionInputExactResult(sessionKey: "4242", request: asked, dir: queue)
        check("W6: \(label) refuses a composer-only line before one byte is written (writer 0, refused-dialog, its own detail)",
              writers == 0 && answer?.outcome == "refused-dialog" && answer?.detail?.contains(said) == true)
        guard let answer else { continue }
        let waited = runQueuedWaitJson { trace in
            reportLineEnding(.answered(answer), sessionKey: "4242", trace: trace)
        }
        let transport = waited.doc?["transport"] as? [String: Any]
        let error = waited.doc?["error"] as? [String: Any]
        check("W6: \(label): the waiting entry ends 6 with error.kind dialog_open, not_sent, nothing written, receipt none, the tick's own sentence",
              waited.rc == 6 && error?["kind"] as? String == "dialog_open"
                  && transport?["state"] as? String == "not_sent" && transport?["written"] as? String == "nothing"
                  && (waited.doc?["receipt"] as? [String: Any])?["state"] as? String == "none"
                  && (error?["message"] as? String)?.contains(said) == true)
    }
    // A line refused before anything was written ends a waiting send with its KIND's own exit code, not the queueing's.
    for (kind, queueCode, ends) in [(FfiSendError.unsupportedTransport, Int32(7), Int32(3)), (.dialogOpen, 6, 6), (.staleTarget, 4, 4)] {
        let ended = runQueuedWaitJson { trace in refuseLine(trace, kind, "refused before a write", exitCode: queueCode) }
        let error = ended.doc?["error"] as? [String: Any]
        check("a wait whose line was refused as \(kind) ends \(ends) and says so in the document (queueing returned \(queueCode))",
              ended.rc == ends && error?["message"] as? String == "refused before a write"
                  && (ended.doc?["transport"] as? [String: Any])?["written"] as? String == "nothing")
    }
    // no_queue_grace_only_extends_reply_collection: the grace past a `--no-queue` line's life is how long its
    // reply is collected, never how long it may be written. Numbers are 5 s of life, 4 s of grace, 1_000_000 ms epoch.
    let seconds = sessionInputRequestSeconds(waitFor: 5, noQueue: true)
    check("no_queue_grace: the reply is collected for 9 s (life 5 + grace 4) and the request carries life 5",
          seconds.waitSeconds == 9 && seconds.lifeSeconds == 5 && seconds.wait == 9)
    let carried = SessionInputRequest(epoch: 1_000_000, text: "x", waitSeconds: seconds.waitSeconds, life: seconds.lifeSeconds)
    check("no_queue_grace: reply collection runs to 1_009_000 but the last instant a byte may be written is 1_005_000",
          Int64(carried.epoch) + Int64(carried.waitSeconds ?? 0) * 1000 == 1_009_000 && sessionInputWriteDeadlineMs(carried) == 1_005_000)
    var earlier = carried
    earlier.deadlineMs = 1_003_000
    check("no_queue_grace: a caller's own earlier deadline (1_003_000) wins over the life",
          sessionInputWriteDeadlineMs(earlier) == 1_003_000)
}
