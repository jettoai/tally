import Darwin
import Foundation

// IDLE SLEEP, SUPERVISOR HALF (pack B): the station's decisions fed with the pack-A truth table, the
// settings and shadow-log formats, the descendants gate, the resume gate, and the process endpoint
// idlesleeppty.py drives. Expected values are written out by hand or come from the truth-table FILE's
// own `expected` column, never from the code under test.

private func temp(_ name: String) -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("idlesleep-\(name)-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func token(_ pid: Int?, _ start: String?, _ sid: String?) -> FfiSleepToken {
    FfiSleepToken(childPid: UInt32(pid ?? 0), childStart: start ?? "", sessionId: sid ?? "", windowGeneration: 1,
                  conversationGeneration: 1)
}

/// Runs a station over one row. `decision` is what pack A answers for that row; returns the TERMs sent,
/// the shadow lines written and how many ticks it took.
private func driveStation(sessionID: String, decision: IdleSleepDecision, enabled: Bool, confirms: Bool = true,
                          busy: Bool = false, ticks: Int = 4) -> (terms: [pid_t], shadow: [[String: Any]]) {
    let dir = temp("station")
    defer { try? FileManager.default.removeItem(at: dir) }
    let settings = dir.appendingPathComponent("idle-sleep.json")
    let json = "{\"enabled\": \(enabled), \"lineHours\": 12, \"mainHours\": 24, \"excludePM\": true}"
    try! json.write(to: settings, atomically: true, encoding: .utf8)
    let shadow = dir.appendingPathComponent("shadow.log")
    var terms: [pid_t] = []
    let sleeper = Process()
    sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
    sleeper.arguments = ["30"]
    try! sleeper.run()
    defer { kill(sleeper.processIdentifier, SIGKILL); sleeper.waitUntilExit() }
    var station = IdleSleepStation(settingsFile: settings, shadowFile: shadow, logFile: dir.appendingPathComponent("handoff.log"))
    station.terminate = { terms.append($0) }
    idleSleepSeam = IdleSleepSeam(interval: 60, decide: { r in
        if case .eligible = decision { return .eligible(token(r.childPid, r.childStart, r.sessionID)) }
        return decision
    }, confirm: { first, r in confirms && first == token(r.childPid, r.childStart, r.sessionID) })
    defer { idleSleepSeam = nil }
    station.arm(child: sleeper.processIdentifier, judge: ClaudeWindowJudge(), cwd: dir.path,
                project: PickProject(name: "p", path: dir.path, worktree: "line"), now: Date(timeIntervalSince1970: 0))
    for n in 0..<ticks {
        station.tick(now: Date(timeIntervalSince1970: 100 + Double(n) * 120), busy: busy) {
            IdleSleepSample(sessionID: sessionID, transcript: nil, quiet: true, keyboardIdle: true, draftSuspected: false)
        }
    }
    let lines = ((try? String(contentsOf: shadow, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
        (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
    }
    return (terms, lines)
}

func runIdleSleepChecks() {
    // The pack-A truth table, 20 sleep + 11 stay + 3 observation rows, straight from its fixture file.
    let table = (try? String(contentsOfFile: "rust/crates/claude-state/tests/fixtures/idle_sleep/truth_table.tsv", encoding: .utf8)) ?? ""
    let rows = table.split(separator: "\n").filter { !$0.hasPrefix("#") && !$0.hasPrefix("label") }
        .map { $0.split(separator: "\t").map(String.init) }.filter { $0.count == 3 }
    check("idle sleep: the truth table has 34 rows (20 sleep, 11 stay, 3 observation)",
          rows.count == 34 && rows.filter { $0[2] == "sleep" }.count == 20 && rows.filter { $0[2] == "stay" }.count == 11)
    var onTerms = 0, offTerms = 0, onWrong: [String] = [], offWrong: [String] = []
    for row in rows {
        let sleeps = row[2] == "sleep" || row[2] == "observe-sleep"
        let verdict: IdleSleepDecision = sleeps ? .eligible(token(1, "1", "s")) : .refused(reason: "age_below_threshold")
        let sid = "session-" + row[0]
        let on = driveStation(sessionID: sid, decision: verdict, enabled: true)
        onTerms += on.terms.count
        if on.terms.count != (sleeps ? 1 : 0) { onWrong.append(row[0]) }
        let off = driveStation(sessionID: sid, decision: verdict, enabled: false)
        offTerms += off.terms.count
        let line = off.shadow.first
        if !off.terms.isEmpty || off.shadow.count != 1 || line?["enabled"] as? Bool != false
            || line?["decision"] as? String != (sleeps ? "eligible" : "refused")
            || line?["reason"] as? String != (sleeps ? "eligible" : "age_below_threshold")
            || line?["window"] as? String != idleSleepWindowName(sid) { offWrong.append(row[0]) }
    }
    check("idle sleep: enabled, every sleeping row gets exactly one TERM over four ticks, every staying row none (\(onTerms) TERMs; wrong: \(onWrong))",
          onWrong.isEmpty && onTerms == 21)
    check("idle sleep: disabled, 0 TERMs for all 34 rows and exactly one correct shadow line each (wrong: \(offWrong))",
          offWrong.isEmpty && offTerms == 0)

    let busy = driveStation(sessionID: "s", decision: .eligible(token(1, "1", "s")), enabled: true, busy: true)
    check("idle sleep: a tick with anything else pending yields (no TERM, nothing logged)", busy.terms.isEmpty && busy.shadow.isEmpty)
    let cancelled = driveStation(sessionID: "s", decision: .eligible(token(1, "1", "s")), enabled: true, confirms: false)
    check("idle sleep: a failed confirm sends nothing and says so", cancelled.terms.isEmpty
          && cancelled.shadow.last?["reason"] as? String == "confirm_failed")
    let unbound = driveStation(sessionID: "s", decision: .deferred(reason: "no_window_verdict"), enabled: true)
    check("idle sleep: a deferral is one shadow line however many ticks", unbound.terms.isEmpty && unbound.shadow.count == 1
          && unbound.shadow[0]["decision"] as? String == "deferred")

    // Settings: defaults, clamping and wrong types, each against a written-out file.
    let dir = temp("settings")
    defer { try? FileManager.default.removeItem(at: dir) }
    func policy(_ json: String?) -> IdleSleepPolicy {
        let file = dir.appendingPathComponent(UUID().uuidString)
        if let json { try! json.write(to: file, atomically: true, encoding: .utf8) }
        return readIdleSleepPolicy(file: file)
    }
    let standard = IdleSleepPolicy(enabled: false, lineHours: 12, mainHours: 24, excludePM: true)
    check("idle sleep settings: a missing file is the defaults, disabled", policy(nil) == standard)
    check("idle sleep settings: a file nobody can parse is the defaults", policy("not json") == standard && policy("[1]") == standard)
    check("idle sleep settings: every key read", policy("{\"enabled\":true,\"lineHours\":6,\"mainHours\":48,\"excludePM\":false}")
          == IdleSleepPolicy(enabled: true, lineHours: 6, mainHours: 48, excludePM: false))
    check("idle sleep settings: hours clamp to 1...168", policy("{\"lineHours\":0,\"mainHours\":9999}")
          == IdleSleepPolicy(enabled: false, lineHours: 1, mainHours: 168, excludePM: true))
    check("idle sleep settings: a key of the wrong type is that key's default (enabled stays false)",
          policy("{\"enabled\":1,\"lineHours\":true,\"mainHours\":\"x\",\"excludePM\":0}") == standard)
    check("idle sleep settings: missing keys are defaults", policy("{\"enabled\":true}")
          == IdleSleepPolicy(enabled: true, lineHours: 12, mainHours: 24, excludePM: true))

    // Shadow line format.
    let name = idleSleepWindowName("0f5c3a52-7d3c-4c52-9d6a-1b2c3d4e5f60")
    check("idle sleep shadow: the window name is 12 hex characters and holds no part of the id",
          name == "41f4ef9fe598" && idleSleepWindowName(nil) == "unbound")
    let line = idleSleepShadowLine(at: Date(timeIntervalSince1970: 1_800_000_000), window: "abc", windowClass: .line,
                                   ageHours: 30.04, decision: .refused(reason: "keyboard"), enabled: true)
    check("idle sleep shadow: one JSON object with the contract's keys", line == "{\"ageHours\":30,\"at\":1800000000,\"class\":\"line\",\"decision\":\"refused\",\"enabled\":true,\"reason\":\"keyboard\",\"window\":\"abc\"}")
    check("idle sleep shadow: no age is null", idleSleepShadowLine(at: Date(timeIntervalSince1970: 1), window: "w", windowClass: .main,
          ageHours: nil, decision: .deferred(reason: "x"), enabled: false).contains("\"ageHours\":null"))

    // Descendants gate over a hand-written process table.
    func proc(_ pid: pid_t, _ parent: pid_t) -> HandoffProcess { HandoffProcess(pid: pid, parent: parent, startedAt: Int64(pid)) }
    let argv: [pid_t: [String]] = [20: ["node", "/x/chrome-mcp/index.js"], 21: ["bash", "-c", "sleep 5"], 30: ["npm", "run", "dev"],
                                   40: ["uvx", "mcp-server-git"]]
    let lookup: (pid_t) -> [String]? = { argv[$0] }
    check("idle sleep descendants: nothing below the child is clear", idleSleepDescendantsGate(child: 10, table: [proc(10, 1)], arguments: lookup) == .clear)
    check("idle sleep descendants: an MCP server and what it started are clear",
          idleSleepDescendantsGate(child: 10, table: [proc(10, 1), proc(20, 10), proc(21, 20)], arguments: lookup) == .clear)
    check("idle sleep descendants: a dev server blocks", idleSleepDescendantsGate(child: 10, table: [proc(10, 1), proc(20, 10), proc(30, 10)], arguments: lookup) == .blocked)
    check("idle sleep descendants: an unreadable command line is unknown", idleSleepDescendantsGate(child: 10, table: [proc(10, 1), proc(99, 10)], arguments: lookup) == .unknown)
    check("idle sleep descendants: a blocking process wins over an unreadable one", idleSleepDescendantsGate(child: 10, table: [proc(10, 1), proc(99, 10), proc(30, 10)], arguments: lookup) == .blocked)
    check("idle sleep descendants: an empty table is unknown", idleSleepDescendantsGate(child: 10, table: [], arguments: lookup) == .unknown)
    check("idle sleep descendants: a process outside the child's tree does not count", idleSleepDescendantsGate(child: 10, table: [proc(10, 1), proc(30, 77), proc(40, 10)], arguments: lookup) == .clear)
    let buffer: [UInt8] = [2, 0, 0, 0] + Array("/bin/zsh".utf8) + [0, 0, 0] + Array("zsh".utf8) + [0] + Array("-f".utf8) + [0] + Array("HOME=/x".utf8) + [0]
    check("idle sleep descendants: KERN_PROCARGS2 buffer parses to its arguments and no environment", idleSleepArguments(procargs: buffer) == ["zsh", "-f"])
    check("idle sleep descendants: a short buffer is nothing", idleSleepArguments(procargs: [1, 0, 0, 0]) == nil)

    // The resume gate.
    let file = dir.appendingPathComponent("s.jsonl")
    try! "{}\n".write(to: file, atomically: true, encoding: .utf8)
    func blocker(cwd: String = dir.path, transcript: URL = file, holders: Set<String> = [], cli: Bool = true) -> String? {
        idleSleepResumeBlocker(sessionID: "s", cwd: cwd, transcript: transcript, holders: holders, cliResolvable: cli)
    }
    check("idle sleep resume: everything in place resumes", blocker() == nil)
    check("idle sleep resume: a missing folder blocks", blocker(cwd: dir.path + "/gone") == "the folder is gone")
    check("idle sleep resume: a missing conversation file blocks", blocker(transcript: dir.appendingPathComponent("none")) == "the conversation file is gone")
    check("idle sleep resume: a conversation another window holds blocks", blocker(holders: ["s"]) == "another window holds this conversation")
    check("idle sleep resume: a different conversation held elsewhere does not", blocker(holders: ["other"]) == nil)
    check("idle sleep resume: no claude binary blocks", blocker(cli: false) == "claude cannot be found")

    // The real evidence chain: with no verdict from a window nothing may be eligible.
    let evidence = IdleSleepEvidence(judge: ClaudeWindowJudge())
    let readings = IdleSleepReadings(now: Date(), policy: IdleSleepPolicy(enabled: true, lineHours: 12, mainHours: 24, excludePM: true),
        windowClass: .line, pmWindow: .clear, childPid: 4242, childStart: "1", sessionID: "s", identity: .clear, transcriptQuiet: true,
        transcriptModifiedAt: nil, descendants: .clear, keyboard: .clear, draft: .clear, pendingAction: .clear)
    check("idle sleep: through the real Rust decision a window with no evidence defers", {
        if case .deferred = evidence.decide(readings, transcript: nil) { return true }
        return false
    }())
}

// MARK: - The process endpoint for idlesleeppty.py

/// main.swift's early call. In `--idle-sleep-pty-fixture <fake claude>` mode this process IS the real
/// supervisor over an isolated home, with the evidence decision driven by files under that home:
/// `eligible` (present: the window may sleep) and `cancel-confirm` (present: the last look fails).
func runIdleSleepPTYFixtureIfRequested() {
    let args = CommandLine.arguments
    guard args.count == 3, args[1] == "--idle-sleep-pty-fixture" else { return }
    let home = FileManager.default.homeDirectoryForCurrentUser
    let project = home.appendingPathComponent("proj")
    try! FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    FileManager.default.changeCurrentDirectoryPath(project.path)
    let acct = home.appendingPathComponent("acct")
    setenv("FAKE_PROJECT_DIR", acct.appendingPathComponent("projects/" + projectSlug(forCwd: project.path)).path, 1)
    func present(_ name: String) -> Bool { FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path) }
    idleSleepSeam = IdleSleepSeam(interval: 1, termGrace: 3, decide: { r in
        guard present("eligible") else { return .refused(reason: "age_below_threshold") }
        guard r.childPid != nil, r.childStart != nil, r.sessionID != nil else { return .deferred(reason: "no_session") }
        return .eligible(token(r.childPid, r.childStart, r.sessionID))
    }, confirm: { first, r in !present("cancel-confirm") && first == token(r.childPid, r.childStart, r.sessionID) })
    let account = Snapshot.Account(id: "claude:idle-fixture", provider: "claude", label: "Idle fixture", plan: nil,
        launchHome: acct.path, sessionRemaining: 100, weeklyRemaining: 100, modelRemaining: nil, sessionResetsAt: nil,
        weeklyResetsAt: nil, modelResetsAt: nil, modelWindowName: nil, resetCreditsAvailable: nil, isStale: false,
        error: nil, refreshedAt: Date(), lastRefreshFailed: false)
    runSupervised(Provider(id: "claude", cli: args[2], envKey: "CLAUDE_CONFIG_DIR", modelEnvKey: nil),
                  account: account, args: [])
}
