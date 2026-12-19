import Darwin
import Foundation

// One supervised child: how a pass of the session's loop starts it, and the loop around the passes.
// The values the start sets are the per-child ones in SupervisorChildState.swift; the poll in
// between is SupervisorPump.swift and the tick it runs is SupervisorTick.swift.

extension SupervisorSession {
    @inline(__always)
    func run(adopted: Bool = false) -> Never {
        var useLiveChild = adopted
        while true {
            if useLiveChild { useLiveChild = false } else { startChild() }
            child.poll()
            // The loop lives in SupervisorPump.swift and `tick` above is `@inline(never)`, so what the
            // tick reserves on the stack is given back on every pass (see that file's header).
            pumpClaudeSupervisor(isRunning: { child.isRunning }, poll: { child.poll() },
                                 terminated: { forwardSupervisorTermination(to: child) }, tick: tick)

            if handoff, supervisorTerminationSignal == 0 { continue }
            let status = child.wait()   // no relaunch pending: the child exited on its own, so do we
            closeLaunchIdentity()   // the spawn's socket and published answer go with the child it described
            let endedAfterMs = handoffClockMs() - spawnedAtMs
            if reopenAs == nil, supervisorTerminationSignal == 0,   // our TERM ended it: stay and wait for Enter
               let woken = idleSleep.sleep(account: account, project: boardProject, cwd: cwd, slug: slug,
                                           cli: provider.cli, launchArgs: launchArgs,
                                           supervisorVersion: supervisorVersion, state: &sessionState) {
                launchArgs = woken
                continue
            }
            // A child that Tally resumed on another account and that ended within seconds says so on the
            // terminal and in the handoff log (jettoai/tally#29); the exit below is unchanged.
            reportHandoffResumeExit(movedFrom: movedFromID, account: account, resumeID: resumeID,
                                    forked: forkParentID(launchArgs) != nil, elapsedMs: endedAfterMs,
                                    child: child, status: status, deliberate: reopenAs != nil,
                                    slug: slug, cwd: cwd, supervisorPID: supervisorPID)
            // A hangup is a host that went away (or was closed) and keeps its record; any other end is on purpose.
            retireRecordsOnEnd(pid: supervisorPID, signal: supervisorTerminationSignal, reopen: reopenAs != nil)
            removeSupervisorState(pid: supervisorPID)
            clearPendingNotice(pid: supervisorPID)
            clearSessionContext(pid: supervisorPID)
            clearSessionState(pid: supervisorPID)
            clearUserNotice(pid: supervisorPID)
            // The pid and start carry over a reopen, so a reopen as another provider must not hand it this
            // window's turns: Rust says whether the ledger goes (progress.rs `clear_on_exit`).
            progressClearOnExit(stateDir: supervisorStateDir.path, supervisorPid: UInt32(getpid()), reopen: reopenAs, provider: provider.id)
            // A SESSION ENDING IS A STATE CHANGE, and the one nothing else can announce. Every other
            // knock is posted by the writer when it publishes; this session publishes nothing more, so
            // without this the board hears nothing until some OTHER supervisor happens to move. For a
            // session that was BLOCKED that is not a stale row, it is a red dot in the menu bar for a
            // conversation that no longer exists, standing until an unrelated session changes state.
            for event in sessionWaits.finish(now: Date(), reason: supervisorEndReason(status)) { appendSessionWaitEvent(event) }
            maybeSpawnEventDeliverer(now: Date(), last: &lastDeliverySpawn, force: true)
            postSessionStateChanged(pid: supervisorPID)
            if let reopenAs {
                drainTerminalInput()   // what the dead child left queued is not the new window's
                execProviderReopen(reopenAs, current: provider.id, spendReserve: spendReserve)
            }
            exit(supervisorExitCode(childStatus: status))
        }
    }

    func startChild() {
        let launchedAt = Date()
        // What the child is launched with: the account's config home and the markers every Tally
        // surface reads back out of it (SupervisorRuntime.swift).
        // Make this pass's home reach the session's one task list before the child reads it.
        let placement = placeTaskList(taskList, inHome: account.launchHome!)
        if case .rebased(let moved) = placement { taskList = moved }
        if placement != .inPlace && placement != .alreadyLinked {
            appendHandoffLine(taskListLine(pid: supervisorPID, pin: taskList, source: "place",
                                           placement: placement), to: handoffLog)
        }
        var environment = supervisedChildEnvironment(
            provider: provider, home: account.launchHome!, supervisorVersion: supervisorVersion,
            supervisorPID: supervisorPID, supervisorStartedAt: supervisorStartedAt,
            taskListID: provider.id == "claude" ? taskList.id : nil, launchArgs: launchArgs)
        // THIS SPAWN'S OWN ARGUMENTS: the SessionStart hook is added to these and never to
        // `launchArgs`, which stays the original intent every relaunch starts from (SupervisorIdentity.swift).
        let spawnArgs = prepareClaudeSpawn(environment: &environment)
        // A relaunch inherits a terminal whose reader was just killed, and everything queued on it
        // since - the answer to a query the dead child never collected, a keystroke typed into the
        // gap - would arrive as the first thing the new child reads and land in its prompt box
        // (TerminalHandover.swift). Not on the user's own first launch: they typed the command a
        // moment ago, nothing has died here, and anything they type next is theirs.
        if relaunching { drainTerminalInput() }
        // Void the last child's report before a new pid can inherit it (TranscriptIdentity.swift).
        clearTranscriptIdentity(pid: supervisorPID)
        clearStatuslineModel(pid: supervisorPID)
        // WHICH CHANNEL THIS CHILD CAN BE TOLD THROUGH, read here and held for its whole life: the
        // hooks a Claude Code runs are the ones its settings.json held when it started, so this is a
        // property of the process about to exist rather than of the account or of the supervisor
        // (`quotaKnockFilingAvailable` argues the reading, and why it is taken BEFORE the spawn
        // rather than after). Re-read on every pass, so a relaunch onto another account - or one
        // that follows an install - answers for the child it is starting.
        quotaKnockFiling = quotaKnockFilingAvailable(home: account.launchHome)
        preModelSwitchHook = preModelSwitchHookRegistered(home: account.launchHome)
        // The MCP authorizations this account is missing, taken from the siblings that have them
        // (MCPAuthSync.swift). Inside the loop rather than before it, because the account can CHANGE
        // between two passes: a cap handoff moves the session onto a home that has never authorized
        // anything, and that is the case this whole feature exists for. Silent and best-effort, so a
        // home it cannot seed is a home Claude Code will ask about, exactly as it does today.
        //
        // INTERACTIVE ONLY ON THE FIRST PASS, read off the same flag the terminal drain above reads:
        // this pass happens in the same second as the command the user typed, so this process is
        // allowed to keep its own Keychain consent on. Every pass after it is something this
        // supervisor decided to do on its own - a cap handoff, a settings follow, a resupervise after
        // an app update - and one of those stopping on a panel would hang a session with nobody at
        // the machine. A resumed supervisor starts with `relaunching` already true, which is right
        // for the same reason: an app update is not somebody typing. The seeding's secret reads no
        // longer raise a panel on any path (MCPAuthSync.swift); what this flag still covers is the
        // write and the attribute probes.
        // The same Keychain repair the plain exec runs, on the same axis and for the same reason
        // (MCPAuthSync.swift: `repairClaudeKeychain`), and it is NOT inside the `launchHome` branch
        // below: the items it heals belong to config homes rather than to this launch, and a session
        // whose home the snapshot cannot name still spawns a `claude` that will read one of them.
        repairClaudeKeychain(provider: provider, interactive: !relaunching)
        if let seedHome = account.launchHome {
            seedMCPAuthorization(provider: provider, home: seedHome, interactive: !relaunching)
            // AND THE OTHER QUESTION A FRESH CHILD ASKS: is this folder trusted. Claude Code decides
            // that once, at start-up, so a conversation can run for hours past the decision that let
            // it start and still be asked again the moment Tally restarts it. On 2026-09-02 that is
            // exactly what happened: a session launched in a directory that was not yet a git
            // repository (the trust walk climbed to `~/workspace`, which was accepted, and said
            // nothing), the conversation ran `git init`, and three hours later a self-update
            // relaunched it with `--resume`. The new child's walk was now bounded to that directory,
            // nothing named it, and the trust dialog stopped the session for three minutes with
            // nobody at the machine. Anything typed in from outside would have queued behind it.
            //
            // ON A RELAUNCH, OR ON A FIRST PASS ANOTHER ACCOUNT HAS ALREADY ANSWERED FOR, and that
            // is the whole boundary of this. A relaunch restarts a session that was ALREADY running
            // in this directory, by a decision of Tally's, so re-asking is friction and nothing else.
            // A first pass is seeded only when this home has no answer anywhere along the trust walk
            // and a sibling account's own answer for the same folder is yes
            // (`firstLaunchTrustVoucher`, TrustSeedRelaunch.swift): a project window opened on
            // whichever account the pick chose must not stop on a question the user already answered
            // on another one, with nobody at the machine. A folder no account has an answer for is
            // still left to Claude Code, because the user's own answer is the only thing that can put
            // the flag there in the first place. The home is this pass's TARGET (`seedHome`), which
            // is what makes a cap handoff onto an account that has never seen this folder work too.
            let vouchedBy = relaunching ? nil
                : firstLaunchTrustVoucher(provider: provider, cwd: cwd, home: seedHome)
            if relaunching || vouchedBy != nil,
               seedFolderTrust(forDirectory: cwd, inConfigDir: URL(fileURLWithPath: seedHome)) {
                appendHandoffLine(
                    trustSeedLine(sessionID: typedResumeValue(launchArgs),
                                  pid: supervisorPID, vouchedBy: vouchedBy,
                                  home: seedHome, cwd: cwd),
                    to: handoffLog)
            }
        }
        // Read before the flag flips below: whether THIS child is one Tally restarted, what the
        // handoff said about it, and whether it resumes a conversation at all (RestartWake.swift).
        // A first child carrying a note (a resume by hand) is armed as if Tally restarted it.
        let spawnedByTally = relaunching || restartNote != nil
        let childNote = restartNote
        restartNote = nil
        let resumeID = resumedConversationID(launchArgs)
        let resumesConversation = launchResumesConversation(launchArgs)
        // Armed for every child that resumes a conversation in place (a fork does not), whoever
        // typed the command (B-5936).
        let ownerDialog = OwnerDialogWatch(
            move: ownerDialogMove(handoff: crossAccountMove,
                                  resumeID: resumesConversation ? resumeID : nil,
                                  label: account.label, home: account.launchHome),
            launchedAt: launchedAt)
        let ownerCopyTried = false
        // The hold last written to the log, so a wait is one line rather than one per tick.
        let capHoldLogged: CapResumeHold? = nil
        crossAccountMove = nil
        if crossAccountFromID == nil, let token = carriedMove {
            carriedMove = nil
            crossAccountFromID = terminalHostHandoffClaim(token: token, to: account.id, resume: resumeID, cwd: cwd)
        }
        let movedFromID = crossAccountFromID
        crossAccountFromID = nil
        // A terminal with no screen to read cannot be pressed for: say so before the child draws.
        noteOwnerDialogUnwatched(ownerDialog, environment: ProcessInfo.processInfo.environment,
                                 pid: supervisorPID, warn: warn)
        let spawnedAtMs = handoffClockMs()
        beginRestartSpawn()   // a request taken over from a dead supervisor (ConversationPin.swift)
        guard let childPID = spawnChild([provider.cli] + spawnArgs, environment: environment) else {
            closeLaunchIdentity()
            finishRestartSpawn(spawned: false)
            warn("cannot launch `\(provider.cli)`")
            reportHandoffResumeExit(movedFrom: movedFromID, account: account, resumeID: resumeID,
                                    forked: forkParentID(launchArgs) != nil, elapsedMs: 0, child: nil,
                                    status: 0, deliberate: false, slug: slug, cwd: cwd,
                                    supervisorPID: supervisorPID)
            // Only "not found anywhere" (PATH or the fixed install places) gets a hint; a binary
            // that resolved but would not start has a different cause.
            warnMissingCLIHint(provider.cli,
                               notFound: !resolveProviderExecutable(provider.cli).contains("/"),
                               warn: warn)
            exit(127)
        }
        finishRestartSpawn(spawned: true)
        // An open resume picker can move accounts without carrying a transcript.
        let previousAccountID = lastSpawnedAccountID ?? movedFromID
        let firstSpawnOfProcess = lastSpawnedAccountID == nil
        lastSpawnedAccountID = account.id
        if relaunching || previousAccountID != nil {
            // The first child of this process after a self-update exec is the only spawn with no handoff behind it.
            let fields = relaunchedEventFields(
                provider: provider.id, session: supervisorPID, account: account.id, from: previousAccountID,
                childPID: childPID, facts: pendingRelaunchFacts,
                selfUpdateTakeover: relaunching && firstSpawnOfProcess, resumed: resumesConversation)
            writeSupervisorRelaunchedAt(pid: supervisorPID)   // `relaunchedAt` in `tally status --json`
            emitAutomationEvent("session.relaunched", fields: fields)
            if let previousAccountID, previousAccountID != account.id {
                emitAutomationEvent("account.switched", fields: fields)
            }
        }
        pendingRelaunchFacts = nil
        // Every child from here on is one this supervisor decided to start.
        relaunching = true
        // WHICH CLAUDE CODE THIS SESSION IS, published now rather than with the first reading: it
        // is what a prompt hook matches its own parent against, and the commonest way to reach the
        // pickers at all is a bare `/tally-model` typed before the conversation has had a single
        // turn (SwitchRequest.swift states the whole rule). Written here rather than at start-up so
        // a relaunch replaces the pid of the child it just ended.
        writeSupervisorChild(childPID, pid: supervisorPID)
        // AND WHICH ACCOUNT IT IS ON, published on the same terms and for the same reason: the
        // inventory `tally status --json` answers with is a roster of live supervisors, and the
        // reading next door cannot attribute one until the conversation has had a turn
        // (SwitchRequest.swift). Written beside the pid rather than derived from it so a handoff
        // names the account this child is really running on.
        writeSupervisorAccount(account.id, pid: supervisorPID)
        publishTaskListPin(taskList, pid: supervisorPID)

        // What became of this child, remembered because a reaped pid cannot be waited on twice
        // and three places here ask (ChildReaper.swift).
        let child = ChildReaper(pid: childPID)
        idleSleep.arm(child: childPID, judge: sessionState.judge, cwd: cwd, project: boardProject,
                      enabled: provider.id == "claude")
        // Herdr never heard this child's status handshake: one reading, one idle relaunch (HerdrStatusRecheck.swift).
        let herdrRecheck = HerdrStatusRecheck(
            environment: provider.id == "claude" ? ProcessInfo.processInfo.environment : [:],
            restartReason: childNote?.reason)

        // `--resume daily` names a conversation by NAME (Rust `start_mode`: only a full uuid is an id):
        // the file is `<uuid>.jsonl`, so nothing is pinned or keyed until a witness names it.
        let resumedByName = provider.id == "claude" && terminalHostStartMode(args: launchArgs).kind == "search"
        var watcher = TranscriptWatcher(
            projectDir: URL(fileURLWithPath: account.launchHome!).appendingPathComponent("projects/\(slug)"),
            since: launchedAt, resumeID: resumedByName ? nil : resumeID,
            isForeign: { [self] in liveConversations(in: cwd, excluding: supervisorPID).contains($0) })
        // A fork's parent is never this child's file, the holder's or not (TranscriptWatcher.swift).
        watcher.forkedFrom = forkParentID(launchArgs)
        watcher.bareResumePicker = provider.id == "claude" && opensResumePicker(launchArgs)
        watcher.resumedByName = resumedByName
        let handoff = false
        /// Set when a `tally session clear` chose to reopen this window as another provider.
        let reopenAs: String? = nil
        /// Whether the relaunch this child ends in found the conversation it was in being written by
        /// somebody else, so it resumes a FORK of it instead of the file itself (HandoffResume.swift).
        /// Per child like the flag above, and read by the three places that would otherwise attribute
        /// a conversation to a window that is not in it.
        let secondHead = false

        // A cap this child could not hand off yet: remembered across poll ticks so a blocked
        // handoff retries instead of stranding the session. Reset per child - a fresh launch is
        // a clean slate; the previous account's cap is not this one's - except for what the last
        // relaunch chose to hand over, which is consumed here so it can never leak further.
        let pendingCap = carriedCap
        carriedCap = nil
        // Per-child drift tracking: the safeguard episode is this session's, and a handoff starts a
        // fresh child (and a fresh monitor). Its state file is cleared on handoff and on exit.
        let drift = DriftMonitor()
        // Per-child keyboard history. Fed once per tick below, because what the non-urgent gates
        // need is whether stamps arrive in RUNS (typing) or alone (terminal chatter), and that is
        // only visible across successive readings (KeyboardIdle.swift).
        let keyboard = KeyboardActivity()
        /// When this supervisor last typed into this child's composer itself, and nil until it has.
        /// Per child, like the keyboard history above, and for a sharper reason than symmetry: what
        /// reads it is the draft guard, whose question is whether a PERSON has typed lately - and
        /// injected bytes stamp that terminal exactly as fingers do (SessionInputDraft.swift). A
        /// stamp left by the previous child is not evidence about this one either way.
        let lastComposerWrite: Date? = nil
        /// What this child's screen readings add up to: a menu on record, or a stretch that could
        /// not be read (SessionScreenMenu.swift).
        let screenEpisode = ScreenMenuEpisode()
        /// What this child has been asked to type that closes its own window (WindowRepick.swift).
        /// Per child, like the keyboard history above: a relaunch replaces the conversation, so
        /// anything armed against the old one is already answered.
        let windowRepick = WindowRepickState()
        /// Which turn boundaries the turn-boundary mover has already ruled on (TurnBoundaryMove.
        /// swift). Per child on the same terms as the arm above: a relaunch replaces the
        /// conversation, and a boundary recorded against the old one is answered by the restart.
        let turnBoundary = TurnBoundaryState()
        let burnCache = BurnSampleCache()
        /// Said once per child rather than on every 2s tick a plan is stood down: the planners keep
        /// re-planning while they wait, and the child is drawing on this terminal. Never reset -
        /// the only way out of the hold is a relaunch, and that child gets a fresh one of these.
        let unresolvedHoldWarned = false
        /// The plan the identity wait last spoke about (`reason>target`), so it speaks once per plan.
        let identityWaitLogged: String? = nil
        let identityWaitChecks = 0
        // What the tick and the handoff read of this child.
        self.launchedAt = launchedAt; self.environment = environment
        self.spawnedByTally = spawnedByTally; self.childNote = childNote; self.resumeID = resumeID
        self.resumesConversation = resumesConversation; self.ownerDialog = ownerDialog
        self.ownerCopyTried = ownerCopyTried; self.capHoldLogged = capHoldLogged
        self.movedFromID = movedFromID; self.spawnedAtMs = spawnedAtMs; self.childPID = childPID
        self.child = child; self.herdrRecheck = herdrRecheck; self.watcher = watcher
        self.handoff = handoff; self.reopenAs = reopenAs; self.secondHead = secondHead
        self.pendingCap = pendingCap; self.drift = drift; self.keyboard = keyboard
        self.lastComposerWrite = lastComposerWrite; self.screenEpisode = screenEpisode
        self.windowRepick = windowRepick; self.turnBoundary = turnBoundary
        self.burnCache = burnCache; self.unresolvedHoldWarned = unresolvedHoldWarned
        self.identityWaitLogged = identityWaitLogged; self.identityWaitChecks = identityWaitChecks
        identityPlanned = nil
        identityTokens = IdentityTokens()
        attachClaudeIdentity()   // reports that came before the child was known are judged from here
    }
}
