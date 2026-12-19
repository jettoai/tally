import Darwin
import Foundation

/// Per-child memory that cannot be derived safely by replaying the transcript.
/// This checkpoint is carried in the authenticated live-upgrade packet, never in argv or a file.
struct ClaudeLiveChild: Codable {
    let launchedAt: Date
    let environmentChanges: [String: String]
    let environmentRemoved: [String]
    let spawnedByTally: Bool
    let childNote: RestartNote?
    let resumeID: String?
    let resumesConversation: Bool
    let ownerDialog: OwnerDialogWatch
    let ownerCopyTried: Bool
    let capHoldLogged: CapResumeHold?
    let movedFromID: String?
    let spawnedAtMs: UInt64
    let childPID: Int32
    let herdrRecheck: HerdrStatusRecheck
    let watcher: TranscriptWatcher
    let secondHead: Bool
    let pendingCap: PendingCapRecovery?
    let drift: DriftMonitor
    let keyboard: KeyboardActivity
    let lastComposerWrite: Date?
    let screenEpisode: ScreenMenuEpisode
    let windowRepick: WindowRepickState
    let turnBoundary: TurnBoundaryState
    let burnCache: BurnSampleCache
    let unresolvedHoldWarned: Bool
    let identityWaitLogged: String?
    let identityWaitChecks: Int
    let identityHeld: Bool
    let identityBoundID: String?
    let identityRevision: UInt64
    let identityHoldLogged: String?
    let statuslineWritten: Date?
    let identityTokens: IdentityTokens
}

extension SupervisorSession {
    /// Read on the supervisor thread between ticks. A pending transfer must finish first.
    func liveChildSnapshot() -> ClaudeLiveChild? {
        guard childPID > 1, child.pid == childPID, child.isRunning,
              supervisorTerminationSignal == 0, !handoff, reopenAs == nil,
              ownerDialog.seenAt == nil else { return nil }
        let base = ProcessInfo.processInfo.environment
        let changes = environment.filter { base[$0.key] != $0.value }
        let removed = base.keys.filter { environment[$0] == nil }.sorted()
        return ClaudeLiveChild(launchedAt: launchedAt, environmentChanges: changes,
            environmentRemoved: removed,
            spawnedByTally: spawnedByTally, childNote: childNote, resumeID: resumeID,
            resumesConversation: resumesConversation, ownerDialog: ownerDialog,
            ownerCopyTried: ownerCopyTried, capHoldLogged: capHoldLogged,
            movedFromID: movedFromID, spawnedAtMs: spawnedAtMs, childPID: childPID,
            herdrRecheck: herdrRecheck, watcher: watcher, secondHead: secondHead,
            pendingCap: pendingCap, drift: drift, keyboard: keyboard,
            lastComposerWrite: lastComposerWrite, screenEpisode: screenEpisode,
            windowRepick: windowRepick, turnBoundary: turnBoundary, burnCache: burnCache,
            unresolvedHoldWarned: unresolvedHoldWarned, identityWaitLogged: identityWaitLogged,
            identityWaitChecks: identityWaitChecks, identityHeld: identityHeld,
            identityBoundID: identityBoundID, identityRevision: identityRevision,
            identityHoldLogged: identityHoldLogged, statuslineWritten: statuslineWritten,
            identityTokens: identityTokens)
    }

    /// Called only after the new image has validated the packet, parent and child generation.
    func restoreLiveChild(_ state: ClaudeLiveChild) {
        launchedAt = state.launchedAt
        environment = ProcessInfo.processInfo.environment
        for key in state.environmentRemoved { environment.removeValue(forKey: key) }
        for (key, value) in state.environmentChanges { environment[key] = value }
        spawnedByTally = state.spawnedByTally; childNote = state.childNote
        resumeID = state.resumeID; resumesConversation = state.resumesConversation
        ownerDialog = state.ownerDialog; ownerCopyTried = state.ownerCopyTried
        capHoldLogged = state.capHoldLogged; movedFromID = state.movedFromID
        spawnedAtMs = state.spawnedAtMs; childPID = state.childPID
        child = ChildReaper(pid: state.childPID); herdrRecheck = state.herdrRecheck
        watcher = state.watcher
        watcher.isForeign = { [self] in liveConversations(in: cwd, excluding: supervisorPID).contains($0) }
        secondHead = state.secondHead; pendingCap = state.pendingCap; drift = state.drift
        keyboard = state.keyboard; lastComposerWrite = state.lastComposerWrite
        screenEpisode = state.screenEpisode; windowRepick = state.windowRepick
        turnBoundary = state.turnBoundary; burnCache = state.burnCache
        unresolvedHoldWarned = state.unresolvedHoldWarned
        identityWaitLogged = state.identityWaitLogged; identityWaitChecks = state.identityWaitChecks
        identityHeld = state.identityHeld; identityBoundID = state.identityBoundID
        identityRevision = state.identityRevision; identityHoldLogged = state.identityHoldLogged
        statuslineWritten = state.statuslineWritten; identityTokens = state.identityTokens
    }
}

struct ClaudeLiveSession: Codable {
    struct Quarantined: Codable { let model: String?; let until: Date }
    let follow: FollowAxes
    let spendReserve: Bool
    let cwd: String
    let slug: String
    let projectKey: String
    let project: ProjectPolicy
    let projectStamp: ProjectPolicyStamp
    let account: Snapshot.Account
    let launchArgs: [String]
    let typedModel: String?
    let fallbackApplied: Bool
    let followState: FollowState
    let fuse: RecoveryFuse
    let reloadEpoch: Int
    let reloadNotice: ReloadWait
    let keyboardTrace: KeyboardTrace
    let sessionContext: SessionContextWriter
    let lastConversation: LastConversationWriter
    let lastRan: LastRanWriter
    let taskListRecord: ConversationTaskListRecorder
    let relaunching: Bool
    let lastSpawnedAccountID: String?
    let pendingRelaunchFacts: RelaunchFacts?
    let preSpawnHold: PreSpawnHold
    let carriedCap: PendingCapRecovery?
    let selfUpdateAttempted: String?
    let appRelaunch: AppRelaunchState
    let supervisorPID: String
    let supervisorStartedAt: String?
    let pendingNotice: PendingNoticeWriter
    let sessionWaits: SessionWaitTracker
    let lastDeliverySpawn: Date?
    let boardProject: PickProject
    let manualMoves: ManualMoveState
    let sessionModelState: SessionModelState
    let sessionInput: SessionInputState
    let quotaKnock: QuotaKnockState
    let drought: DroughtWatch
    let reserveHoldLogged: Bool
    let capResume: CapResumeState
    let selfUpdateHeldSince: Date?
    let selfUpdatePacer: SelfUpdatePacer
    let selfUpdateDeferredLogged: String?
    let capLimitReset: CapLimitResetState
    let limitResetFolded: Date?
    let quotaKnockFiling: Bool
    let overloadRevert: OverloadRevertState
    let preModelSwitchHook: Bool
    let hostHealthKnock: HostHealthKnockState
    let recordedPin: SessionModelPin
    let restartNote: RestartNote?
    let restartWake: RestartWakeState
    let crossAccountMove: OwnerDialogMove?
    let crossAccountFromID: String?
    let carriedMove: String?
    let taskList: TaskListPin
    let idleSleep: IdleSleepStation
    let routineStation: SelfUpdateRoutineStation
    let quarantine: [String: Quarantined]
    let sessionState: Data
    let child: ClaudeLiveChild
    let identity: Data?
}

extension SupervisorSession {
    func tryLiveUpgrade() {
        var frozen: FfiClaudeLiveSnapshot?
        attemptLiveUpgrade(provider: "claude", child: childPID, terminating: { supervisorTerminationSignal != 0 },
                           snapshot: { () -> (ClaudeLiveSession, [Int32])? in
            guard sessionWriteGate.permit == nil, let childState = liveChildSnapshot(),
                  let writer = sessionState.liveSnapshot() else { return nil }
            if let identity = launchIdentity {
                guard let snapshot = identity.freezeLive() else { return nil }
                frozen = snapshot
            }
            let state = ClaudeLiveSession(
            follow: follow,
            spendReserve: spendReserve,
            cwd: cwd,
            slug: slug,
            projectKey: projectKey,
            project: project,
            projectStamp: projectStamp,
            account: account,
            launchArgs: launchArgs,
            typedModel: typedModel,
            fallbackApplied: fallbackApplied,
            followState: followState,
            fuse: fuse,
            reloadEpoch: reloadEpoch,
            reloadNotice: reloadNotice,
            keyboardTrace: keyboardTrace,
            sessionContext: sessionContext,
            lastConversation: lastConversation,
            lastRan: lastRan,
            taskListRecord: taskListRecord,
            relaunching: relaunching,
            lastSpawnedAccountID: lastSpawnedAccountID,
            pendingRelaunchFacts: pendingRelaunchFacts,
            preSpawnHold: preSpawnHold,
            carriedCap: carriedCap,
            selfUpdateAttempted: selfUpdateAttempted,
            appRelaunch: appRelaunch,
            supervisorPID: supervisorPID,
            supervisorStartedAt: supervisorStartedAt,
            pendingNotice: pendingNotice,
            sessionWaits: sessionWaits,
            lastDeliverySpawn: lastDeliverySpawn,
            boardProject: boardProject,
            manualMoves: manualMoves,
            sessionModelState: sessionModelState,
            sessionInput: sessionInput,
            quotaKnock: quotaKnock,
            drought: drought,
            reserveHoldLogged: reserveHoldLogged,
            capResume: capResume,
            selfUpdateHeldSince: selfUpdateHeldSince,
            selfUpdatePacer: selfUpdatePacer,
            selfUpdateDeferredLogged: selfUpdateDeferredLogged,
            capLimitReset: capLimitReset,
            limitResetFolded: limitResetFolded,
            quotaKnockFiling: quotaKnockFiling,
            overloadRevert: overloadRevert,
            preModelSwitchHook: preModelSwitchHook,
            hostHealthKnock: hostHealthKnock,
            recordedPin: recordedPin,
            restartNote: restartNote,
            restartWake: restartWake,
            crossAccountMove: crossAccountMove,
            crossAccountFromID: crossAccountFromID,
            carriedMove: carriedMove,
            taskList: taskList,
            idleSleep: idleSleep,
            routineStation: routineStation,
            quarantine: quarantine.mapValues { ClaudeLiveSession.Quarantined(model: $0.model, until: $0.until) },
            sessionState: writer, child: childState, identity: frozen?.bytes)
            return (state, frozen.map { [$0.fd] } ?? [])
        })
        if frozen != nil, launchIdentity?.thawLive() != true {
            warn("Could not restore the Claude identity listener after a deferred live upgrade.")
        }
    }
}

func restoreClaudeLiveUpgrade(payload: Data, child: pid_t, keeping: [Int32], validateOnly: Bool) -> Bool {
    guard let state = try? JSONDecoder().decode(ClaudeLiveSession.self, from: payload),
          state.child.childPID == child, state.supervisorPID == String(getpid()) || validateOnly,
          SessionStateWriter.liveSnapshotValid(state.sessionState),
          state.identity.map({ claudeLaunchValidateLive(bytes: $0) }) ?? keeping.isEmpty,
          keeping.count == (state.identity == nil ? 0 : 1) else { return false }
    if validateOnly { return true }
    guard let writer = SessionStateWriter(liveSnapshot: state.sessionState) else { return false }
    let session = SupervisorSession(live: state, sessionState: writer)
    if let bytes = state.identity, let fd = keeping.first {
        guard let identity = claudeLaunchRestoreLive(bytes: bytes, fd: fd) else { return false }
        close(fd)
        session.launchIdentity = identity
    }
    session.run(adopted: true)
}
