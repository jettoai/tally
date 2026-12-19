import Darwin
import Foundation

/// The reopen KILL deadline's four cells, the tick throttle, and the pump's three exits.
func runCodexPumpChecks() {
    let now = Date(timeIntervalSince1970: 1_000)
    var sent: [Int32] = []
    func apply(_ deadline: inout Date?, sameGeneration: Bool) -> CodexKillDeadline {
        applyCodexReopenKillDeadline(&deadline, now: now, sameGeneration: { sameGeneration }, send: { sent.append($0) })
    }
    var deadline: Date? = nil
    check("reopen deadline: unset does nothing", apply(&deadline, sameGeneration: true) == .unset && sent.isEmpty && deadline == nil)
    deadline = now.addingTimeInterval(2)
    check("reopen deadline: not yet due keeps the deadline and sends nothing",
          apply(&deadline, sameGeneration: true) == .pending && sent.isEmpty && deadline == now.addingTimeInterval(2))
    deadline = now
    check("reopen deadline: due for the same generation sends KILL once and clears",
          apply(&deadline, sameGeneration: true) == .killed && sent == [SIGKILL] && deadline == nil)
    sent = []
    deadline = now.addingTimeInterval(-1)
    check("reopen deadline: due for another generation clears without a signal",
          apply(&deadline, sameGeneration: false) == .staleGeneration && sent.isEmpty && deadline == nil)

    var next = Date.distantFuture
    check("tick throttle: a future tick is not due and is left alone", !codexTickDue(&next) && next == Date.distantFuture)
    next = Date.distantPast
    check("tick throttle: a due tick is taken and the next one is a quarter second out",
          codexTickDue(&next) && next.timeIntervalSinceNow > 0.2 && next.timeIntervalSinceNow <= 0.25)

    // posix_spawn, not Process: Foundation reaps a Process's child itself and the reaper would never see it.
    func sleeper(_ seconds: String) -> ChildReaper {
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup(seconds), nil]
        precondition(posix_spawn(&pid, "/bin/sleep", nil, nil, argv, environ) == 0)
        return ChildReaper(pid: pid)
    }
    var forwarded: [Int32] = []
    var ticks = 0, expiries = 0
    var reaper = sleeper("0.2")
    var exit = pumpCodexSupervisor(reaper: &reaper, hasRelay: true, pumpRelay: { usleep(10_000); return true },
        forward: { forwarded.append($0) }, expireDeadline: { expiries += 1 }, pendingSignal: { 0 }, tick: { ticks += 1 })
    check("pump: runs ticks and the deadline check until the child is reaped",
          exit == .childGone && ticks >= 1 && expiries >= 1 && forwarded.isEmpty && !reaper.isRunning)

    reaper = sleeper("30")
    exit = pumpCodexSupervisor(reaper: &reaper, hasRelay: true, pumpRelay: { false },
        forward: { forwarded.append($0) }, expireDeadline: {}, pendingSignal: { 0 }, tick: {})
    check("pump: a failed relay forwards HUP and leaves", exit == .relayFailed && forwarded == [SIGHUP])

    forwarded = []
    exit = pumpCodexSupervisor(reaper: &reaper, hasRelay: true, pumpRelay: { true },
        forward: { forwarded.append($0) }, expireDeadline: {}, pendingSignal: { SIGTERM }, tick: {})
    check("pump: a supervisor signal is forwarded as it arrived and leaves",
          exit == .signalled && forwarded == [SIGTERM])
    kill(reaper.pid, SIGKILL)
    _ = reaper.wait()
}
