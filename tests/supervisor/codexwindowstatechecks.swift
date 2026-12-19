import Foundation

// The Codex window judge's Swift side: the relay's output tap and the observer's rollout tap both
// reach the Rust judge, and what comes back is what the state file publishes. Rust owns the rules
// (rust/crates/claude-state/tests/codex_judge.rs); this only proves the wiring and the projection.

func runCodexWindowStateChecks() {
    let escape = "\u{1B}"
    func report(_ body: String) -> [UInt8] { Array("\(escape)]7501;\(body)\(escape)\\".utf8) }
    let idle = report("state=idle:app=codex")
    let trust = report("state=blocked:app=codex:kind=permission:id=startup/trust")
    let trustClear = report("state=clear:id=startup/trust")
    let launched = Date(timeIntervalSince1970: 1_800_000_000)
    func judge(_ args: [String] = []) -> CodexWindowJudge {
        CodexWindowJudge(childPid: 4242, childStart: 1_796_648_400_000_000, launchedAt: launched, args: args)
    }
    func look(_ j: CodexWindowJudge, caughtUp: Bool = false, hook: Bool = false) -> FfiCodexVerdict {
        j.observe(rolloutCaughtUp: caughtUp, permissionHookPending: hook)
    }

    check("a new Codex window with nothing heard is unknown, with the old reason",
          look(judge()).supervisedState == .unknown && look(judge()).reason == "Codex session status is not available.")
    let fresh = judge()
    fresh.feedOutput(idle)
    check("a fresh launch reads idle from Codex's own report before any binding",
          look(fresh).supervisedState == .idle && look(fresh).cardKey == "idleReady" && look(fresh).backgroundKey == "absent")
    let resumed = judge(["resume", "0b000000-0000-4000-8000-00000000000b"])
    resumed.feedOutput(idle)
    check("a resumed one does not take the first idle on trust", look(resumed).supervisedState == .unknown)
    check("fresh/resume reads off the arguments",
          codexLaunchStartsNewConversation([]) && codexLaunchStartsNewConversation(["-m", "x", "hello"])
          && !codexLaunchStartsNewConversation(["resume", "--last"]) && !codexLaunchStartsNewConversation(["fork", "x"]))

    // The relay's tap: a real relay hands Codex's output over in arbitrary chunks.
    let blocked = judge()
    for chunk in stride(from: 0, to: trust.count, by: 7).map({ Array(trust[$0..<min($0 + 7, trust.count)]) }) {
        blocked.feedOutput(chunk)
    }
    check("a trust dialog reported in 7-byte chunks blocks the window",
          look(blocked).supervisedState == .blocked && look(blocked).cardKey == "permission")
    blocked.feedOutput(trustClear + idle)
    check("withdrawing that dialog returns to the real state",
          look(blocked).supervisedState == .idle)

    // The state file: card and background keys ride along, and a change of card at the same state
    // word (permission to question) is published as a move.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tally-codex-window-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    var writer = SessionStateWriter()
    var notices = 0
    let identity = SessionIdentity(accountID: "codex:fixture", directory: "/work/x", project: "x", childPid: 4242)
    func publish(_ v: FfiCodexVerdict, at: TimeInterval) {
        writer.sync(v.supervisedState, reason: v.reason, card: v.cardKey, background: v.backgroundKey,
                    identity: identity, pid: "9701", dir: dir, now: launched.addingTimeInterval(at), notify: { _ in notices += 1 })
    }
    let dialog = judge()
    dialog.feedOutput(trust)
    publish(look(dialog), at: 1)
    let first = readSessionState(pid: "9701", dir: dir)
    check("the published record carries the card and the background key",
          first?.supervised == .blocked && first?.card == "permission" && first?.background == "absent" && notices == 1)
    dialog.feedOutput(report("state=blocked:app=codex:kind=question:id=startup/update"))
    dialog.feedOutput(trustClear)
    publish(look(dialog), at: 2)
    check("a blocked window changing its dialog is published and notified",
          readSessionState(pid: "9701", dir: dir)?.card == "question" && notices == 2)

    // The observer's tap: bytes of the bound rollout reach the judge, a spawn call keeps a finished
    // turn from reading as done, and a rewritten file voids what was read.
    let home = dir.appendingPathComponent("home")
    let sessions = home.appendingPathComponent("sessions")
    try? FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let sid = UUID().uuidString, turn = UUID().uuidString
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func rolloutLine(_ type: String, _ payload: [String: Any], after: TimeInterval) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: ["type": type, "payload": payload,
            "timestamp": iso.string(from: launched.addingTimeInterval(after))])) ?? Data()
        data.append(10)
        return data
    }
    let file = sessions.appendingPathComponent("rollout.jsonl")
    var content = rolloutLine("session_meta", ["id": sid, "session_id": sid, "source": "cli", "originator": "codex-tui"], after: -1)
    try? content.write(to: file)
    let j = judge()
    j.feedOutput(idle)
    var observer = CodexSessionObserver(binding: CodexSessionBinding(nonce: "n", sessionID: sid,
        transcriptPath: file.path, model: "m"), launchedAt: launched)
    observer.feed(j)
    func append(_ more: Data) {
        content.append(more)
        try? content.write(to: file)
        observer.poll(home: home.path)
    }
    observer.poll(home: home.path)
    check("a bound rollout with no turn yet keeps the fresh launch idle",
          look(j, caughtUp: observer.rolloutCaughtUp).supervisedState == .idle)
    append(rolloutLine("event_msg", ["type": "task_started", "turn_id": turn], after: 1))
    check("the observer's bytes reach the judge: an open turn is working",
          look(j, caughtUp: observer.rolloutCaughtUp).supervisedState == .working)
    append(rolloutLine("response_item", ["type": "function_call", "name": "spawn_agent", "call_id": "c"], after: 2)
           + rolloutLine("event_msg", ["type": "task_complete", "turn_id": turn], after: 3))
    var finished = look(j, caughtUp: observer.rolloutCaughtUp)
    check("a finished main turn with a spawn call behind it is not done",
          finished.supervisedState == .unknown && finished.backgroundKey == "unknown"
          && finished.reason == "Codex background activity is unknown.")
    // The window's ledger, with nobody calling `--wait`: the ended root turn is written once as a Codex
    // row, a repeated tick writes nothing more, and a rollout the observer no longer vouches for hands nothing over.
    let ledgerDir = dir.appendingPathComponent("ledger")
    try? FileManager.default.createDirectory(at: ledgerDir, withIntermediateDirectories: true)
    let ledger = ledgerDir.appendingPathComponent("\(getpid())" + codexProgressSuffix)
    j.commitTurnEnds(observer: observer, supervisor: getpid(), stateDir: ledgerDir)
    let written = (try? String(contentsOf: ledger, encoding: .utf8)) ?? ""
    j.commitTurnEnds(observer: observer, supervisor: getpid(), stateDir: ledgerDir)
    check("the ended root turn is in the window's ledger once, as a rollout row",
          written.split(separator: "\n").count == 2 && written.contains("\"source\":\"codex_rollout\"")
          && written.contains(turn) && written.contains("\"outcome\":\"completed\"")
          && (try? String(contentsOf: ledger, encoding: .utf8)) == written)
    // A continuing window keeps its ledger when Rust says so, a real exit removes it; every other file goes either way.
    for (keep, reopen) in [(true, "codex"), (false, "claude")] {
        let state = dir.appendingPathComponent("clear-\(keep)")
        try? FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        // The look-at ledger (`.seen-v1` and its lock) is the ledger's twin: it goes and stays with it.
        for suffix in [codexProgressSuffix, ".seen-v1", ".seen-v1.lock", sendAddressSidecarSuffix, ".codex-binding"] {
            try? "x".write(to: state.appendingPathComponent("9703" + suffix), atomically: true, encoding: .utf8)
        }
        clearCodexSupervisorState(pid: "9703", dir: state, keepProgress: codexProgressRetained(
            imageStart: false, handoff: false, update: false, reopen: reopen))
        let left = (try? FileManager.default.contentsOfDirectory(atPath: state.path)) ?? []
        check("clearing a window (reopened as \(reopen)) \(keep ? "keeps" : "removes") only its ledger's fate",
              left.contains("9703" + codexProgressSuffix) == keep && !left.contains("9703.codex-binding"))
        check("a window reopened as \(reopen) \(keep ? "keeps" : "starts without") what the person had seen",
              left.contains("9703.seen-v1") == keep && left.contains("9703.seen-v1.lock") == keep)
    }
    check("a hook that fired is only a hint: unknown, never blocked",
          look(fresh, hook: true).supervisedState == .unknown && look(fresh, hook: true).cardKey == "unknown")
    try? Data().write(to: file)
    observer.poll(home: home.path)
    finished = look(j, caughtUp: observer.rolloutCaughtUp)
    check("a truncated rollout voids what was read from it, and the window is unknown rather than done",
          observer.invalidated && finished.supervisedState == .unknown && finished.backgroundKey == "unknown")
}
