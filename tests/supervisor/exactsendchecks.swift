import Darwin
import Foundation

// A send addressed with `--target tN` reaches THAT window or nothing (SessionInputPin.swift): the pin a
// request carries, the slot it waits in, the checks before the first byte and before Return, the
// native socket's peer, and the address a Codex window keeps through an exec. What counts as current
// is the Rust crate's decision (rust/crates/session-send/tests/request.rs); what is asserted here is
// that this side asks it at the right moments and writes nothing when the answer is no.

func runExactSendChecks() {
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-exactsend-\(getpid())-\(UUID().uuidString)")
    let state = scratch.appendingPathComponent("state")
    let queue = scratch.appendingPathComponent("queue")
    let log = scratch.appendingPathComponent("input.log")
    for dir in [state, queue] { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    defer { try? FileManager.default.removeItem(at: scratch) }
    let start: (pid_t) -> String? = { "S\($0)" }
    let repo = "/Users/a/workspace/repo"
    @discardableResult
    func publish(_ phase: String = "idle", child: Int? = 77, conversation: String? = "c1") -> SendAddressBinding? {
        publishSendAddress(pid: "4242", provider: "claude", checkout: repo, phase: phase, childPid: child,
                           conversationID: conversation, dir: state, start: start)
    }
    let first = publish()
    func pin() -> SessionInputPin? { exactPin(supervisorPid: 4242, dir: state, start: start) }
    func stale(_ p: SessionInputPin, start s: @escaping (pid_t) -> String? = start) -> String? {
        exactPinStale(p, dir: state, start: s)
    }

    // MARK: - What a pin carries, and when it stops being current

    guard let p = pin() else { fatalError("no pin from a published window") }
    check("a pin carries the address, supervisor, child with its start time, conversation and binding",
          p.address == "t1" && p.provider == "claude" && p.supervisorPid == 4242 && p.supervisorStart == "S4242"
              && p.childPid == 77 && p.childStart == "S77" && p.conversationId == "c1"
              && p.bindingId == first?.bindingID && !p.requestId.isEmpty)
    check("an unchanged window is current", stale(p) == nil)
    check("a reused child pid (same pid, another start time) is not the pinned child",
          stale(p, start: { $0 == 77 ? "S-other" : "S\($0)" }) != nil)
    check("a reused supervisor pid is another window", stale(p, start: { $0 == 4242 ? "S-other" : "S\($0)" }) != nil)
    check("a request past its deadline is refused",
          exactPinStale(p, dir: state, now: Date().addingTimeInterval(sessionInputQueuedLife + 5), start: start) != nil)

    // THE SAMPLE: resolved, then the conversation is cleared, then the line would be typed.
    publish(conversation: "c2")
    check("a /clear after the address was resolved makes the pin stale", stale(p) != nil)
    publish(conversation: "c1")
    publish("sleeping", child: nil, conversation: nil)
    check("a window that went to sleep is stale for a line resolved while it was awake, address kept",
          stale(p) != nil && publish(child: 99)?.address == "t1")

    // MARK: - A window from before pins is refused, not reached by pid

    let sidecar = state.appendingPathComponent("4242.send-address-v1.json")
    publish()
    let fresh = pin()
    check("a current sidecar yields a pin", fresh != nil)
    if var json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: sidecar))) as? [String: Any] {
        json.removeValue(forKey: "exact")
        try? JSONSerialization.data(withJSONObject: json).write(to: sidecar)
    }
    check("a sidecar without the exact claim yields no pin (the supervisor would never read one)", pin() == nil)
    publish(conversation: "c9")

    // MARK: - The slot: one pinned request, a second sender is refused and writes nothing

    let pinned = SessionInputRequest(epoch: Int(Date().timeIntervalSince1970 * 1000), text: "one", pin: p)
    let rival = SessionInputRequest(epoch: pinned.epoch + 1, text: "two", pin: p)
    let w1 = try? writeSessionInputExact(pinned, sessionKey: "4242", dir: queue)
    let before = try? Data(contentsOf: sessionInputSlotFile(.exact, sessionKey: "4242", dir: queue))
    let w2 = try? writeSessionInputExact(rival, sessionKey: "4242", dir: queue)
    check("the first sender takes the slot and the second is told it is busy",
          w1?.result == .written && w2?.result == .busy)
    check("…and the loser did not touch the winner's request",
          (try? Data(contentsOf: sessionInputSlotFile(.exact, sessionKey: "4242", dir: queue))) == before
              && readSessionInputRequest(sessionKey: "4242", dir: queue)?.text == "one"
              && readSessionInputRequest(sessionKey: "4242", dir: queue)?.pin == p)
    check("a supervisor from before pins reads only `<pid>`, which is empty, so it never consumes the line",
          !FileManager.default.fileExists(atPath: sessionInputFile(sessionKey: "4242", dir: queue).path))
    clearSessionInputRequest(sessionKey: "4242", dir: queue)
    check("serving it removes the pinned file", readSessionInputRequest(sessionKey: "4242", dir: queue) == nil)

    // The command's own path: a stale pin writes nothing and exits 4, the first sender queues, the second exits 3.
    let queued = Int(Date().timeIntervalSince1970 * 1000)
    let busyTrace = SessionLineTrace()
    func enqueue(_ text: String, _ using: SessionInputPin, at offset: Int = 0) -> Int32? {
        try? queuePinnedRequest(SessionInputRequest(epoch: queued + offset, text: text, pin: using),
                                sessionKey: "4242", dir: queue, stateDir: state, trace: busyTrace, start: start)
    }
    publish(conversation: "c1")
    guard let live1 = pin() else { fatalError("no pin") }
    publish(conversation: "c2")
    let staleExit = captureSendOutput { enqueue("old", live1) ?? -1 }.rc
    check("a line resolved before a /clear exits 4 and leaves nothing in the slot",
          staleExit == 4 && readSessionInputRequest(sessionKey: "4242", dir: queue) == nil)
    guard let live2 = pin() else { fatalError("no pin") }
    let firstExit = enqueue("first", live2)
    let secondExit = captureSendOutput { enqueue("second", live2, at: 1) ?? -1 }
    check("the first sender queues (nil) and the second is refused with exit 3 and a busy sentence",
          firstExit == nil && secondExit.rc == 3 && refusedKind(busyTrace.end) == .targetBusy)
    check("…and the first sender's line is still the one waiting",
          readSessionInputRequest(sessionKey: "4242", dir: queue)?.text == "first")
    clearSessionInputRequest(sessionKey: "4242", dir: queue)

    // MARK: - The supervisor: first byte

    func serve(_ request: SessionInputRequest, exact: ((SessionInputPin) -> String?)?,
               injected: inout [String]) -> SessionInputAction {
        if request.pin != nil {
            stageSessionInputRequest(request, sessionKey: "4242", dir: queue)
        } else {
            try? writeSessionInputRequest(request, sessionKey: "4242", dir: queue)
        }
        var input = SessionInputState(sessionKey: "4242", servedEpoch: 0, dir: queue)
        var sent: [String] = []
        let action = applySessionInput(&input, session: .idle, quiet: .quiet, turnEnded: { true },
                                       keyboardIdle: true, relaunchPlanned: false, draftSuspected: false,
                                       waitingOnPerson: false, exact: exact,
                                       injectExact: { text, _, _ in sent.append(text); return .done },
                                       dir: queue, log: log, now: Date(), inject: { text, _ in
            sent.append(text)
            return .done
        })
        injected = sent
        return action
    }
    func outcome() -> String? { readSessionInputResult(sessionKey: "4242", dir: queue)?.outcome }
    publish()
    guard let current = pin() else { fatalError("no pin") }
    var typed: [String] = []
    let epoch = Int(Date().timeIntervalSince1970 * 1000)
    var action = serve(SessionInputRequest(epoch: epoch, text: "hello", pin: current),
                       exact: { exactPinStale($0, dir: state, start: start) }, injected: &typed)
    check("a pinned line whose window is unchanged is typed", typed == ["hello"] && action.typed == "hello"
          && outcome() == "submitted")
    publish(conversation: "after-clear")
    typed = []
    action = serve(SessionInputRequest(epoch: epoch + 10, text: "hello", pin: current),
                   exact: { exactPinStale($0, dir: state, start: start) }, injected: &typed)
    check("RESOLVED, THEN /clear: nothing is typed, the answer is stale-target, the request is consumed",
          typed.isEmpty && action.typed == nil && outcome() == "stale-target"
              && readSessionInputRequest(sessionKey: "4242", dir: queue) == nil)
    check("…and the caller is told so with exit 4 and a sentence that says nothing was typed",
          readSessionInputResult(sessionKey: "4242", dir: queue).map(sessionInputExitCode) == 4
              && readSessionInputResult(sessionKey: "4242", dir: queue)
                  .map { said($0, sessionKey: "4242").contains("nothing was typed") } == true)
    typed = []
    action = serve(SessionInputRequest(epoch: epoch + 20, text: "hello", pin: current), exact: nil, injected: &typed)
    check("a supervisor that cannot check a pin refuses it rather than typing (fail closed)",
          typed.isEmpty && outcome() == "stale-target")
    typed = []
    _ = serve(SessionInputRequest(epoch: epoch + 30, text: "plain"), exact: nil, injected: &typed)
    check("a line with no pin is typed as it always was", typed == ["plain"] && outcome() == "submitted")

    // MARK: - The supervisor: before Return

    var pushed: [UInt8] = []
    let plan: [SessionInputStep] = [.press(0x61), .wait(0), .press(sessionInputReturnByte)]
    var asks = 0
    let moved = runSessionInputPlan(plan, sink: TtyInjectSink(push: { pushed.append($0); return true },
                                                              bound: { asks += 1; return asks == 1 }),
                                    permit: unrequestedWritePermit(), sleep: { _ in })
    check("a window that moved after the text was typed is uncertain and Return is never pressed",
          moved == .uncertain(.partial) && pushed == [0x61])
    pushed = []
    check("…and one that moved before anything was typed is stale, with nothing pressed",
          runSessionInputPlan([.press(sessionInputReturnByte)],
                              sink: TtyInjectSink(push: { pushed.append($0); return true }, bound: { false }),
                              permit: unrequestedWritePermit(), sleep: { _ in }) == .stale && pushed.isEmpty)
    pushed = []
    check("a window that did not move gets its Return",
          runSessionInputPlan(plan, sink: TtyInjectSink(push: { pushed.append($0); return true }),
                              permit: unrequestedWritePermit(), sleep: { _ in }) == .done
              && pushed == [0x61, sessionInputReturnByte])

    // MARK: - `--target` carries the pin from resolution

    let me = String(getpid())
    let live = publishSendAddress(pid: me, provider: "claude", checkout: repo, phase: "idle", childPid: Int(getppid()),
                                  conversationID: "c1", dir: state)
    let roster = [SessionProjectCandidate(pid: Int(getppid()), directory: repo, provider: "claude", state: "idle",
                                          address: live?.address, supervisorPid: Int(getpid()),
                                          supervisorStart: sendAddressStart(getpid()), bindingId: live?.bindingID)]
    if case .success(let target) = externalControlTarget(session: live?.address, project: nil,
                                                         candidates: { roster }, dir: state) {
        check("external control resolves one short address to its pinned supervisor",
              target.key == me && target.pin.bindingId == live?.bindingID)
        let receipt = externalControlReceipt(state: "queued", message: "queued",
                                             requestID: target.pin.requestId, pin: target.pin)
        let window = receipt["session"] as? [String: Any]
        check("external control receipt names the pinned window without promising completion",
              JSONSerialization.isValidJSONObject(receipt) && receipt["confirmed"] as? Bool == false
              && receipt["result"] as? String == "queued" && receipt["requestId"] as? String == target.pin.requestId
              && window?["supervisorPid"] as? UInt32 == UInt32(me) && window?["address"] as? String == live?.address)
    } else { check("external control resolves one short address to its pinned supervisor", false) }
    if case .success(let target) = externalControlTarget(session: nil, project: repo,
                                                         candidates: { roster }, dir: state) {
        check("external control resolves one project to its pinned supervisor", target.key == me)
    } else { check("external control resolves one project to its pinned supervisor", false) }
    if case .failure = externalControlTarget(session: nil, project: repo,
                                             candidates: { roster + roster }, dir: state) {
        check("external control refuses an ambiguous project", true)
    } else { check("external control refuses an ambiguous project", false) }
    let resolved = resolveSessionTarget(SessionSendIntent(text: "hi", target: live?.address), sessions: roster, dir: state)
    if case .addressed(let spent, let reported) = resolved {
        check("--target resolves to a pin that carries the window's binding, and reports the same binding",
              spent.pin?.bindingId == live?.bindingID && spent.pin?.address == live?.address
                  && reported?.bindingId == live?.bindingID && spent.session == me && spent.target == nil)
    } else {
        check("--target resolves to an addressed intent", false)
    }
    let byDirectory = resolveSessionTarget(SessionSendIntent(text: "hi", project: repo), sessions: roster, dir: state)
    if case .addressed(let spent, _) = byDirectory {
        check("--project is pinned too when the window can check a pin", spent.pin?.bindingId == live?.bindingID)
    } else {
        check("--project resolves to an addressed intent", false)
    }
    let liveSidecar = state.appendingPathComponent("\(me).send-address-v1.json")
    if var json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: liveSidecar))) as? [String: Any] {
        json.removeValue(forKey: "exact")
        try? JSONSerialization.data(withJSONObject: json).write(to: liveSidecar)
    }
    if case .refused(let refusal) = resolveSessionTarget(SessionSendIntent(text: "hi", target: live?.address),
                                                         sessions: roster, dir: state) {
        check("--target at a window from before pins is refused as unsupported, with nothing queued",
              refusal.kind == .unsupportedTransport && refusal.message.contains("nothing was queued"))
    } else {
        check("--target at a window from before pins is refused", false)
    }

    // MARK: - Native socket: the listener must be the pinned child

    let path = "/tmp/tally-exact-\(getpid()).sock"
    unlink(path)
    let server = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    path.withCString { source in
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: UnsafeRawBufferPointer(start: source, count: path.utf8.count + 1)) }
    }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    check("the test listener is up", bound == 0 && listen(server, 4) == 0)
    defer { close(server); unlink(path) }
    func received() -> Int {
        let connection = accept(server, nil, nil)
        guard connection >= 0 else { return -1 }
        defer { close(connection) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        return read(connection, &buffer, buffer.count)
    }
    let frame = Data("frame\n".utf8)
    var peers: [pid_t] = []
    let accepted = writeClaudeNativeFrame(path: path, data: frame, peerAccepted: { peers.append($0); return $0 == getpid() }).state == .whole
    check("the peer pid is read off the connection, and the right listener gets the frame",
          accepted && peers == [getpid()] && received() == frame.count)
    check("a listener that is not the pinned child gets nothing: the frame is not written",
          writeClaudeNativeFrame(path: path, data: frame, peerAccepted: { _ in false }).state == .nothing && received() <= 0)
    check("the delivery reports a refused peer as stale, exit 4",
          deliverClaudeNativeMessage(socket: path, session: UUID().uuidString, body: .text("hi"), dryRun: false,
                                     peerAccepted: { _ in false }) == 4)
    _ = received()
    // A2b: the deadline is a Rust permit asked before every send, and the peer is asked again after a first chunk.
    check("a deadline already reached: connected, then not one byte is sent",
          writeClaudeNativeFrame(path: path, data: frame, permit: sendNativePermit(windowMs: 0)).state == .nothing && received() <= 0)
    let big = Data(repeating: 65, count: 4_000_000)
    // `work` writes to the test listener on a second thread while this one accepts the connection and reads
    // it to its end (or only its first read): what `work` answered and how many bytes the listener got.
    func whileDraining<T>(closeAfterFirstRead: Bool = false, _ work: @escaping () -> T) -> (value: T, total: Int) {
        var value: T?
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            value = work()
            finished.signal()
        }
        let connection = accept(server, nil, nil)
        var total = 0
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while connection >= 0 {
            let n = read(connection, &chunk, chunk.count)
            if n <= 0 { break }
            total += n
            if closeAfterFirstRead { break }
        }
        if connection >= 0 { close(connection) }
        finished.wait()
        return (value!, total)
    }
    func sendBig(permit: FfiWritePermit, peer: ((pid_t) -> Bool)?) -> (write: NativeFrameWrite, total: Int, seconds: Double) {
        let began = Date()
        let sent = whileDraining { writeClaudeNativeFrame(path: path, data: big, peerAccepted: peer, permit: permit) }
        return (sent.value, sent.total, Date().timeIntervalSince(began))
    }
    var asked = 0
    let firstOnly = sendBig(permit: sendNativePermit(windowMs: 3000), peer: { _ in asked += 1; return asked == 1 })
    check("a peer that changed after the first chunk gets no further send: asked twice, the rest never written",
          firstOnly.write.state == .partial && asked == 2 && firstOnly.total > 0 && firstOnly.total < big.count)
    // THE DEADLINE BETWEEN THE LAST CHECK AND THE SEND (B-5936): the permit is asked before EVERY send, through
    // Rust `WritePermit::write`, on a test clock so the instant of expiry is chosen rather than raced.
    let clock = sendTestClock(startMs: 1000)!
    let atFirstGate = sendBig(permit: clock.permit(windowMs: 3000, expireAtGate: 1), peer: nil)
    check("a2b: a deadline reached at the first data gate sends nothing, and nothing may have been written",
          atFirstGate.write.state == .nothing && atFirstGate.total <= 0)
    clock.setMs(ms: 1000)
    let atSecondGate = sendBig(permit: clock.permit(windowMs: 3000, expireAtGate: 2), peer: nil)
    check("a2b: a deadline reached after the first chunk sends no later chunk, and the write may have happened",
          atSecondGate.write.state == .partial && atSecondGate.total > 0 && atSecondGate.total < big.count)
    clock.setMs(ms: 1000)
    var peerAsked = 0
    let duringPeer = sendBig(permit: clock.permit(windowMs: 1, expireAtGate: 0), peer: { _ in
        peerAsked += 1
        if peerAsked == 2 { clock.setMs(ms: 1002) }
        return true
    })
    check("a2b: a deadline crossed during the peer re-check sends no second chunk (deadline 1001, send at 1002)",
          duringPeer.write.state == .partial && peerAsked == 2
              && duringPeer.total > 0 && duringPeer.total < big.count)
    clock.setMs(ms: 1000)
    let whole = sendBig(permit: clock.permit(windowMs: 60_000, expireAtGate: 0), peer: nil)
    print("a2b: a 4 MB native frame took \(String(format: "%.3f", whole.seconds)) s through the permit (64 KiB offered per send)")
    check("a2b CONTROL: a 4 MB frame with time left goes out whole",
          whole.write.state == .whole && whole.total == big.count)
    // THE ANSWER TO A PEER REFUSED AFTER A FIRST CHUNK must not say nothing was sent: part of the frame is there.
    let errFile = scratch.appendingPathComponent("native-stderr.txt").path
    func deliverCapturing(peer: @escaping (pid_t) -> Bool) -> (rc: Int32, err: String, asked: Int) {
        let saved = dup(2)
        let target = open(errFile, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        dup2(target, 2)
        close(target)
        var calls = 0
        let rc = whileDraining {
            deliverClaudeNativeMessage(socket: path, session: UUID().uuidString, body: .text(String(repeating: "A", count: 60_000)),
                                       dryRun: false, peerAccepted: { calls += 1; return peer($0) })
        }.value
        dup2(saved, 2)
        close(saved)
        return (rc, (try? String(contentsOfFile: errFile, encoding: .utf8)) ?? "", calls)
    }
    var gone = 0
    let refusedLate = deliverCapturing(peer: { _ in gone += 1; return gone == 1 })
    check("a peer refused after the first chunk: still exit 4, and the text says part of the frame may have been written",
          refusedLate.rc == 4 && refusedLate.asked >= 2 && refusedLate.err.contains("Part of the frame may have been written")
              && !refusedLate.err.contains("Nothing was sent"))
    let refusedFirst = deliverCapturing(peer: { _ in false })
    check("CONTROL: a peer refused before any byte: exit 4 and the text says nothing was sent",
          refusedFirst.rc == 4 && refusedFirst.asked == 1 && refusedFirst.err.contains("Nothing was sent"))
    // THE DOCUMENT OF THE SAME TWO ENDINGS (`tally message claude --json`): once a byte is out, transport.state and
    // receipt must not say nothing was sent, and error must not contradict the sentence. The exit codes stay.
    func nativeJson(peer: ((pid_t) -> Bool)?, closeAfterFirstChunk: Bool = false) -> (rc: Int32, doc: [String: Any]?) {
        let captured = whileDraining(closeAfterFirstRead: closeAfterFirstChunk) {
            captureSendOutput {
                runNativeMessageAsJson(target: nil, provider: "claude") { trace in
                    deliverClaudeNativeMessage(socket: path, session: UUID().uuidString, body: .text(String(repeating: "A", count: 60_000)),
                                               dryRun: false, peerAccepted: peer, trace: trace)
                }
            }
        }.value
        let doc = (try? JSONSerialization.jsonObject(with: Data(captured.out.utf8))) as? [String: Any]
        return (captured.rc, doc)
    }
    func transportState(_ d: [String: Any]?) -> String? { (d?["transport"] as? [String: Any])?["state"] as? String }
    func receiptState(_ d: [String: Any]?) -> String? { (d?["receipt"] as? [String: Any])?["state"] as? String }
    var seen = 0
    let lateJson = nativeJson(peer: { _ in seen += 1; return seen == 1 })
    check("--json: a peer refused after the first chunk is sent and unconfirmed (written partial) with the sentence as its reason, exit 4 kept",
          lateJson.rc == 4 && transportState(lateJson.doc) == "unconfirmed-input" && receiptState(lateJson.doc) == "unconfirmed"
              && (lateJson.doc?["transport"] as? [String: Any])?["written"] as? String == "partial"
              && (lateJson.doc?["error"] as? [String: Any])?["message"] is String)
    let brokenJson = nativeJson(peer: nil, closeAfterFirstChunk: true)
    check("--json: a write that failed after the first chunk is sent and unconfirmed, exit 1 kept",
          brokenJson.rc == 1 && transportState(brokenJson.doc) == "unconfirmed-input" && receiptState(brokenJson.doc) == "unconfirmed"
              && (brokenJson.doc?["transport"] as? [String: Any])?["written"] as? String == "partial"
              && (brokenJson.doc?["error"] as? [String: Any])?["message"] is String)
    let firstJson = nativeJson(peer: { _ in false })
    check("--json CONTROL: a peer refused before any byte stays not_sent with a stale_target error, exit 4",
          firstJson.rc == 4 && transportState(firstJson.doc) == "not_sent" && receiptState(firstJson.doc) == "none"
              && (firstJson.doc?["error"] as? [String: Any])?["kind"] as? String == "stale_target")
    let wholeJson = nativeJson(peer: nil)
    check("--json CONTROL: a frame written whole is written-unconfirmed, written whole, receipt unconfirmed, no error, exit 0",
          wholeJson.rc == 0 && transportState(wholeJson.doc) == "written-unconfirmed"
              && (wholeJson.doc?["transport"] as? [String: Any])?["written"] as? String == "whole"
              && receiptState(wholeJson.doc) == "unconfirmed" && wholeJson.doc?["error"] is NSNull)
    let peerPin = SessionInputPin(FfiSendPin(requestId: "r", address: "t1", provider: "claude", supervisorPid: 1,
                                             supervisorStart: "s", childPid: 5, childStart: "S5",
                                             conversationId: "u", bindingId: "b", deadlineMs: 1))
    func peerAccepted(_ pid: pid_t, start: String) -> Bool {
        nativePinnedPeerAccepted(peerPin, conversation: "u", currentConversation: { "u" },
                                 start: { _ in start }, stale: { _ in nil })(pid)
    }
    check("the Rust decision: the peer must match the pinned child by pid and start time",
          peerAccepted(5, start: "S5") && !peerAccepted(5, start: "S6") && !peerAccepted(6, start: "S5"))

    // MARK: - SAMPLE 1: a Codex account change keeps the window's address

    let codexState = scratch.appendingPathComponent("codex-state")
    try? FileManager.default.createDirectory(at: codexState, withIntermediateDirectories: true)
    func codexWindow() -> SendAddressBinding? {
        publishSendAddress(pid: "5151", provider: "codex", checkout: repo, phase: "idle", childPid: 88,
                           conversationID: "t-1", dir: codexState, start: start)
    }
    let before3 = codexWindow()
    // The handoff: cleanup before exec, then the new image's own cleanup at start, then it publishes again.
    clearCodexSupervisorState(pid: "5151", dir: codexState, keepHandoffReceipt: true, keepSendAddress: true)
    clearCodexSupervisorState(pid: "5151", dir: codexState, keepSendAddress: true)
    check("a Codex window keeps its address through the exec of an account change",
          codexWindow()?.address == before3?.address)
    clearCodexSupervisorState(pid: "5151", dir: codexState)
    check("only a real exit removes it, and the next window gets a new one",
          readSendAddress(pid: "5151", dir: codexState, start: start) == nil
              && codexWindow()?.address != before3?.address)
}

/// A fixture's publish: the raw slot write WITHOUT the occupancy question, for tests that serve one line after
/// another at one address or stage two slots on purpose. The CLI itself publishes through `writeSessionInputExact`.
@discardableResult
func stageSessionInputRequest(_ request: SessionInputRequest, sessionKey: String, dir: URL,
                              now: Date = Date()) -> FfiSlotResult {
    guard let data = sessionInputData(request) else { return .failed }
    try? makeSessionInputDirectory(dir, log: sessionInputLog)
    return sendSlotEnqueue(dir: dir.path, kind: request.pin == nil ? .plain : .exact, supervisorKey: sessionKey,
                           bytes: data, nowMs: Int64(now.timeIntervalSince1970 * 1000),
                           maxAgeMs: Int64(sessionInputQueuedLife * 1000))
}
