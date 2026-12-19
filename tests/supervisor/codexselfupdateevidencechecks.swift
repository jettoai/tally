import Darwin
import Foundation

// B-5936 round 1: the evidence a Codex window's self-update reads, asserted through
// `codexSelfUpdateEvidence` itself (TallyCLI/CodexSelfUpdate.swift), not through the Rust rule. A bound
// window is built in process from a real observer and judge; an empty one runs through a real PTY child
// and a real CodexInputRelay (driven by tally-ptycheck (rust/crates/ptycheck), which holds the expected
// answers). Negative cases that the Swift wiring alone must catch pass the card the caller would have
// read as idle-ready, so the Rust rule cannot be what turns them down.

func runCodexSelfUpdateEvidenceChecks() {
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tally-selfupdate-evidence-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    let home = base.appendingPathComponent("home"), work = base.appendingPathComponent("work")
    let state = base.appendingPathComponent("state")
    let day = home.appendingPathComponent("sessions/2026/12/11")
    let thread = UUID().uuidString
    let transcript = day.appendingPathComponent("rollout-2026-12-11T00-00-00-\(thread).jsonl")
    let launched = Date().addingTimeInterval(-600), now = Date()
    let pid = String(getpid()), parent = String(getppid())
    let nonce = "evidence-nonce"
    func row(_ type: String, _ payload: [String: Any], _ at: TimeInterval) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: ["type": type, "payload": payload,
            "timestamp": ISO8601DateFormatter().string(from: launched.addingTimeInterval(at))])) ?? Data()
        return String(decoding: data, as: UTF8.self) + "\n"
    }
    let turn = UUID().uuidString
    func register(_ owner: String, processID: Int32, nonce: String) throws {
        let identity = SessionMonitoring(provider: "codex", supervisorPID: processID,
            supervisorStart: SessionMonitoring.generation(processID)!, nonce: nonce, home: home.path)
        try identity.write(dir: state)
        try (SessionMonitoring.presencePrefix + String(identity.supervisorStart)).write(
            to: state.appendingPathComponent(owner), atomically: true, encoding: .utf8)
    }
    func bind(_ owner: String, nonce: String) throws {
        try JSONEncoder().encode(CodexSessionBinding(nonce: nonce, sessionID: thread, transcriptPath: transcript.path,
            model: nil, directory: work.path)).write(to: state.appendingPathComponent(owner + ".codex-binding"))
    }
    // The rollout a turn leaves, without and with the `turn_context` Codex writes at the turn's start.
    let rolloutHead = row("session_meta", ["id": thread, "session_id": thread, "source": "cli"], 1)
        + row("event_msg", ["type": "task_started", "turn_id": turn], 2)
    let rolloutTail = row("event_msg", ["type": "user_message", "message": "hello"], 3)
        + row("event_msg", ["type": "task_complete", "turn_id": turn], 4)
    let context = row("turn_context", ["model": "gpt-5.4", "effort": "high"], 2.5)
    do {
        for url in [day, work, state] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try (rolloutHead + rolloutTail).write(to: transcript, atomically: true, encoding: .utf8)
        try register(pid, processID: getpid(), nonce: nonce)
        try bind(pid, nonce: nonce)
    } catch { check("evidence fixture builds", false); return }

    /// A fresh observer and judge reading the rollout as it is now, the way the supervisor's tick keeps them.
    func read() -> (CodexSessionObserver, CodexWindowJudge) {
        let judge = CodexWindowJudge(childPid: 1, childStart: nil, launchedAt: launched, args: ["resume", thread])
        var observer = CodexSessionObserver(binding: CodexSessionBinding(nonce: nonce, sessionID: thread,
            transcriptPath: transcript.path, model: nil, directory: work.path), launchedAt: launched)
        observer.feed(judge)
        observer.poll(home: home.path)
        return (observer, judge)
    }
    func evidence(_ observer: CodexSessionObserver, _ judge: CodexWindowJudge, card: FfiCard? = nil, idleSince: Date? = now.addingTimeInterval(-130),
                  draft: Bool = false, queued: Bool = false) -> CodexSelfUpdateEvidence {
        let read = card ?? judge.observe(rolloutCaughtUp: observer.rolloutCaughtUp, permissionHookPending: false).card
        return codexSelfUpdateEvidence(pid: pid, home: home.path, now: now, launchedAt: launched, idleSince: idleSince,
            observer: observer, terminal: nil, judge: judge, card: read, draftSuspected: draft, inputQueued: queued,
            fallbackDirectory: nil, dir: state)
    }

    // A turn ran since launch but no `turn_context` was read: which model the conversation is on is
    // unknown, so a replay of the launch vector could reopen it on another. Asserted with the card the
    // caller would have read as idle-ready, so only the Swift wiring can be what turns it down.
    do {
        let (bare, bareJudge) = read()
        check("fixture: that window is otherwise idle and proven", bare.lastUserTurnAt != nil && !bare.hasTurnContext
              && bare.verifiedRollout != nil && bare.rolloutCaughtUp)
        check("turns ran but no model was read: not released", !evidence(bare, bareJudge, card: .idleReady).quiet)
    }
    do {
        try row("session_meta", ["id": thread, "session_id": thread, "source": "cli"], 1)
            .write(to: transcript, atomically: true, encoding: .utf8)
        let (resumed, resumedJudge) = read()
        check("a resumed conversation without a new turn has no proven model",
              resumed.lastUserTurnAt == nil && !resumed.hasTurnContext
              && !evidence(resumed, resumedJudge, card: .idleReady).quiet)
    } catch { check("empty resumed rollout fixture rewrites", false) }
    do {
        let withoutModel = row("turn_context", ["effort": "medium"], 2.8)
        try (rolloutHead + context + withoutModel + rolloutTail).write(to: transcript, atomically: true, encoding: .utf8)
        let (missing, missingJudge) = read()
        check("a newer context cannot inherit the previous model for replay",
              missing.hasTurnContext && missing.model == nil && !evidence(missing, missingJudge, card: .idleReady).quiet)
    } catch { check("missing model fixture rewrites", false) }
    do { try (rolloutHead + context + rolloutTail).write(to: transcript, atomically: true, encoding: .utf8) }
    catch { check("rollout fixture rewrites", false); return }

    let (observer, judge) = read()
    check("fixture: the bound window's own judge reads it idle-ready", judge.observe(rolloutCaughtUp: observer.rolloutCaughtUp,
          permissionHookPending: false).card == .idleReady && observer.verifiedRollout != nil && observer.rolloutCaughtUp)
    let good = evidence(observer, judge)
    check("a bound window with no human input at all is released, carrying its thread and directory",
          good.quiet && good.thread == thread && good.directory == work.path)
    check("and the model and effort the conversation is on now, for the replay to name",
          good.model == "gpt-5.4" && good.effort == "high")
    check("an idle stretch that has not begun is not quiet", !evidence(observer, judge, idleSince: nil).quiet)
    check("an idle stretch shorter than the bar is not quiet", !evidence(observer, judge, idleSince: now.addingTimeInterval(-119)).quiet)
    check("a suspected draft holds a bound window", !evidence(observer, judge, draft: true).quiet)
    check("a queued `tally session send` holds a bound window", !evidence(observer, judge, queued: true).quiet)

    // The binding does not match this supervisor's launch.
    do {
        try bind(pid, nonce: "another-launch")
        let held = evidence(observer, judge, card: .idleReady)
        check("a binding that does not match the launch is not released, and names no conversation", !held.quiet && held.thread == nil)
        try bind(pid, nonce: nonce)
    } catch { check("binding fixture rewrites", false) }

    // The rollout is not read to its end: a half-written trailing line.
    do {
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"type\":\"event_msg\"".utf8))
        try handle.close()
        let (behind, behindJudge) = read()
        check("fixture: the rollout is verified but not caught up", behind.verifiedRollout != nil && !behind.rolloutCaughtUp)
        check("a rollout not read to its end is not released", !evidence(behind, behindJudge, card: .idleReady).quiet)
    } catch { check("rollout fixture appends", false) }

    // Another live window holds the same conversation (this test's parent process stands in for it).
    do {
        try register(parent, processID: getppid(), nonce: "other")
        try bind(parent, nonce: "other")
        let held = evidence(observer, judge, card: .idleReady)
        check("another live window on the same thread is not released", !held.quiet && held.thread == nil)
        try FileManager.default.removeItem(at: state.appendingPathComponent(parent + ".codex-binding"))
        check("and once that window's binding is gone the same reading releases it again",
              evidence(observer, judge, card: .idleReady).quiet)
    } catch { check("second-writer fixture builds", false) }
}

// MARK: - an empty window through a real PTY

/// The child: draws what Codex draws for the case, then idles until the fixture kills it.
func runCodexSelfUpdatePTYReader() -> Never {
    var raw = termios()
    guard tcgetattr(STDIN_FILENO, &raw) == 0 else { exit(20) }
    cfmakeraw(&raw)
    guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { exit(21) }
    let idle = "\u{1B}]7501;state=idle:app=codex\u{1B}\\"
    let composer = "Ask Codex to do anything\r\n"
    let drawing: String
    switch CommandLine.arguments.last! {
    case "noidle": drawing = composer
    case "halfosc": drawing = composer + idle + "\u{1B}]7501;state=idl"
    case "nocomposer": drawing = idle
    default: drawing = composer + idle
    }
    FileHandle.standardOutput.write(Data((drawing + "DRAWN\r\n").utf8))
    sleep(20)
    exit(0)
}

/// The supervisor's side: a real relay and judge around the child, then the evidence the tick would read.
func runCodexSelfUpdatePTYFixture() -> Never {
    let mode = CommandLine.arguments.last!
    if mode.hasPrefix("image:") { runCodexImageReplacementFixture(prefix: String(mode.dropFirst("image:".count))) }
    guard let terminal = CodexInputRelay() else { exit(10) }
    guard let child = terminal.spawn([CommandLine.arguments[0], "--codex-selfupdate-pty-reader", mode],
                                     environment: ProcessInfo.processInfo.environment) else { terminal.close(); exit(11) }
    func stop(_ code: Int32) -> Never {
        kill(child, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(child, &status, 0)
        terminal.close()
        exit(code)
    }
    guard let generation = SessionMonitoring.generation(child) else { stop(12) }
    let judge = CodexWindowJudge(childPid: child, childStart: generation, launchedAt: Date(), args: [])
    final class Heard { var text = "" }
    let heard = Heard()
    terminal.onOutput = { judge.feedOutput($0); heard.text += String(decoding: $0, as: UTF8.self) }
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline {
        _ = terminal.pump(timeout: 0.02)
        if heard.text.contains("DRAWN"), mode != "typed" || terminal.lastHumanInputAt != nil { break }
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tally-selfupdate-pty-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let key = String(getpid())
    if mode == "binding" { try? Data("{}".utf8).write(to: dir.appendingPathComponent(key + ".codex-binding")) }
    let card = judge.observe(rolloutCaughtUp: false, permissionHookPending: false).card
    // A clock 300s on, so the keyboard bar is met and only the evidence under test can hold the window.
    let later = Date().addingTimeInterval(300)
    let seen = codexSelfUpdateEvidence(pid: key, home: dir.path, now: later, launchedAt: Date().addingTimeInterval(-300),
        idleSince: later.addingTimeInterval(-130), observer: nil, terminal: terminal, judge: judge, card: card,
        draftSuspected: false, inputQueued: mode == "queued", fallbackDirectory: nil, dir: dir)
    let drawn = heard.text.contains("DRAWN")
    print("CASE \(mode) quiet=\(seen.quiet) drawn=\(drawn) human=\(terminal.lastHumanInputAt != nil) card=\(card == .idleReady ? "idleReady" : "other")\r")
    fflush(stdout)
    tcdrain(STDOUT_FILENO)
    stop(0)
}
