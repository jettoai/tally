import Darwin
import Foundation

// What one supervised child keeps while it runs, and what one poll tick hands from one of its
// stations to the next. Both used to be locals of `runSupervised`: the first set was declared
// inside its `while true` pass, the second inside the nested `tick`. They are stored here, in the
// class `SupervisorSession` inherits from, so the pass, the handoff and the tick's stations can sit
// in files of their own. Every value is assigned where the declaration used to stand (the
// per-child ones in SupervisorChild.swift, the per-tick ones at the top of each station); the
// initial values below only make the class constructible before the first child exists and are
// never read.

class SupervisorChildState {
    // MARK: Per child (SupervisorChild.swift)
    var launchedAt = Date()
    var environment: [String: String] = [:]
    var spawnedByTally = false
    var childNote: RestartNote?
    var resumeID: String?
    var resumesConversation = false
    var ownerDialog = OwnerDialogWatch(move: nil, launchedAt: .distantPast)
    var ownerCopyTried = false
    var capHoldLogged: CapResumeHold?
    var movedFromID: String?
    var spawnedAtMs: UInt64 = 0
    var childPID: pid_t = 0
    // A pid no process has: this is replaced by the first spawn before anything polls it.
    var child = ChildReaper(pid: pid_t.max)
    var herdrRecheck = HerdrStatusRecheck(environment: [:], restartReason: nil)
    var watcher = TranscriptWatcher(projectDir: URL(fileURLWithPath: "/"), since: .distantPast,
                                    resumeID: nil, isForeign: { _ in false })
    var handoff = false
    var reopenAs: String?
    var secondHead = false
    var pendingCap: PendingCapRecovery?
    var drift = DriftMonitor()
    var keyboard = KeyboardActivity()
    var lastComposerWrite: Date?
    var screenEpisode = ScreenMenuEpisode()
    var windowRepick = WindowRepickState()
    var turnBoundary = TurnBoundaryState()
    var burnCache = BurnSampleCache()
    var unresolvedHoldWarned = false
    var identityWaitLogged: String?
    var identityWaitChecks = 0
    // The window's conversation as Rust's arbiter has it (SupervisorIdentity.swift). nil channel: the
    // status line's own adoption is all there is.
    var launchIdentity: FfiLaunchIdentity?
    var identityHeld = false
    var identityBoundID: String?
    var identityRevision: UInt64 = 0
    var identityHoldLogged: String?
    var statuslineWritten: Date?
    var identityTokens = IdentityTokens()
    /// What this tick's plans are made against: the bound id, its revision and the newest request's token.
    var identityPlanned: (id: String?, revision: UInt64, token: UInt64)?

    // MARK: Per tick (handed between the stations)
    var installedVersion: String?
    var installedFloor: String?
    var keyboardSeen: [KeyboardObservation] = []
    var appPolicy = LaunchPolicy()
    var fleetPolicy = LaunchPolicy()
    var reserves: AccountReserves!
    var steering = false
    var effectivePrimary: String?
    var reserveHeld = false
    var policy = LaunchPolicy()
    var plan: RelaunchPlan?
    var committed: TickCommitments!
    var safeguardRecord: PendingSafeguardRecord?
    var switchRecord: PendingSwitchConsumption?
    var modelRecord: PendingModelConsumption?
    var limitResetHolds = false
    var gap: ModelGapAttribution!
    var axes: SessionAxes!
    var board: SessionTick!
    var tickNow = Date()
    var draftSuspected = false
    var boundary: SessionTurnEnd?
    var roster: SessionAgentsRecord?
    var agentsWorking = false
    var childAge: TimeInterval = 0
    var carryable = false
    var composerIdle = false
    var turnOver: () -> Bool = { false }
    var turnSettled: () -> Bool = { false }
    var replacingChild = false

    init() {}
}
