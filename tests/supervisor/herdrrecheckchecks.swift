import Foundation

// Herdr status recheck (TallyCLI/HerdrStatusRecheck.swift): a restarted Claude whose status
// handshake with Herdr was lost is noticed once, and restarted once behind the idle bar.
// The 2026-12-07 sample is the failure: status null and a title opening with the spinner glyph.
// Expected values are written out by hand from that sample and from `hc get --json` readings of
// healthy terminals; none are computed with the code under test.

func runHerdrRecheckChecks() {
    func json(_ status: String, _ title: String) -> Data {
        Data(#"{"address":"t5","state":"live","status":\#(status),"title":\#(title)}"#.utf8)
    }
    let working = #"{"app":"claude-code","state":"working","progress":47}"#

    // MARK: - The verdict

    check("herdr: null status + spinner title is lost", herdrStatusLost(json("null", "\"✳ Claude Code\"")))
    check("herdr: a status object is never lost, spinner or not",
          !herdrStatusLost(json(working, "\"✳ Claude Code\"")) && !herdrStatusLost(json(working, "\"Claude Code\"")))
    check("herdr: a null status with an ordinary title is not lost (plain zsh, codex)",
          !herdrStatusLost(json("null", "\"釐清 Hook 問題原因 | .codex\"")) && !herdrStatusLost(json("null", "\"\"")))
    check("herdr: the glyph must open the title", !herdrStatusLost(json("null", "\"a ✳ b\"")))
    check("herdr: a missing status key, missing title or non-string title is not lost",
          !herdrStatusLost(Data(#"{"title":"✳ x"}"#.utf8)) && !herdrStatusLost(Data(#"{"status":null}"#.utf8))
              && !herdrStatusLost(json("null", "7")))
    check("herdr: damaged or empty JSON is not lost",
          !herdrStatusLost(Data("{\"status\":null,".utf8)) && !herdrStatusLost(Data()) && !herdrStatusLost(Data("[]".utf8)))

    // MARK: - One reading per child

    var env = ["HC_TERMINAL_ID": "t5"]
    var state = HerdrStatusRecheck(environment: env, restartReason: "self-update")
    check("herdr: no reading before the child is ten seconds old", !state.probeDue(childAge: 9.9))
    check("herdr: one reading at ten seconds", state.probeDue(childAge: 10))
    check("herdr: and never a second for the same child", !state.probeDue(childAge: 11) && !state.probeDue(childAge: 600))
    check("herdr: not inside Herdr (no or empty HC_TERMINAL_ID) reads nothing",
          HerdrStatusRecheck(environment: [:], restartReason: nil).terminal == nil
              && HerdrStatusRecheck(environment: ["HC_TERMINAL_ID": ""], restartReason: nil).terminal == nil)
    var ours = HerdrStatusRecheck(environment: env, restartReason: herdrRecheckReason)
    check("herdr: a child this recheck started is never read", !ours.probeDue(childAge: 60))
    env = [:]

    // MARK: - What it plans, and behind which bar

    let account = Snapshot.Account(
        id: "claude:A", provider: "claude", label: "A", launchHome: "/tmp/A",
        sessionRemaining: 90, weeklyRemaining: 90, modelRemaining: 90, sessionResetsAt: nil,
        weeklyResetsAt: nil, modelResetsAt: nil, modelWindowName: nil, resetCreditsAvailable: nil,
        isStale: false, error: nil)
    var reads = 0
    var lines: [String] = []
    func tick(_ state: inout HerdrStatusRecheck, answer: Data?, age: TimeInterval = 30,
              transcriptQuiet: Bool = true, hasTranscript: Bool = true,
              keyboardQuiet: Bool = true, backgroundWorking: Bool = false,
              dialogHeld: Bool = false) -> RelaunchPlan? {
        herdrRecheckPlan(&state, account: account, pid: "4242", childAge: age,
                         transcriptQuiet: transcriptQuiet, hasTranscript: hasTranscript,
                         keyboardQuiet: keyboardQuiet, backgroundWorking: backgroundWorking,
                         dialogHeld: dialogHeld,
                         read: { id in reads += 1; return id == "t5" ? answer : nil },
                         log: { lines.append($0) })
    }
    let lost = json("null", "\"✳ Claude Code\"")

    var typing = HerdrStatusRecheck(environment: ["HC_TERMINAL_ID": "t5"], restartReason: nil)
    check("herdr: a lost window while somebody is typing plans NOTHING (idle relaunch, not immediate)",
          tick(&typing, answer: lost, keyboardQuiet: false) == nil)
    check("herdr: and a busy transcript holds it too",
          tick(&typing, answer: lost, transcriptQuiet: false) == nil)
    check("herdr: and so does a child with no transcript yet and under two minutes",
          tick(&typing, answer: lost, age: 60, hasTranscript: false) == nil)
    let planned = tick(&typing, answer: lost)
    check("herdr: once the bar is met the SAME verdict plans the relaunch (no second reading)",
          reads == 1 && planned?.reason == herdrRecheckReason && planned?.target.id == "claude:A"
              && planned?.countsFuse == false && planned?.fresh == false)
    check("herdr: it logs one line naming the terminal, at the reading",
          lines.count == 1 && lines[0].contains("pid=4242 herdr-recheck terminal=t5 verdict=lost\n"))

    // A background shell or Monitor is an answered tool call and a question dialog reaches the transcript
    // only once answered, so both leave the quiet readings true; the restart would end them (收線審 42cb857).
    var busyBackground = HerdrStatusRecheck(environment: ["HC_TERMINAL_ID": "t5"], restartReason: nil)
    check("herdr: lost, quiet on both readings, but background work running plans NOTHING",
          tick(&busyBackground, answer: lost, backgroundWorking: true) == nil
              && tick(&busyBackground, answer: lost, age: 7200, backgroundWorking: true) == nil)
    var openDialog = HerdrStatusRecheck(environment: ["HC_TERMINAL_ID": "t5"], restartReason: nil)
    check("herdr: lost, quiet on both readings, but a dialog open or possible plans NOTHING",
          tick(&openDialog, answer: lost, dialogHeld: true) == nil)
    check("herdr: and the same verdicts plan the relaunch the tick the work and dialog are gone",
          tick(&busyBackground, answer: lost)?.reason == herdrRecheckReason
              && tick(&openDialog, answer: lost)?.reason == herdrRecheckReason)
    var healthy = HerdrStatusRecheck(environment: ["HC_TERMINAL_ID": "t5"], restartReason: nil)
    reads = 0; lines = []
    check("herdr: a window with a status plans nothing, then or later",
          tick(&healthy, answer: json(working, "\"Claude Code\"")) == nil && tick(&healthy, answer: lost) == nil
              && reads == 1 && lines.isEmpty)
    var unreadable = HerdrStatusRecheck(environment: ["HC_TERMINAL_ID": "t5"], restartReason: nil)
    check("herdr: an unreadable reading (hc missing, timeout, nonzero) plans nothing",
          tick(&unreadable, answer: nil) == nil && tick(&unreadable, answer: lost) == nil)
    var young = HerdrStatusRecheck(environment: ["HC_TERMINAL_ID": "t5"], restartReason: nil)
    reads = 0
    check("herdr: nothing is read before the delay", tick(&young, answer: lost, age: 5) == nil && reads == 0)
    var secondGeneration = HerdrStatusRecheck(environment: ["HC_TERMINAL_ID": "t5"],
                                              restartReason: herdrRecheckReason)
    check("herdr: the child the recheck started plans nothing even if still blank",
          tick(&secondGeneration, answer: lost) == nil && reads == 0)

    // MARK: - The real reader asks the core's socket and runs nothing (B-5936 B2a)
    // `hc get` starts a core when none is listening, so with no core the reader must find nothing,
    // run none of the stand-in `hc`, `herdr` or `herdr-core` below (first on PATH), and make no socket.

    let standIns = FileManager.default.temporaryDirectory.appendingPathComponent("tally-hc-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: standIns, withIntermediateDirectories: true)
    let ranMark = standIns.appendingPathComponent("ran").path
    for name in ["hc", "herdr", "herdr-core"] {
        let file = standIns.appendingPathComponent(name)
        try! "#!/bin/sh\n/usr/bin/touch \(ranMark)\nexit 99\n".write(to: file, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }
    let absent = standIns.appendingPathComponent("absent.sock").path
    // The stand-ins are first on the PROCESS's PATH, which is what a spawn from inside the reader would use.
    let pathBefore = String(cString: getenv("PATH") ?? strdup(""))
    setenv("PATH", standIns.path + ":" + pathBefore, 1)
    let readEnvironment = ["PATH": standIns.path + ":/usr/bin:/bin", "HC_TERMINAL_SOCKET": absent]
    let readWithoutCore = readHerdrTerminal("t5", environment: readEnvironment)
    setenv("PATH", pathBefore, 1)
    check("herdr: with no core listening the reader finds nothing and starts nothing",
          readWithoutCore == nil
              && !FileManager.default.fileExists(atPath: ranMark) && !FileManager.default.fileExists(atPath: absent))
    check("herdr: without a socket path in the environment there is nothing to read",
          readHerdrTerminal("t5", environment: ["PATH": standIns.path]) == nil
              && readHerdrTerminal("t5", environment: ["HC_TERMINAL_SOCKET": ""]) == nil
              && !FileManager.default.fileExists(atPath: ranMark))
    let recheckSource = (try? String(contentsOfFile: "TallyCLI/HerdrStatusRecheck.swift", encoding: .utf8)) ?? ""
    check("herdr: the reader's source has no process to run",
          !recheckSource.isEmpty && !recheckSource.contains("Process()") && !recheckSource.contains("\"/hc\"")
              && !recheckSource.contains("isExecutableFile"))

    // MARK: - Wiring (source locks: the unit above is worthless if the loop never calls it)

    let loop = supervisorAllFiles()
    let recheck = (try? String(contentsOfFile: "TallyCLI/HerdrStatusRecheck.swift", encoding: .utf8)) ?? ""
    check("herdr: the poll tick asks for the recheck behind every other reason",
          loop.contains("plan = plan ?? herdrRecheckPlan(")
              && loop.contains("keyboardQuiet: keyboard.idle(followIdleSeconds)")
              && loop.contains("backgroundWorking: backgroundWorking,")
              && loop.contains("dialogHeld: board.holdsIdleRestart")
              && loop.contains("restartReason: childNote?.reason"))
    check("herdr: the plan is only ever made behind `reloadQuiet` (never an urgent restart)",
          recheck.contains("reloadQuiet(") && recheck.components(separatedBy: "RelaunchPlan(").count == 2)
}
