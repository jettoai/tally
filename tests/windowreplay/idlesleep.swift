import Foundation

// IDLE-SLEEP EVIDENCE (idle-sleep pack A), through the real Rust library: the child stamp on hook log
// lines, the conversation clock read off a transcript, and the decision end to end. Everything laid down
// here is synthetic (no conversation text); expected values are written out by hand.

private func iso(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: date)
}

private func transcriptLine(_ type: String, _ at: Date, _ extra: [String: Any] = [:]) -> String {
    var object: [String: Any] = ["type": type, "timestamp": iso(at), "isSidechain": false]
    extra.forEach { object[$0.key] = $0.value }
    return String(data: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8)!
}

private func prompt(_ at: Date) -> String {
    transcriptLine("user", at, ["origin": ["kind": "human"], "message": ["content": "x"]])
}

private func reply(_ at: Date) -> String {
    transcriptLine("assistant", at, ["message": ["content": [["type": "text", "text": "x"]]]])
}

private func notification(_ at: Date) -> String {
    transcriptLine("user", at, ["origin": ["kind": "task-notification"], "message": ["content": "x"]])
}

private func append(_ text: String, to file: URL) {
    if let handle = try? FileHandle(forWritingTo: file) {
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8))
        try? handle.close()
    } else {
        try! Data(text.utf8).write(to: file)
    }
}

func idleSleepChecks(root: URL) {
    let dir = root.appendingPathComponent("idlesleep")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let now = Date(timeIntervalSince1970: 1_796_648_400 + 40 * 3600)
    let typed = now.addingTimeInterval(-30 * 3600)

    // The child stamp: written, found by the ancestor walk, and absent when the walk cannot reach the supervisor.
    let payload: [String: Any] = ["hook_event_name": "Stop", "background_tasks": []]
    let stamped = hookEventLogLine(payload, registered: nil, at: now, child: (pid: 4242, startMicros: 1_796_648_400_000_001))!
    let plain = hookEventLogLine(payload, registered: nil, at: now)!
    check("hook line: stamped with the child pid and start", stamped.contains("\"child_pid\":4242") && stamped.contains("\"child_start\":\"1796648400000001\""))
    check("hook line: no child, no stamp", !plain.contains("child_pid") && !plain.contains("child_start"))
    let table: [pid_t: (parent: pid_t, startMicros: Int64)] = [30: (20, 3), 20: (10, 2), 10: (1, 1), 77: (77, 5), 5: (4, 9)]
    check("stamp walk: the ancestor whose parent is the supervisor",
          supervisedChildStamp(supervisor: 10, from: 30, identity: { table[$0] }).map { [Int($0.pid), Int($0.startMicros)] } == [20, 2])
    check("stamp walk: the hook's own parent counts", supervisedChildStamp(supervisor: 20, from: 30, identity: { table[$0] })?.pid == 30)
    check("stamp walk: never reaching the supervisor is no stamp", supervisedChildStamp(supervisor: 99, from: 30, identity: { table[$0] }) == nil)
    check("stamp walk: a process the machine will not describe is no stamp", supervisedChildStamp(supervisor: 10, from: 31, identity: { table[$0] }) == nil)
    check("stamp walk: a self-parent loop ends", supervisedChildStamp(supervisor: 10, from: 77, identity: { table[$0] }) == nil)
    let sleeper = Process()
    sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
    sleeper.arguments = ["20"]
    try! sleeper.run()
    defer { sleeper.terminate() }
    let live = processIdentity(sleeper.processIdentifier).map { (parent: $0.parent, startMicros: $0.startedAt) }
    let found = supervisedChildStamp(supervisor: getpid(), from: sleeper.processIdentifier)
    check("stamp walk: a real child of this process is found with its kernel start time",
          live != nil && found?.pid == sleeper.processIdentifier && found?.startMicros == live?.startMicros
              && (live?.startMicros ?? 0) > 1_700_000_000_000_000)

    // The conversation clock off a transcript.
    let reader = ConversationReader()
    let file = dir.appendingPathComponent("t.jsonl")
    check("clock: a missing file is unreadable, not old", reader.read(file) == ConversationReading(at: nil, readable: false))
    append(prompt(typed) + "\n" + reply(typed.addingTimeInterval(60)) + "\n" + notification(now.addingTimeInterval(-3600)) + "\n"
           + reply(now.addingTimeInterval(-3500)) + "\n", to: file)
    let read = reader.read(file)
    check("clock: the file was just written, yet the clock is the last typed turn (30h - 1m ago), not the modification time",
          read.readable && read.at == typed.addingTimeInterval(60))
    append(prompt(now.addingTimeInterval(-600)), to: file)
    check("clock: a prompt still being written (no newline yet) is not read", reader.read(file).at == typed.addingTimeInterval(60))
    append("\n", to: file)
    check("clock: finished, it moves the clock", reader.read(file).at == now.addingTimeInterval(-600))
    let silent = dir.appendingPathComponent("silent.jsonl")
    append(notification(typed) + "\n" + reply(typed) + "\n", to: silent)
    check("clock: no typed prompt in the file is unproven, not zero", ConversationReader().read(silent) == ConversationReading(at: nil, readable: true))
    // A backlog bigger than one read: until the reader has caught up its clock may be older than the truth, so it says nothing.
    let lag = dir.appendingPathComponent("lag.jsonl")
    append(prompt(typed) + "\n", to: lag)
    let catching = ConversationReader()
    _ = catching.read(lag)
    var backlog = ""
    let stuff = transcriptLine("user", typed, ["toolUseResult": [:], "message": ["content": [["type": "tool_result", "content": String(repeating: "z", count: 180)]]]])
    for _ in 0..<25_000 { backlog += stuff + "\n" }
    append(backlog + prompt(now.addingTimeInterval(-600)) + "\n", to: lag)
    let behind = catching.read(lag)
    var caught = behind
    for _ in 0..<6 where !caught.readable { caught = catching.read(lag) }
    check("clock: 5 MB behind, the reader says nothing rather than something old", behind == ConversationReading(at: nil, readable: false))
    check("clock: and once caught up it has the newest prompt", caught.readable && caught.at == now.addingTimeInterval(-600))
    // One line longer than twice the 4 MB a call reads, its end not written yet: the clock says nothing
    // (it cannot know what lies past the line), and once the end and a newer prompt land it catches up.
    let wide = dir.appendingPathComponent("wide.jsonl")
    append(prompt(typed) + "\n", to: wide)
    let widening = ConversationReader()
    _ = widening.read(wide)
    append(transcriptLine("assistant", typed, ["blob": String(repeating: "q", count: 8_000_000)]), to: wide)
    let unfinished = widening.read(wide)
    append("\n" + prompt(now.addingTimeInterval(-600)) + "\n", to: wide)
    var finished = widening.read(wide)
    for _ in 0..<6 where !finished.readable { finished = widening.read(wide) }
    check("clock: a long unfinished line defers, not the old prompt", unfinished == ConversationReading(at: nil, readable: false))
    check("clock: a long unfinished line's completion lets the reader catch up",
          finished.readable && finished.at == now.addingTimeInterval(-600))
    // A prompt far from the end: the first block (1 MB) misses it, the walk widens until it is in view.
    let big = dir.appendingPathComponent("big.jsonl")
    var body = prompt(typed) + "\n"
    let filler = transcriptLine("user", typed, ["toolUseResult": [:], "message": ["content": [["type": "tool_result", "content": String(repeating: "y", count: 180)]]]])
    for _ in 0..<9000 { body += filler + "\n" }
    append(body, to: big)
    check("clock: the walk back finds a prompt more than 1 MB from the end",
          ConversationReader().read(big).at == typed && (try? big.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0 > 1 << 20)

    // The decision end to end: a window whose roll call proved zero, asked through IdleSleepEvidence.
    let state = dir.appendingPathComponent("state")
    let config = dir.appendingPathComponent("cfg")
    try! FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: config.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    let child = 4242
    let start = "1796648400000000"
    let stop = hookEventLogLine(payload, registered: nil, at: now.addingTimeInterval(-5),
                                child: (pid: pid_t(child), startMicros: Int64(start)!))!
    appendHookEventLog(stop, pid: "9000", dir: state)
    let judge = ClaudeWindowJudge()
    _ = judge.observe(ClaudeWindowJudge.Reading(
        supervisorPid: "9000", childPid: child, childStart: start, conversationID: "sid", configHome: config,
        now: now.addingTimeInterval(-1), registry: ClaudeRegistryReading(status: "idle", waitingFor: nil, statusUpdatedAt: nil, version: "2.1.337"),
        notice: nil, loginRequiredAt: nil, loginLastFailedAt: nil, openQuestionSince: nil, stateDir: state, transcript: nil))
    let evidence = IdleSleepEvidence(judge: judge)
    let readings = IdleSleepReadings(
        now: now, policy: IdleSleepPolicy(enabled: true, lineHours: 12, mainHours: 24, excludePM: true), windowClass: .line,
        pmWindow: .clear, childPid: child, childStart: start, sessionID: "sid", identity: .clear, transcriptQuiet: true,
        transcriptModifiedAt: now, descendants: .clear, keyboard: .clear, draft: .clear, pendingAction: .clear)
    var old = dir.appendingPathComponent("old.jsonl")
    append(prompt(typed) + "\n", to: old)
    guard case .eligible(let token) = evidence.decide(readings, transcript: old) else {
        check("decision: an idle window nobody has talked to for 30 hours may sleep (got \(evidence.decide(readings, transcript: old)))", false)
        return
    }
    check("decision: eligible, token names the child and the session", token.childPid == 4242 && token.sessionId == "sid" && token.childStart == start)
    check("decision: the confirm before signalling holds for the same window", evidence.confirm(token, readings: readings, transcript: old))
    var moved = readings
    moved.childStart = "1796648400000009"
    check("decision: another child start is a deferral, never a sleep",
          evidence.decide(moved, transcript: old) == .deferred(reason: "verdict_of_another_window"))
    check("decision: ...and cancels the confirm", !evidence.confirm(token, readings: moved, transcript: old))
    var typing = readings
    typing.keyboard = .blocked
    check("decision: a key pressed lately refuses", evidence.decide(typing, transcript: old) == .refused(reason: "keyboard"))
    var unsure = readings
    unsure.draft = .unknown
    check("decision: a draft nobody could read defers", evidence.decide(unsure, transcript: old) == .deferred(reason: "draft"))
    check("decision: no transcript, no conversation instant, is a deferral", evidence.decide(readings, transcript: nil) == .deferred(reason: "conversation_clock"))
    old = dir.appendingPathComponent("recent.jsonl")
    append(prompt(now.addingTimeInterval(-3600)) + "\n", to: old)
    check("decision: an hour since the last prompt stays awake", evidence.decide(readings, transcript: old) == .refused(reason: "age_below_threshold"))
}
