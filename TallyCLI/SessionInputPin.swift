import Foundation

// THE WINDOW A SEND IS PINNED TO, and the slot a pinned request waits in. The decisions (what makes a
// pin current, who wins a contested slot) are the Rust crate's (rust/crates/session-send/src/request.rs);
// this file carries the pin through the request file and gives the supervisor the one call it asks.
//
// WHY A SLOT OF ITS OWN: a pinned request is written to `<pid>.exact-v1`. A supervisor from before pins
// reads only `<pid>`, so it never consumes a line it cannot verify; the sender refuses such a window
// up front (`resolve` answers `Unsupported`, SessionSendBridge.swift), and a leftover file is swept with
// the other husks. The pin itself is made from the window the resolver chose (`FfiResolvedWindow.pin`).

/// `FfiSendPin` (rust/crates/session-send/src/request.rs) as the request file stores it.
struct SessionInputPin: Codable, Equatable {
    var requestId: String
    var address: String
    var provider: String
    var supervisorPid: UInt32
    var supervisorStart: String
    var childPid: UInt32?
    var childStart: String?
    var conversationId: String?
    var bindingId: String
    var deadlineMs: Int64

    init(_ p: FfiSendPin) {
        (requestId, address, provider, supervisorPid, supervisorStart) =
            (p.requestId, p.address, p.provider, p.supervisorPid, p.supervisorStart)
        (childPid, childStart, conversationId, bindingId, deadlineMs) =
            (p.childPid, p.childStart, p.conversationId, p.bindingId, p.deadlineMs)
    }

    var ffi: FfiSendPin {
        FfiSendPin(requestId: requestId, address: address, provider: provider, supervisorPid: supervisorPid,
                   supervisorStart: supervisorStart, childPid: childPid, childStart: childStart,
                   conversationId: conversationId, bindingId: bindingId, deadlineMs: deadlineMs)
    }
}

/// WHAT THE RECEIPT OF A `--wait` LINE PROVES: which window it was pressed in, when, and through which
/// release row the gate let it. The decision about it (does it fit this request, which prompt may it
/// own) is the Rust crate's (rust/crates/claude-state/src/wait_evidence.rs, `Wait::attach`); Swift only
/// observes and carries it. A receipt without one, from a supervisor that predates it or a Return that
/// was not observed, makes the waiting caller end `unconfirmed`.
struct SessionWaitEvidence: Codable, Equatable {
    var version: UInt32 = 1
    var requestId: String
    var childPid: UInt32
    var childStart: String
    /// `claudeStopSettled`, `claudeQuietComposer`, `claudeQuietWithSubagents` or `codexObserverIdle`.
    var releasedBy: String
    /// Wall clock of the successful Return write, milliseconds since the unix epoch.
    var returnAtMs: Int64
    /// Codex only: the `turn_id` of the native UserMessage the relay confirmed.
    var turnId: String?

    var ffi: FfiWaitReceipt {
        FfiWaitReceipt(version: version, requestId: requestId, childPid: childPid, childStart: childStart,
                       releasedBy: releasedBy, returnAtMs: returnAtMs, turnId: turnId)
    }
}

/// The release row `sessionInputHold` actually let a line through on, for the receipt. Codex has one
/// row (its observer says idle). Claude: a turn Claude Code said it ended (Stop hook), else a turn only
/// subagents are still writing in, else a composer that was idle or blocked and quiet.
func sessionInputReleasedBy(codex: Bool, state: SupervisedState, turnEnded: Bool) -> String {
    if codex { return "codexObserverIdle" }
    guard state == .working else { return "claudeQuietComposer" }
    return turnEnded ? "claudeStopSettled" : "claudeQuietWithSubagents"
}

/// The evidence for a typed `--wait` line, or nil when anything it needs was not observed: the request
/// must be a pinned wait, the pin must name the child, the Return must have been written and seen
/// (`FfiWritePermit.returnAtMs`: the wall clock read BEFORE the Return byte and published only after it
/// went out whole), and a Codex line needs the native turn id the relay confirmed. Pure.
func sessionWaitEvidence(for request: SessionInputRequest, releasedBy: String, returnAtMs: Int64?,
                         turnId: String?, codex: Bool) -> SessionWaitEvidence? {
    guard request.waitTurn == true, let pin = request.pin, let childPid = pin.childPid,
          let childStart = pin.childStart, let returnAtMs, !codex || turnId != nil else { return nil }
    return SessionWaitEvidence(requestId: pin.requestId, childPid: childPid, childStart: childStart,
                               releasedBy: releasedBy, returnAtMs: returnAtMs, turnId: turnId)
}

/// Where the tick puts the permit of the line it is typing, for the writers it calls. One per supervisor;
/// it is nil outside a landing, and a writer that finds it nil writes nothing (there is no default
/// permit). The Rust permit (`FfiWritePermit`, rust/crates/session-send/src/permit.rs) owns the
/// deadline, the partial-write loop and the Return's lower bound; a writer only supplies a sink.
final class SessionWritePermitBox {
    var permit: FfiWritePermit?
}

/// A permit for a write that answers to no request (a knock, a restart line, a model pick's keys): the
/// same Rust permit, good for a minute, so every request-less write is gated exactly like the others.
func unrequestedWritePermit() -> FfiWritePermit {
    sendNativePermit(windowMs: 60_000)
}

/// One tty byte per syscall, the only `TIOCSTI` this module issues. A pinned line's bytes and an
/// interrupt's Esc go through their request's permit; a model pick's and an owner copy's keys go through
/// `unrequestedWritePermit`, which no request's deadline binds. `bound` is the caller's proof the target
/// is still the one it meant (a pinned line's window), asked inside every gate. `push` and `code` are
/// injectable so a suite can refuse the byte of its choosing.
final class TtyInjectSink: FfiWriteSink, @unchecked Sendable {
    private let push: (UInt8) -> Bool
    private let isBound: () -> Bool
    private let code: () -> Int32

    init(push: @escaping (UInt8) -> Bool, bound: @escaping () -> Bool = { true },
         code: @escaping () -> Int32 = { errno }) {
        self.push = push
        isBound = bound
        self.code = code
    }

    convenience init(fd: Int32, bound: @escaping () -> Bool = { true }) {
        self.init(push: { TtyInjectSink.inject(fd, $0) }, bound: bound)
    }

    static func inject(_ fd: Int32, _ byte: UInt8) -> Bool {
        var character = CChar(bitPattern: byte)
        return ioctl(fd, sessionInputInjectRequest, &character) == 0
    }

    func bound(written: UInt64) -> Bool { isBound() }

    /// One byte per syscall, the first of whatever is offered: a longer offer is a short write the
    /// permit loops over, with its gate before every byte, so a key cut half-way is visible to it.
    func write(bytes: Data) -> Int64 {
        guard let byte = bytes.first else { return -Int64(EINVAL) }
        return push(byte) ? 1 : -Int64(max(code(), 1))
    }

    func waitWritable(maxMs: Int64) -> Bool { false }
}

/// One Esc for an interrupt request through its permit: Rust asks the deadline, then `sink.bound`, then
/// the deadline again, immediately before the one syscall (permit.rs `WritePermit::write`).
func pressEscapeThroughPermit(_ permit: FfiWritePermit, sink: FfiWriteSink) -> SessionInputInjection {
    sessionInputInjection(after: permit.write(op: .esc, bytes: Data([0x1B]), sink: sink)) ?? .done
}

/// One key for a walk that answers to no request (a model pick, an owner copy): the whole key as ONE
/// `permit.write` through `push`, so a key cut half-way is a `.partial` the permit reports, then `gap`.
/// True only when every byte went out. The caller passes the `permit` (`unrequestedWritePermit()`; a walk passes one for all its keys).
func pressUnrequestedKey(_ key: [UInt8], gap: TimeInterval, push: (UInt8) -> Bool,
                         permit: FfiWritePermit, sleep: (TimeInterval) -> Void) -> Bool {
    let wrote = withoutActuallyEscaping(push) { escapable in
        permit.write(op: .key, bytes: Data(key), sink: TtyInjectSink(push: escapable))
    }
    guard wrote.end == .complete else { return false }
    sleep(gap)
    return true
}

/// The instant after which no byte of `request` may be written, wall-clock ms: the earliest of its life
/// (`life` seconds, else `sessionInputQueuedLife`, from the stamp), its caller's own `deadlineMs`, and the
/// pin's deadline. `now >= deadline` is expired.
func sessionInputWriteDeadlineMs(_ request: SessionInputRequest) -> Int64 {
    let life = request.life.map(TimeInterval.init) ?? sessionInputQueuedLife
    var deadline = Int64(request.epoch) &+ Int64(life * 1000)
    if let wait = request.deadlineMs { deadline = min(deadline, wait) }
    if let pin = request.pin { deadline = min(deadline, pin.deadlineMs) }
    return deadline
}

/// The slot of this kind in `dir` for the supervisor `sessionKey`. EVERY slot name comes from the Rust
/// crate (`send_slot_name`): nothing here spells `<pid>.exact-v1` or any other name.
func sessionInputSlotFile(_ kind: FfiSlotKind, sessionKey: String, dir: URL = sessionInputDir) -> URL {
    dir.appendingPathComponent(sendSlotName(kind: kind, supervisorKey: sessionKey))
}

/// A pending request together with the slot and the bytes it was read from, so whoever withdraws it
/// takes back THAT request and no other (`removeSessionInputRequest`). A read-only peek: the supervisor
/// serves a request through a claim (`claimSessionInput`), never through this.
struct SessionInputSlot {
    let request: SessionInputRequest
    let kind: FfiSlotKind
    let sessionKey: String
    let data: Data
}

/// This session's pending request and where it was read from, or nil when there is none (or it
/// cannot be read). A pinned request is read first: it is the one a `--target` sender is waiting on.
func readSessionInputSlot(sessionKey: String, dir: URL = sessionInputDir) -> SessionInputSlot? {
    for kind in [FfiSlotKind.exact, .firstPrompt, .plain] {
        let file = sessionInputSlotFile(kind, sessionKey: sessionKey, dir: dir)
        if let data = try? Data(contentsOf: file), let request: SessionInputRequest = parseSessionInput(data) {
            return SessionInputSlot(request: request, kind: kind, sessionKey: sessionKey, data: data)
        }
    }
    return nil
}

/// Take back the request that was READ, and only while that slot still holds it and no write has begun
/// for it: the comparison and the unlink are one step under the directory lock the Rust crate publishes
/// and claims under, so a request that arrived in the other slot, or over this one, is never the one
/// removed, and a request already being written is not "withdrawn". True only when this call removed it.
@discardableResult
func removeSessionInputRequest(_ slot: SessionInputSlot, dir: URL = sessionInputDir) -> Bool {
    sendSlotWithdraw(dir: dir.path, kind: slot.kind, supervisorKey: slot.sessionKey, expected: slot.data)
}

/// Stamp a request (pinned or plain) into its slot, unless anything stands at this session's address: a
/// live request in either slot, or an answer its caller may still collect. The reads, the removal of a
/// husk answer and the write are ONE step under a lock in the Rust crate (`enqueue_vacant`), so two
/// senders cannot both find the address empty; the loser gets `.busy`, the sentence to tell, and wrote
/// nothing.
func writeSessionInputExact(_ request: SessionInputRequest, sessionKey: String,
                            dir: URL = sessionInputDir, now: Date = Date(), firstPrompt: Bool = false) throws -> FfiEnqueue {
    guard let data = sessionInputData(request) else { throw CocoaError(.coderInvalidValue) }
    try makeSessionInputDirectory(dir, log: sessionInputLog)
    return sendSlotEnqueueVacant(dir: dir.path, kind: firstPrompt ? .firstPrompt : request.pin == nil ? .plain : .exact, supervisorKey: sessionKey,
                                 bytes: data, nowMs: Int64(request.pin == nil ? Double(request.epoch) : now.timeIntervalSince1970 * 1000),
                                 queuedLife: sessionInputQueuedLife, defaultAnswerWait: sessionInputWaitSeconds)
}

/// The slot `sessionKey` serves, read once, as a claim and the request in it. A pinned request is claimed
/// before a plain one (the one a `--target` sender is waiting on); a slot whose bytes this build cannot
/// read as a request is left alone and the other is tried. nil when nothing waits, or the request in the
/// slot was already handed to a writer (the Rust claim then removes it and never serves it again).
func claimSessionInput(sessionKey: String, dir: URL = sessionInputDir)
    -> (claim: FfiSlotClaim, request: SessionInputRequest)? {
    for kind in [FfiSlotKind.exact, .plain] {
        guard let claim = sendSlotClaim(dir: dir.path, kind: kind, supervisorKey: sessionKey) else { continue }
        if let request: SessionInputRequest = parseSessionInput(claim.bytes()) { return (claim, request) }
    }
    return nil
}

/// nil while the pin still names the window, else why it does not. Re-reads the pinned child's kernel
/// start time on every call, so a reused pid is caught the moment it is asked.
func exactPinStale(_ pin: SessionInputPin, dir: URL = supervisorStateDir, now: Date = Date(),
                   start: (pid_t) -> String? = sendAddressStart) -> String? {
    sendPinStale(stateDir: dir.path, pin: pin.ffi, nowMs: Int64(now.timeIntervalSince1970 * 1000),
                 liveSupervisorStart: pid_t(exactly: pin.supervisorPid).flatMap { start($0) },
                 liveChildStart: pin.childPid.flatMap { pid_t(exactly: $0) }.flatMap { start($0) })
}

/// Queue a request (pinned or plain), or the exit code it ends the command with when it must not be: 4
/// when a pin no longer names the window, 3 when anything stands at the address. The address is taken
/// under one lock, so a second sender is refused instead of overwriting the first.
func queuePinnedRequest(_ request: SessionInputRequest, sessionKey: String, dir: URL = sessionInputDir,
                        stateDir: URL = supervisorStateDir, trace: SessionLineTrace? = nil,
                        start: (pid_t) -> String? = sendAddressStart, firstPrompt: Bool = false) throws -> Int32? {
    if let pin = request.pin {
        let stale = String(pin.supervisorPid) == sessionKey
            ? exactPinStale(pin, dir: stateDir, start: start) : "the line was addressed to another supervisor"
        if let stale {
            return refuseLine(trace, .staleTarget, "stale: \(stale), so nothing was queued and nothing was sent anywhere else",
                              exitCode: 4)
        }
    }
    let queued = try writeSessionInputExact(request, sessionKey: sessionKey, dir: dir, firstPrompt: firstPrompt)
    switch queued.result {
    case .written: return nil
    case .busy:
        return refuseLine(trace, .targetBusy,
            queued.busyMessage ?? "session \(sessionKey) already has a line waiting, so nothing was queued for this one")
    case .failed: throw CocoaError(.fileWriteUnknown)
    }
}

// MARK: - Answers

/// Drop ANSWERS addressed to supervisors that are gone.
///
/// Its own loop beside `sweepDeadSessionRequests` rather than a call to it, and the reason is
/// written on that function: it reads a file name as a pid outright, so nothing in the directories
/// it sweeps may be suffixed - a rule this channel breaks by holding two documents per session.
/// Pointing it here would make its naming contract this directory's, and the request husks it does
/// sweep would start depending on a suffix rule it never agreed to. So each function reads exactly
/// the names it owns: that one the bare pids, this one the `.result` neighbours.
///
/// Swept by the command as it writes, which is the only moment anything here grows. A result the
/// command read is unlinked by the command; this is for the ones nobody came back for (a caller
/// killed mid-wait, a wait that timed out).
func sweepDeadSessionInputResults(dir: URL = sessionInputDir) {
    let files = (try? FileManager.default.contentsOfDirectory(at: dir,
        includingPropertiesForKeys: nil)) ?? []
    let markerSuffix = sendSlotMarkerSuffix()
    let own = [sessionInputResultSuffix, markerSuffix]
    for file in files {
        let name = file.lastPathComponent
        // A first prompt left in the slot of a supervisor that is gone is never read again.
        if name.hasSuffix(sendSlotName(kind: .firstPrompt, supervisorKey: "")),
           let stem = name.split(separator: ".").first, let pid = pid_t(String(stem)), !supervisorAlive(pid) {
            try? FileManager.default.removeItem(at: file)
            continue
        }
        // A pinned request's own answer is named for the request, not the supervisor, so it goes by age.
        if name.hasSuffix(sendExactAnswerSuffix()) {
            let age = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate.map { Date().timeIntervalSince($0) } ?? 0
            if age > sessionInputQueuedLife { try? FileManager.default.removeItem(at: file) }
            continue
        }
        // `<pid>.result` and the marker of a writing request (`<pid>[.slot].writing`) belong to a supervisor.
        guard own.contains(where: { name.hasSuffix($0) }), let stem = name.split(separator: ".").first,
              let pid = pid_t(String(stem)) else { continue }
        if !supervisorAlive(pid) { try? FileManager.default.removeItem(at: file); continue }
        // A running pid's marker from an earlier boot (the pid was reused): the Rust crate removes it with
        // its request, which is never typed again (`store::sweep_marker_from_earlier_boot`).
        if name.hasSuffix(markerSuffix) { _ = sendSlotMarkerSweep(dir: dir.path, markerName: name) }
    }
}

/// A pinned request's answer: its own file, or the shared `<pid>.result` of a supervisor that predates the
/// per-request file when that one is this request's (same epoch). The match on the epoch is the Rust crate's.
func readSessionInputExactResult(sessionKey: String, request: SessionInputRequest, dir: URL = sessionInputDir)
    -> SessionInputResult? {
    guard let id = request.pin?.requestId,
          let data = sendExactAnswerRead(dir: dir.path, supervisorKey: sessionKey, requestId: id,
                                         epoch: Int64(request.epoch)) else { return nil }
    return parseSessionInput(data)
}

/// The answer to `request` has been read: remove it (its own file when pinned, the shared one otherwise).
/// The shared file goes only while it still carries THIS request's epoch, checked under the directory lock:
/// a caller that comes late must not delete the answer of a line published after its own.
func clearSessionInputAnswer(sessionKey: String, request: SessionInputRequest, dir: URL = sessionInputDir) {
    if let id = request.pin?.requestId { sendExactAnswerClear(dir: dir.path, requestId: id) }
    _ = sendAnswerClearShared(dir: dir.path, supervisorKey: sessionKey, epochMs: Int64(request.epoch))
}
