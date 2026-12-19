import Foundation

// `--keep-running` and `tally attach` (TerminalHostCommand.swift, SendAddressPublish.swift): the
// argv grammar, the refusals before any side effect, and the whole path against a REAL tmux on an
// isolated socket: a supervisor stand-in publishes its binding the way the supervisor does, the
// roster resolves the address, and `runAttach` hands back the tmux command for exactly that pane.
// What the crate decides is asserted in rust/crates/terminal-host/tests; what is asserted here is
// that this side asks it the right question and maps its answer to the exit codes.
//
// The tmux server is the harness's own: a socket under a scratch directory made here, and
// `kill-server` is only sent to a socket inside it.

private func hostRun(_ tool: String, _ args: [String], environment: [String: String]? = nil) -> (rc: Int32, out: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = args
    var env = environment ?? ProcessInfo.processInfo.environment
    env["TMUX"] = nil
    env["TMUX_PANE"] = nil
    process.environment = env
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return (-1, "") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try? pipe.fileHandleForReading.close()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

private func hostTmuxBinary() -> String? {
    ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first { FileManager.default.isExecutableFile(atPath: $0) }
        ?? ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":")
            .map { "\($0)/tmux" }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

func runTerminalHostChecks() {
    // MARK: - The grammar

    func keepAsked(_ arguments: [String], interactive: Bool = true) -> FfiKeepRunning {
        terminalHostKeepRunning(arguments: arguments, interactive: interactive)
    }
    func keepInner(_ arguments: [String]) -> [String]? {
        let decision = keepAsked(arguments)
        return decision.kind == "keep" ? decision.inner : nil
    }
    func keepRefusal(_ arguments: [String], interactive: Bool = true) -> String? {
        let decision = keepAsked(arguments, interactive: interactive)
        return decision.kind == "refused" ? decision.text : nil
    }

    check("--keep-running on claude, codex and start is taken out of what the pane runs",
          keepInner(["claude", "--keep-running", "--model", "opus"]) == ["claude", "--model", "opus"]
              && keepInner(["codex", "resume", "--keep-running"]) == ["codex", "resume"]
              && keepInner(["start", "--keep-running"]) == ["start"])
    check("without the flag, or on another command, or after a bare --, nothing is kept running",
          keepAsked(["claude", "--model", "opus"]).kind == "not_requested"
              && keepAsked(["status", "--keep-running"]).kind == "not_requested"
              && keepAsked(["claude", "--", "--keep-running"]).kind == "not_requested"
              && keepAsked([]).kind == "not_requested")
    check("the words after a bare -- reach the pane untouched",
          keepInner(["claude", "--keep-running", "--", "fix", "--keep-running"])
              == ["claude", "--", "fix", "--keep-running"])
    check("no terminal, or --print, is refused before anything starts",
          keepRefusal(["claude", "--keep-running"], interactive: false)?.contains("terminal") == true
              && keepRefusal(["claude", "--keep-running", "-p", "hi"])?.contains("--print") == true
              && keepRefusal(["claude", "--keep-running", "--print"]) != nil
              && keepRefusal(["claude", "--keep-running", "--", "-p"]) == nil
              && keepRefusal(["claude", "--keep-running", "--model", "opus"]) == nil)
    // A fake `gemini` on a scratch PATH: the plan is Rust's (agent-census start.rs), Swift only hands it PATH.
    let fakeBin = FileManager.default.temporaryDirectory.appendingPathComponent("tally-fake-gemini-\(getpid())")
    try? FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: fakeBin.appendingPathComponent("gemini").path,
                                   contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
    func geminiArgv(_ args: [String], path: String? = nil) -> [String]? {
        if case .gemini(let argv) = startPlan(pathVar: path ?? fakeBin.path, args: args) { return Array(argv.dropFirst()) }
        return nil
    }
    func isProject(_ args: [String]) -> Bool {
        if case .project = startPlan(pathVar: fakeBin.path, args: args) { return true }
        return false
    }
    check("start --provider gemini hands Gemini its own arguments, a leading -- dropped, and nothing else is Gemini",
          geminiArgv(["--provider", "gemini", "--", "--model", "x"]) == ["--model", "x"]
              && geminiArgv(["--provider", "gemini"]) == []
              && geminiArgv(["--provider", "gemini", "-m", "x"]) == ["-m", "x"]
              && isProject(["--provider", "codex"]) && isProject(["--model", "--provider", "gemini"]) && isProject([]))
    if case .refused(let message, let code) = startPlan(pathVar: "", args: ["--provider", "gemini"]) {
        check("a missing gemini is said plainly and ends with exit code 1", message.contains("gemini is not installed") && code == 1)
    } else {
        check("a missing gemini is said plainly and ends with exit code 1", false)
    }
    try? FileManager.default.removeItem(at: fakeBin)
    check("a kept-running Codex tool command is refused as a one-shot with exit code 2, other commands are not",
          terminalHostKeepRunningToolRefusal(provider: "codex", args: ["model-resolve"])?.exitCode == 2
              && terminalHostKeepRunningToolRefusal(provider: "codex", args: ["model-resolve"])?.text.contains("requires an interactive session") == true
              && terminalHostKeepRunningToolRefusal(provider: "claude", args: ["model-resolve"]) == nil
              && terminalHostKeepRunningToolRefusal(provider: "codex", args: ["--model", "x"]) == nil)
    check("--keep-running with Gemini is refused before a host exists, and a Claude start still is not",
          keepRefusal(["start", "--provider", "gemini", "--keep-running"])?.contains("Gemini") == true
              && keepRefusal(["start", "--provider", "gemini", "--keep-running"], interactive: false)?.contains("Gemini") == true
              && keepRefusal(["start", "--keep-running"]) == nil)

    // MARK: - A window nobody supervises has no address, so it is not kept running

    // One cell per route: the pane's own decision (`resolveLaunch`) asked what `--keep-running`
    // asks before it starts a host. The words are literals, not read back from the function.
    let kNow = Date(timeIntervalSince1970: 1_800_000_000)
    func kRow(_ provider: String, _ label: String) -> Snapshot.Account {
        Snapshot.Account(id: "\(provider):\(label)", provider: provider, label: label, launchHome: "/tmp/\(label)",
                         sessionRemaining: 90, weeklyRemaining: 90, modelRemaining: 90,
                         sessionResetsAt: kNow.addingTimeInterval(4 * 3600),
                         weeklyResetsAt: kNow.addingTimeInterval(100 * 3600),
                         modelResetsAt: kNow.addingTimeInterval(100 * 3600), modelWindowName: "fable",
                         resetCreditsAvailable: nil, isStale: false, error: nil, refreshedAt: kNow)
    }
    func keepText(_ providerID: String, args: [String] = [], account: String? = nil,
                  env: [String: String] = [:], rows: [Snapshot.Account]? = nil,
                  policy: LaunchPolicy = LaunchPolicy()) -> String? {
        guard let provider = providers.first(where: { $0.id == providerID }) else { return "no provider" }
        let snapshot = rows.map { Snapshot(version: 2, generatedAt: kNow, accounts: $0) }
        let decision = resolveLaunch(provider, intent: launchIntent(provider, args: args, accountFlag: account,
                                                                   stdoutIsTTY: true, environment: env),
                                     readings: LaunchReadings(snapshot: snapshot, policy: policy,
                                                              pinnedBy: "pinned in Tally", primaryModel: "fable",
                                                              reserves: .none, quarantined: [], clearance: false,
                                                              now: kNow))
        return keepRunningUnsupervisedText(decision.supervision, route: decision.route)
    }
    let tail = "This launch has no address for tally attach. "
    let work = [kRow("claude", "Work")]
    let codexWork = [kRow("codex", "Work")]
    var pinGone = LaunchPolicy()
    pinGone.mode = "manual"
    pinGone.pinnedAccountID = "claude:Gone"
    pinGone.pinnedHome = "/tmp/Gone"
    var codexPinGone = pinGone
    codexPinGone.pinnedAccountID = "codex:Gone"
    let optedOut = "--keep-running requires a supervised session. With handoff disabled, this launch has no "
        + "address for tally attach. Remove --no-handoff or unset TALLY_AUTO_HANDOFF, then retry."
    check("keep-running: a Claude pick and a Claude pin run under a supervisor, so they are kept",
          keepText("claude", rows: work) == nil
              && keepText("claude", rows: work, policy: { var p = LaunchPolicy(); p.mode = "manual"
                  p.pinnedAccountID = "claude:Work"; return p }()) == nil)
    check("keep-running: Claude --account has no address and says how out",
          keepText("claude", account: "Work", rows: work)
              == "--keep-running cannot be used with --account for Claude. " + tail
              + "Omit --account to let Tally choose, or run without --keep-running to use that account.")
    check("keep-running: Claude on an exported CLAUDE_CONFIG_DIR is refused",
          keepText("claude", env: ["CLAUDE_CONFIG_DIR": "/tmp/Work"], rows: work)
              == "--keep-running cannot be used with CLAUDE_CONFIG_DIR set for this launch. " + tail
              + "Unset CLAUDE_CONFIG_DIR and retry, or run without --keep-running to use that home.")
    check("keep-running: a Claude pin missing from the account list is refused",
          keepText("claude", rows: work, policy: pinGone)
              == "--keep-running cannot use a pinned Claude account missing from Tally's account list. " + tail
              + "Sign in to that account in Tally or clear the pin, then retry.")
    let noAccount = "--keep-running needs an eligible Claude account in Tally. " + tail
        + "Open Tally to sign in or select an eligible account, then retry."
    check("keep-running: Claude with no snapshot, or no eligible account, is refused",
          keepText("claude") == noAccount && keepText("claude", rows: []) == noAccount)
    check("keep-running: handoff turned off is refused for Claude and Codex, by flag and by variable",
          keepText("claude", args: ["--no-handoff"], rows: work) == optedOut
              && keepText("claude", env: ["TALLY_AUTO_HANDOFF": "0"], rows: work) == optedOut
              && keepText("codex", args: ["--no-handoff"], rows: codexWork) == optedOut
              && keepText("codex", env: ["TALLY_AUTO_HANDOFF": "0"], rows: codexWork) == optedOut)
    check("keep-running: Codex is monitored on every route, so --account, an exported home, a missing pin "
          + "and a bare launch are all kept",
          keepText("codex", account: "Work", rows: codexWork) == nil
              && keepText("codex", env: ["CODEX_HOME": "/tmp/Work"], rows: codexWork) == nil
              && keepText("codex", rows: codexWork, policy: codexPinGone) == nil
              && keepText("codex") == nil)
    check("keep-running: a Codex one-shot command has no session to keep",
          keepText("codex", args: ["exec", "hi"], rows: codexWork)
              == "--keep-running requires an interactive session. This command has no address for tally "
              + "attach. Start an interactive session or run this command without --keep-running.")

    // MARK: - The report

    let row = StatusReport.Session(accountID: "claude:.claude", supervisorPid: 4_000, state: "idle", provider: "claude",
                                   supervised: true, address: "t7", terminalHost: "tally_tmux",
                                   capabilities: .init(attach: true))
    let encoded = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(row))) as? [String: Any] ?? [:]
    check("status --json lists terminalHost and capabilities.attach, and nothing private",
          encoded["terminalHost"] as? String == "tally_tmux"
              && (encoded["capabilities"] as? [String: Any])?["attach"] as? Bool == true
              && !(String(data: (try? JSONEncoder().encode(row)) ?? Data(), encoding: .utf8) ?? "").contains("socket"))
    let bound = (encoded["capabilities"] as? [String: Any]) ?? [:]
    let ttyRow = StatusReport.Session(accountID: "claude:.claude", supervisorPid: 4_001, state: "idle", provider: "claude",
                                       supervised: true, address: "t8", terminalHost: "tty",
                                       capabilities: .init(attach: false))
    let unboundCaps = ((try? JSONSerialization.jsonObject(with: JSONEncoder().encode(ttyRow))) as? [String: Any])?["capabilities"]
        as? [String: Any] ?? [:]
    check("status --json lists read_screen, read_history and wait_text with the host, snake_case",
          ["read_screen", "read_history", "wait_text"].allSatisfy { bound[$0] as? Bool == true && unboundCaps[$0] as? Bool == false }
              && bound["readScreen"] == nil)
    // MARK: - Against a real tmux

    guard let tmux = hostTmuxBinary() else {
        check("these checks need tmux", false)
        return
    }
    // /private/tmp, not /tmp: the crate canonicalizes the socket path it publishes.
    let root = URL(fileURLWithPath: "/private/tmp/ths-\(getpid())")
    // Other checks of this suite replace PATH; the crate is told which tmux to run.
    setenv("TALLY_TMUX", tmux, 1)
    try? FileManager.default.removeItem(at: root)
    let state = root.appendingPathComponent(".tally/supervisor-state")
    let hosts = root.appendingPathComponent(".tally/hosts")
    try? FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: hosts, withIntermediateDirectories: true)
    var sockets: [String] = []
    defer {
        for socket in sockets where socket.hasPrefix(root.path + "/") { _ = hostRun(tmux, ["-S", socket, "kill-server"]) }
        try? FileManager.default.removeItem(at: root)
    }

    /// One window the way the launcher opens it (a server of its own, one pane), and the supervisor
    /// inside it publishing: the pane's process stands in for the supervisor. `publish: false`
    /// leaves it as an ordinary window that nothing bound.
    func openWindow(_ name: String, publish: Bool = true, user: Bool = false,
                    shell: String? = nil) -> (socket: String, supervisor: Int, pane: String)? {
        // `user`: the user's own tmux, whose socket is not under the hosts directory.
        let socket = (user ? root : hosts).appendingPathComponent("\(name).sock").path
        sockets.append(socket)
        guard hostRun(tmux, ["-S", socket, "-f", "/dev/null", "new-session", "-d", "-s", "tally-\(name)",
                             "--"] + (shell.map { ["/bin/sh", "-c", $0] } ?? ["/bin/sleep", "600"])).rc == 0
        else { return nil }
        let parts = hostRun(tmux, ["-S", socket, "display-message", "-p", "#{pane_id} #{pane_pid} #{pid} #{pane_tty}"])
            .out.split(separator: " ").map(String.init)
        guard parts.count == 4, let supervisor = Int(parts[1]) else { return nil }
        if publish {
            setenv("TMUX", "\(socket),\(parts[2]),0", 1)
            setenv("TMUX_PANE", parts[0], 1)
            _ = publishSendAddress(pid: String(supervisor), provider: "claude", checkout: "/x/repo", phase: "idle",
                                   childPid: nil, conversationID: nil, dir: state, tty: { parts[3] })
            unsetenv("TMUX")
            unsetenv("TMUX_PANE")
        }
        return (socket, supervisor, parts[0])
    }
    /// The facts `liveSessionProjectCandidates` reads beside a row: the supervisor's start and the sidecar's binding.
    func listed(_ row: SessionProjectCandidate) -> SessionProjectCandidate {
        var row = row
        guard let supervisor = row.supervisorPid else { return row }
        row.supervisorStart = sendAddressStart(pid_t(supervisor))
        row.bindingId = readSendAddress(pid: String(supervisor), dir: state)?.bindingID
        return row
    }
    func candidate(_ window: (socket: String, supervisor: Int, pane: String)) -> SessionProjectCandidate {
        listed(SessionProjectCandidate(pid: nil, directory: "/x/repo", provider: "claude", state: "idle",
                                       address: readSendAddress(pid: String(window.supervisor), dir: state)?.address,
                                       supervisorPid: window.supervisor))
    }
    func attach(_ address: String, _ rows: [SessionProjectCandidate]) -> (rc: Int32, argv: [String]) {
        var argv: [String] = []
        var said: [String] = []
        let previous = warnTee
        warnTee = { said.append($0) }
        defer { warnTee = previous }
        let rc = runAttach(args: [address], sessions: { rows }, environment: [:], dir: state,
                           exec: { argv = $0; return 0 })
        if rc != 0 { print("  attach \(address) -> rc \(rc): \(said.joined(separator: " | "))") }
        return (rc, argv)
    }

    guard let one = openWindow("a"), let two = openWindow("b"), let plain = openWindow("c", publish: false) else {
        check("a tmux server could be started on a scratch socket", false)
        return
    }
    let (rowOne, rowTwo, rowPlain) = (candidate(one), candidate(two), candidate(plain))
    check("both published windows have their own address; the unpublished one has none",
          rowOne.address != nil && rowTwo.address != nil && rowOne.address != rowTwo.address
              && rowPlain.address == nil)
    check("status reads tally_tmux with attach for a bound window and tty without",
          readTerminalHost(pid: String(one.supervisor), dir: state).host == "tally_tmux"
              && readTerminalHost(pid: String(one.supervisor), dir: state).attach
              && readTerminalHost(pid: String(plain.supervisor), dir: state).host == "tty"
              && !readTerminalHost(pid: String(plain.supervisor), dir: state).attach
              && readTerminalHost(pid: "99999999", dir: state).host == "unknown")

    let first = attach(rowOne.address ?? "", [rowOne, rowTwo, rowPlain])
    check("attach to a published address execs tmux on that window's own socket and nothing else's",
          first.rc == 0 && first.argv.contains(one.socket) && first.argv.contains { $0.hasPrefix("attach-session -t ") }
              && !first.argv.contains(two.socket))
    let second = attach(rowTwo.address ?? "", [rowOne, rowTwo, rowPlain])
    check("the other window's address goes to the other window",
          second.rc == 0 && second.argv.contains(two.socket) && !second.argv.contains(one.socket))

    // `tally session machine attach`: the same host guards, reached only when all four values still name the window.
    let counter = sendAddressCounterDir(stateDir: state)
    _ = ffiMachineAttachPick(candidates: [], counterDir: counter.path, nodeId: "", address: "t1", supervisorPid: 1,
                             supervisorStart: "s") // makes this Mac's node id
    let node = (try? String(contentsOf: counter.appendingPathComponent("node-id"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    func machineAttach(_ row: SessionProjectCandidate, rows: [SessionProjectCandidate], node: String = node,
                       pid: Int? = nil, start: String? = nil, address: String? = nil,
                       viewer: Bool = false) -> (rc: Int32, argv: [String], said: String, viewed: Bool) {
        var argv: [String] = []
        var said: [String] = []
        var viewed = false
        let previous = warnTee
        warnTee = { said.append($0) }
        defer { warnTee = previous }
        let rc = runSessionMachineAttach(
            ["--node", node, "--address", address ?? row.address ?? "", "--supervisor-pid",
             String(pid ?? row.supervisorPid ?? 0), "--supervisor-start", start ?? row.supervisorStart ?? ""],
            sessions: { rows }, environment: [:], dir: state, exec: { argv = $0; return 0 },
            herdrViewer: { _, _, _, _ in viewed = true; return FfiViewerEnd(exitCode: 0, message: "") })
        return (rc, argv, said.joined(separator: " | "), viewed)
    }
    let all = [rowOne, rowTwo, rowPlain]
    let viaMachine = machineAttach(rowOne, rows: all)
    check("machine attach with all four values execs the same tmux command `tally attach` does",
          !node.isEmpty && viaMachine.rc == 0 && viaMachine.argv == first.argv)
    let reusedAddress = machineAttach(rowOne, rows: all, pid: rowTwo.supervisorPid)
    let reusedPid = machineAttach(rowOne, rows: all, start: "an older start")
    let anotherMac = machineAttach(rowOne, rows: all, node: "00000000-0000-4000-8000-000000000000")
    let noSuchWindow = machineAttach(rowOne, rows: all, pid: 999_999, start: "x", address: "t99")
    check("machine attach refuses a pid, a start or a Mac that differs, and execs nothing",
          reusedAddress.rc == 4 && reusedAddress.said.hasPrefix("stale_target: ") && reusedAddress.argv.isEmpty
              && reusedPid.rc == 4 && reusedPid.argv.isEmpty && anotherMac.rc == 5
              && anotherMac.said.hasPrefix("node_mismatch: ") && anotherMac.argv.isEmpty
              && noSuchWindow.rc == 3 && noSuchWindow.said.hasPrefix("window_not_found: ") && noSuchWindow.argv.isEmpty)
    check("machine attach arguments must be the four flags once each, with a pid that is a number",
          machineAttachArguments(["--node", "n", "--address", "t1", "--supervisor-pid", "12", "--supervisor-start", "a b"])?.start == "a b"
              && machineAttachArguments(["--node", "n", "--address", "t1", "--supervisor-pid", "x", "--supervisor-start", "s"]) == nil
              && machineAttachArguments(["--node", "n", "--node", "m", "--address", "t1", "--supervisor-pid", "1", "--supervisor-start", "s"]) == nil
              && machineAttachArguments(["--node", "n", "--address", "t1; id", "--supervisor-pid", "1", "--supervisor-start", "s"]) == nil
              && runSessionMachineAttach(["--node", "n"], sessions: { [] }, exec: { _ in 0 }) == 2)

    // A window in the user's own tmux comes back to its exact pane, guarded by tmux itself.
    if let mine = openWindow("u", user: true) {
        let rowMine = candidate(mine)
        let reading = readTerminalHost(pid: String(mine.supervisor), dir: state)
        let theirs = attach(rowMine.address ?? "", [rowMine, rowOne])
        check("a window in the user's own tmux says tmux and attach, and does not claim to be readable",
              reading.host == "tmux" && reading.attach && !reading.readScreen && !reading.nativeState
                  && !reading.screenState)
        check("attach to it execs tmux's own guard on that pane id (-t %N), on its own socket",
              theirs.rc == 0 && theirs.argv.contains(mine.socket) && theirs.argv.contains("if-shell")
                  && theirs.argv.firstIndex(of: "-t").flatMap { theirs.argv[$0 + 1] } == mine.pane
                  && theirs.argv.contains("attach-session -t \(mine.pane)") && !theirs.argv.contains(one.socket))
    } else {
        check("a window in the user's own tmux could be started", false)
    }
    // herdr: recorded with its own name, never reconnected.
    let herdrWindow = (pid: Int(getpid()), tty: "/dev/ttys777")
    setenv("HC_TERMINAL_ID", "t5", 1)
    setenv("HC_TERMINAL_SOCKET", "/x/herdr-core.sock", 1)
    _ = publishSendAddress(pid: String(herdrWindow.pid), provider: "claude", checkout: "/x/repo", phase: "idle",
                           childPid: nil, conversationID: nil, dir: state, tty: { herdrWindow.tty })
    unsetenv("HC_TERMINAL_ID")
    unsetenv("HC_TERMINAL_SOCKET")
    let herdrRow = listed(SessionProjectCandidate(
        pid: nil, directory: "/x/repo", provider: "claude", state: "idle",
        address: readSendAddress(pid: String(herdrWindow.pid), dir: state)?.address,
        supervisorPid: herdrWindow.pid))
    let herdrReading = readTerminalHost(pid: String(herdrWindow.pid), dir: state)
    check("a herdr window says herdr_core and offers nothing",
          herdrReading.host == "herdr_core" && !herdrReading.attach && !herdrReading.readScreen)
    var herdrSaid: [String] = []
    let previousWarn = warnTee
    warnTee = { herdrSaid.append($0) }
    let herdrRc = runAttach(args: [herdrRow.address ?? ""], sessions: { [herdrRow] }, environment: [:], dir: state,
                            exec: { _ in 0 })
    warnTee = previousWarn
    check("attach to a herdr window is unsupported_host (7) and names its terminal",
          herdrRc == 7 && herdrSaid.joined().contains("t5") && herdrSaid.joined().contains("/x/herdr-core.sock"))
    let herdrViaMachine = machineAttach(herdrRow, rows: [herdrRow])
    check("machine attach to a herdr window without a bound core is unsupported_host (7) too",
          herdrViaMachine.rc == 7 && herdrViaMachine.said.hasPrefix("unsupported_host") && !herdrViaMachine.viewed
              && herdrViaMachine.argv.isEmpty)

    // A Core window whose terminal was shown to be this supervisor's (B-5936 B2a): Tally's own viewer
    // runs, with the state directory, this supervisor, its start time and the caller's own terminal id.
    let herdrStart = sendAddressStart(pid_t(herdrWindow.pid)) ?? ""
    let coreBound = """
        {"version":1,"supervisorPid":\(herdrWindow.pid),"supervisorStart":"\(herdrStart)","kind":"herdr_core",\
        "socket":"/x/herdr-core.sock","terminal":"t5","coreId":"C1","terminalPid":9001,"createdMs":1,\
        "tty":"/dev/ttys777"}
        """
    try? coreBound.write(toFile: state.appendingPathComponent("\(herdrWindow.pid).terminal-host-native-v1.json").path,
                     atomically: true, encoding: .utf8)
    var viewerCalls: [(String, UInt32, String, String?)] = []
    herdrSaid = []
    warnTee = { herdrSaid.append($0) }
    let viewedRc = runAttach(args: [herdrRow.address ?? ""], sessions: { [herdrRow] },
                             environment: ["HC_TERMINAL_ID": "t3"], dir: state, exec: { _ in 99 },
                             herdrViewer: { dir, pid, start, caller in
                                 viewerCalls.append((dir, pid, start, caller))
                                 return FfiViewerEnd(exitCode: 4, message: "stale_target: the core is gone")
                             })
    warnTee = previousWarn
    check("attach to a bound Core window runs the viewer (never exec) and ends with its exit code and message",
          viewedRc == 4 && viewerCalls.count == 1 && viewerCalls[0].0 == state.path
              && viewerCalls[0].1 == UInt32(herdrWindow.pid) && viewerCalls[0].2 == herdrStart
              && viewerCalls[0].3 == "t3" && herdrSaid == ["stale_target: the core is gone"])

    // S9: the look-at ledger moves only when the viewer ran to its end; a tmux attach execs away and records nothing.
    func ledger(_ pid: Int, _ start: String) {
        let text = "{\"owner\":\"\(start)\"}\n{\"seq\":1,\"conversationId\":\"c\",\"turnId\":\"t1\",\"endedAt\":\"2026-12-12T10:00:00.000Z\",\"outcome\":\"completed\",\"source\":\"claude_transcript\"}\n"
        try? text.write(to: state.appendingPathComponent("\(pid).turn-progress-v1"), atomically: true, encoding: .utf8)
    }
    func seenText(_ pid: Int) -> String? { try? String(contentsOf: state.appendingPathComponent("\(pid).seen-v1"), encoding: .utf8) }
    func attachedThenRead(_ row: SessionProjectCandidate, pid: Int, viewerExit: Int32) -> String? {
        try? FileManager.default.removeItem(at: state.appendingPathComponent("\(pid).seen-v1"))
        _ = runAttach(args: [row.address ?? ""], sessions: { [row] }, environment: [:], dir: state, exec: { _ in 0 },
                      herdrViewer: { _, _, _, _ in FfiViewerEnd(exitCode: viewerExit, message: "") })
        return seenText(pid)
    }
    ledger(herdrWindow.pid, herdrStart)
    let viewed = attachedThenRead(herdrRow, pid: herdrWindow.pid, viewerExit: 0)
    let viewerFailed = attachedThenRead(herdrRow, pid: herdrWindow.pid, viewerExit: 4)
    check("S9: a herdr viewer that ends with exit 0 moves `seen` to the ledger's count (1); one that fails writes nothing",
          viewed?.contains("\"seen\":1") == true && viewerFailed == nil)
    if let tmuxPid = rowOne.supervisorPid, let tmuxStart = rowOne.supervisorStart {
        ledger(tmuxPid, tmuxStart)
        check("S9: a tmux attach (exec, no way back) records nothing",
              attachedThenRead(rowOne, pid: tmuxPid, viewerExit: 0) == nil)
    } else {
        check("S9: the tmux window carries a supervisor pid and start", false)
    }

    // The refusals, each with its own exit code.
    check("an address nobody holds exits 3 and runs nothing",
          attach("t99999", [rowOne, rowTwo]).rc == 3 && attach("t99999", [rowOne, rowTwo]).argv.isEmpty)
    check("something that is not an address exits 2",
          attach("7", [rowOne]).rc == 2 && attach("T1", [rowOne]).rc == 2)
    let twin = listed(SessionProjectCandidate(pid: nil, directory: "/x/repo", provider: "claude", state: "idle",
                                              address: rowOne.address, supervisorPid: two.supervisor))
    let ambiguous = attach(rowOne.address ?? "", [rowOne, twin])
    check("an address held by two windows exits 8 and attaches to neither",
          ambiguous.rc == 8 && ambiguous.argv.isEmpty)
    // An ordinary-terminal window has its own published address (the roster only lists such windows).
    _ = publishSendAddress(pid: String(plain.supervisor), provider: "claude", checkout: "/x/repo", phase: "idle",
                           childPid: nil, conversationID: nil, dir: state)
    let plainAddress = readSendAddress(pid: String(plain.supervisor), dir: state)?.address ?? "t77777"
    let unbound = listed(SessionProjectCandidate(pid: nil, directory: "/x/repo", provider: "claude", state: "idle",
                                                 address: plainAddress, supervisorPid: plain.supervisor))
    let ordinary = attach(plainAddress, [unbound, rowOne])
    check("a window in an ordinary terminal is unsupported_host (exit 7), not the neighbour that is bound",
          ordinary.rc == 7 && ordinary.argv.isEmpty)
    let sleeping = listed(SessionProjectCandidate(pid: nil, directory: "/x/repo", provider: "claude", state: "sleeping",
                                                  address: rowTwo.address, supervisorPid: two.supervisor))
    check("a sleeping window still has its screen to come back to",
          attach(rowTwo.address ?? "", [sleeping]).rc == 0)
    // H1: the same sleeping window can be looked at but never typed into, and two sleeping windows
    // holding one address are ambiguous rather than "the first one".
    var typedInto = false
    if case .refused(let asleep) = resolveSessionTarget(SessionSendIntent(text: "x", target: rowTwo.address),
                                                        sessions: [sleeping], dir: state) {
        check("H1: a send to the lone sleeping window is refused asleep (exit 3), nothing queued",
              asleep.kind == .asleep && asleep.exitCode == 3)
    } else {
        typedInto = true
        check("H1: a send to the lone sleeping window is refused asleep (exit 3), nothing queued", false)
    }
    check("H1: …and no request slot exists for it", !typedInto
              && ((try? FileManager.default.contentsOfDirectory(atPath: sessionInputDir.path))?
                  .filter { $0.hasPrefix("\(two.supervisor)") } ?? []).isEmpty)
    var viewerCalled = false
    let twinSleeping = listed(SessionProjectCandidate(pid: nil, directory: "/x/repo", provider: "claude",
                                                      state: "sleeping", address: rowTwo.address,
                                                      supervisorPid: one.supervisor))
    let sleepingPair = runAttach(args: [rowTwo.address ?? ""], sessions: { [sleeping, twinSleeping] },
                                 environment: [:], dir: state, exec: { _ in 0 },
                                 herdrViewer: { _, _, _, _ in viewerCalled = true; return FfiViewerEnd(exitCode: 0, message: "") })
    check("H1: two sleeping windows with one address are ambiguous (exit 8): neither is attached, no viewer runs",
          sleepingPair == 8 && !viewerCalled)
    let inside = runAttach(args: [rowOne.address ?? ""], sessions: { [rowOne] },
                           environment: ["TMUX": "\(one.socket),1,0"], dir: state, exec: { _ in 0 })
    check("inside the same server attach switches the client (still a success)", inside == 0)

    // `tally read` and `tally wait-text`: the roster resolves the address, the crate reads the screen.
    if let shown = openWindow("d", shell: "echo SWIFT_SAW_THIS; exec sleep 600") {
        let rowShown = candidate(shown)
        let address = rowShown.address ?? ""
        func observe(_ verb: String, _ args: [String], _ rows: [SessionProjectCandidate]) -> FfiObserveResult {
            terminalHostObserve(verb: verb, args: args, stateDir: state.path, hostsDir: hosts.path,
                                candidates: rows.map(\.ffi))
        }
        var seen = observe("read", ["--target", address, "--json"], [rowShown, rowOne])
        for _ in 0..<50 where !seen.stdout.contains("SWIFT_SAW_THIS") {
            usleep(100_000)
            seen = observe("read", ["--target", address, "--json"], [rowShown, rowOne])
        }
        check("read prints the screen of the window the address names, not its neighbour's",
              seen.exitCode == 0 && seen.stdout.contains("SWIFT_SAW_THIS"))
        let waited = observe("wait-text", ["--target", address, "--timeout", "5", "--", "SWIFT_SAW_THIS"], [rowShown])
        check("wait-text prints the 1-based row and exits 0", waited.exitCode == 0 && waited.stdout == "1\n")
        let nobody = observe("read", ["--target", "t99999", "--json"], [rowShown, rowOne])
        check("an address nobody holds is not_found (3), reported as the one document",
              nobody.exitCode == 3 && nobody.stdout.contains("\"state\":\"not_found\""))
        let twinShown = listed(SessionProjectCandidate(pid: nil, directory: "/x/repo", provider: "claude", state: "idle",
                                                       address: address, supervisorPid: one.supervisor))
        check("an address held twice is ambiguous_target (8) and reads neither",
              observe("read", ["--target", address, "--json"], [rowShown, twinShown]).exitCode == 8)
        check("a window in an ordinary terminal is unsupported_host (7)",
              observe("read", ["--target", plainAddress, "--json"], [unbound, rowOne]).exitCode == 7)
        check("a sleeping window is still read",
              observe("read", ["--target", address], [listed(SessionProjectCandidate(
                pid: nil, directory: "/x/repo", provider: "claude", state: "sleeping", address: address,
                supervisorPid: shown.supervisor))]).stdout.contains("SWIFT_SAW_THIS"))
        let reused = listed(SessionProjectCandidate(pid: nil, directory: "/x/repo", provider: "claude", state: "idle",
                                                    address: "t88888", supervisorPid: shown.supervisor))
        check("a pid that no longer holds the address is stale_target (4), for read and for attach",
              observe("read", ["--target", "t88888", "--json"], [reused]).exitCode == 4
                  && attach("t88888", [reused]).rc == 4)
        check("a repeated --target and an address that is not canonical are usage (2), not a window",
              observe("read", ["--target", address, "--target", address, "--json"], [rowShown]).exitCode == 2
                  && observe("wait-text", ["--target", address, "--target", "t99", "--", "x"], [rowShown]).exitCode == 2
                  && ["t0", "t01", "t3w5e11264sgsg"].allSatisfy { observe("read", ["--target", $0], [rowShown]).exitCode == 2 })
        let literal = observe("wait-text", ["--target", address, "--timeout", "1", "--", "--help"], [rowShown])
        let missing = observe("wait-text", ["--target", address], [rowShown])
        if literal.exitCode != 124 || missing.exitCode != 2 {
            print("  wait-text: \(literal.exitCode) \(literal.stderr) / \(missing.exitCode) \(missing.stderr)")
        }
        check("wait-text takes --help after -- as the text, and a missing text is usage (2)",
              literal.exitCode == 124 && missing.exitCode == 2)
    } else {
        check("a window that prints could be started", false)
    }

    _ = hostRun(tmux, ["-S", one.socket, "kill-server"])
    let gone = attach(rowOne.address ?? "", [rowOne, rowTwo])
    check("a window whose tmux server died is stale_target (exit 4), not the neighbour that lives",
          gone.rc == 4 && gone.argv.isEmpty)
    check("and the live neighbour still attaches",
          attach(rowTwo.address ?? "", [rowOne, rowTwo]).rc == 0)
}
