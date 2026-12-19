import Darwin
import Foundation

// HOW A `tally claude` SUPERVISOR IS TOLD TO END, and why it no longer simply dies.
//
// SIGINT and SIGQUIT are ignored (Supervisor.swift): the foreground group shares them with the
// child, and they mean "interrupt the turn". SIGHUP (the terminal went away: a closed window, a
// `tmux kill-session`) and SIGTERM (somebody asked this process to stop) used to take the default
// action, which killed the supervisor mid-sleep with its exit path never run: no `session.ended`,
// no `wait.resolved(session-ended)` for a wait still standing, no delivery of either (real CLI run,
// 2026-09-23: a killed tmux session left zero new spool lines, where Codex's supervisor, which
// already trapped both, wrote both events).
//
// So the handler does the one async-signal-safe thing, records which signal came, and the poll
// loop does the rest on its own thread: it forwards the signal to the child (for SIGHUP the child
// usually has it already, from the same hangup; a second one is harmless) and leaves through the
// ordinary exit path, the same one a child exiting on its own takes. The loop polls with a 2s
// `usleep`, which a handled signal interrupts, so the flag is read on the next pass rather than
// after a blocking wait.
//
// Handlers do not survive `execv`, so a self-update image installs its own at startup; a
// relaunch (handoff) never execs and keeps them.

nonisolated(unsafe) private var claudeSupervisorSignal: Int32 = 0
nonisolated(unsafe) private var watchedKeeperPID: pid_t = 0

/// The keeper (rust/crates/sys/src/keeper.rs) that started this supervisor, or nil when something
/// else did. `TALLY_KEEPER_PID` alone is not enough: a supervisor started INSIDE a supervised
/// session (`tally claude -p` from a hook) inherits the variable from the session's environment while
/// its parent is a shell or a tool, and would read that parent as a dead keeper. So it counts only
/// while the keeper is this process's parent at start-up. One more case: the parent is already launchd
/// (the keeper died before this registration) and the keeper's published start time
/// (`TALLY_KEEPER_STARTED_AT`) no longer matches a live process at that pid. Known misfire: an inherited
/// marker whose outer keeper is dead AND whose parent exited before registration ends one session too
/// many. `startOf` reads the start through proc_pidinfo, which, unlike sysctl, does not see a zombie.
func keeperToWatch(environment: [String: String], parent: pid_t,
                   startOf: (pid_t) -> Int64? = { handoffProcess($0)?.startedAt }) -> pid_t? {
    guard let raw = environment["TALLY_KEEPER_PID"], let keeper = pid_t(raw), keeper > 1 else { return nil }
    if keeper == parent { return keeper }
    guard parent == 1, let stamp = environment["TALLY_KEEPER_STARTED_AT"].flatMap({ Int64($0) }) else { return nil }
    return startOf(keeper) == stamp ? nil : keeper
}

/// The keeper was killed: a watched keeper is the parent, or was already gone at registration, and a
/// parent that changed (this process was handed to launchd) means the job leader is gone. It cannot
/// clean up after itself any more, so this supervisor ends the way it would for a hangup.
func keeperIsGone(watching keeper: pid_t, parent: pid_t) -> Bool { keeper > 1 && parent != keeper }

/// Called once at startup, beside the SIGINT/SIGQUIT ignores.
func installSupervisorTerminationHandlers() {
    signal(SIGTERM) { claudeSupervisorSignal = $0 }
    signal(SIGHUP) { claudeSupervisorSignal = $0 }
    watchedKeeperPID = keeperToWatch(environment: ProcessInfo.processInfo.environment, parent: getppid()) ?? 0
}

/// The termination signal this supervisor has received, or 0. A killed keeper counts as a SIGHUP,
/// noticed on the next poll like a real one (the poll already runs every two seconds, so this adds
/// one `getppid`).
var supervisorTerminationSignal: Int32 {
    terminationSignalPoll(keeper: watchedKeeperPID, parent: getppid, flag: { claudeSupervisorSignal },
                          hangup: { claudeSupervisorSignal = SIGHUP })
}

/// One poll of the signal flag, shared by the Claude and the Codex supervisor. The parent is asked
/// BEFORE the flag is read: a SIGTERM that lands while `parent` runs is then seen by the read, and
/// the synthetic hangup is written only over a flag that was still 0 (a signal arriving between that
/// read and the write is the one window left, a few instructions wide).
func terminationSignalPoll(keeper: pid_t, parent: () -> pid_t, flag: () -> Int32, hangup: () -> Void) -> Int32 {
    let gone = keeperIsGone(watching: keeper, parent: parent())
    if flag() == 0, gone { hangup() }
    return flag()
}

/// The `session.ended` reason for a child that left with `childStatus`: which signal (if any) this
/// supervisor received, beside how the child exited.
func supervisorEndReason(_ childStatus: Int32) -> SessionEndReason {
    SessionEndReason(supervisorSignal: claudeSupervisorSignal, childStatus: childStatus)
}

/// True when a termination signal has arrived, after forwarding it to the child if it is still
/// running. The pid is safe to signal while `isRunning` holds: an unreaped child keeps its pid.
func forwardSupervisorTermination(to child: ChildReaper) -> Bool {
    let received = supervisorTerminationSignal
    guard received != 0 else { return false }
    if child.isRunning { kill(child.pid, received) }
    return true
}
