import Foundation
import os

// How long one account operation (Update this account, Retry, a renewal sign-in) takes from the click
// to the row changing, split into the stretches a person waits through: queued for a Claude place,
// running a process, the row landing in the store. Each operation gets one random id and every line
// it logs carries it, so a later reader can rebuild the whole path from `account_operation ` lines.
//
// Privacy by construction: a line is assembled from the enums below, the random id, an integer and a
// process number. There is no field that takes a string from the caller, so an email, a config home
// or an account id cannot get into it.
//
// Honest limits: `row_landed` is the moment the row was written to the store and `onChange` fired,
// not the moment pixels changed. A stage that cannot be timed (a Terminal hand-off has no process
// of ours, a spawn that failed) is logged as `ms=none` with a reason, never as zero.

enum OperationKind: String, Sendable { case update, retry, relogin, remove }

enum OperationProvider: String, Sendable { case claude, codex, other }

/// The part of the operation a line belongs to: the sign-in itself, or the read that follows it.
enum OperationPart: String, Sendable { case read }

enum OperationStage: String, Sendable {
    case click, enqueue, acquire
    case processStart = "process_start"
    /// Codex only: the session asked its app-server to stop. The real exit is a later line.
    case processClose = "process_close"
    case processExit = "process_exit"
    case rowLanded = "row_landed"
}

enum MissingReason: String, Sendable {
    case terminalHandoff = "terminal_handoff"
    case spawnFailed = "spawn_failed"
    case notInstalled = "not_installed"
    case stillRunning = "still_running"
    /// The read never started (disabled, signed out, folded into one already out) or its answer was
    /// voided before it landed.
    case notLanded = "not_landed"
}

final class AccountOperationTrace: @unchecked Sendable {
    /// The operation the current task is working for; CLIRunner and the provider readers pick it up
    /// from here so no signature on the read path changes. Not carried across GCD hops: a runner
    /// that hops reads it first and passes it along.
    @TaskLocal static var current: AccountOperationTrace?

    /// Shared by the trace and every `scoped` copy, so process numbers never repeat within one id.
    private final class Counter: Sendable {
        let value = OSAllocatedUnfairLock(initialState: 0)
    }

    let id: String
    private let provider: OperationProvider
    private let kind: OperationKind
    private let part: OperationPart?
    private let origin: ContinuousClock.Instant
    private let counter: Counter
    private let emit: @Sendable (String) -> Void

    init(provider: OperationProvider, kind: OperationKind, id: String = AccountOperationTrace.newID(),
         origin: ContinuousClock.Instant = .now, emit: @escaping @Sendable (String) -> Void) {
        self.id = id
        self.provider = provider
        self.kind = kind
        self.part = nil
        self.origin = origin
        self.counter = Counter()
        self.emit = emit
    }

    private init(copying other: AccountOperationTrace, part: OperationPart) {
        id = other.id
        provider = other.provider
        kind = other.kind
        self.part = part
        origin = other.origin
        counter = other.counter
        emit = other.emit
    }

    static func newID() -> String { String(UUID().uuidString.prefix(8)).lowercased() }

    /// The same operation, same clock, same id, for the read that follows a sign-in: its stages
    /// carry `part=read` so they do not collide with the sign-in's own.
    func scoped(_ part: OperationPart) -> AccountOperationTrace { AccountOperationTrace(copying: self, part: part) }

    /// The next process number for this operation: reserved before the spawn so a termination
    /// handler can carry it, and shared by both Claude reads (isolated, then legacy).
    func nextProcess() -> Int { counter.value.withLock { $0 += 1; return $0 } }

    func mark(_ stage: OperationStage, process: Int? = nil, at instant: ContinuousClock.Instant = .now) {
        emit(line(stage, ms: Self.milliseconds(origin.duration(to: instant)), process: process, reason: nil))
    }

    func missing(_ stage: OperationStage, _ reason: MissingReason, process: Int? = nil) {
        emit(line(stage, ms: nil, process: process, reason: reason))
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return max(0, Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000))
    }

    private func line(_ stage: OperationStage, ms: Int?, process: Int?, reason: MissingReason?) -> String {
        var text = "account_operation id=\(id) provider=\(provider.rawValue) op=\(kind.rawValue)"
        if let part { text += " part=\(part.rawValue)" }
        text += " stage=\(stage.rawValue) ms=\(ms.map(String.init) ?? "none")"
        if let process { text += " proc=\(process)" }
        if let reason { text += " reason=\(reason.rawValue)" }
        if stage == .rowLanded { text += " basis=store" }
        return text
    }
}
