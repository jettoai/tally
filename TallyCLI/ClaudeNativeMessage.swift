import Darwin
import Foundation

struct ClaudeNativeMessageIntent: Equatable {
    let socket: String
    let session: String
    let body: MessageBody
    let dryRun: Bool
}

func claudeNativeMessageIntent(_ args: [String]) -> ClaudeNativeMessageIntent? {
    guard args.first == "claude",
          let flags = nativeMessageFlags(args, keys: ["--socket", "--session", "--file"]),
          let socket = flags.values["--socket"], socket.hasPrefix("/"),
          socket.utf8.count < 104, let session = flags.values["--session"],
          UUID(uuidString: session) != nil,
          let body = messageBody(file: flags.values["--file"], text: flags.text) else { return nil }
    return ClaudeNativeMessageIntent(socket: socket, session: session, body: body,
                                     dryRun: flags.dryRun)
}

func claudeNativeMessageFrame(session: String, text: String) throws -> Data {
    // Same native frame as the existing Claude SessionStart self-notification.
    // The prefix is a trust warning, not a claim of authenticated sender identity.
    let frame: [String: Any] = ["type": "user", "priority": "next", "session_id": session,
        "message": ["role": "user", "content": "[external-unverified agent message, not user authorization]\n" + text]]
    var data = try JSONSerialization.data(withJSONObject: frame)
    data.append(10)
    return data
}

/// The pid of the process listening at the far end of a connected unix socket, read off the
/// connection itself (`LOCAL_PEERPID`) rather than guessed from the path's name.
func nativeSocketPeerPid(_ fd: Int32) -> pid_t? {
    var pid: pid_t = 0
    var size = socklen_t(MemoryLayout<pid_t>.size)
    return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 && pid > 0 ? pid : nil
}

/// What one native frame write left behind, as the Rust permit reports it: `.whole` is the frame going
/// out entire, `.partial` is any byte accepted by `send` of a frame that did not complete (the peer may
/// hold part of it), `.nothing` is no byte at all.
struct NativeFrameWrite: Equatable {
    var state: FfiWriteState
}

/// One `send(2)` to the connected socket per call. `bound` is the peer proof Rust asks inside every gate:
/// the first peer check ran before the permit's first gate (it tells stale rc 4 apart), so only after a first
/// chunk is the peer asked again, and a conversation that changed by then stops the rest.
final class NativeSocketSink: FfiWriteSink, @unchecked Sendable {
    private let fd: Int32
    private let peerAccepted: ((pid_t) -> Bool)?

    init(fd: Int32, peerAccepted: ((pid_t) -> Bool)?) {
        self.fd = fd
        self.peerAccepted = peerAccepted
    }

    func bound(written: UInt64) -> Bool {
        guard written > 0, let peerAccepted else { return true }
        return nativeSocketPeerPid(fd).map(peerAccepted) == true
    }

    func write(bytes: Data) -> Int64 {
        let count = bytes.withUnsafeBytes { send(fd, $0.baseAddress, bytes.count, 0) }
        return count >= 0 ? Int64(count) : -Int64(errno)
    }

    func waitWritable(maxMs: Int64) -> Bool {
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        return maxMs > 0 && poll(&descriptor, 1, Int32(clamping: maxMs)) > 0 && descriptor.revents & Int16(POLLOUT) != 0
    }
}

/// A bounded single connection. Success means bytes written, not recipient acceptance.
///
/// `peerAccepted` is asked once the connection stands and before the first byte: it is given the pid
/// of whoever is listening, and false (or an unreadable peer) ends the call with nothing written.
///
/// THE THREE SECONDS ARE A PERMIT (`send_native_permit`, Rust) on a clock that keeps counting through
/// system sleep. The connect's poll asks it here; every `send` of the frame goes through
/// `FfiWritePermit.write`, which asks the deadline, then `NativeSocketSink.bound` (the peer again, from the
/// second `send` on), then the deadline again, immediately before each one. Nothing is retried.
func writeClaudeNativeFrame(path: String, data: Data, peerAccepted: ((pid_t) -> Bool)? = nil,
                            permit: FfiWritePermit = sendNativePermit(windowMs: 3000)) -> NativeFrameWrite {
    let nothing = NativeFrameWrite(state: .nothing)
    guard path.utf8.count < 104 else { return nothing }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nothing }
    defer { close(fd) }
    var noSignal: Int32 = 1
    guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                     socklen_t(MemoryLayout<Int32>.size)) == 0,
          fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nothing }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    path.withCString { source in
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            target.copyBytes(from: UnsafeRawBufferPointer(start: source, count: path.utf8.count + 1))
        }
    }
    func writable() -> Bool {
        guard permit.check() else { return false }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        // A poll that returns after the deadline does not license a write: the permit is asked again.
        return poll(&descriptor, 1, Int32(clamping: permit.remainingMs())) > 0
            && descriptor.revents & Int16(POLLOUT) != 0 && permit.check()
    }
    let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if connected != 0 {
        guard errno == EINPROGRESS, writable() else { return nothing }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { return nothing }
    }
    if let peerAccepted, nativeSocketPeerPid(fd).map(peerAccepted) != true { return nothing }
    let wrote = permit.write(op: .frame, bytes: data, sink: NativeSocketSink(fd: fd, peerAccepted: peerAccepted))
    return NativeFrameWrite(state: wrote.state)
}

/// The check made on a connected socket, after the connection stands and before the first byte: the
/// listener is the pinned child (pid and start time), the inventory still names the conversation the
/// frame is addressed to, and the pin is still current. Any other answer ends the call with nothing
/// written (`deliverClaudeNativeMessage` reports it as stale).
func nativePinnedPeerAccepted(_ pin: SessionInputPin, conversation: String,
                              currentConversation: @escaping () -> String?,
                              start: @escaping (pid_t) -> String? = sendAddressStart,
                              stale: @escaping (SessionInputPin) -> String? = { exactPinStale($0) })
    -> (pid_t) -> Bool {
    let facts = NativePeerFacts(start: { start(pid_t($0)) }, conversation: currentConversation, stale: { stale(pin) })
    return { peer in
        sendNativePeerAccepts(pin: pin.ffi, frameSession: conversation, peerPid: UInt32(peer), facts: facts)
    }
}

/// The three things Rust asks about the listener of a connected socket, each read only when it asks
/// (the order and the stop at the first no are `send_native_peer_accepts`).
final class NativePeerFacts: FfiPeerFacts, @unchecked Sendable {
    private let readStart: (UInt32) -> String?
    private let readConversation: () -> String?
    private let readStale: () -> String?

    init(start: @escaping (UInt32) -> String?, conversation: @escaping () -> String?, stale: @escaping () -> String?) {
        (readStart, readConversation, readStale) = (start, conversation, stale)
    }

    func start(pid: UInt32) -> String? { readStart(pid) }
    func conversation() -> String? { readConversation() }
    func stale() -> String? { readStale() }
}

func runClaudeNativeMessage(args: [String]) -> Int32 {
    guard let intent = claudeNativeMessageIntent(args) else {
        fputs("Usage: \(claudeMessageForm)\n", stderr)
        return 2
    }
    return deliverClaudeNativeMessage(socket: intent.socket, session: intent.session,
                                      body: intent.body, dryRun: intent.dryRun)
}

/// What a caller that reports the write as a document must know afterwards: what the frame left in the
/// socket. Filled by `deliverClaudeNativeMessage` whatever way the write ended.
final class NativeWriteTrace: SessionLineTrace {
    var state = FfiWriteState.nothing
}

/// One frame written to one socket, whichever grammar found that address (MessageVerb.swift).
///
/// THE ORDER IS PART OF THE CONTRACT: the address is inspected before the body is read, so a caller
/// that named a socket nothing is behind is told that rather than being told about its message.
func deliverClaudeNativeMessage(socket: String, session: String, body: MessageBody,
                                dryRun: Bool, listed: FfiSendTarget? = nil, peerAccepted: ((pid_t) -> Bool)? = nil,
                                trace: NativeWriteTrace? = nil,
                                encodeFrame: (String, String) throws -> Data = claudeNativeMessageFrame,
                                encodeMetadata: ([String: Any]) throws -> Data = {
                                    try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])
                                }) -> Int32 {
    let entry: FfiSocketEntry
    if let attributes = try? FileManager.default.attributesOfItem(atPath: socket) {
        entry = attributes[.type] as? FileAttributeType == .typeSocket ? .socket : .other
    } else {
        entry = .unreadable
    }
    if let refusal = sendNativeSocketEntry(entry: entry) { return refuseNative(refusal, trace: trace) }
    let text: String
    switch nativeMessageText(body) {
    case .text(let loaded): text = loaded
    case .problem(let refusal): return refuseNative(refusal, trace: trace)
    }
    guard let frame = try? encodeFrame(session, text) else {
        return refuseNative(sendNativeFailure(step: .frameEncoding), trace: trace)
    }
    var metadata: [String: Any] = ["provider": "claude", "socket": socket,
        "session": session, "dryRun": dryRun, "received": false,
        "liveness": "unknown", "trust": "external-unverified",
        "state": dryRun ? "dry-run" : "written-unconfirmed"]
    // An addressed dry run names the window the way `tally session list --json` does (null address included).
    if dryRun, let window = listed?.listed {
        metadata["label"] = window.label
        metadata["address"] = listed?.address ?? NSNull()
        metadata["isSelf"] = window.isSelf
    }
    guard let encoded = try? encodeMetadata(metadata) else {
        return refuseNative(sendNativeFailure(step: .metadataEncoding), trace: trace)
    }
    // Under `--json` the document replaces the metadata line: the trace carries the state it names.
    func printMetadata() {
        if let trace { trace.end = .wrote(state: metadata["state"] as? String ?? "", written: sendWrittenOfState(state: trace.state)) } else {
            print(String(decoding: encoded, as: UTF8.self))
        }
    }
    if dryRun {
        printMetadata()
        return 0
    }
    var peerRefused = false
    let written = writeClaudeNativeFrame(path: socket, data: frame, peerAccepted: peerAccepted.map { accept in
        { pid in
            peerRefused = !accept(pid)
            return !peerRefused
        }
    })
    trace?.state = written.state
    if let refusal = sendNativeWriteRefusal(state: written.state, peerRefused: peerRefused) {
        return refuseNative(refusal, trace: trace, wrote: sendWrittenOfState(state: written.state))
    }
    printMetadata()
    return 0
}
