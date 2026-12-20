import Darwin
import Foundation

_ = runCodexPTYChildIfRequested()

// `tally` - launch a provider CLI on the account with the most proven headroom.
//
//   tally claude [args…]       launch `claude` on the best Claude account (args pass through);
//                              stays resident and auto-hands-off on a cap hit (see Supervisor.swift)
//   tally codex  [args…]       launch and monitor interactive Codex sessions on the best account
//   tally resume [args…]       continue this directory's latest Claude session on the best account
//   tally status [--json]      print every account's remaining windows (--json for scripts)
//   tally best-dir <provider>  print the `export CLAUDE_CONFIG_DIR=…` line for the best account
//
// Selection/launch plumbing lives in Snapshot.swift; auto-handoff in Supervisor.swift.
// Fail open: a missing/stale snapshot or no eligible account warns on stderr and runs the bare
// CLI. The one refusal is a reserve (B-1213): every launchable account under its owner's line, or
// a named one under it (`--account`, a pin, an exported home), exits 1 unless `--spend-reserve`.

func runLaunch(_ provider: Provider, args: [String], worktreeOpenOnly: Bool = false) -> Never {
    // `--account <name>` pins a specific account (matched against the label or the config-dir
    // name, case-insensitive) - the manual override, so nobody needs hand-rolled per-account
    // aliases. The flag is tally's own; it is stripped before the args pass through.
    var passthrough = args
    let pinned = takeAccountFlag(&passthrough)
    // `-w/--worktree [name]` launches inside a git worktree (claude only): resolve/create it, share
    // the project's memory, run the repo setup hook, and chdir so the supervisor and the CLI inherit
    // it. Done before the decision below, so every launch it settles runs in the worktree.
    let (wantsWorktree, worktreeName) = extractWorktreeFlag(&passthrough)
    if wantsWorktree, provider.id != "claude" {
        warn("--worktree is claude-only for now")
        exit(2)
    }
    // Suppress "continue" for a worktree with no conversation to continue (fresh, or a hand-made one
    // with no session yet): strip a hand-typed --continue/--resume (claude errors out continuing
    // nothing) and mark it new so the policy's continue-by-default is suppressed via wantsNew.
    let worktreeFresh = wantsWorktree ? enterWorktree(name: worktreeName, openOnly: worktreeOpenOnly) : false
    if worktreeFresh, stripContinueResume(&passthrough) {
        warn("no conversation in this worktree yet - starting fresh")
    }
    // What the launch's own args, environment and terminal ask for (LaunchDecision.swift): whether
    // it is a one-shot run, the opt-outs, an exported or inherited config home, Tally's own flags.
    let stdoutIsTTY = isatty(STDOUT_FILENO) == 1
    var intent = launchIntent(provider, args: passthrough, accountFlag: pinned,
                              stdoutIsTTY: stdoutIsTTY)
    passthrough = intent.passthrough
    for flag in intent.rejectedPinFlags { warn("ignoring \(flag): it needs a model or effort name") }
    // Say so when the pipe is why a Claude session is left unsupervised, the one reason nobody
    // typed: a session silently losing its auto-handoff is only noticed later, at the wall. On
    // stderr, out of the piped output. Piped Codex commands deliberately remain one-shot.
    if provider.id == "claude", intent.pipedOnly {
        warn("not supervised: stdout is not a terminal (claude runs one-shot when piped)")
    }

    let (snapshot, problem) = loadSnapshot()
    if let problem { warn(problem) }

    // Launch defaults, injected only when the user typed no flag of their own on the same axis -
    // explicit flags always win. Two sources, narrower first: this directory's own launch profile
    // (`tally project`) laid over the app's Settings. What that decides is not only what the session
    // runs but - through `primaryModel` below - which accounts it may run on. Resolved once; the cwd
    // cannot change under this process (the worktree chdir already happened).
    // `--new` is tally's own flag: it suppresses a "continue by default" setting for this one launch
    // and is never passed through.
    let project = projectPolicy(provider.id)
    let policy = effectivePolicy(launchPolicy(provider.id), project: project)
    let wantsNew = optionsOnly(passthrough).contains("--new") || worktreeFresh
    passthrough = removingOption(passthrough, "--new")
    // `tally attach --recover` pins the account in the environment: neither a dead supervisor's request nor where the conversation last ran outranks it.
    let strictAccount = ProcessInfo.processInfo.environment["TALLY_STRICT_ACCOUNT"]
    // A switch or model request a dead supervisor left for this conversation, taken before the first child (RestartTakeover.swift).
    if pinned == nil, intent.exportedHome == nil, strictAccount == nil { takeOverRestartRequests(provider: provider, args: passthrough, snapshot: snapshot, intent: &intent) }
    passthrough = injectingRestoredPin(passthrough, intent.restoredPin)
    passthrough = launchDefaults(passthrough, policy: policy, providerID: provider.id)

    // The start mode needs the config home this launch lands on, settled only below, so every exec
    // path finalizes its args through this. What it injects is `--resume <id>` rather than a bare
    // `--continue`, because that flag answers out of a pointer private to whichever account was
    // picked - which walked the conversation backwards a launch at a time (LaunchResume.swift). The
    // live set is read HERE, once, so the decision is made against the sessions running in this
    // directory at this instant.
    /// The cleared, never-used conversation the start mode declined to resume, for the supervisor
    /// to find its task list by (TaskListPin.swift).
    var clearedConversation: String? = nil
    /// Set once the launch is decided: Rust's resume rule (resume_claim.rs) reads it with the args.
    var handoff = false
    func startModeArgs(_ args: [String], home: String, preflight: Bool = true) -> [String] {
        if provider.id == "codex" {
            let next = applyCodexStartMode(args, policy: policy, wantsNew: wantsNew, home: home,
                cwd: FileManager.default.currentDirectoryPath, interactive: stdoutIsTTY, live: liveCodexConversations())
            return preflight ? prepareCodexLaunch(next, home: home, interactive: stdoutIsTTY) : next
        }
        // One reading of the working directory for both halves of the question, rather than two: the
        // chdir a worktree launch performs has already happened by here (above), and a decision made
        // about one directory must not be filtered by the sessions running in another.
        let here = FileManager.default.currentDirectoryPath
        let (next, note, cleared) = applyStartMode(args, policy: policy, wantsNew: wantsNew,
                                                   home: home, live: liveConversations(in: here),
                                                   cwd: here, pane: { paneChoice(cwd: $0, resumable: $1, live: $2, handoff: handoff, args: args) })
        clearedConversation = cleared
        if let note { warn(note) }
        return next
    }

    // What the accounts are scored FOR, off the args the launch runs with (Snapshot.swift), each
    // owner's reserve (AccountReserve.swift), and the accounts another session just saw cap (the
    // snapshot lags the real cap: Quarantine.swift). Then the one decision (LaunchDecision.swift):
    // an exported home, `--account`, the pin, or the headroom pick, refused under a reserve unless
    // `--spend-reserve`, and supervised or not.
    let primaryModel = launchPrimaryModel(passthrough, providerID: provider.id) ?? policy.model
    let reserves = accountReserves()
    let pinnedBy = project.accountID != nil ? "pinned for this project" : "pinned in Tally"
    let chromeAccount = launchChromeAccount(project, setting: chromeAccountSetting())
    // The account this conversation was moved to by hand (ConversationPin.swift). Asked here for a
    // conversation named by an id on the command line, and again below for the one the start mode
    // resolves; `--account` and an exported home are one-launch choices that leave the pin alone.
    let hereForPin = FileManager.default.currentDirectoryPath
    let spendForPin = intent.spendReserve
    func pinFor(_ conversation: String) -> ConversationPinChoice? {
        guard pinned == nil, intent.exportedHome == nil else { return nil }
        // `tally attach --recover` pins the account in the environment: a conversation pin naming another account takes no part.
        if let want = strictAccount,
           conversationPinLoad(dir: conversationPinDir.path, provider: provider.id, cwd: hereForPin, conversation: conversation).account != want { return nil }
        return conversationPinChoice(provider: provider, conversation: conversation, cwd: hereForPin,
                                     snapshot: snapshot, primaryModel: primaryModel,
                                     quarantined: quarantinedAccounts(forPrimary: primaryModel), reserves: reserves,
                                     spendReserve: spendForPin, now: Date())
    }
    let typedConversation = resumedConversationID(passthrough)
    // Where a conversation last ran (ConversationPin.swift): for an id typed here before the ranking, for one
    // the start mode resolves once its home is known (below). `--account` and an exported home never ask.
    // `tally attach --recover` pins the account in the environment: where the conversation last ran does not outrank it.
    func lastRanFor(_ conversation: String, higher: String) -> ConversationPinChoice? {
        guard pinned == nil, intent.exportedHome == nil, strictAccount == nil else { return nil }
        return lastRanChoice(provider: provider, conversation: conversation, cwd: hereForPin, higher: higher,
                             snapshot: snapshot, primaryModel: primaryModel,
                             quarantined: quarantinedAccounts(forPrimary: primaryModel), reserves: reserves,
                             spendReserve: spendForPin, now: Date())
    }
    let decision = resolveLaunch(provider, intent: intent, readings: LaunchReadings(
        snapshot: snapshot, policy: policy, pinnedBy: pinnedBy, primaryModel: primaryModel,
        reserves: reserves, quarantined: quarantinedAccounts(forPrimary: primaryModel),
        clearance: true, now: Date(), chromeAccount: chromeAccount,
        conversationPin: typedConversation.flatMap(pinFor),
        lastRan: typedConversation.map { id in { lastRanFor(id, higher: $0) } }))
    var sessionPin = decision.sessionPin
    handoff = decision.supervision == .handoff

    // An inherited environment's home and marker go before any exec: the bare fallbacks hand the
    // child `env: nil`, THIS process's environment, and Claude Code reads the marker as "you are a
    // child session" and stops saving the transcript.
    decision.envToUnset.forEach { unsetenv($0) }
    decision.notices.forEach { warn($0) }
    if let refusal = launchRefusalText(decision, pinnedBy: pinnedBy) {
        warn(refusal); exit(1)
    }
    guard var account = decision.account, let home = account.launchHome else { exit(1) }
    // The recovery pins ride the environment of the one launch only, not of the session it starts.
    unsetenv("TALLY_STRICT_ACCOUNT")
    var args: [String]
    if decision.route == .pick {
        // The start mode is settled before the clearance lane may take the launch (`settleLaunch`).
        guard case let (landed, settled)? = settleLaunch(providerID: provider.id, pick: {
            $0 ? decision.clearanceAccount : decision.account
        }, startArgs: { startModeArgs(passthrough, home: $0, preflight: false) }, pinned: {
            let choice = pinFor($0)
            if case .account(let row)? = choice { sessionPin = row.id }
            // A conversation the start mode found (`--continue`, continue by default): where it last ran.
            // Not a pin, so no session pin is carried, and not asked again for an id typed above.
            if choice == nil, typedConversation == nil, strictAccount == nil {
                return lastRanFor($0, higher: decision.stepAside == nil ? "none" : "cap")
            }
            return choice
        }, original: {
            guard !decision.lastRan else { return nil }   // already settled on the account it last ran on
            // `tally attach --recover` reopens a conversation on the account that had it, or not at all.
            if strictAccount != nil {
                let usable = (snapshot?.accounts ?? []).filter { $0.launchHome != nil }
                let choice = terminalHostStrictAccountChoice(want: strictAccount, available: usable.map(\.id))
                guard choice.kind == "original" else { return nil }
                let row = usable[Int(choice.index)]
                // Refused outright, never nil: nil would land on another account and be refused as "not available".
                if let refusal = strictAccountRefusal(
                    row, spendReserve: intent.spendReserve, primaryModel: primaryModel,
                    quarantined: quarantinedAccounts(forPrimary: primaryModel), reserves: reserves) {
                    warn(refusal); exit(1)
                }
                return row
            }
            // The project's Chrome account is a choice the user made for this directory: it stands.
            guard decision.account?.id != chromeAccount else { return nil }
            return conversationOriginAccount(
                conversation: $0, cwd: FileManager.default.currentDirectoryPath, in: snapshot,
                providerID: provider.id, primaryModel: primaryModel,
                quarantined: quarantinedAccounts(forPrimary: primaryModel), reserves: reserves)
        }, finish: {
            provider.id == "codex" ? prepareCodexLaunch($0, home: $1, interactive: stdoutIsTTY) : $0 })
        else { exit(1) }
        (account, args) = (landed, settled)
        if let dip = reserveDipNotice(account, primaryModel: primaryModel, reserves: reserves) {
            warn(dip)
        }
        warn("→ \(account.label) (\(pickLeftText(account, primaryModel: primaryModel)))")
    } else {
        args = startModeArgs(passthrough, home: home)
        // A launch settled by a standing pin (project or app) or a bare home still resumes the
        // conversation its start mode just named: the account that conversation was moved to by hand
        // outranks those pins (ConversationPin.swift). The args stand: Claude's transcripts are shared.
        if provider.id == "claude", typedConversation == nil,
           let id = resumedConversationID(args) {
            switch pinFor(id) {
            case .account(let row)? where decision.childEnv == .inherit && row.id != account.id:
                // Bare or exported-home launch: the child gets THIS environment, so claiming the
                // pin's account would print one account and run another. Say what happens.
                warn("this conversation is pinned to \(row.label), but this launch runs on the default config home and cannot use it (the pin is kept)")
            case .account(let row)?:
                if row.id != account.id { warn("→ \(row.label) (pinned for this conversation)") }
                (account, sessionPin) = (row, row.id)
            case .refusal(let text)?:
                warn(text); exit(1)
            case .dropped(let text)?:
                warn(text)
            case nil:
                break
            }
        }
    }
    if let refusal = terminalHostStrictAccountRefusal(want: strictAccount, landed: account.id) {
        warn(refusal)
        exit(1)
    }
    if let refusal = strictResumeRefusal(provider: provider, account: account, args: args,
                                         cwd: FileManager.default.currentDirectoryPath) {
        warn(refusal)
        exit(1)
    }
    unsetenv("TALLY_STRICT_RESUME")
    // Register after preflight, before either a direct exec or a supervised spawn.
    if provider.id == "codex", !codexRegisterLaunch(directory: codexUpdateStateDir.path) {
        warn("Cannot start Codex safely. Retry after the update finishes and check access to ~/.tally.")
        exit(1)
    }
    // The read-only hook probe also uses the registered binary. Recheck revocation
    // after any wait, before claiming the conversation or starting the interactive child.
    var hookReview: FfiCodexHookReview?
    if provider.id == "codex", decision.supervision == .monitor, stdoutIsTTY, isatty(STDIN_FILENO) == 1,
       let selectedHome = account.launchHome {
        hookReview = codexHookReview(binary: resolveProviderExecutable("codex"), home: selectedHome,
            cwd: codexLaunchDirectory(args, cwd: FileManager.default.currentDirectoryPath),
            root: supervisorStateDir.deletingLastPathComponent().path)
    }
    if !intent.realChild, let refusal = revocationRefusalBeforeExec(provider, account: account,
                                                                 pathRoute: decision.route == .bare || decision.route == .exportedHome) {
        warn(refusal); exit(1)   // both files re-read: the app withdrew it since the decision
    }
    claimResumedConversation(provider: provider, decision: decision, args: args)
    if decision.supervision != .handoff { beginRestartSpawn(); finishRestartSpawn(spawned: true) }   // no supervisor to start a child later
    executeLaunch(provider, decision: decision, account: account, args: args,
                  clearedConversation: clearedConversation, sessionPin: sessionPin, hookReview: hookReview)
}

// MARK: - Entry

// Asked how a command is used, never run it: answered before any shared setup below (CLIHelp.swift).
if let usage = cliHelpAnswer(Array(CommandLine.arguments.dropFirst()),
                             entries: cliHelpEntries + OverlayCLI.helpEntries) {
    print(usage)
    exit(0)
}
// The app's local event delivery (AutomationEvent.swift): an internal word, answered before any shared setup and before the unknown-word gate below.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "__deliver-local-event" {
    exit(deliverLocalEvent(CommandLine.arguments[2]))
}

// Resolve explicit help and unknown root words before any setup or side effects.
let entryArgs = Array(CommandLine.arguments.dropFirst())
if entryArgs.first == "help" {
    let topic = Array(entryArgs.dropFirst())
    if topic.isEmpty { print(tallyCompactUsage); exit(0) }
    if topic == ["--all"] { print(tallyUsage); exit(0) }
    warn("Unknown help topic. See 'tally help'.")
    exit(2)
}
if let word = entryArgs.first, !liveUpgradeCommand(entryArgs),
   !cliHelpEntries.contains(where: { $0.path.first == word }),
   !cliHelpExempt.contains(where: { $0.path.first == word }),
   !OverlayCLI.commands.contains(word),
   !OverlayCLI.helpEntries.contains(where: { $0.path.first == word }) {
    warn("Unknown command. See 'tally help'.")
    exit(2)
}
// The root words the entry route (rust/crates/sys/src/route.rs) answers, before any setup below: the
// git cache's flush at exit, the hook and overlay probes. The dispatch still carries both cases
// (tests/helpgate and tests/statusline read them), but this is the one that runs.
switch entryRootRoute(args: Array(CommandLine.arguments.dropFirst())) {
case .help: print(tallyCompactUsage); exit(0)
case .skill: print(entrySkillManual(), terminator: ""); exit(0)
case .dispatch: break
}
// Read-only and answered before any shared setup below, the git facts cache's flush included, so the
// query writes nothing (SessionWindowStatus.swift).
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "session", CommandLine.arguments[2] == "window-status" {
    exit(runSessionWindowStatus(args: Array(CommandLine.arguments.dropFirst(3))))
}
// The Claude SessionStart reporter: answered before any shared setup and silent whatever happens (ClaudeSessionBridge.swift).
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "claude-session-hook" { exit(runClaudeSessionHook()) }
wireClearanceSessionCounter()
snapshotAppRunning = bundledAppRunning
wireLoginClaimCheck()
wireRemovedHomesCheck()
prepareLiveUpgrade()
if liveUpgradeCommand(entryArgs) { runLiveUpgrade(entryArgs) }
// Share "which repository is this directory" answers with the next `tally` process for a few
// seconds (GitRepoRoot.swift, `GitFactsCache`): pollers start one process per call.
gitFactsCache.diskFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/git-facts.json")
atexit { gitFactsCache.flush() }
let arguments = Array(CommandLine.arguments.dropFirst())
if let word = arguments.first, let code = runHookSubcommand(word, Array(arguments.dropFirst())) {
    exit(code)
}
// A private build opens `tally claude --on <machine>` on another Mac (OverlayCLI.swift); the public build never takes it.
if arguments.first == "claude", OverlayCLI.takesLaunch(Array(arguments.dropFirst())) {
    exit(OverlayCLI.run("claude", args: Array(arguments.dropFirst())))
}
// `--keep-running` opens the window inside its own tmux server (TerminalHostCommand.swift), decided
// before any launch step has a side effect.
let keepRunning = keepRunningDecision(arguments)
if keepRunning.kind != "not_requested" { runKeepRunning(keepRunning) }
switch arguments.first {
case "claude": runLaunch(providers[0], args: Array(arguments.dropFirst()))
case "codex":
    if terminalHostCodexToolCommand(provider: "codex", args: Array(arguments.dropFirst())) {
        exit(runCodexModelResolve(args: Array(arguments.dropFirst(2))))
    }
    runLaunch(providers[1], args: Array(arguments.dropFirst()))
case "start": runStart(args: Array(arguments.dropFirst()))
case "resume":
    runResume(args: Array(arguments.dropFirst()))
case "worktree":
    // `open` is the launch tail of `-w` without the create (WorktreeCreate.swift).
    runWorktree(args: Array(arguments.dropFirst())) { branch in
        runLaunch(providers[0], args: ["-w", branch], worktreeOpenOnly: true)
    }
case "project":
    runProject(args: Array(arguments.dropFirst()))
case "prespawn":
    exit(runPreSpawn(args: Array(arguments.dropFirst())))
case "status", nil:
    if arguments.contains("--history") { exit(runHostHistory(args: Array(arguments.dropFirst()))) }
    runStatus(json: arguments.contains("--json"))
case "best-dir":
    runBestDir(arguments.dropFirst().first ?? "claude")
case "launch-dir":
    runLaunchDir(arguments.dropFirst().first ?? "codex",
                 arguments: Array(arguments.dropFirst(2)))
case "statusline":
    runStatusline(args: Array(arguments.dropFirst()))
case "reload":
    let reloadArgs = Array(arguments.dropFirst())
    if reloadArgs.contains(where: { ["--session", "--project", "--json"].contains($0) }) {
        exit(runExternalReload(args: reloadArgs))
    }
    exit(reloadArgs.contains("--self") ? runReloadSelf(args: reloadArgs)
                                       : runReload(args: reloadArgs))
// `account` is the name this is called by now, matching the axis it sets, the way `model` does. The
// slash command is `/tally <account>` now; `/tally-account` is a former name. `switch` still answers:
// it is in muscle memory, in the skill files installed by older app versions, and in whatever anyone
// wrote down.
case "account", "switch":
    exit(runSwitch(args: Array(arguments.dropFirst())))
case "model":
    exit(runModel(args: Array(arguments.dropFirst())))
// The acts a supervised session can be asked to perform on ITSELF (SessionInputCommand.swift says
// why a namespace); `type` is its top-level spelling, `send` the name that shipped first.
case "session":
    exit(runSession(args: Array(arguments.dropFirst())))
case "type":
    exit(runSend(args: Array(arguments.dropFirst())))
case "send":
    exit(runSend(args: Array(arguments.dropFirst())))
case "message": exit(runMessage(args: Array(arguments.dropFirst())))
// Reconnect to a window that was started with `--keep-running` (TerminalHostCommand.swift).
case "attach": exit(runAttach(args: Array(arguments.dropFirst())))
// Look at a keep-running window's screen, or wait for text on it (TerminalObservationCommand.swift).
case "read": exit(runObserve(verb: "read", args: Array(arguments.dropFirst())))
case "wait-text": exit(runObserve(verb: "wait-text", args: Array(arguments.dropFirst())))
// Press Esc once in one Claude window and report whether its turn stopped (SessionInterruptCommand.swift).
case "interrupt": exit(runInterrupt(args: Array(arguments.dropFirst())))
// One Claude in Chrome step on the account the extension is signed in to, for a session that
// stays on its own (ChromeRun.swift).
case "chrome":
    exit(runChrome(args: Array(arguments.dropFirst())))
case "harness":
    exit(runHarness(args: Array(arguments.dropFirst())))
case "inbox":
    exit(runInbox(args: Array(arguments.dropFirst()), sessionStartRoster: { sessionStartRoster(provider: $0) }))
case "events":
    exit(runEvents(args: Array(arguments.dropFirst())))
case "codex-session-status":
    runCodexSessionInstall(Array(arguments.dropFirst()))
case "codex-session-hook":
    runCodexSessionHook()
case "codex-hook": // internal: native harness adapter
    exit(runCodexHook(args: Array(arguments.dropFirst())))
case mcpServeCommand:   // internal: the MCP server behind the native pickers (MCPServe.swift)
    exit(runMCPServe())
case resuperviseCommand:   // internal: a supervisor replacing itself after an app update
    runResupervise(args: Array(arguments.dropFirst()))
case "completion":
    exit(runCompletion(args: Array(arguments.dropFirst())))
case "codex-update": exit(runCodexUpdate(args: Array(arguments.dropFirst())))   // internal: CodexUpdateCommand.swift
case "__help-paths": exit(runHelpPaths(Array(arguments.dropFirst())))   // internal: the help gate's table, for tests/helpgate
case "update": runUpdate()
case "cost": exit(runCost(args: Array(arguments.dropFirst())))
case "reap": exit(runReap(args: Array(arguments.dropFirst())))
case "redeem": exit(runRedeem(args: Array(arguments.dropFirst())))
case "forensics": exit(runForensics(args: Array(arguments.dropFirst())))
case "add": runAdd(args: Array(arguments.dropFirst()))
// Commands a private build adds (OverlayCLI.swift); the public build has none.
case let command? where OverlayCLI.handles(command):
    exit(OverlayCLI.run(command, args: Array(arguments.dropFirst())))
// Reached only by a build without the overlay (the case above takes these two words first in a
// Pro build): say where the command lives instead of printing the whole usage.
case "pool", "run":
    warn("This command is not part of this build of Tally.")
    exit(2)
// What `add` does for an account it creates, done to one that is already here (ShareCommand.swift).
case "share": exit(runShare(args: Array(arguments.dropFirst()), liveCounts: { liveSessionCounts() }))
// The one act of repair this binary performs on somebody else's data, and it is repair of damage
// this binary did (KeychainPartitionRepair.swift). Run by hand, by every launch, and once by the app
// at startup; the exit code is what the last of those would read if it read anything.
case "keychain-repair": exit(runKeychainRepair())
// ASKED FOR, so it is an answer rather than a complaint: stdout and a zero exit, which is what a
// shell pipeline and a person typing `tally help | less` both read. Unknown words are errors,
// reported on stderr with exit 2 before setup.
case "help", "--help", "-h":
    print(tallyCompactUsage)
    exit(0)
case "--skill":   // answered by the entry route above; reaching here means the route did not (tests/helpgate needs the word)
    warn("tally: --skill was not answered by the entry route")
    exit(70)
default:
    warn("tally: unknown command. See 'tally help'.")
    exit(2)
}
