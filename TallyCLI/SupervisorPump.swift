import Darwin
import Foundation

// The Claude supervisor's resident poll loop, kept apart from `runSupervised` on purpose. That
// function is huge, and its per-pass `tick` is a nested function the optimizer inlines into the loop.
// Once it does, the resilient-size locals at the top of the tick (Date, URL and snapshot values whose
// size is only known at run time) get dynamic stack slots that nothing gives back before the next
// pass: 0.85.141 left 9 of them per pass, about 1.2 KiB every two seconds, and every supervisor ran
// out of its 8 MiB main stack 3 h 40 min after its last exec (the 2026-12-08 crashes; same family
// as the Codex one in CodexSupervisorPump.swift). Whether that happens is decided by the inliner, so
// any unrelated commit can flip it. Here the loop touches only fixed-size values and calls out
// through closures; the tick it calls is `@inline(never)`, so its frame is popped on every return.
// Do not add a local that needs storage of a size the compiler can not fix (an optional wrapping a
// non-trivial value, an existential, a string) to the loop below: put it in a callee.
// tests/supervisor-stackgate checks the shipped binary for this, and tests/supervisor-soak/run.py
// measures the main thread's stack over 30 minutes.

/// Runs the poll loop until the child is gone, a TERM/HUP arrived, or a tick replaced the child, in
/// the order the loop has always had: sleep, child poll, termination forward, tick.
@inline(never)
func pumpClaudeSupervisor(isRunning: () -> Bool, poll: () -> Void, terminated: () -> Bool,
                          tick: () -> TickOutcome) {
    while isRunning() {
        usleep(2_000_000)
        poll()
        guard isRunning() else { break }
        if terminated() { break }   // SupervisorTermination.swift
        // The pool the whole tick runs in, and the one line this loop exists to hold: what it
        // reclaims is every Foundation temporary the tick made, which had nowhere else to go.
        if autoreleasepool(invoking: tick) == .childReplaced { break }
    }
}
