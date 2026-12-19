import Foundation

// Replays one captured window (tests/windowreplay/fixtures/*.json) through the REAL tick, the same
// `syncSessionState` the supervisor runs every 2 seconds, against files this rig lays down in a temp
// directory: a transcript, the user notice, Claude Code's session registry.
//
// THE CLOCK. `TranscriptWatcher` reads `Date()` for mtime ages, so the rig does not fake time; it
// lays every artefact down at `now + offset` (offsets in a fixture are seconds relative to the
// capture instant, so past events are negative) and ticks with `now` as the tick clock. Replaying
// the same fixture therefore always shows the same ages, whenever it runs.

/// What one replay of a window produced: the three outputs the design sheet (§5) asserts on.
struct ReplayOutput: Equatable {
    /// How many background tasks the judge published, when it could stand behind a number.
    var backgroundCount: Int?
    /// The card label the judge published for the window, in the design sheet's words (§1 table).
    var card: String
    /// The board word (`SupervisedState` raw value).
    var state: String
    /// `hard` when the tick says a person is being waited for, nil otherwise (`SessionTick.wait`).
    var wait: String?
    /// What the movers that restart a child read (`SessionTick.waitingOnPerson`).
    var waitingOnPerson: Bool
    /// `quiet` / `subagentsWriting` / `busy`.
    var quiet: String
    /// Wait events the tick emitted, as `<event kind> <request kind>/<confidence>`.
    var events: [String]
}

final class ReplayRig {
    let now = Date()
    let child: Int
    let pid = "70001"
    let dir: URL
    let state: URL
    let file: URL
    let fixture: [String: Any]
    var watcher: TranscriptWatcher
    var tracker = SessionWaitTracker()
    var writer = SessionStateWriter()

    init(root: URL, fixture: [String: Any]) {
        self.fixture = fixture
        let source = fixture["source"] as! [String: Any]
        child = source["childPid"] as! Int
        dir = root.appendingPathComponent(fixture["id"] as! String)
        let projects = dir.appendingPathComponent("cfg/projects/p")
        state = dir.appendingPathComponent("state")
        for sub in [projects, state, dir.appendingPathComponent("cfg/sessions")] {
            try! FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        }
        file = projects.appendingPathComponent("session.jsonl")
        watcher = TranscriptWatcher(projectDir: projects, file: file, since: now.addingTimeInterval(-600))
        watcher.auditLog = dir.appendingPathComponent("audit.log")
        layDownTranscript()
        layDownRegistry()
        layDownNotice()
        layDownHookLog()
    }

    private func at(_ offset: Double) -> Date { now.addingTimeInterval(offset) }

    private func stamp(_ offset: Double) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: at(offset))
    }

    private func layDownTranscript() {
        let transcript = fixture["transcript"] as! [String: Any]
        var lines: [String] = []
        for event in transcript["events"] as! [[String: Any]] {
            var line: [String: Any] = ["type": event["type"]!, "uuid": event["uuid"]!,
                                       "isSidechain": !(event["main"] as! Bool),
                                       "timestamp": stamp(event["t"] as! Double)]
            line["parentUuid"] = event["parent"] ?? NSNull()
            for key in ["subtype", "level", "promptSource", "message"] { line[key] = event[key] }
            if let origin = event["origin"] { line["origin"] = ["kind": origin] }
            lines.append(String(data: try! JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]),
                                encoding: .utf8)!)
        }
        try! Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        try! FileManager.default.setAttributes([.modificationDate: at(transcript["mtime"] as! Double)],
                                               ofItemAtPath: file.path)
    }

    private func layDownRegistry() {
        let reg = fixture["registry"] as! [String: Any]
        var object: [String: Any] = ["pid": child, "status": reg["status"]!, "version": reg["version"]!]
        if let waitingFor = reg["waitingFor"] as? String { object["waitingFor"] = waitingFor }
        if let updated = reg["statusUpdatedAt"] as? Double {
            object["statusUpdatedAt"] = Int((at(updated).timeIntervalSince1970 * 1000).rounded())
        }
        let url = dir.appendingPathComponent("cfg/sessions/\(child).json")
        try! JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    /// The turn end's roll call the fixture recorded: `hookAgents.background` tasks, counted without ids
    /// (the fixtures are de-identified), arriving a second before the capture.
    private func layDownHookLog() {
        let count = ((fixture["hookAgents"] as! [String: Any])["background"] as? Int) ?? 0
        guard count > 0 else { return }
        let payload: [String: Any] = ["hook_event_name": "Stop",
                                      "background_tasks": Array(repeating: ["type": "shell"], count: count)]
        let line = try! JSONSerialization.data(withJSONObject: ["at": at(-1).timeIntervalSince1970, "payload": payload])
        appendHookEventLog(String(data: line, encoding: .utf8)!, pid: pid, dir: state)
    }

    private func layDownNotice() {
        guard let notice = fixture["notice"] as? [String: Any] else { return }
        writeUserNotice(UserNotice(message: "Claude is waiting for your input", at: at(notice["t"] as! Double),
                                   type: notice["type"] as? String), pid: pid, dir: state)
    }

    /// One tick at `offset` seconds past the capture instant, and what it decided and emitted.
    func tick(offset: TimeInterval = 0) -> ReplayOutput {
        _ = watcher.sawCapHit()
        var emitted: [SessionWaitEvent] = []
        let result = syncSessionState(&writer, pid: pid, project: PickProject(name: "p", path: file.path),
                                      accountID: "claude:.claude", childPid: child, model: nil,
                                      supervisorVersion: nil, watcher: &watcher, keyboardBurstAt: nil,
                                      tracker: &tracker, dir: state, now: at(offset),
                                      loginRenewedRoot: dir.appendingPathComponent("login-renewed"),
                                      // The captured child pids are not live processes: no start time to fence on.
                                      childStart: { _ in nil },
                                      emit: { emitted += $0 })
        let quiet: String
        switch result.quiet {
        case .quiet: quiet = "quiet"
        case .subagentsWriting: quiet = "subagentsWriting"
        case .busy: quiet = "busy"
        }
        return ReplayOutput(
            backgroundCount: readSessionState(pid: pid, dir: state)?.backgroundCount,
            card: cardLabel(readSessionState(pid: pid, dir: state)?.card),
            state: result.state.rawValue, wait: result.wait.map { $0 == .hard ? "hard" : "soft" },
            waitingOnPerson: result.waitingOnPerson, quiet: quiet,
            events: emitted.map { "\($0.kind) \($0.request?.kind ?? "-")/\($0.request?.confidence ?? "-")" })
    }
}

/// Card labels of the design sheet (§1 table), from the key a supervisor publishes in its state record.
func cardLabel(_ key: String?) -> String {
    switch key {
    case "permission": return "權限框"
    case "question": return "待答"
    case "loginFailed": return "登入失效"
    case "runningWithBackground": return "跑中含背景"
    case "running": return "跑中"
    case "idleReady": return "閒置可接話"
    default: return "未知"
    }
}
