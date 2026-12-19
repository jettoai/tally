import Foundation

// THE WRITES OF ONE CODEX SUBMISSION. The relay (CodexInputRelay.swift) decides when a line may be
// typed; every byte it types goes through `FfiWritePermit.write`, which runs the whole partial-write
// loop and asks the deadline, then the sink's proof that this exact child still owns the terminal, then
// the deadline again, before EVERY write(2): the first paste segment, each later one, and the Return.

/// One `write(2)` to the relay's PTY master per call, and a `poll(POLLOUT)` for a full master.
/// `bound` is the relay's own proof that the exact child generation still owns the foreground terminal.
final class CodexMasterSink: FfiWriteSink, @unchecked Sendable {
    private let master: Int32
    private let isBound: () -> Bool
    private let waits: Bool

    /// `waits: false` is the interrupt's Esc: a full master ends the try at once, never a poll and a retry.
    init(master: Int32, bound: @escaping () -> Bool, waits: Bool = true) {
        self.master = master
        isBound = bound
        self.waits = waits
    }

    func bound(written: UInt64) -> Bool { isBound() }

    func write(bytes: Data) -> Int64 {
        let count = bytes.withUnsafeBytes { Darwin.write(master, $0.baseAddress, bytes.count) }
        return count >= 0 ? Int64(count) : -Int64(errno)
    }

    func waitWritable(maxMs: Int64) -> Bool {
        var waiter = pollfd(fd: master, events: Int16(POLLOUT), revents: 0)
        return waits && maxMs > 0 && poll(&waiter, 1, Int32(clamping: maxMs)) > 0
    }
}

/// The Esc's last look. The pinned window is asked FIRST (it reads process info and a registry file, a
/// stretch in which a person can press a key or the child can lose the terminal); the relay's own proof of
/// the terminal and of the outer keyboard is asked LAST, immediately before the byte.
func codexEscapeBound(pinned: () -> Bool, relay: () -> Bool) -> Bool { pinned() && relay() }

/// The one reading of a stop (`sessionInputInjection(after:)`) as the Codex relay words it: a relay has
/// no pin, so a terminal it lost before the first byte is `.failed(ENOTTY)`, and a refusal after bytes
/// were accepted is `.uncertain` (the relay then stays shut to direct sends) with the state it carries.
private func codexStop(_ wrote: FfiWrote) -> SessionInputInjection? {
    switch sessionInputInjection(after: wrote) {
    case .stale?: return .failed(ENOTTY, .nothing)
    case .failed(_, let state)? where state != .nothing: return .uncertain(state)
    case let stopped: return stopped
    }
}

/// The paste, the settle pause, then the Return. `settle` runs the pause and says whether to go on.
/// `.expired` and `.failed(ENOTTY, .nothing)` mean nothing reached the terminal (the paste was refused
/// at its first gate); any other stop leaves the composer in an unknown state, which is `.uncertain`,
/// and a Return that was not written whole never publishes its lower bound (the permit decides that).
func codexPasteThenReturn(payload: [UInt8], permit: FfiWritePermit, paste: FfiWriteSink, enter: FfiWriteSink,
                          settle: () -> Bool) -> SessionInputInjection {
    if !payload.isEmpty,
       let stopped = codexStop(permit.write(op: .paste, bytes: Data(payload), sink: paste)) { return stopped }
    guard settle() else { return .uncertain(permit.state()) }
    return codexStop(permit.write(op: .return, bytes: Data([sessionInputReturnByte]), sink: enter)) ?? .done
}
