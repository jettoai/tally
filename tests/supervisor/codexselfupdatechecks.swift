import Foundation

// A Codex window replacing its own supervisor image (TallyCLI/CodexSelfUpdate.swift, B-5936). The
// release rule and the argv shapes are Rust (claude-state `codex::judge`, `launch_args`); what is
// here is the Swift half: the vector the exec runs, the launcher predicting the same account, the
// gate order, and the wiring in the supervisor loop. Expected values are written out by hand.

func runCodexSelfUpdateChecks() {
    let thread = "0199aaaa-bbbb-cccc-dddd-eeeeffff0001"
    let home = "/tmp/cu-homes/.codex1"
    let cwd = "/tmp/cu-work"

    check("a resumed conversation without turn context has no proven model",
          !codexUpdateModelProven(hasTurnContext: false, model: nil))
    check("turn context without a model cannot establish the model",
          !codexUpdateModelProven(hasTurnContext: true, model: nil)
          && !codexUpdateModelProven(hasTurnContext: true, model: ""))
    check("turn context with a model establishes the model",
          codexUpdateModelProven(hasTurnContext: true, model: "gpt-5.4"))

    var input = CodexTerminalInputClassifier()
    func editPending(_ bytes: String) -> Bool {
        _ = input.consume(Array(bytes.utf8))
        return input.updateEditPending || input.pending
    }
    check("a delayed turn receipt cannot clear a later edit or paste",
          editPending("next") && editPending("\ra") && editPending("\n")
              && editPending("\u{1b}[200~paste\r") && editPending("\u{1b}[201~"))
    check("plain and split Kitty Return allow the native turn receipt check",
          !editPending("\r") && !editPending("prompt\r") && editPending("next\u{1b}[13;")
              && !editPending("1u") && !editPending("\u{1b}[13u"))
    check("modified Return and focus reports cannot release a draft",
          editPending("\u{1b}[13;2u") && editPending("\u{1b}[I"))

    // MARK: - the vector the exec runs

    func argv(_ args: [String], thread: String?, spend: Bool = false, dir: String? = nil) -> [String]? {
        codexSelfUpdateArgv(home: home, args: args, thread: thread, spendReserve: spend, bindingDirectory: dir, cwd: cwd)
    }
    let head = ["tally", "codex", "--account", ".codex1"]
    let override = ["-c", codexHandoffResumeCwdOverride]
    check("a bound window resumes its thread, same options in the same order, the prompt not replayed",
          argv(["-s", "read-only", "-m", "gpt-x", "--", "do the thing"], thread: thread)
            == head + ["-s", "read-only", "-m", "gpt-x", "resume", thread] + override)
    check("an original `resume` keeps the options on each side of it",
          argv(["-m", "x", "resume", thread, "-c", "a=b"], thread: thread)
            == head + ["-m", "x", "resume", thread, "-c", "a=b"] + override)
    check("a typed tui.resume_cwd is not doubled",
          argv(["-c", "tui.resume_cwd=\"x\""], thread: thread) == head + ["-c", "tui.resume_cwd=\"x\"", "resume", thread])
    check("the window's own reserve spend rides along, before the vector",
          argv(["-m", "x"], thread: thread, spend: true) == head + ["--spend-reserve", "-m", "x", "resume", thread] + override)
    check("an empty window reopens empty: --new, so the start mode cannot pick a conversation up",
          argv(["-m", "x", "--no-alt-screen"], thread: nil) == head + ["--new", "-m", "x", "--no-alt-screen"])
    check("an empty window that carries a prompt is not replayed", argv(["-m", "x", "hello"], thread: nil) == nil)
    check("another conversation's resume is refused", argv(["resume", "0199aaaa-bbbb-cccc-dddd-eeeeffff0002"], thread: thread) == nil)
    check("an option the reader does not carry is refused", argv(["--bogus"], thread: thread) == nil)
    check("a typed -C that is not the conversation's directory is refused",
          argv(["-C", "/tmp/cu-other"], thread: thread, dir: "/tmp/cu-work") == nil)
    check("a typed -C that is the conversation's directory is kept",
          argv(["-C", "/tmp/cu-work"], thread: thread, dir: "/tmp/cu-work")
            == head + ["-C", "/tmp/cu-work", "resume", thread] + override)

    // THE MODEL AND EFFORT THE CONVERSATION IS ON NOW: a `/model` typed in the window is not in the vector.
    func argvOn(_ args: [String], model: String?, effort: String?, upgraded: Bool = false) -> [String]? {
        codexSelfUpdateArgv(home: home, args: args, thread: thread, spendReserve: false, bindingDirectory: nil,
                            cwd: cwd, upgradedCodex: upgraded, model: model, effort: effort)
    }
    check("a model the launch did not name is appended after the resume",
          argvOn(["-s", "read-only"], model: "gpt-5.4", effort: nil)
            == head + ["-s", "read-only", "resume", thread, "-m", "gpt-5.4"] + override)
    check("a window switched off its launch model resumes on the one it is on",
          argvOn(["-m", "gpt-5.5"], model: "gpt-5.4", effort: "high")
            == head + ["-m", "gpt-5.5", "resume", thread, "-m", "gpt-5.4", "-c", "model_reasoning_effort=high"] + override)
    check("the launch model, said again, is not doubled",
          argvOn(["-m", "gpt-5.4"], model: "gpt-5.4", effort: nil) == head + ["-m", "gpt-5.4", "resume", thread] + override)
    check("an upgraded Codex's replay carries the model after its own update-check override",
          argvOn(["-m", "x"], model: "gpt-5.4", effort: nil, upgraded: true)
            == head + ["-m", "x", "resume", thread, "-c", "check_for_update_on_startup=false", "-m", "gpt-5.4"] + override)
    check("a model that cannot be one command-line word is not replayed at all",
          argvOn(["-m", "x"], model: "-bad", effort: nil) == nil && argvOn([], model: nil, effort: "two words") == nil)

    // THE LAUNCHER RE-APPLIES ITS DEFAULTS TO THE REPLAYED VECTOR: it must find them already said.
    for mode in ["plan", "acceptEdits", "bypass"] {
        let policy = LaunchPolicy(permissionMode: mode, model: "gpt-5.5", effort: "high")
        let once = applyLaunchDefaults(["--no-alt-screen"], policy: policy, providerID: "codex")
        let twice = applyLaunchDefaults(once, policy: policy, providerID: "codex")
        check("applying the launch defaults to a vector that already carries them changes nothing (\(mode))",
              twice == once && once != ["--no-alt-screen"])
    }

    // THE REPLAY IS THE WINDOW'S OWN: Settings changed after it opened must not widen it (B-5936).
    do {
        let now = LaunchPolicy(permissionMode: "bypass", model: "gpt-5.5", effort: "high")
        let replayed = ["--no-alt-screen", "resume", thread]
        check("a self-update replay keeps its vector word for word: no permission, model or effort added",
              launchDefaults(replayed, policy: now, providerID: "codex", replaying: true) == replayed)
        let fresh = launchDefaults(replayed, policy: now, providerID: "codex", replaying: false)
        check("a window opened now still gets the settings", fresh == applyLaunchDefaults(replayed, policy: now, providerID: "codex")
              && fresh.contains("--dangerously-bypass-approvals-and-sandbox") && fresh.contains("-m"))
        check("only Codex is exempt: another provider keeps its defaults on a replay",
              launchDefaults(["--x"], policy: now, providerID: "claude", replaying: true)
                == applyLaunchDefaults(["--x"], policy: now, providerID: "claude"))
        setenv(selfUpdateTargetEnvKey, "0.85.145", 1)
        check("the replay flag defaults to the environment variable the exec sets",
              launchDefaults(replayed, policy: now, providerID: "codex") == replayed)
        unsetenv(selfUpdateTargetEnvKey)
        check("and is off without it", launchDefaults(replayed, policy: now, providerID: "codex") != replayed)
    }

    // MARK: - the launcher predicting the same account

    let instant = Date(timeIntervalSince1970: 1_800_000_000)
    func acct(_ name: String, weekly: Double = 80, home: String? = nil) -> Snapshot.Account {
        Snapshot.Account(id: "codex:\(name)", provider: "codex", label: name,
                         launchHome: home ?? "/tmp/cu-homes/\(name)", sessionRemaining: weekly, weeklyRemaining: weekly,
                         modelRemaining: weekly, sessionResetsAt: instant.addingTimeInterval(4 * 3600),
                         weeklyResetsAt: instant.addingTimeInterval(100 * 3600), modelResetsAt: instant.addingTimeInterval(100 * 3600),
                         modelWindowName: nil, resetCreditsAvailable: nil, isStale: false, error: nil, refreshedAt: instant)
    }
    guard let codex = providers.first(where: { $0.id == "codex" }) else { check("codex provider exists", false); return }
    let mine = acct(".codex1")
    func snap(_ accounts: [Snapshot.Account]) -> Snapshot { Snapshot(version: 2, generatedAt: instant, accounts: accounts) }
    func launchable(_ s: Snapshot?, argv: [String], reserves: AccountReserves = .none, installed: Bool = true) -> Bool {
        codexUpdateLaunchable(codex, argv: argv, account: mine, cwd: cwd, snapshot: s, policy: LaunchPolicy(),
                              reserves: reserves, quarantined: [], installed: { _ in installed }, stdoutIsTTY: true, now: instant)
    }
    let resume = head + ["resume", thread]
    check("the window's own account launches it again", launchable(snap([mine, acct(".codex2")]), argv: resume))
    check("no snapshot is no prediction", !launchable(nil, argv: resume))
    check("an account the fleet no longer lists is not launched", !launchable(snap([acct(".codex2")]), argv: resume))
    check("a missing Codex binary is not launched", !launchable(snap([mine]), argv: resume, installed: false))
    check("a vector with no --account cannot be predicted", !launchable(snap([mine]), argv: Array(resume.filter { $0 != "--account" })))
    check("a second account whose config directory shares the name is refused, not guessed",
          !launchable(snap([mine, acct(".codex1", home: "/tmp/cu-other/.codex1")]), argv: resume))
    // The fleet now lists the window's folder under ANOTHER account id (the same folder signed in as someone
    // else), and the window's own account under another folder: the launcher would start a different account.
    var relabelled = acct(".codex1"); relabelled.id = "codex:someone-else"
    check("a folder that now belongs to another account id is not launched",
          !launchable(snap([relabelled]), argv: resume))
    check("an account id now registered on another folder of the same name is not launched",
          !launchable(snap([acct(".codex1", home: "/tmp/cu-moved/.codex1")]), argv: resume))
    let reserve = AccountReserves(settings: [normalizedConfigHome("/tmp/cu-homes/.codex1")!:
        AccountRoleSetting(role: AccountRoles.personal, reserve: 60)])
    let low = snap([acct(".codex1", weekly: 30)])
    check("a window under its reserve is refused unless it carried --spend-reserve",
          !launchable(low, argv: resume, reserves: reserve)
            && launchable(low, argv: head + ["--spend-reserve", "resume", thread], reserves: reserve))

    // MARK: - the gate order

    var now = instant
    func step(_ state: inout CodexSelfUpdateState, args: [String] = ["-m", "x"], captured: String? = "0.85.140", installed: String = "0.85.145",
              floor: String? = "0.85.143", uptime: TimeInterval = 600, quiet: Bool = true, thread: String? = thread,
              launches: Bool = true, slot: Bool = true, last: Bool = true, quietAfter: Bool = true,
              mode: CodexRoutineMode = .live, asked: inout [String]) -> CodexSelfUpdateLaunch? {
        var log: [String] = []
        defer { asked += log }
        return codexSelfUpdateLaunch(&state, now: now, captured: captured, pid: "1", launchedAt: now.addingTimeInterval(-uptime),
            account: mine, args: args, spendReserve: false, cwd: cwd, installed: (installed, floor), binary: "/bin/ls",
            evidence: { log.append("evidence"); return CodexSelfUpdateEvidence(quiet: log.filter { $0 == "evidence" }.count > 1 ? quietAfter : quiet, thread: thread, directory: nil) },
            launchable: { _ in log.append("launchable"); return launches }, finalCheck: { log.append("final"); return last },
            slot: { _, _, _, _ in log.append("slot"); return slot }, routine: mode)
    }
    func run(_ name: String, expect: Bool, evidenceRead: Bool? = nil, attempted: String? = nil, args: [String] = ["-m", "x"],
             captured: String? = "0.85.140", installed: String = "0.85.145", floor: String? = "0.85.143",
             uptime: TimeInterval = 600, quiet: Bool = true, thread: String? = thread, launches: Bool = true,
             slot: Bool = true, last: Bool = true, quietAfter: Bool = true, mode: CodexRoutineMode = .live) {
        var state = CodexSelfUpdateState(); state.attempted = attempted
        var asked: [String] = []
        let launch = step(&state, args: args, captured: captured, installed: installed, floor: floor, uptime: uptime, quiet: quiet,
                          thread: thread, launches: launches, slot: slot, last: last, quietAfter: quietAfter, mode: mode, asked: &asked)
        check("\(name): \(expect ? "one exec" : "no exec")", (launch != nil) == expect)
        if let evidenceRead { check("\(name): evidence read \(evidenceRead)", asked.contains("evidence") == evidenceRead) }
        if expect { check("\(name): aims at the installed build, resuming the thread or reopening empty",
                          launch?.target == "0.85.145"
                            && launch?.argv.contains(thread == nil ? "--new" : "0199aaaa-bbbb-cccc-dddd-eeeeffff0001") == true) }
    }
    run("floor above the running build, default preview", expect: false, mode: .shadow)
    run("floor above the running build, disabled", expect: false, evidenceRead: false, mode: .off)
    run("floor above the running build, quiet, opted in", expect: true)
    run("no floor", expect: false, evidenceRead: false, floor: nil, mode: .off)
    run("floor equal to the running build", expect: false, evidenceRead: false, floor: "0.85.140", mode: .off)
    run("floor below the running build", expect: false, evidenceRead: false, floor: "0.85.139", mode: .off)
    run("floor above what is installed", expect: false, installed: "0.85.141", floor: "0.85.143")
    run("a downgrade", expect: false, captured: "0.85.150")
    run("a dev build", expect: false, captured: nil)
    run("up 59 seconds", expect: false, uptime: 59)
    run("not quiet", expect: false, quiet: false)
    run("the target an earlier image already aimed at", expect: false, attempted: "0.85.145")
    run("an older attempt does not hold a newer target", expect: true, attempted: "0.85.144")
    run("an empty window that carries a prompt", expect: false, args: ["-m", "x", "hello"], thread: nil)
    run("an empty window with only options", expect: true, thread: nil)
    run("the launcher would not start the account", expect: false, launches: false)
    run("the restart slot is not granted", expect: false, slot: false)
    run("a key arrived at the last look", expect: false, last: false)
    run("the evidence was quiet at the sample but not at the last look", expect: false, quietAfter: false)
    do {
        var state = CodexSelfUpdateState(); state.attempted = nil
        var asked: [String] = []
        _ = step(&state, floor: nil, mode: .off, asked: &asked)
        _ = step(&state, asked: &asked)   // same instant: the two-second look has not come round again
        check("the look comes round once every two seconds", asked.isEmpty)
        now = now.addingTimeInterval(2)
        _ = step(&state, asked: &asked)
        check("and then reads the evidence and asks in order: launcher, slot, last look, evidence again",
              asked == ["evidence", "launchable", "slot", "final", "evidence"])
    }

    do {
        var state = CodexSelfUpdateState(); state.attempted = nil
        let spaced = acct(".codex1", home: "/tmp/cu homes/.codex1")
        let launch = codexSelfUpdateLaunch(&state, now: now.addingTimeInterval(10), captured: "0.85.140", pid: "1", launchedAt: now.addingTimeInterval(-600),
            account: spaced, args: ["-m", "x"], spendReserve: false, cwd: cwd, installed: ("0.85.145", "0.85.143"), binary: "/bin/ls",
            evidence: { CodexSelfUpdateEvidence(quiet: true, thread: thread, directory: nil) }, launchable: { _ in true },
            finalCheck: { true }, slot: { _, _, _, _ in true }, routine: .live)
        check("the way back by hand quotes a config home that has a space in it",
              launch?.recovery == "CODEX_HOME='/tmp/cu homes/.codex1' codex resume \(thread)")
    }

    // MARK: - a window already replacing its image takes no other relaunch

    let updating = "this window is restarting on a newer Tally build"
    check("busy: an image replacement outranks a clear and a queued hand-off",
          codexWindowBusy(updating: true, reopening: true, queued: true) == updating
            && codexWindowBusy(updating: true, reopening: false, queued: false) == updating)
    check("busy: a clear, then a queued hand-off, keep their own sentences",
          codexWindowBusy(updating: false, reopening: true, queued: true) == "a clear is already reopening this window"
            && codexWindowBusy(updating: false, reopening: false, queued: true) == "a hand-off is already queued for this window"
            && codexWindowBusy(updating: false, reopening: false, queued: false) == nil)
    do {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tally-selfupdate-busy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ask = CodexHandoffRequest(nonce: "n-1", accountID: "codex:.codex2", threadID: thread, spendReserve: false, at: Date())
        try? startupChoiceEncoder().encode(ask).write(to: dir.appendingPathComponent("77" + codexHandoffSuffix))
        let plan = serveCodexHandoff(pid: "77", busy: codexWindowBusy(updating: true, reopening: false, queued: false),
                                     targetHome: { _ in "/tmp/cu-homes/.codex2" }, fallbackDirectory: nil, dir: dir)
        let receipt = (try? Data(contentsOf: dir.appendingPathComponent("77" + codexHandoffReceiptSuffix)))
            .flatMap { try? startupChoiceDecoder().decode(CodexHandoffReceipt.self, from: $0) }
        check("an account move asked of a window that is replacing its image is refused with that reason, nothing queued",
              plan == nil && receipt == CodexHandoffReceipt(nonce: "n-1", result: updating)
                && !FileManager.default.fileExists(atPath: dir.appendingPathComponent("77" + codexHandoffSuffix).path))
    }

    // MARK: - the loop is wired to it

    let loop = (try? String(contentsOfFile: "TallyCLI/CodexSupervisor.swift", encoding: .utf8)) ?? ""
    let station = (try? String(contentsOfFile: "TallyCLI/CodexSelfUpdate.swift", encoding: .utf8)) ?? ""
    check("the tick asks for a replacement and ends the child with TERM only when it is given one",
          loop.contains("codexSelfUpdateLaunch(&updateState") && loop.contains("kill(child, SIGTERM); updateLaunch = launch"))
    check("the watch on the executable the child was spawned from reaches the gate, taken by the relay's own spawn",
          loop.contains("updateState.image = terminal?.imageWatch")
            && (try? String(contentsOfFile: "TallyCLI/CodexInputRelay.swift", encoding: .utf8))?.contains("imageWatch = watch") == true)
    check("the exec follows the loop, after the child's state is swept", loop.contains("if let updateLaunch { execCodexSelfUpdate(updateLaunch, autoMoves: autoFuse.carried()) }"))
    check("the window and its send address ride over the exec",
          loop.contains("reopenAs == \"codex\" || updateLaunch != nil {") && loop.contains("keepSendAddress: handoffTo != nil || reopenAs == \"codex\" || updateLaunch != nil"))
    check("a planned replacement stops an interrupt and a clear from landing on the dying child",
          loop.contains("handoffTo != nil || updateLaunch != nil,") && loop.contains("handoff != nil ? nil : updateLaunch != nil ? nil"))
    // Text locks only: the loop is not run here. They keep the usage-wall plan and the hand-off gate (the two
    // paths that set `handoffTo`) from starting once the child was sent TERM for an image replacement.
    check("a usage wall plans nothing, and the hand-off gate does not run, once an image replacement has the child",
          loop.contains("if reopenAs == nil, updateLaunch == nil, observer != nil, handoff == nil || handoff?.wall != nil {")
            && loop.contains("if let plan = handoff, updateLaunch == nil, metadata.childStart == SessionMonitoring.generation(child) {")
            && loop.contains("codexWindowBusy(updating: updateLaunch != nil, reopening: reopenAs != nil, queued: handoff != nil)"))
    check("the attempted target is taken from the environment before the child's, and set before the exec",
          station.contains("var attempted: String? = consumeSelfUpdateAttempt()") && station.contains("setenv(selfUpdateTargetEnvKey, launch.target, 1)"))
    let main = (try? String(contentsOfFile: "TallyCLI/main.swift", encoding: .utf8)) ?? ""
    check("a launch goes through launchDefaults, which a self-update replay passes by", main.contains("passthrough = launchDefaults(passthrough, policy: policy, providerID: provider.id)")
          && !main.contains("applyLaunchDefaults("))
    check("the evidence is sampled fresh and read again after the last look; the pump comes before the signal",
          loop.contains("card: stateJudge.observe(rolloutCaughtUp:") && station.contains("finalCheck(), evidence() == seen")
            && station.contains("terminal.pump(timeout: 0) && terminal.lastHumanInputAt == typedAt && !terminal.inputPending && signal() == 0"))
    check("a stop signal that arrives while the child goes down cancels the exec",
          loop.contains("if codexSupervisorSignal != 0 { updateLaunch = nil }"))
    check("the slot is asked through the real pacer by default", station.contains("$0.admits(target: $1, pid: $2, now: $3)"))
}
