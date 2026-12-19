import Foundation

// `tally session model` on a window outside tmux: refused with its own exit code (7), and with not
// one byte typed. Two layers hold that: the CLI reads the target's launch record before it writes a
// request (SessionModelCommand.swift), and the supervisor refuses before it opens its terminal
// (SessionModelPick.swift) when the record could not say.
//
// WHAT THIS CANNOT SHOW, said out loud: that the refusal happens before the first byte on a real
// window. The two ORDERS are pinned as source order below (the CLI check before the request is
// written, the supervisor check before `/dev/tty` is opened), because running the real path on a
// live window is the one thing that would type.

func runSessionModelTmuxChecks() {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-model-notmux-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let alive: (pid_t) -> Bool = { _ in true }
    func put(_ pid: String, provider: String = "claude", pane: String?, session: String = "",
             terminal: String = "") {
        SessionLaunchRecord(cwd: "/tmp", args: [], tmuxSession: session, terminal: terminal,
                            provider: provider, tmuxPane: pane).write(pid: pid, dir: dir)
    }
    func refusal(_ pid: String) -> String? {
        sessionModelNoTmuxRefusal(sessionKey: pid, dir: dir, isLive: alive)
    }

    // MARK: - NT-1 The CLI reads the record
    put("7001", pane: "")
    put("7002", pane: "%1")
    put("7003", provider: "codex", pane: "")
    put("7004", pane: nil, terminal: "ghostty")
    put("7005", pane: nil, terminal: "")
    put("7006", pane: nil, session: "baton", terminal: "ghostty")
    check("NT-1: a Claude record with an empty pane id is refused, and says nothing was queued",
          refusal("7001")?.contains("tmux") == true && refusal("7001")?.contains("Nothing was queued") == true)
    check("NT-1: a record with a pane id is not refused", refusal("7002") == nil)
    check("NT-1: a Codex record is not this check's to refuse (the Claude-only refusal says it)",
          refusal("7003") == nil)
    check("NT-1: no record at all gives no opinion, the supervisor decides", refusal("7999") == nil)
    check("NT-1: an old record under another terminal program with no tmux session is NOT refused here "
          + "(P2-of 8fdfd18: it may be a tmux window, so the supervisor decides)",
          refusal("7004") == nil)
    put("7007", pane: "", terminal: "ghostty")
    check("NT-1: a new record with an empty pane id under that terminal is still refused",
          refusal("7007")?.contains("Nothing was queued") == true)
    check("NT-1: an old record that says nothing about the terminal gives no opinion",
          refusal("7005") == nil)
    check("NT-1: an old record with a tmux session name is not refused", refusal("7006") == nil)
    check("NT-1: a pid that is not live reads as no record, so no opinion",
          sessionModelNoTmuxRefusal(sessionKey: "7001", dir: dir, isLive: { _ in false }) == nil)

    // MARK: - NT-2 The supervisor refuses before it opens a terminal
    let outside = sessionModelPickNoTmux(environment: [:])
    check("NT-2: no TMUX_PANE refuses with the new outcome and types nothing",
          outside?.outcome == .refusedModelNoTmux && outside?.typed == false
              && outside?.detail?.contains("nothing was typed") == true)
    check("NT-2: an empty TMUX_PANE is outside tmux too",
          sessionModelPickNoTmux(environment: ["TMUX_PANE": ""])?.outcome == .refusedModelNoTmux)
    check("NT-2: a pane id leaves the pick to run", sessionModelPickNoTmux(environment: ["TMUX_PANE": "%1"]) == nil)

    // MARK: - NT-3 The screen read and the refusal share one judgement
    check("NT-3: the screen read still says outside tmux without a pane",
          tmuxPaneCapture(environment: [:]) == .outsideTmux
              && tmuxPaneCapture(environment: ["TMUX_PANE": ""]) == .outsideTmux)
    check("NT-3: and the shared judgement agrees on both",
          sessionModelPaneMissing([:]) && sessionModelPaneMissing(["TMUX_PANE": ""])
              && !sessionModelPaneMissing(["TMUX_PANE": "%3"]))

    // MARK: - NT-4 What the caller is told
    func answer(_ outcome: String, _ detail: String? = nil) -> SessionInputResult {
        SessionInputResult(epoch: 1, outcome: outcome, detail: detail, waitSeconds: nil)
    }
    let said = said(answer("refused-model-no-tmux"), sessionKey: "9")
    check("NT-4: the outcome is spelled as the log and the receipt spell it",
          SessionInputOutcome.refusedModelNoTmux.rawValue == "refused-model-no-tmux"
              && answer("refused-model-no-tmux").resolved == .refusedModelNoTmux)
    check("NT-4: it exits 7, which is not a delivery, and 7 is not a code another refusal uses",
          sessionInputExitCode(answer("refused-model-no-tmux")) == 7 && sessionModelNoTmuxExitCode == 7
              && !answer("refused-model-no-tmux").delivered
              && [1, 2, 3, 4, sessionInputWithdrawnExitCode, sessionInputComposerOnlyExitCode]
                  .allSatisfy { $0 != sessionModelNoTmuxExitCode })
    check("NT-4: it is worded as a refusal about tmux, never as a send",
          said.hasPrefix("refused:") && said.contains("tmux") && said.contains("nothing was typed")
              && !said.contains("sent"))
    check("NT-4: the other model refusals keep their codes",
          sessionInputExitCode(answer("refused-model-screen")) == 3
              && sessionInputExitCode(answer("refused-model-missing")) == 3
              && sessionInputExitCode(answer("refused-dialog")) == 6)
    check("NT-4: the usage says exit 7",
          sessionModelUsage.contains("7 the window is not in tmux") && tallyUsageHead.contains("exit 7)"))

    // MARK: - NT-6 The two orders, as source order
    let pickSource = (try? String(contentsOfFile: "TallyCLI/SessionModelPick.swift", encoding: .utf8)) ?? ""
    let commandSource = (try? String(contentsOfFile: "TallyCLI/SessionInputCommand.swift", encoding: .utf8)) ?? ""
    let wrapperHead = "func runSessionModelPick(_ request: SessionInputRequest, draft: SessionInputDraftGuard,"
    let wrapper = pickSource.range(of: wrapperHead).map { String(pickSource[$0.lowerBound...]) } ?? ""
    let guardAt = wrapper.range(of: "sessionModelPickNoTmux(")
    let ttyAt = wrapper.range(of: "open(\"/dev/tty\"")
    check("NT-6: the supervisor's refusal is asked before /dev/tty is opened",
          guardAt != nil && ttyAt != nil && guardAt!.lowerBound < ttyAt!.lowerBound)
    let cliAt = commandSource.range(of: "sessionModelNoTmuxRefusal(")
    let writeAt = commandSource.range(of: "try queuePinnedRequest(request, sessionKey: sessionKey")
    let sweepAt = commandSource.range(of: "sweepDeadSessionRequests(dir: sessionInputDir)")
    let returnAt = commandSource.range(of: "exitCode: sessionModelNoTmuxExitCode)")
    check("NT-6: the CLI's refusal is asked before anything is swept or written, and returns 7 itself",
          cliAt != nil && writeAt != nil && sweepAt != nil && returnAt != nil
              && cliAt!.lowerBound < returnAt!.lowerBound && returnAt!.lowerBound < sweepAt!.lowerBound
              && sweepAt!.lowerBound < writeAt!.lowerBound)
    check("NT-6: and only a model pick asks it",
          commandSource.contains("requestIntent == sessionModelRequestIntent,\n       let noTmux = sessionModelNoTmuxRefusal("))

    // MARK: - NT-7 The supervisor's own environment, not the child's
    check("NT-7: the wrapper judges ProcessInfo's environment, which is the supervisor's",
          wrapper.contains("sessionModelPickNoTmux(environment: ProcessInfo.processInfo.environment)")
              && !wrapper.contains("sessionModelPickNoTmux(environment: environment)"))

    // MARK: - NT-8 A herdr terminal is a screen too (B-5936, 12-08)
    func tmuxOrHerdr(_ environment: [String: String], socket: Bool = true) -> PaneSource? {
        paneSource(environment, fileExists: { _ in socket })
    }
    let herdrEnv = ["HC_TERMINAL_ID": "t5", "HC_TERMINAL_SOCKET": "/tmp/herdr.sock"]
    check("NT-8: a herdr terminal is read over its socket, the current screen only, with no executable",
          tmuxOrHerdr(herdrEnv) == .herdrCore(terminal: "t5", socket: "/tmp/herdr.sock"))
    check("NT-8: a tmux pane still reads with capture-pane, and wins when both are set",
          tmuxOrHerdr(herdrEnv.merging(["TMUX_PANE": "%3"]) { $1 })
              == .tmux(PaneCaptureCommand(executable: "/usr/bin/env",
                                          arguments: ["tmux", "capture-pane", "-p", "-t", "%3"])))
    check("NT-8: no socket file is no screen", tmuxOrHerdr(herdrEnv, socket: false) == nil)
    check("NT-8: an empty id or an empty socket path is no screen",
          tmuxOrHerdr(herdrEnv.merging(["HC_TERMINAL_ID": ""]) { $1 }) == nil
              && tmuxOrHerdr(herdrEnv.merging(["HC_TERMINAL_SOCKET": ""]) { $1 }) == nil
              && tmuxOrHerdr(["HC_TERMINAL_ID": "t5"]) == nil)
    check("NT-8: a flag-looking id is no screen", tmuxOrHerdr(herdrEnv.merging(["HC_TERMINAL_ID": "--help"]) { $1 }) == nil)
    check("NT-8: the refusal judges the same way (a missing socket file is still outside tmux)",
          sessionModelPaneMissing(["HC_TERMINAL_ID": "t5", "HC_TERMINAL_SOCKET": "/nonexistent/herdr.sock"])
              && sessionModelPaneMissing([:]) && !sessionModelPaneMissing(["TMUX_PANE": "%3"]))
    let herdrSource = PaneSource.herdrCore(terminal: "t5", socket: "/tmp/herdr.sock")
    var ran: [(String, [String], TimeInterval)] = []
    var asked: [(String, String)] = []
    func stub(_ run: CommandRun) -> (String, [String], TimeInterval) -> CommandRun {
        { ran.append(($0, $1, $2)); return run }
    }
    func answer(_ status: String, _ text: String) -> FfiHerdrAnswer { FfiHerdrAnswer(status: status, text: text) }
    func direct(_ answer: FfiHerdrAnswer) -> (String, String) -> FfiHerdrAnswer {
        { asked.append(($0, $1)); return answer }
    }
    check("NT-8: no source is outsideTmux and reads nothing",
          screenReading(nil, run: stub(.output("x")), herdrRead: direct(answer("ok", "x"))) == .outsideTmux
              && ran.isEmpty && asked.isEmpty)
    check("NT-8: a herdr read asks the socket for the terminal and runs no command",
          screenReading(herdrSource, run: stub(.output("never")), herdrRead: direct(answer("ok", "screen"))) == .text("screen")
              && asked.last?.0 == "/tmp/herdr.sock" && asked.last?.1 == "t5" && ran.isEmpty)
    check("NT-8: a failed, gone or empty herdr read is unreadable, not outsideTmux",
          screenReading(herdrSource, herdrRead: direct(answer("failed", "why"))) == .unreadable("exit", rc: 1)
              && screenReading(herdrSource, herdrRead: direct(answer("gone", "why"))) == .unreadable("exit", rc: 1)
              && screenReading(herdrSource, herdrRead: direct(answer("ok", ""))) == .unreadable("empty")
              && screenReading(herdrSource, herdrRead: direct(answer("ok", "  \n"))) == .unreadable("empty"))
    check("NT-8: a herdr read the core marked partial keeps its text apart, and is no text",
          screenReading(herdrSource, herdrRead: direct(answer("partial", "  menu  \n"))) == .partial("menu")
              && screenReading(herdrSource, herdrRead: direct(answer("partial", ""))) == .partial("")
              && screenReading(herdrSource, herdrRead: direct(answer("partial", "menu"))).text == nil)
    // The screen read no longer starts a core (B-5936 B2a): with no core listening and a stand-in `hc`,
    // `herdr-core` and `herdr` first on PATH, the read finds nothing, runs none of them, makes no socket.
    let standIns = FileManager.default.temporaryDirectory.appendingPathComponent("tally-nocore-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: standIns, withIntermediateDirectories: true)
    let ranMark = standIns.appendingPathComponent("ran").path
    for name in ["hc", "herdr", "herdr-core"] {
        let file = standIns.appendingPathComponent(name)
        try? "#!/bin/sh\n/usr/bin/touch \(ranMark)\nexit 99\n".write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }
    let pathBefore = String(cString: getenv("PATH") ?? strdup(""))
    setenv("PATH", standIns.path + ":" + pathBefore, 1)
    let noCore = standIns.appendingPathComponent("absent.sock").path
    let readWithoutCore = screenReading(.herdrCore(terminal: "t5", socket: noCore))
    setenv("PATH", pathBefore, 1)
    check("NT-8: the screen read starts no core: unreadable, no stand-in ran, no socket appeared",
          readWithoutCore == .unreadable("exit", rc: 1) && !FileManager.default.fileExists(atPath: ranMark)
              && !FileManager.default.fileExists(atPath: noCore))
    let screenSource = (try? String(contentsOfFile: "TallyCLI/SessionScreenMenu.swift", encoding: .utf8)) ?? ""
    check("NT-8: the herdr branch has no process to run (no executable, no Process, no hc)",
          !screenSource.isEmpty && !screenSource.contains("herdrCoreBinary") && !screenSource.contains("herdr-core\"")
              && !screenSource.contains("Process()") && !screenSource.contains("\"/hc\""))
    // A real `herdr-core read` of a herdr terminal that printed the ownership dialog (hc 0.1.23, 2026-12-08),
    // account de-identified. runCommand trims it, so the reading is the trimmed text.
    let herdrRead = (try? String(contentsOfFile: "tests/supervisor/fixtures/herdr-owner-dialog-read-2026-12-08.txt",
                                 encoding: .utf8)) ?? ""
    let herdrText = screenReading(herdrSource, herdrRead: direct(answer("ok", herdrRead))).text
    check("NT-8: that real herdr read is the ownership dialog for account-b, cursor on Exit, Copy offered",
          !herdrRead.isEmpty && !herdrRead.contains("\u{1B}") && herdrText.flatMap(ownerDialogScreen)?.stage == .ask
              && herdrText.map { ownerDialogProof($0, accounts: OwnerCopyAccounts(from: nil, to: "account-b@example.com")) }
                  == .success(.ask(rows: [.exit, .login, .copy], cursor: .exit)))
    put("7008", pane: "")
    SessionLaunchRecord(cwd: "/tmp", args: [], tmuxSession: "", terminal: "", provider: "claude", tmuxPane: "",
                        herdrTerminal: "t5").write(pid: "7009", dir: dir)
    check("NT-8: the CLI does not refuse a herdr window's pick, and still refuses a plain one",
          refusal("7009") == nil && refusal("7008")?.contains("Nothing was queued") == true)
    check("NT-8: a new launch record keeps the herdr terminal id",
          SessionLaunchRecord.current(provider: "claude", args: [], cwd: "/tmp",
                                      environment: ["HC_TERMINAL_ID": "t5"], tmuxName: { nil })
              .herdrTerminal == "t5")
}
