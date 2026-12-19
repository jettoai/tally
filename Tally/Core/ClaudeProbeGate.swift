import Foundation

/// The cap on `claude -p /usage` processes running at once, shared by the refresh round and a
/// single-row Retry (ProbeCadence.swift says why a probe is expensive). The round alone never starts
/// more than `ProbeCadence.maxLanes`; a Retry pressed while it runs would be one more, so every
/// Claude probe takes a place here first and a press waits for one instead of adding a process.
actor ClaudeProbeGate {
    static let shared = ClaudeProbeGate(limit: ProbeCadence.maxLanes)

    /// What a caller that wants to show the queue is told: it was put in line, and later it holds a
    /// place (at once on a free slot, at the hand-over on a full one).
    enum Event: Sendable { case waiting, acquired }

    private let limit: Int
    private var running = 0
    private var waiting: [(wake: CheckedContinuation<Void, Never>, onEvent: (@Sendable (Event) -> Void)?)] = []

    init(limit: Int) { self.limit = limit }

    /// How many probes hold a place right now.
    var inFlight: Int { running }

    /// `onEvent` runs inside the gate, in order: `.waiting` when the caller is queued, `.acquired`
    /// when it is handed a place. It must only record and return; the receiver may still see the two
    /// out of order once they cross to another actor.
    func acquire(onEvent: (@Sendable (Event) -> Void)? = nil) async {
        if running < limit {
            running += 1
            onEvent?(.acquired)
            return
        }
        onEvent?(.waiting)
        await withCheckedContinuation { waiting.append(($0, onEvent)) }
    }

    /// Hands the place straight to the next waiter, so the count never dips below what is running.
    func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            let next = waiting.removeFirst()
            next.onEvent?(.acquired)
            next.wake.resume()
        }
    }
}
