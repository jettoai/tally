import Darwin
import Foundation

// A Codex window replacing its own supervisor image once the installed release raised
// `TallySupervisorFloor` above it (the Claude loop's rule, SelfUpdate.swift). The supervisor ends its
// child and execs `tally codex --account <same account> ...` with the window's own launch vector:
// `resume <thread>` for a window that holds a conversation, an empty window (`--new`) for one nobody
// typed into. Which windows may go is decided by `codexSelfUpdateQuiet` in Rust (claude-state `codex::judge`):
// every piece of evidence must be positive, and an unknown means the window stays as it is.

/// What the exec runs: the new image, the vector, and the hand-written way back if the exec fails.
struct CodexSelfUpdateLaunch: Equatable {
    var target: String
    var binary: String
    var argv: [String]
    var recovery: String
    /// The reopen is for a Codex that was upgraded under the window (#34), not for a newer Tally build.
    var codexImage = false
}

/// This window's self-update bookkeeping, kept across ticks.
struct CodexSelfUpdateState: Codable {
    /// The Codex executable this window was started from, watched for a replacement (claude-state
    /// `codex::image_watch`); nil for a window outside the cask layout, which is never reopened for it.
    var image: CodexImageWatch? = nil
    private enum CodingKeys: String, CodingKey { case attempted, pacer, nextAt, idleSince, routineLogged, routineStation }
    /// The target a previous image's exec was aiming for, consumed from the environment so it does not
    /// reach the Codex child: the same "already tried this exact build" rule the Claude loop has.
    var attempted: String? = consumeSelfUpdateAttempt()
    var pacer = SelfUpdatePacer()
    private var nextAt = Date.distantPast
    private(set) var idleSince: Date?
    /// The last routine line written (`event|target`), so a wait is one line and not one per look.
    var routineLogged: String?
    var routineStation = SelfUpdateRoutineStation()

    /// What this window does with a routine update now: off when the settings say so or this is the PM
    /// window (cwd `~/.claude`, kept out unless `excludePM` is off); an unclassifiable cwd is kept out.
    mutating func routineMode(cwd: String, now: Date) -> CodexRoutineMode {
        // A live-capable supervisor never falls back to terminating its
        // child for a Tally update. Codex's own image watch is independent.
        guard residentUpgradeProtocol == nil else { return .off }
        let settings = routineStation.current(now: now)
        guard settings.routine, !settings.excludePM || idleSleepIsPMWindow(cwd: cwd) == .clear else { return .off }
        return settings.shadow ? .shadow : .live
    }

    /// Whether this tick may look at all: the installed build is re-read from disk, so every two seconds.
    mutating func due(_ now: Date) -> Bool {
        guard now >= nextAt else { return false }
        nextAt = now.addingTimeInterval(2)
        return true
    }

    /// The unbroken stretch the window's verdict has been idle-ready.
    mutating func observe(idleReady: Bool, now: Date) { idleSince = idleReady ? (idleSince ?? now) : nil }
}

/// The window's quiet and the conversation it holds, as one tick read them.
struct CodexSelfUpdateEvidence: Equatable {
    var quiet: Bool
    var thread: String?
    var directory: String?
    /// What the conversation is running on now, read off the rollout's `turn_context`, so the replay
    /// can name it: a `/model` typed in the window is nowhere in the launch vector.
    var model: String?
    var effort: String?
    /// The same evidence read against a routine update's bar (`selfUpdateRoutineIdleSeconds`).
    var routineQuiet = false
}

/// What a Codex window does with a routine update (SelfUpdateRoutine.swift): nothing, only log that it
/// would, or restart.
enum CodexRoutineMode: Equatable { case off, shadow, live }

func codexUpdateModelProven(hasTurnContext: Bool, model: String?) -> Bool {
    hasTurnContext && model?.isEmpty == false
}

/// Reads the evidence the Rust rule weighs. A bound window must have its conversation proven by its own
/// hook (`codexHandoffSource`), its rollout read to the end, and no other live window on that thread;
/// an empty one must have no binding file at all, no input ever seen, Codex's first idle report and the
/// composer on screen.
func codexSelfUpdateEvidence(pid: String, home: String, now: Date, launchedAt: Date, idleSince: Date?,
                             observer: CodexSessionObserver?, terminal: CodexInputRelay?,
                             judge: CodexWindowJudge, card: FfiCard?, draftSuspected: Bool,
                             inputQueued: Bool, fallbackDirectory: String?,
                             dir: URL = supervisorStateDir) -> CodexSelfUpdateEvidence {
    var thread: String?, directory: String?
    var proven = true
    // A resumed conversation may not have a turn in this launch. Its previous model is still
    // unknown unless this observer read a turn context with a model, so do not guess on replay.
    if let observer, !codexUpdateModelProven(hasTurnContext: observer.hasTurnContext, model: observer.model) { proven = false }
    if let observer {
        if case .ready(let id, let place) = codexHandoffSource(pid: pid, targetHome: home,
                                                                fallbackDirectory: fallbackDirectory, dir: dir),
           observer.verifiedRollout != nil,   // read to the end: the gate's `canAcceptInput` below says so
           codexHandoffOtherWriter(thread: id, pid: pid, dir: dir) == nil {
            (thread, directory) = (id, place)
        } else { proven = false }
    } else {
        proven = terminal != nil
            && !FileManager.default.fileExists(atPath: dir.appendingPathComponent(pid + ".codex-binding").path)
    }
    let gate = codexHandoffGate(
        turnEnded: observer.map(\.canAcceptInput) ?? true, permissionPending: observer?.pendingPermission != nil,
        questionPending: observer?.pendingQuestion != nil,
        draftSuspected: draftSuspected || terminal?.updateEditPending == true, keyboardIdle: true,
        inputPending: terminal?.inputPending == true, inputQueued: inputQueued)
    let screen = terminal?.startupScreen
    // The same readings under two bars: the floor's (two minutes) and a routine update's (fifteen).
    func quiet(_ bar: TimeInterval) -> Bool {
        codexSelfUpdateQuiet(
            idleReady: card == .idleReady, firstIdle: judge.freshIdle, oscAtBoundary: judge.oscAtBoundary,
            gateOpen: proven && gate == nil, bound: thread != nil,
            freshComposer: observer == nil && (screen.map { !$0.unreliable && $0.reachedPrompt } ?? false),
            sawHumanInput: terminal?.lastHumanInputAt != nil,
            idleFor: idleSince.map { now.timeIntervalSince($0) } ?? 0,
            keyboardQuietFor: now.timeIntervalSince(terminal?.lastHumanInputAt ?? launchedAt),
            bar: bar)
    }
    return CodexSelfUpdateEvidence(quiet: quiet(followIdleSeconds), thread: thread, directory: directory,
        model: observer?.model, effort: observer?.effort, routineQuiet: quiet(selfUpdateRoutineIdleSeconds()))
}

/// Why a request for this window (an account move, a clear) cannot be taken now, nil when it can.
/// An image replacement already under way ends the child on its own: a second TERM and a hand-off
/// planned behind it would be dropped by the exec while the asker was told it was accepted.
func codexWindowBusy(updating: Bool, reopening: Bool, queued: Bool) -> String? {
    updating ? "this window is restarting on a newer Tally build"
        : reopening ? "a clear is already reopening this window"
        : queued ? "a hand-off is already queued for this window" : nil
}

/// The last zero-wait look at the terminal before TERM: a key typed or a stop signal since the sample
/// defers the replacement. The pump comes first and the signal is read after it, so what the pump
/// itself let through is seen; a queued line is covered by the evidence read again after this.
func codexSelfUpdateFinalCheck(terminal: CodexInputRelay, signal: @autoclosure () -> Int32) -> Bool {
    let typedAt = terminal.lastHumanInputAt
    return terminal.pump(timeout: 0) && terminal.lastHumanInputAt == typedAt && !terminal.inputPending && signal() == 0
}

/// The launch defaults, except for a self-update's replay: that vector is the window's own, complete,
/// and what Settings says now is for windows opened now. The exec set the target variable, and the new
/// image's supervisor takes it only after this runs.
func launchDefaults(_ args: [String], policy: LaunchPolicy, providerID: String,
                    replaying: Bool = getenv(selfUpdateTargetEnvKey) != nil) -> [String] {
    providerID == "codex" && replaying ? args : applyLaunchDefaults(args, policy: policy, providerID: providerID)
}

/// The vector a self-update execs for this window, or nil when it cannot be replayed as it was. The
/// working directory stays the launcher's own, so a relative `-C` or `--add-dir` keeps its base; a typed
/// `-C` must still name the directory the conversation runs in, or `resume` would not land there.
func codexSelfUpdateArgv(home: String, args: [String], thread: String?, spendReserve: Bool,
                         bindingDirectory: String?, cwd: String, upgradedCodex: Bool = false,
                         model: String? = nil, effort: String? = nil) -> [String]? {
    guard let restart = upgradedCodex ? codexRestartArgsWithoutUpdateCheck(args: args, thread: thread)
                                      : codexRestartArgs(args: args, thread: thread),
          // The model and effort the conversation is on now, where the launch vector says otherwise.
          var replay = codexReplayWithSessionModel(args: restart, model: model, effort: effort)
    else { return nil }
    if thread != nil {
        if codexLaunchArgs(args: args).workingDir != nil,
           bindingDirectory.map({ URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path })
            != codexLaunchDirectory(args, cwd: cwd) { return nil }
        if !codexLaunchArgs(args: replay).overrides.contains(where: { $0.key == "tui.resume_cwd" }) {
            replay += ["-c", codexHandoffResumeCwdOverride]
        }
    }
    return ["tally", "codex", "--account", URL(fileURLWithPath: home).lastPathComponent]
        + (spendReserve ? [spendReserveFlag] : []) + (thread == nil ? ["--new"] : []) + replay
}

/// Whether the launcher, run with exactly `argv`, would start this window's account again under the
/// monitor: asked BEFORE the child is ended, because the exec after it cannot be taken back.
func codexUpdateLaunchable(_ provider: Provider, argv: [String], account: Snapshot.Account, cwd: String,
                           snapshot: Snapshot?, policy: LaunchPolicy? = nil,
                           reserves: AccountReserves = accountReserves(), quarantined: Set<String>? = nil,
                           installed: (String) -> Bool = providerInstalled,
                           stdoutIsTTY: Bool = isatty(STDOUT_FILENO) == 1, now: Date = Date()) -> Bool {
    guard let snapshot, let expectedHome = normalizedConfigHome(account.launchHome),
          installed(provider.id) else { return false }
    var args = Array(argv.dropFirst(2))
    guard let name = takeAccountFlag(&args) else { return false }
    var intent = launchIntent(provider, args: args, accountFlag: name, stdoutIsTTY: stdoutIsTTY)
    intent.oneShot = false
    let policy = policy ?? effectivePolicy(launchPolicy(provider.id), project: projectPolicy(provider.id, cwd: cwd))
    let model = launchPrimaryModel(removingOption(intent.passthrough, "--new"), providerID: provider.id) ?? policy.model
    let decision = resolveLaunch(provider, intent: intent, readings: LaunchReadings(
        snapshot: snapshot, policy: policy, pinnedBy: "pinned", primaryModel: model, reserves: reserves,
        quarantined: quarantined ?? quarantinedAccounts(forPrimary: model), clearance: false, now: now))
    return decision.refusal == nil && decision.supervision == .monitor
        && decision.account?.id == account.id && normalizedConfigHome(decision.account?.launchHome) == expectedHome
}

/// What a Codex that was upgraded under the window aims at (#34): the replaced file as the target (the
/// slot ledger and the attempted-target environment carry it as one word), this build's own binary, the
/// window's home. The same idle, quiet and uptime rules as a Tally update apply, and so does its replay: a
/// window holding a conversation resumes it, an empty one reopens empty.
func codexImageDue(replaced: String, isQuiet: Bool, uptime: TimeInterval, home: String?,
                   binary: String?) -> (target: String, binary: String, home: String)? {
    guard let home, let binary, isQuiet, uptime >= selfUpdateMinUptime else { return nil }
    return ("codex-image:" + replaced, binary, home)
}

/// The one gate order: floor or a replaced Codex executable or a routine update, due (idle, uptime, not
/// the attempted target), replayable argv, the launcher predicting the same account, the machine-wide
/// restart slot, then a last look at the terminal and the evidence read once more (it must come out the
/// same). nil is the answer to anything unclear. All three triggers share this one plan and one slot;
/// the replaced executable's one attempt is spent only once everything above has passed. A routine
/// update is the weakest of them: it never takes a slot by force (`routineSlot`), and in `.shadow` it
/// stops after the launcher check and writes one `would-restart` line.
func codexSelfUpdateLaunch(_ state: inout CodexSelfUpdateState, now: Date, captured: String?, pid: String,
                           launchedAt: Date, account: Snapshot.Account, args: [String], spendReserve: Bool,
                           cwd: String, installed: @autoclosure () -> (version: String?, floor: String?),
                           binary: String? = selfUpdateBinary(), evidence: () -> CodexSelfUpdateEvidence,
                           launchable: ([String]) -> Bool, finalCheck: () -> Bool,
                           slot: (inout SelfUpdatePacer, String, String, Date) -> Bool = { $0.admits(target: $1, pid: $2, now: $3) },
                           routine: CodexRoutineMode = .off,
                           allowTallyRestart: () -> Bool = { true },
                           routineSlot: (inout SelfUpdatePacer, String, String, Date) -> Bool = {
                               $0.admits(target: $1, pid: $2, now: $3, allowForce: false) },
                           routineLog: (String) -> Void = { _ in })
    -> CodexSelfUpdateLaunch? {
    guard state.due(now) else { return nil }
    state.image?.observe()   // the two-second look is also the sample of the executable this window started from
    let installed = installed()
    // A floor above what is installed is a release that does not exist yet: nothing to exec into.
    let floorRequired = routine != .off && selfUpdateRequired(captured: captured, floor: installed.floor)
        && installed.floor.flatMap { floor in installed.version.map { !isNewerBuild(floor, than: $0) } } == true
    let replaced = state.image?.replaced()
    // A routine update only ever looks once the installed build is newer than this process.
    let routineWanted = routine != .off && !floorRequired && replaced == nil
        && captured.flatMap({ captured in installed.version.map { isNewerBuild($0, than: captured) } }) == true
    guard floorRequired || replaced != nil || routineWanted else { return nil }
    let seen = evidence()
    let uptime = now.timeIntervalSince(launchedAt)
    let floorDue = floorRequired && replaced == nil
        ? selfUpdateDue(captured: captured, attempted: state.attempted, isQuiet: seen.quiet, relaunchPlanned: false,
                        uptime: uptime, home: account.launchHome, installed: installed.version, binary: binary)
        : nil
    let imageDue = floorDue == nil ? replaced.flatMap {
        codexImageDue(replaced: $0, isQuiet: seen.quiet, uptime: uptime, home: account.launchHome, binary: binary) } : nil
    let routineDue = routineWanted
        ? selfUpdateDue(captured: captured, attempted: state.attempted, isQuiet: seen.routineQuiet, relaunchPlanned: false,
                        uptime: uptime, home: account.launchHome, installed: installed.version, binary: binary)
        : nil
    guard let due = floorDue ?? imageDue ?? routineDue,
          let argv = codexSelfUpdateArgv(home: due.home, args: args, thread: seen.thread, spendReserve: spendReserve,
                                         bindingDirectory: seen.directory, cwd: cwd, upgradedCodex: replaced != nil,
                                         model: seen.model, effort: seen.effort),
          launchable(argv)
    else { return nil }
    let routineOnly = floorDue == nil && imageDue == nil
    func logOnce(_ event: String) {
        guard state.routineLogged != "\(event)|\(due.target)" else { return }
        state.routineLogged = "\(event)|\(due.target)"
        routineLog(selfUpdateRoutineLine(pid: pid, event: event, target: due.target, reason: "idle", now: now))
    }
    // A package manager replacing Codex itself can break every command in the old
    // window (#34). Its idle repair is independent of adopting a newer Tally build.
    guard imageDue != nil || routine == .live else { logOnce("would-restart"); return nil }
    let admitted = routineOnly ? routineSlot(&state.pacer, due.target, pid, now) : slot(&state.pacer, due.target, pid, now)
    guard admitted, imageDue != nil || allowTallyRestart(), finalCheck(), evidence() == seen else { return nil }
    if routineOnly { logOnce("restart") }
    _ = state.image?.attempt()   // spent here, never on a tick that stood down
    return CodexSelfUpdateLaunch(target: due.target, binary: due.binary, argv: argv,
        recovery: seen.thread.map { "CODEX_HOME=\(shellSingleQuoted(due.home)) codex resume \($0)" } ?? "tally codex",
        codexImage: imageDue != nil)
}

/// Replace this process with the new build. The old child is already gone and its state swept; on a
/// failed exec the window has ended, so the way to carry on by hand is printed (a path and an id).
func execCodexSelfUpdate(_ launch: CodexSelfUpdateLaunch, autoMoves: [Date]) -> Never {
    warn(launch.codexImage ? "Codex was upgraded, reopening this window on the new Codex"
                           : "tally updated to \(launch.target), restarting this Codex window on the new build")
    setenv(selfUpdateTargetEnvKey, launch.target, 1)
    if !autoMoves.isEmpty { setenv(codexWallFuseEnv, encodeRecoveryFuse(autoMoves), 1) }
    var argv: [UnsafeMutablePointer<CChar>?] = launch.argv.map { strdup($0) } + [nil]
    execv(launch.binary, &argv)
    warn("could not restart this window on the new \(launch.codexImage ? "Codex" : "build"); carry on with: \(launch.recovery)")
    exit(1)
}
