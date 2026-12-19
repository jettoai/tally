import Darwin
import Foundation

// Auto-handoff supervision (Phase B).
//
// `tally claude` stays resident as a thin parent around the interactive claude child. It tails the
// session transcript for a cap-hit event; on a hit it terminates the child, re-picks the best other
// account, and relaunches `claude --resume <session>` in the same terminal - the conversation
// continues on the fresh account with no manual step. The transcript tailer that detects the cap
// lives in TranscriptWatcher.swift; the value types and pure helpers in SupervisorRuntime.swift.

/// Resident supervision: spawn claude, tail its transcript, hand off on a cap hit.
///
/// `follow`: the axes that adopt a later change to the launch default at the next quiet moment. The
/// caller holds an axis when the user typed its flag, and both when they passed `--no-follow`.
///
/// `recoveries`: the recovery fuse this session had already spent, handed over by the supervisor
/// this process replaced in a self-update. Empty for every normal launch.
///
/// `resumed`: this process took over a session that was ALREADY running (the self-update exec), so
/// even its first spawn is a relaunch. Two things read it: the resume-prompt suppression in
/// ResumePrompt.swift (nobody is at the keyboard for a restart Tally performed on its own), and the
/// switch request's served stamp, which must not be seeded from a request this same session made.
///
/// `sessionPin`: the account a `tally switch` pinned this session to, handed over by the supervisor
/// this process replaced (SessionSwitch.swift). `pinOverride`: the pin a switch took a session off
/// under an older build, which had no session pin. Both nil for every normal launch.
///
/// `pendingCap`: the cap recovery that supervisor was still waiting out, handed over the same way
/// (SelfUpdate.swift) - without it an upgrade would hand a capped session back with nothing left to
/// notice a sibling freeing up. `sessionModel`: the pair a `tally model` pinned, on the same terms
/// and for the same reason as the account pin (SessionModel.swift). Both nil for a normal launch.
// Out of line, with `SupervisorSession.run` inlined into it: the stack gate measures the resident loop under this name.
@inline(never)
func runSupervised(_ provider: Provider, account initial: Snapshot.Account, args: [String],
                   follow: FollowAxes = .none, recoveries: [Date] = [], resumed: Bool = false,
                   sessionPin: String? = nil, pinOverride: String? = nil,
                   pendingCap: PendingCapRecovery? = nil,
                   sessionModel carriedPin: SessionModelPin? = nil,
                   lastConversation: String? = nil,
                   capResume carriedResume: CapResumeState? = nil,
                   taskList carriedTaskList: TaskListPin? = nil,
                   clearedConversation: String? = nil,
                   restartNote carriedNote: RestartNote? = nil,
                   spendReserve: Bool = false,
                   modelRewrite: ModelGapLedger.Rewrite? = nil,
                   typed: FollowAxes? = nil,
                   movedToken: String? = nil) -> Never {
    SupervisorSession(provider, account: initial, args: args, follow: follow, recoveries: recoveries,
                      resumed: resumed, sessionPin: sessionPin, pinOverride: pinOverride,
                      pendingCap: pendingCap, sessionModel: carriedPin,
                      lastConversation: lastConversation, capResume: carriedResume,
                      taskList: carriedTaskList, clearedConversation: clearedConversation,
                      restartNote: carriedNote, spendReserve: spendReserve,
                      modelRewrite: modelRewrite, typed: typed, movedToken: movedToken).run()
}

/// One supervised terminal window. `runSupervised` used to keep all of this in its locals; the
/// session is a class so that the poll tick, the handoff and the start of a child can live in files
/// of their own. This class holds what lives as long as the session, and is filled in once, at the
/// end of `init`, from the statements that used to open `runSupervised`. What lives as long as one
/// child, and what one tick hands from one of its stations to the next, are in
/// SupervisorChildState.swift.
final class SupervisorSession: SupervisorChildState {
    let provider: Provider
    let follow: FollowAxes
    let spendReserve: Bool
    let cwd: String
    let slug: String
    let projectKey: String
    var project: ProjectPolicy
    var projectStamp: ProjectPolicyStamp
    var account: Snapshot.Account
    var launchArgs: [String]
    let typedModel: String?
    var fallbackApplied: Bool
    var followState: FollowState
    var fuse: RecoveryFuse
    var quarantine: [String: (model: String?, until: Date)]
    var reloadEpoch: Int
    var reloadNotice: ReloadWait
    var keyboardTrace: KeyboardTrace
    var sessionContext: SessionContextWriter
    var lastConversation: LastConversationWriter
    var lastRan: LastRanWriter
    var taskListRecord: ConversationTaskListRecorder
    var relaunching: Bool
    var lastSpawnedAccountID: String?
    /// Why the next child replaces the last one, set by `performHandoff` and read once by the spawn (the relaunch events).
    var pendingRelaunchFacts: RelaunchFacts?
    var preSpawnHold: PreSpawnHold
    var carriedCap: PendingCapRecovery?
    let supervisorVersion: String?
    var selfUpdateAttempted: String?
    var appRelaunch: AppRelaunchState
    let supervisorPID: String
    let supervisorStartedAt: String?
    var pendingNotice: PendingNoticeWriter
    var sessionState: SessionStateWriter
    var sessionWaits: SessionWaitTracker
    var lastDeliverySpawn: Date?
    let boardProject: PickProject
    var manualMoves: ManualMoveState
    var sessionModelState: SessionModelState
    var sessionInput: SessionInputState
    let sessionWriteGate: SessionWritePermitBox
    var quotaKnock: QuotaKnockState
    var drought: DroughtWatch
    var reserveHoldLogged: Bool
    var capResume: CapResumeState
    var selfUpdateHeldSince: Date?
    var selfUpdatePacer: SelfUpdatePacer
    var selfUpdateDeferredLogged: String?
    var capLimitReset: CapLimitResetState
    var limitResetFolded: Date?
    var quotaKnockFiling: Bool
    var overloadRevert: OverloadRevertState
    var preModelSwitchHook: Bool
    var hostHealthKnock: HostHealthKnockState
    var recordedPin: SessionModelPin
    var restartNote: RestartNote?
    var restartWake: RestartWakeState
    var crossAccountMove: OwnerDialogMove?
    var crossAccountFromID: String?
    var carriedMove: String?
    var taskList: TaskListPin
    var idleSleep: IdleSleepStation
    var routineStation: SelfUpdateRoutineStation   // SelfUpdateRoutine.swift: lives across children

    init(live state: ClaudeLiveSession, sessionState: SessionStateWriter) {
        self.provider = providers.first { $0.id == "claude" }!
        self.follow = state.follow; self.spendReserve = state.spendReserve; self.cwd = state.cwd; self.slug = state.slug
        self.projectKey = state.projectKey; self.project = state.project; self.projectStamp = state.projectStamp; self.account = state.account
        self.launchArgs = state.launchArgs; self.typedModel = state.typedModel; self.fallbackApplied = state.fallbackApplied; self.followState = state.followState
        self.fuse = state.fuse; self.reloadEpoch = state.reloadEpoch; self.reloadNotice = state.reloadNotice; self.keyboardTrace = state.keyboardTrace
        self.sessionContext = state.sessionContext; self.lastConversation = state.lastConversation; self.lastRan = state.lastRan; self.taskListRecord = state.taskListRecord
        self.relaunching = state.relaunching; self.lastSpawnedAccountID = state.lastSpawnedAccountID; self.pendingRelaunchFacts = state.pendingRelaunchFacts; self.preSpawnHold = state.preSpawnHold
        self.carriedCap = state.carriedCap; self.selfUpdateAttempted = state.selfUpdateAttempted; self.appRelaunch = state.appRelaunch; self.supervisorPID = state.supervisorPID
        self.supervisorStartedAt = state.supervisorStartedAt; self.pendingNotice = state.pendingNotice; self.sessionWaits = state.sessionWaits; self.lastDeliverySpawn = state.lastDeliverySpawn
        self.boardProject = state.boardProject; self.manualMoves = state.manualMoves; self.sessionModelState = state.sessionModelState; self.sessionInput = state.sessionInput
        self.quotaKnock = state.quotaKnock; self.drought = state.drought; self.reserveHoldLogged = state.reserveHoldLogged; self.capResume = state.capResume
        self.selfUpdateHeldSince = state.selfUpdateHeldSince; self.selfUpdatePacer = state.selfUpdatePacer; self.selfUpdateDeferredLogged = state.selfUpdateDeferredLogged; self.capLimitReset = state.capLimitReset
        self.limitResetFolded = state.limitResetFolded; self.quotaKnockFiling = state.quotaKnockFiling; self.overloadRevert = state.overloadRevert; self.preModelSwitchHook = state.preModelSwitchHook
        self.hostHealthKnock = state.hostHealthKnock; self.recordedPin = state.recordedPin; self.restartNote = state.restartNote; self.restartWake = state.restartWake
        self.crossAccountMove = state.crossAccountMove; self.crossAccountFromID = state.crossAccountFromID; self.carriedMove = state.carriedMove; self.taskList = state.taskList
        self.idleSleep = state.idleSleep; self.routineStation = state.routineStation; self.quarantine = state.quarantine.mapValues { (model: $0.model, until: $0.until) }
        self.supervisorVersion = adoptedSupervisorVersion; self.sessionState = sessionState
        self.sessionWriteGate = SessionWritePermitBox()
        super.init()
        signal(SIGINT, SIG_IGN); signal(SIGQUIT, SIG_IGN)
        installSupervisorTerminationHandlers()
        finishLiveUpgradeSignals()
        restoreLiveChild(state.child)
        idleSleep.rebindAfterUpgrade(judge: sessionState.judge)
    }

    init(_ provider: Provider, account initial: Snapshot.Account, args: [String],
         follow: FollowAxes, recoveries: [Date], resumed: Bool,
         sessionPin: String?, pinOverride: String?,
         pendingCap: PendingCapRecovery?,
         sessionModel carriedPin: SessionModelPin?,
         lastConversation: String?,
         capResume carriedResume: CapResumeState?,
         taskList carriedTaskList: TaskListPin?,
         clearedConversation: String?,
         restartNote carriedNote: RestartNote?,
         spendReserve: Bool,
         modelRewrite: ModelGapLedger.Rewrite?,
         typed: FollowAxes?,
         movedToken: String?) {
        let cwd = FileManager.default.currentDirectoryPath
        let slug = projectSlug(forCwd: cwd)
        /// This session's project launch profile (ProjectPolicy.swift), read ONCE: the cwd cannot change
        /// under a running supervisor, and the git probe behind the key must not run on every 2s tick.
        /// Its model and effort are re-read at each relaunch (B-1091); the account it pins keeps this.
        let projectKey = projectPolicyKey(cwd: cwd)
        let project = launchableProfile(loadProjectPolicies().policy(provider.id, for: projectKey),
                                        providerID: provider.id)
        /// When that profile was last written, so a `tally project set` mid-session is noticed without
        /// reading the file's content every tick (FollowAdoption.swift, #623).
        let projectStamp = ProjectPolicyStamp()

        // THE USER'S PRE-SPAWN CHECK, first launch only (PreSpawnHook.swift). Before the signal
        // dispositions below, so Ctrl+C still ends tally while the check runs, and before any state
        // file is written, so a rejection leaves nothing to clean. A self-update image (`resumed`)
        // skips it: the image it replaced ran the check against this home before it exec'd.
        if !resumed {
            let gate = preSpawnVerdict(preSpawnContext(provider, initial, reason: "launch"))
            if gate.unreadable {
                warn("\(preSpawnConfigURL.path) exists but cannot be read; ignoring the pre-spawn check")
            }
            if let line = preSpawnTerminalLine(gate.verdict, label: initial.label) { warn(line) }
            if case .rejected = gate.verdict { exit(1) }
        }

        // The parent must survive Ctrl+C - claude uses SIGINT to interrupt a turn, and the whole
        // foreground process group (which the child shares) receives it.
        signal(SIGINT, SIG_IGN)
        signal(SIGQUIT, SIG_IGN); installSupervisorTerminationHandlers()
        finishLiveUpgradeSignals()

        let account = initial
        // Tally's own flags, dropped from the OPTIONS only: past a `--` the same word is the user's
        // prompt, and filtering the whole vector edited what they said (Snapshot.swift).
        //
        // A RESUMED process (the self-update exec) drops the positionals as well, and that is the
        // existing-damage half of the fossil fix (`withoutPositionals`, LaunchFlags.swift): the argv it
        // inherited was written by the OLD build, which copied the prompt forward, so a session already
        // carrying terminal noise cleans itself at its next upgrade instead of needing a human. Never on
        // a first launch: there the positional is the prompt the user just typed, and this process is
        // about to hand it to their first child.
        var launchArgs = removingOption(removingOption(args, "--no-handoff"), "--no-follow")
        if resumed { launchArgs = withoutPositionals(launchArgs) }
        /// What the user typed on the command line, the declaration `launchArgs` stops being once a relaunch
        /// rewrites it; a self-update image takes it from the rewrite, as `args` here is already rewritten.
        let typedModel = modelRewrite?.typed ?? launchPrimaryModel(typedLaunchArgs(args, following: follow), providerID: provider.id)
        /// The fallback profile fires at most once per session.
        let fallbackApplied = false
        /// Everything the launch-default follow remembers between ticks, seeded from this session's own
        /// command line (FollowAdoption.swift). Held across relaunches, like the fuse and the quarantine.
        var followState = FollowState(launchArgs: launchArgs)
        // THE PIN THIS SESSION KEEPS (B-6067): a resumed image lets go of the axes the system put in
        // the pin and keeps a person's, so a carried-in model no longer outranks the project's current
        // setting across a restart. An unknown source keeps the pin, as every build before it did.
        var sessionModel = carriedPin
        // A self-update image re-derives the pair before its first spawn (B-1091; FollowAdoption.swift).
        if resumed {
            let first = resumedLaunch(
                args: launchArgs, carriedPin: carriedPin, follow: follow,
                launched: SessionLaunchRecord.read(pid: String(getpid()), isLive: { _ in true })?.args ?? [],
                policy: effectivePolicy(launchPolicy(provider.id), project: project),
                projectWrittenAt: project.writtenAt, target: initial)
            (launchArgs, sessionModel, followState) = (first.args, first.pin, first.state)
        }
        /// The recovery fuse for THIS session, held across relaunches AND across a self-update exec
        /// (seeded from `recoveries`): at most 3 automatic cross-account recoveries per 10 minutes (a
        /// cap handoff or a degradation rescue). In memory and per session, so a fleet-wide drain never
        /// trips one session on another's account switches, while an app update mid-session cannot
        /// hand this one a fresh budget. Deliberate moves (pin, follow) and same-account relaunches
        /// (fallback) do not count.
        let fuse = RecoveryFuse(recovered: recoveries)
        /// Accounts THIS supervisor saw cap, with the model window that capped, excluded from its own
        /// automatic picks for that model until the TTL passes (union with the cross-supervisor shared
        /// records). Persists across relaunches.
        let quarantine: [String: (model: String?, until: Date)] = [:]
        /// The `tally reload` stamp this supervisor has already served. Captured at startup so an older
        /// request is never replayed - a child spawned now already carries the edited hooks, skills, and
        /// instructions the request was about. Held across relaunches, like the fuse and the quarantine.
        /// The newer of the fleet-wide stamp and this pid's own `tally reload --self` stamp
        /// (ReloadSelf.swift): one served stamp covers both, a file left by a dead supervisor that wore
        /// this pid is old news, and a self-update exec restarts the child, which serves a pending one.
        let reloadEpoch = max(readReloadRequest()?.epoch ?? 0,
                              readReloadRequest(from: reloadSelfFile(sessionKey: String(getpid())))?
                                  .epoch ?? 0)
        /// What has been said about a queued reload: the stamp it was said for, so a session in use
        /// says it once, and when the wait began, so past five minutes the badge is recomputed every
        /// tick and names the gate holding it now.
        let reloadNotice = ReloadWait()
        /// Every stamp the keyboard tracker classified while a reload waits (KeyboardTrace.swift).
        let keyboardTrace = KeyboardTrace()
        /// How big this session's conversation has grown, published on the same track for `tally status`
        /// (SessionContext.swift). Outside the loop, like the notice: the session survives its children.
        let sessionContext = SessionContextWriter()
        /// Which conversation this directory last held, published for the NEXT launch here rather than
        /// for this one (LastConversation.swift). Outside the loop for the same reason as the reading
        /// above: the session survives its children, and so does the record - and seeded from the
        /// supervisor this process replaced in a self-update, so an upgrade does not re-announce an
        /// unchanged conversation over a sibling session's newer one.
        let lastConversation = LastConversationWriter(current: lastConversation)
        /// Which account the child that reported its conversation runs it on (ConversationPin.swift).
        let lastRan = LastRanWriter()
        let taskListRecord = ConversationTaskListRecorder(forkedFrom: forkParentID(launchArgs))
        /// Whether the next child is a RELAUNCH rather than the launch the user typed: every spawn
        /// after the first, and all of them when this process is a self-update taking a running session
        /// over. Read only by the resume-prompt suppression (ResumePrompt.swift).
        let relaunching = resumed
        /// Relaunch targets the user's pre-spawn check rejected, left alone for `preSpawnHoldSeconds`.
        let preSpawnHold = PreSpawnHold()
        /// A pending cap recovery handed from one child to the next (see `capCarriedAcrossRelaunch`),
        /// seeded from the supervisor this process replaced in a self-update: that exec is one of the
        /// relaunches which carry it, and the argv is how it arrived (SelfUpdate.swift).
        let carriedCap = pendingCap
        /// Stamped into the child env so the status line can tell whether the supervisor watching this
        /// session is the current build (a session launched before an app update runs stale logic).
        let supervisorVersion = supervisorBuildVersion()
        /// The version a self-update exec was aiming for: read from the environment when this process
        /// IS that exec, and written again when this process attempts one of its own.
        let selfUpdateAttempted = consumeSelfUpdateAttempt()
        let appRelaunch = AppRelaunchState()
        let supervisorPID = String(getpid())
        /// Which supervisor that pid means, stamped into every child so a handoff can tell this
        /// session's detached jobs from those of whatever wore the number before it
        /// (HandoffKill.swift). A process's start time is fixed for its whole life, exec included.
        let supervisorStartedAt = handoffProcess(getpid()).map { String($0.startedAt) }
        /// The status line's view of what this supervisor is waiting to do, SEEDED from this pid's own
        /// notice file: a self-update exec keeps the pid and leaves its badge behind for the image it
        /// hands over to, which then has to be the one that takes it down (PendingNotice.swift).
        let pendingNotice = PendingNoticeWriter(pid: supervisorPID)   // cleared when it exits
        /// What this session is DOING, for the status board outside this terminal (SessionState.swift).
        /// Seeded from this pid's own file for the same reason the notice above is: a self-update keeps
        /// the pid, and the image it hands over to has to be the one that decides what stands there.
        let sessionState = SessionStateWriter(pid: supervisorPID)
        /// Publishes to `~/.tally/events` (plan §6.8), seeded like `sessionState` above.
        let sessionWaits = SessionWaitTracker(pid: supervisorPID, supervisorPid: Int(getpid()),
            supervisorStartedAt: Int(supervisorStartedAt ?? "") ?? 0)
        /// Throttles the detached delivery spawn (plan §5.3 revision 2) to at most once per 10s.
        let lastDeliverySpawn: Date? = nil
        /// Which project this session is in, resolved ONCE: a supervisor's cwd cannot change under it
        /// (`writeSupervisorCwd` rests on the same fact), and the answer costs two git subprocesses.
        /// Asked here rather than in the app so a panel that lists ten sessions is ten file reads
        /// rather than twenty git spawns, and so the board and the pickers name a project by the one
        /// rule (`pickProject`).
        let boardProject = pickProjectForCwd(cwd)
        /// What the user has asked for by hand about the account this session runs on, held across
        /// relaunches and across a self-update exec like the fuse (SessionSwitch.swift owns the rules;
        /// `resumed` is what stops a request this same session just made from being seeded away).
        var manualMoves = ManualMoveState(sessionKey: supervisorPID, servedEpoch: resumed ? 0 : nil,
                                          sessionPin: sessionPin, overriddenPin: pinOverride)
        // A self-update image re-reads the request its predecessor was serving; when that predecessor
        // had already made its pin durable, the request is served and is not replayed (ConversationPin.swift).
        if resumed, let pending = readSwitchRequest(sessionKey: supervisorPID),
           pinServesRequest(provider: provider.id, cwd: cwd, sessionKey: supervisorPID, epoch: pending.epoch) {
            manualMoves.servedEpoch = max(manualMoves.servedEpoch, pending.epoch)
        }
        /// What the user has asked this session to RUN, on the same terms as the account pin above
        /// (SessionModel.swift owns the rules; `resumed` stops a request this session just made from
        /// being seeded away as served).
        var sessionModelState = SessionModelState(sessionKey: supervisorPID,
                                                  servedEpoch: resumed ? 0 : nil,
                                                  pin: sessionModel ?? SessionModelPin())
        sessionModelState.gap = ModelGapLedger(rewrite: modelRewrite)   // carried over the exec (B-4551)
        /// What this session has been asked to TYPE on its own behalf (SessionInput.swift owns the
        /// rules). `resumed` carries the same meaning it does above: a self-update exec keeps the pid
        /// and is the same session, so a request written moments before it must not be seeded away.
        let sessionInput = SessionInputState(sessionKey: supervisorPID, servedEpoch: resumed ? 0 : nil)
        // The permit of the line being typed, put here by the input tick for the writers below to ask.
        let sessionWriteGate = SessionWritePermitBox()
        /// What this session has been TOLD about the account under it running out (QuotaKnock.swift
        /// owns the rules). Per session rather than per child, so a relaunch does not re-announce a
        /// drought this conversation has already heard about; a relaunch that moves accounts re-arms it
        /// by itself, because the new account's binding window is a different cycle.
        let quotaKnock = QuotaKnockState()
        /// What this session knows about the account under it running out (DroughtWatch.swift owns the
        /// rules): whether the pins over it still hold, and whether the one line a blocked drought
        /// leaves has been written. Per session on the same terms as the arm above, and re-keyed by the
        /// ACCOUNT rather than aged out, so a relaunch that moves reads the new account at once.
        let drought = DroughtWatch()
        /// Whether the current reserve hold (B-1213) has left its handoff.log line.
        let reserveHoldLogged = false
        /// And what it owes the conversation once a wall has actually moved it (CapResume.swift owns the
        /// rules): the one line saying the turn was cut short and asking it to carry on. Per session and
        /// necessarily so - the arm is raised by the tick that ends one child and spent by a tick of the
        /// next one, which is the one event a per-child value could never carry it across.
        let capResume = carriedResume ?? CapResumeState()
        // What this supervisor types from here on (AutomaticInput.swift); anything earlier is unknown.
        automaticInputLedger = AutomaticInputLedger(knownSince: Date())
        /// The first tick an idle self-update was held for background work (`selfUpdateHeldByBackground`).
        let selfUpdateHeldSince: Date? = nil
        let selfUpdatePacer = SelfUpdatePacer()   // this session's wait for a machine-wide restart slot
        let selfUpdateDeferredLogged: String? = nil     // the installed build the deferred line was written for
        /// What this session has tried about answering a 5-hour wall with the account's own weekly
        /// `/limit-reset` rather than by moving the conversation (CapLimitReset.swift owns every rule).
        /// Per session and necessarily so, on `capResume`'s own terms: the wall is seen by one child
        /// and the answer can land in the next.
        let capLimitReset = CapLimitResetState()
        /// The newest reset signal already folded into this ACCOUNT's shared record, so a reading the
        /// watcher goes on holding is written once rather than on every tick for the rest of the
        /// session (`observeLimitReset`). Per session because the reading is, and re-keyed by nothing:
        /// a handoff onto another account writes that account's record from that account's own
        /// observations, and a signal from before the move is older than the one that follows it.
        let limitResetFolded: Date? = nil
        /// And HOW it is told: filed for this child's own hooks to deliver where they are registered and
        /// runnable, typed into the composer where they are not (QuotaKnockNotice.swift).
        ///
        /// DECLARED BESIDE THE ARM AND ANSWERED BESIDE THE CHILD, which is the one thing about this
        /// value that is load-bearing: the arm belongs to the conversation and outlives every relaunch,
        /// while this belongs to the PROCESS, because the hooks a Claude Code runs are the ones its
        /// settings.json held when it started (`quotaKnockFilingAvailable`). It is re-read at each
        /// spawn below and holds for exactly that child. False until then, so a session that somehow
        /// announced before its first child was up would be typed into rather than filed for.
        let quotaKnockFiling = false
        /// The capacity-fallback net's state (OverloadFallback.swift), per session, and whether THIS
        /// child's account has the hook that lets its typed `/model` through, read at spawn like
        /// `quotaKnockFiling`.
        let overloadRevert = OverloadRevertState()
        let preModelSwitchHook = false
        /// And what it has been told about the MACHINE the session is running on (HostHealthKnock.swift
        /// owns the rules). Per session rather than per child, on the arm above's terms: a relaunch
        /// replaces the conversation's process and not the alarm, and an alarm this session has already
        /// heard about must not be announced again because its child restarted.
        let hostHealthKnock = HostHealthKnockState()
        // A self-update keeps the pid and gives this state a fresh start, so a cancellation notice the
        // replaced image had just raised lives only in its file - where the seeded writer above would
        // take it down on the first tick, as the honest answer to "this session has nothing pending".
        // Adopted back only on that path (`resumed`): on a normal launch the pid is this process's own
        // and any notice under it belongs to a dead session, which the sweep below removes.
        // Both axes are offered the same file, and each takes it only if the kind is its own: the
        // notice track holds one badge at a time, so at most one of these adopts anything.
        if resumed {
            let carried = readPendingNotice(pid: supervisorPID)
            manualMoves.adoptCancellation(carried)
            sessionModelState.adoptAdoption(carried)
        }
        // THE OTHER DOCUMENT AN IMAGE CAN LEAVE UNDER ITS OWN PID, reconciled the other way: a knock
        // filed and not yet delivered is news rather than a live wait, and this image has announced
        // nothing, so it is discarded rather than adopted. Unconditional, and outside the `resumed`
        // branch on purpose - the self-update is the case the sweep below cannot reach, because the pid
        // never died (QuotaKnockNotice.swift enumerates all four ways the file outlives its arm).
        discardCarriedQuotaKnockNotice(pid: supervisorPID)
        // Reap drift-state files left by dead supervisors (a SIGKILL skips the clear path) before this
        // one starts writing its own; also shrinks the pid-reuse window for a stale badge.
        // Before the sweep, which removes what it reads: a supervisor that died without its exit path
        // (B-5936) is reported once, in handoff.log and, for this window's directory, on the terminal.
        reportDiedSupervisors(cwd: cwd, quiet: resumed, log: handoffLog)
        sweepDeadSupervisorState()
        // Register in the same directory as a live supervisor (an empty file; a drift episode fills it
        // in later): `tally reload` counts these to say how many sessions its request will restart.
        markSupervisorLive(pid: supervisorPID)
        // Where this session runs, for a `tally switch` typed in a shell with no session marker; written
        // once, because a supervisor's cwd cannot change under it (SwitchRequest.swift).
        writeSupervisorCwd(cwd, pid: supervisorPID)
        // How this session was launched, for reopening it after a reboot (SessionLaunchRecord.swift).
        publishSessionLaunch(provider: provider.id, args: typedLaunchArgs(args, following: follow),
                             typed: typed, pin: sessionModel, cwd: cwd, pid: supervisorPID, resumed: resumed)
        let recordedPin = sessionModelState.pin
        /// What the last handoff told the next child about the restart (RestartWake.swift): nil on a
        /// fresh first launch and on a fresh relaunch. An exec is a self-update whose old image counted
        /// nothing here, and a first launch that resumes a conversation is a session brought back by
        /// hand; either first child is owed the restart line on the notice or on nothing.
        let restartNote: RestartNote? = firstLaunchRestartNote(launchArgs: launchArgs, exec: resumed,
                                                               carried: carriedNote)
        /// Whether this session is owed the line that wakes it after a restart killed its background
        /// work. Per session, since it is raised and spent against the child after a handoff.
        let restartWake = RestartWakeState()
        /// The last handoff's move onto another account, for the next child's ownership dialog watch
        /// (a child that resumes a conversation without one is watched all the same: `ownerDialogMove`).
        let crossAccountMove: OwnerDialogMove? = nil
        /// The account that move left, for the report when the next child ends within seconds (HandoffExit.swift).
        let crossAccountFromID: String? = nil
        /// The move the image before this one (a self-update exec) handed over, claimed once by the first
        /// child it describes (HandoffExit.swift): the same account, the same conversation, the same folder.
        let carriedMove = movedToken
        /// The list every child of this session writes (TaskListPin.swift). Per session and decided
        /// once: carried across a self-update, else the one the user exported, else the one recorded
        /// for the conversation being resumed (`clearedConversation`: the start mode found it cleared
        /// and unused), otherwise new. A fork writes a new conversation, so it never takes a record.
        var taskList: TaskListPin
        let resumedID = resumedConversation(launchArgs: launchArgs, cleared: clearedConversation)
        if let carriedTaskList {
            taskList = carriedTaskList
            appendHandoffLine(taskListLine(pid: supervisorPID, pin: taskList, source: "carried"),
                              to: handoffLog)
        } else if exportedTaskListPin(home: account.launchHome!,
                                      base: ProcessInfo.processInfo.environment) == nil,
                  let recorded = conversationTaskListPin(resumedID, selfPID: supervisorPID) {
            taskList = recorded
            appendHandoffLine(taskListLine(pid: supervisorPID, pin: taskList, source: "conversation"),
                              to: handoffLog)
        } else {
            taskList = initialTaskListPin(home: account.launchHome!,
                                          base: ProcessInfo.processInfo.environment)
            appendHandoffLine(taskListLine(pid: supervisorPID, pin: taskList,
                                           source: resumed ? "unpinned-predecessor" : "fresh"),
                              to: handoffLog)
        }

        let idleSleep = IdleSleepStation()   // SupervisorIdleSleep.swift: lives across children and sleeps
        let routineStation = SelfUpdateRoutineStation()
        // The statements above are the ones `runSupervised` opened with; what the rest of the
        // session reads of them is stored here.
        self.provider = provider; self.follow = follow; self.spendReserve = spendReserve
        self.cwd = cwd; self.slug = slug; self.projectKey = projectKey; self.project = project
        self.projectStamp = projectStamp; self.account = account; self.launchArgs = launchArgs
        self.typedModel = typedModel; self.fallbackApplied = fallbackApplied
        self.followState = followState; self.fuse = fuse; self.quarantine = quarantine
        self.reloadEpoch = reloadEpoch; self.reloadNotice = reloadNotice
        self.keyboardTrace = keyboardTrace; self.sessionContext = sessionContext
        self.lastConversation = lastConversation; self.lastRan = lastRan
        self.taskListRecord = taskListRecord; self.relaunching = relaunching
        self.preSpawnHold = preSpawnHold; self.carriedCap = carriedCap
        self.supervisorVersion = supervisorVersion; self.selfUpdateAttempted = selfUpdateAttempted
        self.appRelaunch = appRelaunch; self.supervisorPID = supervisorPID
        self.supervisorStartedAt = supervisorStartedAt; self.pendingNotice = pendingNotice
        self.sessionState = sessionState; self.sessionWaits = sessionWaits
        self.lastDeliverySpawn = lastDeliverySpawn; self.boardProject = boardProject
        self.manualMoves = manualMoves; self.sessionModelState = sessionModelState
        self.sessionInput = sessionInput; self.sessionWriteGate = sessionWriteGate
        self.quotaKnock = quotaKnock; self.drought = drought
        self.reserveHoldLogged = reserveHoldLogged; self.capResume = capResume
        self.selfUpdateHeldSince = selfUpdateHeldSince; self.selfUpdatePacer = selfUpdatePacer
        self.selfUpdateDeferredLogged = selfUpdateDeferredLogged; self.capLimitReset = capLimitReset
        self.limitResetFolded = limitResetFolded; self.quotaKnockFiling = quotaKnockFiling
        self.overloadRevert = overloadRevert; self.preModelSwitchHook = preModelSwitchHook
        self.hostHealthKnock = hostHealthKnock; self.recordedPin = recordedPin
        self.restartNote = restartNote; self.restartWake = restartWake
        self.crossAccountMove = crossAccountMove; self.crossAccountFromID = crossAccountFromID
        self.carriedMove = carriedMove; self.taskList = taskList; self.idleSleep = idleSleep; self.routineStation = routineStation
        super.init()
    }
}
