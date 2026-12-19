import Darwin
import Foundation

// The Codex supervisor's resident loop, kept apart from `runCodexSupervised` on purpose. That function
// is large, and the optimizer reserved a dynamic stack slot for something inside its loop on every
// pass that nothing ever gave back: 16 bytes per pass at about 50 passes a second, an 8 MiB main
// stack gone in days (the 2026-12-06/07 crashes; the same shape as the `Date?` unwrap that
// `applyCodexReopenKillDeadline` was split out for). Here the loop touches only fixed-size values and
// calls out through closures and `@inline(never)` helpers. A callee's frame is popped on return, so
// nothing a callee reserves can outlive the pass. Do not add a local that needs storage of a size
// the compiler can not fix (an optional wrapping a non-trivial value, an existential, a string) to
// the loop below: put it in a callee. tests/supervisor-soak/run.py measures the main thread's stack
// over 30 minutes and is the gate for this.

enum CodexPumpExit: Equatable {
    case childGone
    case relayFailed
    case signalled
}

/// What `applyCodexReopenKillDeadline` found.
enum CodexKillDeadline: Equatable {
    case unset
    case pending
    case killed
    case staleGeneration
}

/// Whether a quarter-second tick is due, advancing `next` when it is.
@inline(never)
func codexTickDue(_ next: inout Date) -> Bool {
    guard Date() >= next else { return false }
    next = Date().addingTimeInterval(0.25)
    return true
}

/// KILLs the child once a reopen's TERM grace has passed, and clears the deadline once it has. Kept out
/// of line on purpose, for the reason in the file header. A deadline that comes due for a generation
/// other than the child's is cleared without a signal.
@discardableResult
@inline(never)
func applyCodexReopenKillDeadline(_ deadline: inout Date?, now: Date = Date(),
                                  sameGeneration: () -> Bool, send: (Int32) -> Void) -> CodexKillDeadline {
    guard let killAt = deadline else { return .unset }
    guard now >= killAt else { return .pending }
    deadline = nil
    guard sameGeneration() else { return .staleGeneration }
    send(SIGKILL)
    return .killed
}

/// Runs the loop until the child is reaped, the relay fails or a TERM/HUP arrives, in the order the
/// loop has always had: relay pump, child poll, reopen deadline, supervisor signal, tick. `forward`
/// sends a signal to the child when it is still the generation this supervisor started.
@inline(never)
func pumpCodexSupervisor(reaper: inout ChildReaper, hasRelay: Bool,
                         pumpRelay: () -> Bool, forward: (Int32) -> Void, expireDeadline: () -> Void,
                         pendingSignal: () -> Int32, tick: () -> Void) -> CodexPumpExit {
    var nextTick = Date.distantPast
    while reaper.isRunning {
        if !pumpRelay() {
            forward(SIGHUP)
            return .relayFailed
        }
        reaper.poll()
        if !reaper.isRunning { return .childGone }
        expireDeadline()
        let signalled = pendingSignal()
        if signalled != 0 {
            forward(signalled)
            return .signalled
        }
        guard codexTickDue(&nextTick) else { continue }
        tick()
        if !hasRelay { usleep(250_000) }
    }
    return .childGone
}
