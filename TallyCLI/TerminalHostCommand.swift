import Darwin
import Foundation

// A WINDOW THAT OUTLIVES THE TERMINAL SHOWING IT: `tally claude --keep-running` (also `codex` and
// `start`) opens the window inside its own private tmux server, and `tally attach <address>` comes
// back to it from any terminal. The Rust crate (rust/crates/terminal-host) builds the tmux command,
// publishes the binding the supervisor leaves beside its send address, and decides whether a binding
// still names a live pane; this file reads the environment, execs what comes back and says why not.
//
// WHY ONE SERVER PER WINDOW. The launcher starts the server with the one `tmux new-session`
// command, so the pane inherits the launcher's environment and directory and nothing needs
// carrying across; the pane runs this same binary again without the flag, which is where the
// account pick, the worktree and every preflight happen, once. Closing the terminal detaches the
// client and nothing else, where a plain terminal's hangup is forwarded to the provider
// (SupervisorTermination.swift).

/// Whether the three commands (`claude`, `codex`, `start`) were asked for a kept-running window, and
/// why not: decided in Rust (`launch_args.rs`), which also says each refusal. `interactive` is the one
/// thing only this process can tell.
func keepRunningDecision(_ arguments: [String]) -> FfiKeepRunning {
    let terminal = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 && isatty(STDERR_FILENO) == 1
    return terminalHostKeepRunning(arguments: arguments, interactive: terminal)
}

/// Why a launch that no supervisor will watch cannot be kept running, or nil when one will (the
/// words are Rust's). The address `tally attach` needs is published by that supervisor
/// (SendAddressPublish.swift), so a window nobody watches would outlive its terminal with no way back.
func keepRunningUnsupervisedText(_ supervision: LaunchDecision.Supervision,
                                 route: LaunchDecision.Route) -> String? {
    let word: String
    switch supervision {
    case .handoff: word = "handoff"
    case .monitor: word = "monitor"
    case .none(.optedOut): word = "opted_out"
    case .none(.handPinned): word = "hand_pinned"
    case .none(.noAccountRow): word = "no_account_row"
    case .none(.oneShot): word = "one_shot"
    }
    let routeWord = route == .exportedHome ? "exported_home" : route == .pinHome ? "pin_home" : "other"
    return terminalHostKeepRunningUnsupervised(supervision: word, route: routeWord)
}

/// The word and exit code that end a `--keep-running` launch no supervisor would watch, or nil to
/// go on. Asked of the pane's own decision (`resolveLaunch`) before the host exists, so a refused
/// launch leaves no tmux server, socket or binding behind. It repeats what `runLaunch` reads for
/// that decision, minus the worktree and the start mode, which cannot change it.
func keepRunningPreflight(inner: [String]) -> (text: String, code: Int32)? {
    guard let command = inner.first else { return nil }
    var args = Array(inner.dropFirst())
    let providerID = command == "start"
        ? startProviderID(declared: projectDefaultProvider(), installed: providerInstalled) : command
    guard let provider = providers.first(where: { $0.id == providerID }) else { return nil }
    // `tally codex model-resolve` is answered before `runLaunch`, and is no session (Rust says so).
    if let refusal = terminalHostKeepRunningToolRefusal(provider: provider.id, args: args) {
        return (refusal.text, refusal.exitCode)
    }
    let pinned = takeAccountFlag(&args)
    let intent = launchIntent(provider, args: args, accountFlag: pinned, stdoutIsTTY: true)
    let project = projectPolicy(provider.id)
    let policy = effectivePolicy(launchPolicy(provider.id), project: project)
    var passthrough = removingOption(intent.passthrough, "--new")
    passthrough = injectingRestoredPin(passthrough, intent.restoredPin)
    passthrough = applyLaunchDefaults(passthrough, policy: policy, providerID: provider.id)
    let primaryModel = launchPrimaryModel(passthrough, providerID: provider.id) ?? policy.model
    let pinnedBy = project.accountID != nil ? "pinned for this project" : "pinned in Tally"
    let decision = resolveLaunch(provider, intent: intent, readings: LaunchReadings(
        snapshot: loadSnapshot().0, policy: policy, pinnedBy: pinnedBy, primaryModel: primaryModel,
        reserves: accountReserves(), quarantined: quarantinedAccounts(forPrimary: primaryModel),
        clearance: false, now: Date(),
        chromeAccount: launchChromeAccount(project, setting: chromeAccountSetting())))
    if let refusal = launchRefusalText(decision, pinnedBy: pinnedBy) { return (refusal, 1) }
    return keepRunningUnsupervisedText(decision.supervision, route: decision.route).map { ($0, 2) }
}

private let keepRunningExplanation = "Closing this terminal now leaves the work running; reconnect with "
    + "`tally attach <address>` (the address is under sessions[].address in `tally status --json`). If the "
    + "private tmux server dies the work ends with it."

/// Said once, at the first kept-running launch: the marker is `~/.tally/keep-running-explained`.
private func explainKeepRunningOnce(home: String) {
    let marker = URL(fileURLWithPath: home).appendingPathComponent(".tally/keep-running-explained")
    guard !FileManager.default.fileExists(atPath: marker.path) else { return }
    warn(keepRunningExplanation)
    try? FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? Data().write(to: marker)
}

func execArgv(_ argv: [String]) -> Never {
    var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
    execv(argv[0], &cargs)
    warn("could not run \(argv[0]): \(String(cString: strerror(errno)))")
    exit(1)
}

/// This tally binary, symlinks followed, for a window host's pane to run; nil once the reason has been said.
func windowHostExecutable() -> String? {
    guard let executable = Bundle.main.executablePath ?? CommandLine.arguments.first,
          let resolved = realpath(executable, nil) else {
        warn("could not tell where this tally binary is, so it cannot be started inside a window host")
        return nil
    }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// `tally <claude|codex|start> --keep-running ...`: become the tmux client of a new private server
/// whose pane runs this binary on `inner`.
func runKeepRunning(_ decision: FfiKeepRunning) -> Never {
    if decision.kind == "refused" {
        warn(decision.text)
        exit(2)
    }
    let inner = decision.inner
    // Before the host: the plan below already creates the hosts directory and writes its config.
    if let (text, code) = keepRunningPreflight(inner: inner) {
        warn(text)
        exit(code)
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    guard let executable = windowHostExecutable() else { exit(1) }
    // Already in a herdr Core terminal `tally attach` can come back to: that is the host, no tmux on top.
    let environment = ProcessInfo.processInfo.environment
    if terminalHostInsideBoundCore(terminal: environment["HC_TERMINAL_ID"], socket: environment["HC_TERMINAL_SOCKET"]) {
        execArgv([executable] + inner)
    }
    let plan = terminalHostPlanLaunch(home: home, exe: executable,
                                      cwd: FileManager.default.currentDirectoryPath, innerArgs: inner)
    if let error = plan.error {
        warn(error)
        exit(1)
    }
    explainKeepRunningOnce(home: home)
    // A launch from inside someone's tmux would otherwise be refused as a nested session.
    unsetenv("TMUX")
    execArgv(plan.argv)
}

/// The window an address names, or why none: resolved once by the Rust resolver (SessionSendBridge.swift),
/// without a pin because nothing is typed. A sleeping window is still a window with a screen, so a lone
/// one resolves; the host checks that read it (`terminalHostPlanAttach`, `terminalHostObserve`) take the
/// supervisor key off this handle and verify the host itself.
func windowSupervisor(address: String, sessions rows: [SessionProjectCandidate], dir: URL,
                      acting: String? = nil) -> (window: FfiResolvedWindow?, refusal: SendRefusal?) {
    switch resolveSessionTarget(SessionSendIntent(text: "", target: address), sessions: rows, dir: dir,
                                pinned: false, acting: acting) {
    case .addressed(let intent, _): return (intent.window?.handle, nil)
    case .refused(let refusal): return (nil, refusal)
    }
}

/// `tally attach <address>`.
func runAttach(args: [String], sessions: () -> [SessionProjectCandidate] = liveSessionProjectCandidates,
               environment: [String: String] = ProcessInfo.processInfo.environment,
               dir: URL = supervisorStateDir, exec: ([String]) -> Int32 = { execArgv($0) },
               herdrViewer: (String, UInt32, String, String?) -> FfiViewerEnd = terminalHostAttachHerdrCore) -> Int32 {
    if args.first == "--recover" {
        return runAttachRecover(args: Array(args.dropFirst()), dir: dir) { runAttach(args: [$0], sessions: sessions,
            environment: environment, dir: dir, exec: exec, herdrViewer: herdrViewer) }
    }
    guard args.count == 1, sendAddressValid(text: args[0]) else {
        warn("usage: tally attach <address>   (the address is sessions[].address in `tally status --json`)")
        return 2
    }
    let found = windowSupervisor(address: args[0], sessions: sessions(), dir: dir)
    if let refusal = found.refusal {
        warn(refusal.message)
        return refusal.exitCode
    }
    guard let window = found.window else { return 1 }
    return attachWindow(address: args[0], supervisor: window.supervisorPid(), start: window.supervisorStart(),
                        environment: environment, dir: dir, exec: exec, herdrViewer: herdrViewer)
}

/// Come back to the window whose supervisor is `supervisor`/`start`: the host's own guards (Rust,
/// `terminalHostPlanAttach`) decide, then this execs the tmux client or runs the herdr viewer.
/// `address` is only what a refusal tells the person to type.
func attachWindow(address: String, supervisor: UInt32, start: String, environment: [String: String], dir: URL,
                  exec: ([String]) -> Int32,
                  herdrViewer: (String, UInt32, String, String?) -> FfiViewerEnd) -> Int32 {
    let plan = terminalHostPlanAttach(stateDir: dir.path, supervisorPid: supervisor,
                                      supervisorStart: start, currentTmux: environment["TMUX"])
    guard plan.refusal == nil else {
        warn(plan.message.replacingOccurrences(of: "<address>", with: address))
        return plan.exitCode
    }
    if plan.herdrCore {
        // Tally's own viewer: the terminal's identity is shown on the same connection before a byte is.
        let caller = environment["HC_TERMINAL_ID"].flatMap { $0.isEmpty ? nil : $0 }
        let end = herdrViewer(dir.path, supervisor, start, caller)
        if !end.message.isEmpty { warn(end.message) }
        // The viewer ran to its end: the person was looking at the window. The tmux path below execs away and never comes back.
        if end.exitCode == 0 { _ = seenMark(stateDir: dir.path, supervisorPid: supervisor, supervisorStart: start) }
        return end.exitCode
    }
    return exec(plan.argv)
}

/// `tally attach --recover` lists what can be reopened after its tmux server died; `--recover tN`
/// reopens that window's conversation (Rust, `recovery.rs`) and comes back to it with `attachNew`.
func runAttachRecover(args: [String], dir: URL, accounts: () -> [String] = recoverableAccountIDs,
                      attachNew: (String) -> Int32) -> Int32 {
    guard args.count <= 1, args.first.map({ sendAddressValid(text: $0) }) ?? true else {
        warn("usage: tally attach --recover [<address>]   (no address lists what can be reopened)")
        return 2
    }
    guard let address = args.first else {
        print(terminalHostRecoveryList(recoveryDir: recoveryDir(stateDir: dir).path, stateDir: dir.path,
                                       accounts: accounts()), terminator: "")
        return 0
    }
    guard let executable = windowHostExecutable() else { return 1 }
    let done = terminalHostRecoveryRun(recoveryDir: recoveryDir(stateDir: dir).path,
                                       hostsDir: terminalHostsDir(stateDir: dir).path, stateDir: dir.path,
                                       exe: executable, address: address, accounts: accounts(), waitMs: 20_000)
    if let error = done.error {
        warn(error)
        return 1
    }
    print("reopened \(address) as \(done.address)")
    return attachNew(done.address)
}

/// The accounts Tally lists: a reopened conversation goes back to one of them or not at all.
func recoverableAccountIDs() -> [String] {
    (loadSnapshot().0?.accounts ?? []).map(\.id)
}

/// Before a supervised Claude launch that resumes a conversation: take its one-writer lock (Rust,
/// `resume_claim.rs`; whether this launch takes it at all is Rust's too, `resume_claim::lock_conversation`),
/// which this process holds for its life, and look at the live windows again under
/// it. A holder is attached to when it can be, or named; a launch still starting it is said to be
/// pending. NEVER a new conversation (`--new` opens one): a resume that met a window used to end up empty.
func claimResumedConversation(provider: Provider, decision: LaunchDecision, args: [String],
                              dir: URL = supervisorStateDir, attach: (String) -> Int32 = { runAttach(args: [$0]) }) {
    guard let id = terminalHostLockConversation(provider: provider.id, handoff: decision.supervision == .handoff, args: args),
          let start = sendAddressStart(getpid()) else { return }
    let claim = terminalHostClaimConversation(
        claimsDir: claimsDir(stateDir: dir).path, stateDir: dir.path, provider: provider.id, conversation: id,
        pid: UInt32(getpid()), start: start)
    switch claim.kind {
    case "held":
        // A Claude nobody supervises holds no lock; only the live windows can show it.
        guard conversationHolders(in: FileManager.default.currentDirectoryPath, excluding: String(getpid()))[id] != nil,
              terminalHostResumeConflict(liveElsewhere: true, strict: false, fromPane: true) == "report" else { return }
        warn("that conversation is running in another window - not starting a new one (--new opens one)")
        exit(1)
    case "join":
        warn("that conversation is running in window \(claim.address) - not starting a new one (--new opens one)")
        exit(attach(claim.address))
    default:
        warn("that conversation is being started by another launch - not starting a new one: \(claim.reason)")
        exit(1)
    }
}
