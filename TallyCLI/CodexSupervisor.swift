import Darwin
import Foundation

/// Only a value actually passed to this child, never a profile or a configuration-home guess.
func codexLaunchEffort(_ args: [String]) -> String? {
    let value = codexTypedConfigOverrides(optionsOnly(args))
        .last(where: { $0.key == "model_reasoning_effort" })?.value
    return value.flatMap { $0.isEmpty ? nil : $0 }
}

/// Refuse an automatic second writer while a monitored Codex generation owns the conversation.
func liveCodexConversations(dir: URL = supervisorStateDir) -> Set<String> {
    Set(liveCodexConversationOwners(dir: dir).map(\.thread))
}

nonisolated(unsafe) private var codexSupervisorSignal: Int32 = 0
/// The keeper that started this supervisor (SupervisorTermination.swift `keeperToWatch`); 0 when none did.
nonisolated(unsafe) private var codexWatchedKeeper: pid_t = 0

/// Carries out a launch `resolveLaunch` decided (LaunchDecision.swift): the handoff supervisor, the
/// Codex monitor, or a plain exec in the environment the decision names.
func executeLaunch(_ provider: Provider, decision: LaunchDecision, account: Snapshot.Account,
                   args: [String], clearedConversation: String?, sessionPin: String? = nil) -> Never {
    let home = account.launchHome!
    switch decision.supervision {
    case .handoff:
        runSupervised(provider, account: account, args: args, follow: decision.follow,
                      sessionPin: sessionPin, sessionModel: decision.restoredPin,
                      clearedConversation: clearedConversation, spendReserve: decision.spendReserve,
                      typed: decision.typed)
    case .monitor:
        runCodexSupervised(provider, account: account, args: args, spendReserve: decision.spendReserve)
    case .none:
        launchProvider(provider, args: args, home: home,
                       env: decision.childEnv == .inherit ? nil : launchEnv(provider, home: home))
    }
}

/// A supervised Codex resident with an owned PTY for guarded direct input.
/// No recovery policy runs here: the child exits once and its exit status is preserved. The one
/// exception is a `tally session clear` that reopens the window, which execs `tally <provider>`.
/// `spendReserve` is the launch's own `--spend-reserve`, carried into a reopen as Codex.
func runCodexSupervised(_ provider: Provider, account: Snapshot.Account, args: [String],
                        spendReserve: Bool = false, live: CodexUpgradeCheckpoint? = nil) -> Never {
    guard let home = account.launchHome else { exit(1) }
    let pid = String(getpid())
    let launchedAt = live?.launchedAt ?? Date()
    // The automatic hand-offs this window's earlier images made (CodexWall.swift), carried across the exec
    // in the environment and removed here so the Codex child never inherits it.
    var autoFuse = RecoveryFuse(max: codexWallMaxMoves, window: capResumeBudgetWindow,
        recovered: getenv(codexWallFuseEnv).map { decodeRecoveryFuse(String(cString: $0)) } ?? [])
    if let live { autoFuse = live.autoFuse }
    unsetenv(codexWallFuseEnv)
    // The move the image before this one made, claimed below by the child it describes (CodexHandoffExit.swift).
    let movedToken = getenv(codexMovedEnv).map { String(cString: $0) }
    unsetenv(codexMovedEnv)
    var wall = live?.wall ?? CodexWallWatch()
    var input = live?.input ?? SessionInputState(sessionKey: pid)
    // The permit of the line being typed, put here by the input tick for `terminal.submit` to ask.
    let writeGate = SessionWritePermitBox()
    // The line a wall move queued for this window, queued here AFTER the state above seeded its served
    // epoch (which would otherwise count it as already served), and removed before the child's environment.
    if let line = codexWallCarriedResume(getenv(codexWallResumeEnv).map { String(cString: $0) }) {
        let queued = (try? writeSessionInputRequest(SessionInputRequest(
            epoch: Int(Date().timeIntervalSince1970 * 1000), text: line), sessionKey: pid)) != nil
        appendSessionInputLine(codexWallAuditLine(pid: pid, result: queued ? "resume-queued" : "resume-failed", move: nil),
                               to: sessionInputLog)
    }
    unsetenv(codexWallResumeEnv)
    var keyboard = live?.keyboard ?? KeyboardActivity()
    guard let generation = SessionMonitoring.generation(getpid()) else {
        if live != nil { exit(1) }
        exec(provider.cli, args: args, env: launchEnv(provider, home: home))
    }
    let version = adoptedSupervisorVersion ?? supervisorBuildVersion()
    var updateState = live?.update ?? CodexSelfUpdateState()   // consumes the earlier image's target before the child's environment
    var metadata = live?.metadata ?? SessionMonitoring(provider: "codex", supervisorPID: getpid(),
                                     supervisorStart: generation, nonce: UUID().uuidString, home: home)
    // The window this image belongs to, carried over an exec that continues it (CodexWindowRecord.swift).
    var window = live?.window ?? codexWindowStart(pid: getpid(), start: generation)
    metadata.windowId = window.record.windowId
    let cwd = live?.cwd ?? realpathString(FileManager.default.currentDirectoryPath)
    if live == nil {
        reportDiedSupervisors(cwd: cwd, quiet: false, log: handoffLog)   // before the sweep removes what it reads (B-5936)
        sweepDeadSupervisorState()
        // The address is kept: a window continued by exec (account handoff, provider reopen as Codex) is the
        // same process, so its sidecar still reads as its own, and any other leftover fails the start-time check.
        clearCodexSupervisorState(pid: pid, dir: supervisorStateDir, keepSendAddress: true,
                                  keepProgress: codexProgressRetained(imageStart: true, handoff: false, update: false, reopen: nil))
        do { try metadata.write(dir: supervisorStateDir) } catch {
            warn("session monitoring could not register; launching without monitoring")
            exec(provider.cli, args: args, env: launchEnv(provider, home: home))
        }
    }
    var environment = supervisedChildEnvironment(provider: provider, home: home,
        supervisorVersion: version, supervisorPID: pid, supervisorStartedAt: String(generation))
    environment["TALLY_CODEX_LAUNCH_NONCE"] = metadata.nonce
    // Inherited Claude markers belong to the outer CLI, not this Codex session.
    environment.removeValue(forKey: "CLAUDECODE")
    environment.removeValue(forKey: "CLAUDE_CODE_ENTRYPOINT")
    environment.removeValue(forKey: codexWindowEnv)
    signal(SIGINT, SIG_IGN)
    signal(SIGQUIT, SIG_IGN)
    signal(SIGTERM) { codexSupervisorSignal = $0 }
    signal(SIGHUP) { codexSupervisorSignal = $0 }
    finishLiveUpgradeSignals()
    codexWatchedKeeper = keeperToWatch(environment: ProcessInfo.processInfo.environment, parent: getppid()) ?? 0
    var terminal = live.flatMap { CodexInputRelay(live: $0.relay) } ?? (live == nil ? CodexInputRelay() : nil)
    if live != nil && terminal == nil { exit(1) }
    let initializedArgs = live?.childArgs ?? (terminal != nil && CodexSessionHooks.installed(home: home,
        root: supervisorStateDir.deletingLastPathComponent()) ? codexResumeInitializationArgs(args) : args)
    if live == nil && initializedArgs != args {
        warn("Initializing resumed Codex for direct send with one native turn (uses subscription quota). No automatic retry.")
    }
    // Verified against the account, the thread in the argv and the folder this image really runs in.
    let thread = codexResumedThread(args)
    let movedFrom = live?.movedFrom ?? movedToken.flatMap { terminalHostHandoffClaim(token: $0, to: account.id, resume: thread, cwd: cwd) }
    let spawnedAtMs = live?.spawnedAtMs ?? handoffClockMs()
    let relayedChild = live?.metadata.childPID ?? terminal?.spawn([provider.cli] + initializedArgs, environment: environment)
    if relayedChild == nil { terminal?.close(); terminal = nil }
    var initializationDraft = live?.initializationDraft ?? (initializedArgs != args && relayedChild != nil ? CodexResumeDraftGuard() : nil)
    guard let child = relayedChild ?? spawnChild([provider.cli] + args, environment: environment) else {
        clearCodexSupervisorState(pid: pid, dir: supervisorStateDir)
        warn("could not launch Codex")
        reportCodexHandoffExit(movedFrom: movedFrom, account: account, thread: thread, elapsedMs: 0, child: nil,
                               status: 0, terminated: false, cwd: cwd, supervisorPID: pid)
        exit(127)
    }
    // What the child was really started with: the interrupt-key gate reads the same vector codex parsed.
    let childArgs = relayedChild != nil ? initializedArgs : args
    // The image the child was told to exec, by identity, taken before the spawn: the version proof at an
    // Esc is about this file. Right after the spawn the child is still the tally trampoline (CodexInputRelay.swift).
    let childImage = terminal?.spawnedImage
    updateState.image = terminal?.imageWatch
    var reaper = ChildReaper(pid: child)
    metadata.childPID = child
    metadata.childStart = live?.metadata.childStart ?? SessionMonitoring.generation(child)
    // Codex's own lifecycle reports, heard on the relay's copy of its output (CodexWindowState.swift).
    let stateJudge = live.flatMap { CodexWindowJudge(liveSnapshot: $0.judge, childPid: child, childStart: metadata.childStart, args: args) } ?? CodexWindowJudge(childPid: child, childStart: metadata.childStart, launchedAt: launchedAt, args: args, initialization: initializationDraft != nil ? initializedArgs.last : nil)
    terminal?.onOutput = { stateJudge.feedOutput($0) }
    if live == nil, metadata.childStart != nil, (try? metadata.write(dir: supervisorStateDir)) != nil {
        writeSupervisorCwd(cwd, pid: pid)
        publishSessionLaunch(provider: provider.id, args: args, cwd: cwd, pid: pid, resumed: false)
        writeSupervisorAccount(account.id, pid: pid)
        writeSupervisorChild(child, pid: pid)
        // Publish last. Readers of a malformed/missing metadata file refuse Claude controls.
        try? (SessionMonitoring.presencePrefix + String(generation)).write(
            to: supervisorStateDir.appendingPathComponent(pid), atomically: true, encoding: .utf8)
    }
    var writer = live.flatMap { SessionStateWriter(liveSnapshot: $0.writer) } ?? SessionStateWriter()
    var contextWriter = live?.contextWriter ?? CodexSessionContextWriter()
    let launchModel = launchPrimaryModel(args, providerID: "codex")
    let launchEffort = codexLaunchEffort(args)
    var observer: CodexSessionObserver? = live?.observer
    observer?.feed(stateJudge)
    var codexWaits = live?.waits ?? CodexWaitTracker(identity: SessionWaitIdentity(key: "codex:\(pid):\(generation)",
        supervisorPid: Int(getpid()), supervisorStartedAt: Int(generation), childPid: Int(child), transcriptSessionId: nil,
        launchNonce: metadata.nonce, account: account.id, directory: cwd, project: nil, worktree: nil))
    var identity = live?.identity ?? SessionIdentity(accountID: account.id, directory: cwd,
                                   project: URL(fileURLWithPath: cwd).lastPathComponent,
                                   model: launchModel,
                                   childPid: Int(child), supervisorVersion: version)
    identity.supervisorVersion = version
    /// Throttles the detached delivery spawn to once per 10s, as the Claude loop does.
    var lastDeliverySpawn: Date? = live?.lastDeliverySpawn
    // The station that reopens the app when a silent update took it away and never brought it back
    // (AppRelaunch.swift), which until 2026-09-22 only ran in `tally claude` sessions. An automatic
    // install lands when the machine has been idle for five minutes, which is precisely when the
    // terminal nobody is at may be running Codex rather than Claude: who is watching and when the
    // update happens are negatively correlated, so a supervisor that does not watch is half the
    // machine's cover gone. Nothing here has to cede to a self-update the way the other loop does,
    // because this one has no self-update station: it never replaces its own process image.
    var appRelaunch = live?.appRelaunch ?? AppRelaunchState()
    var nextAppRelaunchTick = live?.nextAppRelaunchTick ?? Date.distantPast
    /// Set when a `tally session clear` chose to reopen this window as a provider (ProviderReopen.swift).
    /// The child is sent TERM and the loop keeps pumping until it exits: a Codex child writes its
    /// terminal restore on the way out, and a supervisor blocked in waitpid instead of reading the
    /// PTY leaves it stuck exiting. KILL follows if it is still there after the grace.
    var reopenAs: String?
    var reopenKillAt: Date?
    /// A `tally account <codex account> --session <this pid>` request that was accepted and waits for
    /// a turn boundary (CodexHandoff.swift). `handoffTo` is set once the child was sent TERM for it;
    /// the exec follows the loop, as a reopen's does. A clear and a hand-off are mutually exclusive.
    var handoff: CodexHandoffPlan?
    var handoffTo: CodexHandoffPlan?
    var handoffHeld: String?
    var updateLaunch: CodexSelfUpdateLaunch?   // set once the child was sent TERM for an image replacement
    var lastCard: FfiCard? = live?.lastCardIdle == true ? .idleReady : nil
    var firstPromptSpent = live?.firstPromptSpent ?? false   // a byte of this launch's one first prompt was written (CodexFirstPrompt.swift)
    let firstPromptFresh = sendFirstPromptLaunch(args: childArgs)
    /// Whether text nobody submitted may be on the window's input line.
    func draftSuspected() -> Bool {
        initializationDraft?.suspected == true || codexInputDraftSuspected(
            lastInput: keyboard.lastStamp, userTurnAt: observer?.lastUserTurnAt, launchedAt: launchedAt)
    }
    /// What this tick publishes about a launch stuck before its prompt (CodexStartupScreen.swift).
    var screenRecord: CodexStartupScreenRecord?
    /// One quarter-second tick. A function of its own that returns, so whatever stack it reserves is
    /// given back on every pass (see `pumpCodexSupervisor`).
    @inline(never)
    func tick() {
        autoreleasepool {
            // Every two seconds rather than on this loop's own quarter-second tick, which is the
            // interval the station's readings are written for: it re-reads the bundle's Info.plist
            // and walks the process table, and the app's absence is a state that lasts.
            if Date() >= nextAppRelaunchTick {
                nextAppRelaunchTick = Date().addingTimeInterval(2)
                applyAppRelaunch(&appRelaunch)
            }
            if observer == nil,
               let data = try? Data(contentsOf: supervisorStateDir.appendingPathComponent(pid + ".codex-binding")),
               let binding = try? JSONDecoder().decode(CodexSessionBinding.self, from: data),
               binding.nonce == metadata.nonce {
                observer = CodexSessionObserver(binding: binding, launchedAt: launchedAt)
                observer?.launchArgs = SessionLaunchRecord.read(pid: pid, isLive: { _ in true })?.args ?? []
                observer?.feed(stateJudge)
                if let directory = binding.directory {
                    let git = gitSessionDirectoryIdentity(directory)
                    let project = pickProject(cwd: directory, mainRepo: git.mainRepo, checkout: git.checkout)
                    identity.directory = project.path
                    identity.project = project.name
                    identity.worktree = project.worktree
                    writeSupervisorCwd(directory, pid: pid)
                }
            }
            keyboard.observe(stamp: terminal?.lastHumanInputAt ?? launchedAt)
            let activity = (try? Data(contentsOf: supervisorStateDir.appendingPathComponent(pid + ".codex-activity")))
                .flatMap { try? JSONDecoder().decode(CodexSessionActivity.self, from: $0) }
            observer?.poll(home: home, activity: activity)
            let stall = terminal.flatMap { codexStartupStall(screen: $0.startupScreen, launchedAt: launchedAt,
                                                             bindingLanded: observer != nil, now: Date()) }
            for event in codexWaits.reconcile(observer: observer, directory: identity.directory, project: identity.project,
                                              worktree: identity.worktree, startupScreen: stall,
                                              approvals: stateJudge.takeApprovals(), now: Date()) { appendSessionWaitEvent(event) }
            maybeSpawnEventDeliverer(now: Date(), last: &lastDeliverySpawn)
            screenRecord = terminal.flatMap { codexStartupScreenRecord($0.startupScreen, stall: stall) }
            handleStartupChoice(pid: pid, record: screenRecord, relay: terminal, child: child, childStart: metadata.childStart)
            initializationDraft?.observe(humanInput: terminal?.lastHumanInputAt,
                inputReceipt: observer?.lastInputReceiptAt,
                ready: observer?.canAcceptInput == true && observer?.inputReceiptsAvailable == true)
            if handoffTo == nil {
                let busy = codexWindowBusy(updating: updateLaunch != nil, reopening: reopenAs != nil, queued: handoff != nil)
                if let plan = serveCodexHandoff(pid: pid, busy: busy, targetHome: { id in
                    loadSnapshot().0?.accounts.first(where: { $0.id == id && $0.provider == "codex" })?.launchHome
                }, fallbackDirectory: readSupervisorCwd(pid: pid)) { handoff = plan }
                // A usage wall queues its plan in the same `handoff`: the one gate, kill and exec below.
                if reopenAs == nil, updateLaunch == nil, observer != nil, handoff == nil || handoff?.wall != nil {
                    let verdict = codexWallPlan(watch: &wall, reading: observer?.rateReading, accountID: account.id,
                        pid: pid, fuse: &autoFuse, reserves: accountReserves(),
                        fallbackDirectory: readSupervisorCwd(pid: pid),
                        readSnapshot: { let (snapshot, problem) = loadSnapshot(); return problem == nil ? snapshot : nil })
                    if handoff == nil, let plan = verdict.plan {
                        handoff = plan
                    } else if handoff?.wall != nil, !verdict.wall {
                        handoff = nil
                        appendSessionInputLine(codexWallAuditLine(pid: pid, result: "dropped", move: nil,
                                                                  held: "wall-cleared"), to: sessionInputLog)
                    }
                    if let held = verdict.held, held != handoffHeld {
                        handoffHeld = held
                        appendSessionInputLine(codexWallAuditLine(pid: pid, result: "held", move: nil, held: held),
                                               to: sessionInputLog)
                    }
                }
                if let plan = handoff, updateLaunch == nil, metadata.childStart == SessionMonitoring.generation(child) {
                    let held = codexHandoffGate(
                        turnEnded: observer?.canAcceptInput == true,
                        permissionPending: observer?.pendingPermission != nil,
                        questionPending: observer?.pendingQuestion != nil,
                        draftSuspected: draftSuspected(),
                        keyboardIdle: keyboard.lastStamp != nil && keyboard.idle(manualMoveIdleSeconds),
                        inputPending: terminal?.inputPending == true,
                        inputQueued: readSessionInputRequest(sessionKey: pid) != nil)
                    if let held {
                        if held != handoffHeld {
                            handoffHeld = held
                            appendSessionInputLine("\(ISO8601DateFormatter().string(from: Date())) pid=\(pid) "
                                + "input=codex-handoff result=held reason=\(held)\n", to: sessionInputLog)
                        }
                    } else if case .ready(let thread, _) = codexHandoffSource(
                        pid: pid, targetHome: plan.targetHome, fallbackDirectory: readSupervisorCwd(pid: pid)),
                        thread == plan.threadID {
                        kill(child, SIGTERM)
                        handoffTo = plan
                        window.handOver()
                        if var move = plan.wall {
                            autoFuse.record()
                            move.resumeLine = codexWallResumeLine(move, turnFailed: observer?.lastTurnFailed == true)
                            handoffTo?.wall = move
                        }
                        reopenKillAt = Date().addingTimeInterval(handoffKillGrace)
                    } else {
                        // The window moved to another conversation while the request waited: carrying
                        // the old one over would not be what was asked.
                        handoff = nil
                        appendSessionInputLine("\(ISO8601DateFormatter().string(from: Date())) pid=\(pid) "
                            + "input=codex-handoff result=dropped reason=conversation-changed\n", to: sessionInputLog)
                    }
                }
            }
            updateState.observe(idleReady: lastCard == .idleReady, now: Date())
            if handoffTo == nil, handoff == nil, reopenAs == nil, updateLaunch == nil, let terminal,
               metadata.childStart == SessionMonitoring.generation(child) {
                let idleSince = updateState.idleSince
                let routineMode = updateState.routineMode(cwd: cwd, now: Date())
                if let launch = codexSelfUpdateLaunch(&updateState, now: Date(), captured: version, pid: pid,
                    launchedAt: launchedAt, account: account, args: args, spendReserve: spendReserve, cwd: cwd,
                    installed: installedBuild(),
                    evidence: { codexSelfUpdateEvidence(pid: pid, home: home, now: Date(), launchedAt: launchedAt,
                        idleSince: idleSince, observer: observer, terminal: terminal, judge: stateJudge,
                        card: stateJudge.observe(rolloutCaughtUp: observer?.rolloutCaughtUp == true,
                                                 permissionHookPending: observer?.pendingPermission != nil).card,
                        draftSuspected: draftSuspected(),
                        inputQueued: readSessionInputRequest(sessionKey: pid) != nil,
                        fallbackDirectory: readSupervisorCwd(pid: pid)) },
                    launchable: { codexUpdateLaunchable(provider, argv: $0, account: account, cwd: cwd, snapshot: loadSnapshot().0) },
                    finalCheck: { codexSelfUpdateFinalCheck(terminal: terminal, signal: codexSupervisorSignal) },
                    routine: routineMode,
                    allowTallyRestart: {
                        let policy = readSelfUpdateRoutineSettings()
                        return policy.allowsRestart && (!policy.excludePM || idleSleepIsPMWindow(cwd: cwd) == .clear)
                    },
                    routineLog: { appendHandoffLine($0, to: handoffLog) }) {
                    kill(child, SIGTERM); updateLaunch = launch; window.handOver()
                    reopenKillAt = Date().addingTimeInterval(handoffKillGrace)
                }
            }
            contextWriter.sync(accountID: account.id, launchModel: launchModel,
                               launchEffort: launchEffort, observer: observer, pid: pid)
            // `tally interrupt`: one Esc when every gate agrees, before the text slot below so a line
            // waiting to be typed never lands in the middle of the stop.
            serveCodexInterrupt(
                supervisorKey: pid,
                reading: CodexInterruptReading(
                    thread: observer?.binding.sessionID,
                    rollout: observer.flatMap { $0.verifiedRollout == nil ? nil
                        : codexTranscriptURL(path: $0.binding.transcriptPath, home: home)?.path },
                    working: observer?.state == .working,
                    dialogPending: observer?.pendingPermission != nil || observer?.pendingQuestion != nil,
                    terminalReady: terminal != nil && metadata.childStart != nil
                        && terminal?.canSend == true && terminal?.terminalReady(child: child, startedAt: metadata.childStart!) == true,
                    inputPending: terminal?.inputPending == true,
                    draftSuspected: draftSuspected(),
                    lastHumanInput: terminal?.lastHumanInputAt ?? launchedAt,
                    relaunchPlanned: reopenAs != nil || handoff != nil || handoffTo != nil || updateLaunch != nil,
                    codexVersion: codexRunningVersion(executable: handoffExecutablePath(child), spawned: childImage)),
                // Codex walks up from its real working directory, which the checkout root above it is not.
                keymapCustomized: { codexKeymapCustomized(
                    home: home, directories: [observer?.binding.directory, identity.directory, cwd].compactMap { $0 }, args: childArgs) },
                press: { permit, pinned in
                    terminal?.pressEscape(child: child, startedAt: metadata.childStart ?? 0, permit: permit, pinned: pinned) ?? .failed(ENOTTY, .nothing)
                })
            if let terminal, let childStart = metadata.childStart {
                let terminalReady = terminal.terminalReady(child: child, startedAt: childStart) && terminal.canSend && !terminal.inputPending
                if observer?.invalidated == true || !terminal.canSend, let previous = metadata.inputTTY {
                    metadata.inputTTY = nil
                    if (try? metadata.write(dir: supervisorStateDir)) == nil { metadata.inputTTY = previous }
                }
                if metadata.inputTTY == nil && terminalReady && observer?.canAcceptInput == true
                    && observer?.inputReceiptsAvailable == true {
                    metadata.inputTTY = terminal.path
                    if (try? metadata.write(dir: supervisorStateDir)) == nil {
                        metadata.inputTTY = nil
                    } else if let observer {
                        window.ready(child: child, childStart: childStart, sessionID: observer.binding.sessionID,
                                     rollout: observer.verifiedRollout)
                    }
                }
                tickCodexFirstPrompt(spent: &firstPromptSpent, metadata: &metadata, pid: pid, terminal: terminal, child: child,
                    childStart: childStart, judge: stateJudge, observer: observer, launchFresh: firstPromptFresh,
                    relaunchPlanned: reopenAs != nil || handoff != nil || handoffTo != nil || updateLaunch != nil,
                    gate: writeGate, stopped: { codexSupervisorSignal != 0 })
                var submittedText: String?
                var confirmedTurn: String?
                var submittedAt = Date()
                let submitText: (String, () -> Bool) -> SessionInputInjection = { text, pinCurrent in
                    guard pinCurrent() else { return .stale }
                    observer?.poll(home: home)
                    guard observer?.canAcceptInput == true,
                          (terminal.lastHumanInputAt ?? launchedAt) == keyboard.lastStamp,
                          !terminal.inputPending else {
                        return .held
                    }
                    // Native JSONL timestamps have millisecond precision.
                    submittedAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 * 1000) / 1000)
                    guard let permit = writeGate.permit else { return .held }
                    let result = terminal.submit(text, child: child, startedAt: childStart,
                        shouldContinue: { codexSupervisorSignal == 0 && pinCurrent() }, permit: permit)
                    if result == .done {
                        submittedText = text
                        observer?.inputSubmitted()
                    } else if !terminal.canSend {
                        metadata.inputTTY = nil
                        try? metadata.write(dir: supervisorStateDir)
                    }
                    return result
                }
                let action = applyCodexSessionInput(&input, observer: observer, keyboard: keyboard,
                    launchedAt: launchedAt, terminalReady: metadata.inputTTY != nil && terminalReady,
                    startupDraftSuspected: initializationDraft?.suspected == true,
                    clock: Date.init,
                    reopen: { handoff != nil ? nil : updateLaunch != nil ? nil : clearReopenTarget(
                        current: "codex", cwd: identity.directory ?? cwd, spendReserve: spendReserve) },
                    exact: { exactPinStale($0) }, gate: writeGate,
                    injectExact: submitText,
                    inject: { submitText($0, { true }) }, confirm: {
                        guard let text = submittedText else { return false }
                        let confirmed = awaitCodexInputConfirmation(poll: {
                            guard codexSupervisorSignal == 0, terminal.pump(forwardInput: false) else { return false }
                            observer?.poll(home: home)
                            return observer?.receivedInput(text, after: submittedAt) == true
                        })
                        if confirmed {
                            confirmedTurn = observer?.receivedTurn(text, after: submittedAt)
                        } else {
                            terminal.disableDirectSend()
                            metadata.inputTTY = nil
                            try? metadata.write(dir: supervisorStateDir)
                        }
                        return confirmed
                    }, confirmedTurn: { confirmedTurn })
                if let next = action.reopenAs, metadata.childStart == SessionMonitoring.generation(child) {
                    kill(child, SIGTERM)
                    reopenAs = next
                    if next == "codex" { window.handOver() }
                    reopenKillAt = Date().addingTimeInterval(handoffKillGrace)
                }
            }
            identity.model = observer?.model ?? identity.model
            let verdict = stateJudge.observe(rolloutCaughtUp: observer?.rolloutCaughtUp == true,
                                             permissionHookPending: observer?.pendingPermission != nil)
            lastCard = verdict.card
            stateJudge.commitTurnEnds(observer: observer, supervisor: getpid(), stateDir: supervisorStateDir)
            if handoff == nil, handoffTo == nil, reopenAs == nil, updateLaunch == nil,
               codexSupervisorSignal == 0, let terminal {
                attemptLiveUpgrade(provider: "codex", child: child, terminating: { codexSupervisorSignal != 0 },
                                   snapshot: { () -> (CodexUpgradeCheckpoint, [Int32])? in
                    guard let relay = terminal.liveState(), let judge = stateJudge.liveSnapshot(),
                          let savedWriter = writer.liveSnapshot() else { return nil }
                    let state = CodexUpgradeCheckpoint(account: account, args: args, spendReserve: spendReserve, launchedAt: launchedAt,
                        autoFuse: autoFuse, wall: wall, input: input, keyboard: keyboard, metadata: metadata,
                        window: window, cwd: cwd, movedFrom: movedFrom, spawnedAtMs: spawnedAtMs,
                        relay: relay, initializationDraft: initializationDraft, childArgs: childArgs,
                        judge: judge, writer: savedWriter, contextWriter: contextWriter, observer: observer,
                        waits: codexWaits, identity: identity, lastDeliverySpawn: lastDeliverySpawn,
                        appRelaunch: appRelaunch, nextAppRelaunchTick: nextAppRelaunchTick,
                        update: updateState, lastCardIdle: lastCard == .idleReady, firstPromptSpent: firstPromptSpent)
                    return (state, [relay.outer, relay.master])
                })
            }
            writer.sync(verdict.supervisedState, reason: verdict.reason, startupScreen: screenRecord, card: verdict.cardKey,
                        background: verdict.backgroundKey, reasonCode: verdict.reasonCode, identity: identity, pid: pid,
                        backgroundCount: verdict.backgroundCount.map(Int.init))
        }
    }
    _ = pumpCodexSupervisor(reaper: &reaper, hasRelay: terminal != nil,
        pumpRelay: { terminal?.pump(timeout: 0.02) ?? true },
        forward: { sent in
            if metadata.childStart == SessionMonitoring.generation(child) { kill(child, sent) }
        },
        expireDeadline: {
            applyCodexReopenKillDeadline(&reopenKillAt, sameGeneration: { metadata.childStart == SessionMonitoring.generation(child) },
                                         send: { kill(child, $0) })
        },
        pendingSignal: {
            terminationSignalPoll(keeper: codexWatchedKeeper, parent: getppid, flag: { codexSupervisorSignal },
                                  hangup: { codexSupervisorSignal = SIGHUP })
        }, tick: tick)
    terminal?.drainOutput()
    terminal?.close()
    let status = reaper.wait()
    if codexSupervisorSignal != 0 { updateLaunch = nil }   // somebody asked to stop while the child went down
    // A continuation hands the window on; otherwise it ended, provided this reap is the proof.
    if handoffTo != nil || reopenAs == "codex" || updateLaunch != nil {
        setenv(codexWindowEnv, window.record.windowId, 1)
    } else if reaper.reaped {
        window.close()
        // A cross-provider reopen keeps this PID but no longer uses Codex.
        let stamp = supervisorStateDir.deletingLastPathComponent()
            .appendingPathComponent("codex-launches/\(pid)-\(generation)")
        _ = unlink(stamp.path)
    }
    let endReason = SessionEndReason(supervisorSignal: codexSupervisorSignal, childStatus: status)
    for event in codexWaits.finish(now: Date(), reason: endReason, approvals: stateJudge.takeApprovals()) { appendSessionWaitEvent(event) }
    maybeSpawnEventDeliverer(now: Date(), last: &lastDeliverySpawn, force: true)
    clearCodexSupervisorState(pid: pid, dir: supervisorStateDir, keepHandoffReceipt: handoffTo != nil,
                              keepSendAddress: handoffTo != nil || reopenAs == "codex" || updateLaunch != nil,
                              keepProgress: codexProgressRetained(imageStart: false, handoff: handoffTo != nil,
                                                                  update: updateLaunch != nil, reopen: reopenAs))
    postSessionStateChanged(pid: pid)
    if let updateLaunch { execCodexSelfUpdate(updateLaunch, autoMoves: autoFuse.carried()) }
    if let handoffTo { execCodexHandoff(handoffTo, spendReserve: spendReserve, autoMoves: autoFuse.carried(), from: account.id) }
    if let reopenAs { execProviderReopen(reopenAs, current: "codex", spendReserve: spendReserve) }
    // No exec above ran, so this child ended on its own (or with the supervisor): said once, the
    // terminal already drained, and the exit status below is the child's, as before.
    reportCodexHandoffExit(movedFrom: movedFrom, account: account, thread: thread,
                           elapsedMs: handoffClockMs() - spawnedAtMs, child: reaper, status: status,
                           terminated: codexSupervisorSignal != 0, cwd: cwd, supervisorPID: pid)
    exit(supervisorExitCode(childStatus: status))
}
