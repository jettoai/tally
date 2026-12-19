import Darwin
import Foundation

// The five ways a pinned or addressed send could still reach the wrong place or lose a request
// (codex review of fd4c2b8): a resolved address whose pid now holds another window, a native frame
// into a cleared conversation, a request removed from the wrong slot, a stale pinned request that
// hid every plain line after an account change, and a stash typed before anyone asked whether the
// pin was still good. What counts as current is the Rust crate's decision
// (rust/crates/session-send/tests/request.rs); this asserts the Swift side asks at the right moments.

func runExactSendRaceChecks() {
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-exactrace-\(getpid())-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: scratch) }
    func fresh(_ name: String) -> URL {
        let dir = scratch.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    let repo = "/Users/a/workspace/repo"
    let nowMs = Int(Date().timeIntervalSince1970 * 1000)
    func pin(_ id: String, child: Int = 505) -> SessionInputPin {
        SessionInputPin(FfiSendPin(requestId: id, address: "t1", provider: "claude", supervisorPid: 4242,
                                   supervisorStart: "S4242", childPid: UInt32(child), childStart: "S\(child)",
                                   conversationId: "A", bindingId: "b", deadlineMs: Int64(nowMs + 900_000)))
    }

    // MARK: - 1. A --target is the window the roster listed, not whoever now holds the pid

    let state1 = fresh("state1")
    let me = String(getpid())
    guard let live = publishSendAddress(pid: me, provider: "claude", checkout: repo, phase: "idle",
                                        childPid: Int(getppid()), conversationID: "c1", dir: state1)
    else { fatalError("no address published") }
    func row(address: String, provider: String) -> SessionProjectCandidate {
        SessionProjectCandidate(pid: Int(getppid()), directory: repo, provider: provider, state: "idle",
                                address: address, supervisorPid: Int(getpid()),
                                supervisorStart: sendAddressStart(getpid()), bindingId: live.bindingID)
    }
    let replaced = resolveSessionTarget(SessionSendIntent(text: "hi", target: "t99"),
                                        sessions: [row(address: "t99", provider: "claude")],
                                        requiredProvider: "claude", dir: state1)
    if case .refused(let refusal) = replaced {
        check("a roster address whose pid now publishes another address is stale (exit 4), nothing queued",
              refusal.kind == .staleTarget && refusal.exitCode == 4 && refusal.message.contains("nothing was queued"))
    } else {
        check("a roster address whose pid now publishes another address is refused", false)
    }
    let reopened = resolveSessionTarget(SessionSendIntent(text: "hi", target: live.address),
                                        sessions: [row(address: live.address, provider: "codex")],
                                        requiredProvider: "codex", dir: state1)
    if case .refused(let refusal) = reopened {
        check("the same address under another provider is stale too", refusal.kind == .staleTarget && refusal.exitCode == 4)
    } else {
        check("the same address under another provider is refused", false)
    }
    let genuine = resolveSessionTarget(SessionSendIntent(text: "hi", target: live.address),
                                       sessions: [row(address: live.address, provider: "claude")],
                                       requiredProvider: "claude", dir: state1)
    if case .addressed(let spent, let reported) = genuine {
        check("CONTROL: the window the roster listed gets a pin, reported with that pin's binding",
              spent.pin?.address == live.address && reported?.bindingId == live.bindingID
                  && spent.pin?.bindingId == live.bindingID)
    } else {
        check("CONTROL: the window the roster listed resolves", false)
    }

    // A1: the window is replaced under the same supervisor pid after the roster listed it. Each field
    // the roster recorded is changed alone, for both selectors: exit 4, stale_target, nothing sent, and
    // nothing of the newcomer (`tzz8`, `NEWCOMER-B8`, standing for `t8`, `B8`) in what the caller is told.
    for (field, key, value) in [("address", "address", "tzz8"), ("provider", "provider", "codex"),
                                ("binding", "bindingId", "NEWCOMER-B8"), ("supervisor start", "supervisorStart", "S2")] {
        for byTarget in [true, false] {
            let dir = fresh("a1-\(field)-\(byTarget)")
            let fixture = resolverFixture(dir: dir, supervisor: 4_747, child: 4_748, checkout: repo)
            editSidecar(supervisor: 4_747, dir: dir, key: key, value: value)
            let asked = byTarget ? SessionSendIntent(text: "hi", target: fixture.row.address)
                                 : SessionSendIntent(text: "hi", project: repo)
            let label = "A1 \(byTarget ? "--target" : "--project") with only the \(field) changed"
            if case .refused(let refusal) = resolveSessionTarget(asked, sessions: [fixture.row], dir: dir) {
                let shown = captureSendOutput { printSendRefusal(refusal, transport: "type"); return 0 }.out
                let document = (try? JSONSerialization.jsonObject(with: Data(shown.utf8))) as? [String: Any]
                check("\(label): exit 4, error.kind stale_target, transport not_sent, and the newcomer is not named",
                      refusal.exitCode == 4 && refusal.kind == .staleTarget
                          && (document?["error"] as? [String: Any])?["kind"] as? String == "stale_target"
                          && (document?["transport"] as? [String: Any])?["state"] as? String == "not_sent"
                          && !shown.contains("tzz8") && !shown.contains("NEWCOMER-B8"))
            } else {
                check("\(label): refused as stale", false)
            }
            let slots = (try? FileManager.default.contentsOfDirectory(atPath: sessionInputDir.path))?
                .filter { $0.hasPrefix("4747") } ?? []
            check("\(label): no request slot was written", slots.isEmpty)
        }
    }

    // A1 for the two spellings that name a pid rather than a window: `--session <pid>` and the session this
    // command descends from (a trusted marker). They go through the same resolver, so the same four
    // changes are stale (4, nothing written), the control carries the handle's address and binding, a
    // supervisor that never claimed pins is unsupported (never sent to by its bare pid), and a send
    // reaches the supervisor the handle names.
    let pidLive = Int(getpid())
    for how in ["--session", "this session"] {
        func sessionAsked(_ dir: URL) -> (intent: SessionSendIntent, marker: SessionMarkerTrust) {
            markSupervisorLive(pid: String(pidLive), dir: dir)
            return how == "--session" ? (SessionSendIntent(text: "hi", session: String(pidLive)), .trusted(nil))
                                      : (SessionSendIntent(text: "hi"), .trusted(String(pidLive)))
        }
        for (field, key, value) in [("address", "address", "tzz8"), ("provider", "provider", "codex"),
                                    ("binding", "bindingId", "NEWCOMER-B8"), ("supervisor start", "supervisorStart", "S2")] {
            let dir = fresh("a1s-\(how)-\(field)")
            let fixture = resolverFixture(dir: dir, supervisor: pidLive, child: pidLive + 1, checkout: repo)
            editSidecar(supervisor: pidLive, dir: dir, key: key, value: value)
            let (asked, marker) = sessionAsked(dir)
            let label = "A1 \(how) with only the \(field) changed"
            if case .refused(let refusal) = resolveSessionWindow(asked, marker: marker, sessions: [fixture.row], dir: dir) {
                check("\(label): exit 4, stale_target, and the newcomer is not named",
                      refusal.exitCode == 4 && refusal.kind == .staleTarget
                          && !refusal.message.contains("tzz8") && !refusal.message.contains("NEWCOMER-B8"))
            } else {
                check("\(label): refused as stale", false)
            }
        }
        let dir = fresh("a1s-control-\(how)")
        let fixture = resolverFixture(dir: dir, supervisor: pidLive, child: pidLive + 1, checkout: repo)
        let (asked, marker) = sessionAsked(dir)
        if case .addressed(let spent, let reported) = resolveSessionWindow(asked, marker: marker, sessions: [fixture.row], dir: dir) {
            check("CONTROL \(how): the window resolves, and its address, binding, pin and supervisor all come from the handle",
                  reported?.address == fixture.binding.address && reported?.bindingId == fixture.binding.bindingID
                      && spent.pin?.address == fixture.binding.address && spent.pin?.bindingId == fixture.binding.bindingID
                      && spent.window?.handle.supervisorPid() == UInt32(pidLive) && spent.session == String(pidLive))
            check("CONTROL \(how): a send to it names that handle's supervisor without looking the pid up again",
                  addressedSessionKey(spent, marker: .trusted(nil), stateDir: dir) == .session(String(pidLive)))
        } else {
            check("CONTROL \(how): the window resolves", false)
        }
        let oldDir = fresh("a1s-old-\(how)")
        let old = resolverFixture(dir: oldDir, supervisor: pidLive, child: pidLive + 1, checkout: repo, exact: false)
        let (oldAsked, oldMarker) = sessionAsked(oldDir)
        if case .refused(let refusal) = resolveSessionWindow(oldAsked, marker: oldMarker, sessions: [old.row], dir: oldDir) {
            check("\(how) at a supervisor that never claimed pins is unsupported_transport, not a bare-pid send",
                  refusal.kind == .unsupportedTransport)
        } else {
            check("\(how) at a supervisor that never claimed pins is refused", false)
        }
        let strayDir = fresh("a1s-none-\(how)")
        let stray = resolverFixture(dir: strayDir, supervisor: pidLive, child: pidLive + 1, checkout: repo)
        let (strayAsked, strayMarker) = sessionAsked(strayDir)
        var unlisted = stray.row
        unlisted.supervisorPid = pidLive + 5
        if case .refused(let refusal) = resolveSessionWindow(strayAsked, marker: strayMarker, sessions: [unlisted], dir: strayDir) {
            check("\(how) at a supervisor the roster does not list is refused, not sent to by its pid",
                  refusal.kind == .targetUnavailable)
        } else {
            check("\(how) at a supervisor the roster does not list is refused", false)
        }
    }

    // MARK: - 2. A native frame names the conversation the pin was made for

    let socketPath = "/tmp/tally-race-\(getpid()).sock"
    unlink(socketPath)
    let server = socket(AF_UNIX, SOCK_STREAM, 0)
    var sockAddress = sockaddr_un()
    sockAddress.sun_family = sa_family_t(AF_UNIX)
    sockAddress.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    socketPath.withCString { source in
        withUnsafeMutableBytes(of: &sockAddress.sun_path) {
            $0.copyBytes(from: UnsafeRawBufferPointer(start: source, count: socketPath.utf8.count + 1))
        }
    }
    let bound = withUnsafePointer(to: &sockAddress) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    check("the race listener is up", bound == 0 && listen(server, 4) == 0)
    defer { close(server); unlink(socketPath) }
    func received() -> Data {
        // A listener nobody connected to is an empty read after 3 s, never a hang (a refused send must fail the check, not stall the suite).
        var waiting = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
        guard poll(&waiting, 1, 3000) > 0 else { return Data() }
        let connection = accept(server, nil, nil)
        guard connection >= 0 else { return Data() }
        defer { close(connection) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = read(connection, &buffer, buffer.count)
        return count > 0 ? Data(buffer[0..<count]) : Data()
    }
    let uuidA = UUID().uuidString, uuidB = UUID().uuidString
    let nativePin = SessionInputPin(FfiSendPin(requestId: "n", address: "t1", provider: "claude", supervisorPid: 1,
                                               supervisorStart: "s", childPid: UInt32(getpid()), childStart: "S",
                                               conversationId: uuidA, bindingId: "b", deadlineMs: 1))
    func send(currentConversation: @escaping () -> String?, stale: @escaping (SessionInputPin) -> String? = { _ in nil }) -> Int32 {
        deliverClaudeNativeMessage(
            socket: socketPath, session: uuidA, body: .text("hi"), dryRun: false,
            peerAccepted: nativePinnedPeerAccepted(nativePin, conversation: uuidA, currentConversation: currentConversation,
                                                   start: { _ in "S" }, stale: stale))
    }
    let cleared = captureSendOutput { send(currentConversation: { uuidB }) }
    check("a /clear between the lookup and the first byte: exit 4 and the listener reads nothing",
          cleared.rc == 4 && received().isEmpty)
    let pinMoved = captureSendOutput { send(currentConversation: { uuidA }, stale: { _ in "moved" }) }
    check("a pin that went stale between the lookup and the first byte writes nothing either",
          pinMoved.rc == 4 && received().isEmpty)
    let delivered = captureSendOutput { send(currentConversation: { uuidA }) }
    let frame = (try? JSONSerialization.jsonObject(with: received())) as? [String: Any]
    check("CONTROL: an unchanged conversation gets exactly one frame naming it",
          delivered.rc == 0 && frame?["session_id"] as? String == uuidA)

    // MARK: - 2b. A2a: the frame names the conversation the window held when it was chosen

    func nothingConnected() -> Bool {
        var probe = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
        return poll(&probe, 1, 150) == 0
    }
    // The closures below answer in the shape the inventory used to (socket and UUID, or nothing); this says what nothing means.
    func observed(_ address: @escaping (String) -> (socket: String, session: String)?,
                  missing: FfiNativeMissing = .conversation) -> (String) -> FfiNativeObserved {
        { key in address(key).map { .address(socket: $0.socket, session: $0.session) } ?? .missing(missing: missing) }
    }
    func deliver(address: @escaping (String) -> (socket: String, session: String)?,
                 start: @escaping (pid_t) -> String? = { _ in "S" }) -> (rc: Int32, out: String) {
        let run = captureSendOutput {
            deliverNativeToChosenWindow(pin: nativePin, conversation: uuidA, sessionKey: "1", body: .text("hi"),
                                        dryRun: false, address: observed(address), stale: { _ in nil }, start: start)
        }
        return (run.rc, run.out)
    }
    let beforeWiring = deliver(address: { _ in (socketPath, uuidB) })
    check("A2a: a /clear before the connection is made: exit 4 (stale_target) and nothing connected at all",
          beforeWiring.rc == 4 && nothingConnected())
    var lookups = 0
    let afterWiring = deliver(address: { _ in
        lookups += 1
        return (socketPath, lookups == 1 ? uuidA : uuidB)
    })
    check("A2a: a /clear after the connection stands: exit 4 and the listener read 0 bytes",
          afterWiring.rc == 4 && received().isEmpty)
    let otherStart = deliver(address: { _ in (socketPath, uuidA) }, start: { _ in "NOT-THE-PINNED-START" })
    check("A2a: the same pid with another start time is not the pinned child: exit 4 and 0 bytes",
          otherStart.rc == 4 && received().isEmpty)
    let sameWindow = deliver(address: { _ in (socketPath, uuidA) })
    let sameFrame = (try? JSONSerialization.jsonObject(with: received())) as? [String: Any]
    check("A2a CONTROL: the unchanged window gets exactly one frame whose session_id is the chosen conversation",
          sameWindow.rc == 0 && sameFrame?["session_id"] as? String == uuidA
              && sameWindow.out.contains("\"state\":\"written-unconfirmed\""))

    // MARK: - 2c. N01 to N03: what the chosen window is told before anything connects, as (sentence, kind, exit code)

    func refusedBefore(pin: SessionInputPin?, conversation: String?, address: @escaping (String) -> (socket: String, session: String)?,
                       missing: FfiNativeMissing = .conversation,
                       stale: @escaping (SessionInputPin) -> String? = { _ in nil }, dryRun: Bool = false)
        -> (rc: Int32, said: [String], kind: FfiSendError?, out: String) {
        let trace = NativeWriteTrace()
        let run = captureSendOutput {
            deliverNativeToChosenWindow(pin: pin, conversation: conversation, sessionKey: "70324", body: .text("hi"),
                                        dryRun: dryRun, trace: dryRun ? nil : trace, address: observed(address, missing: missing), stale: stale, start: { _ in "S" })
        }
        // `kind` is the one the refusal recorded where it was decided: what the --json document reports.
        return (run.rc, run.warnings, refusedKind(trace.end), run.out)
    }
    var looked = 0
    let n01 = refusedBefore(pin: nativePin, conversation: uuidA, address: { _ in looked += 1; return (socketPath, uuidA) },
                            stale: { _ in "moved" })
    check("N01: a stale pin is exit 4, stale_target, said with its own reason, and the inventory is not read",
          n01.rc == 4 && n01.kind == .staleTarget && looked == 0
              && n01.said == ["stale: moved, so nothing was sent and it was not sent anywhere else"])
    check("N01: …and its kind is said where it is decided", n01.kind == .staleTarget)
    let n02 = refusedBefore(pin: nativePin, conversation: uuidA, address: { _ in nil })
    check("N02: a window with no bound conversation is exit 3, target_unavailable, and names the missing half",
          n02.rc == 3 && n02.kind == .targetUnavailable
              && n02.said == ["Session 70324 has no verified conversation UUID bound to its Claude native socket. Nothing was sent. Run tally session list to see the window's state."])
    let n02Socket = refusedBefore(pin: nativePin, conversation: uuidA, address: { _ in nil }, missing: .socket)
    check("N02: a window with no verified socket is exit 3, names the socket, and no longer suggests tally type",
          n02Socket.rc == 3 && n02Socket.kind == .targetUnavailable
              && n02Socket.said == ["Session 70324 has no verified Claude native socket. Nothing was sent. Run tally session list to see the window's state."]
              && !(n02Socket.said.first ?? "").contains("tally type"))
    check("N02: …and its kind is said where it is decided", n02.kind == .targetUnavailable)
    let changed = "stale: the window's conversation changed since the address was resolved, so nothing was sent and it was not sent anywhere else"
    let pinnedOther = SessionInputPin(FfiSendPin(requestId: "n", address: "t1", provider: "claude", supervisorPid: 1,
                                                 supervisorStart: "s", childPid: UInt32(getpid()), childStart: "S",
                                                 conversationId: uuidB, bindingId: "b", deadlineMs: 1))
    let pinnedNone = SessionInputPin(FfiSendPin(requestId: "n", address: "t1", provider: "claude", supervisorPid: 1,
                                                supervisorStart: "s", childPid: UInt32(getpid()), childStart: "S",
                                                conversationId: nil, bindingId: "b", deadlineMs: 1))
    for (label, pin, chosen, seen) in [("the window held no conversation when it was chosen", nativePin, nil, uuidA),
                                       ("the inventory names another conversation now", nativePin, uuidA, uuidB),
                                       ("the pin recorded another conversation", pinnedOther, uuidA, uuidA),
                                       ("the pin recorded none", pinnedNone, uuidA, uuidA)] as [(String, SessionInputPin, String?, String)] {
        let n03 = refusedBefore(pin: pin, conversation: chosen, address: { _ in (socketPath, seen) })
        check("N03: \(label): exit 4, stale_target, the conversation sentence",
              n03.rc == 4 && n03.kind == .staleTarget && n03.said == [changed])
        check("N03: \(label): …and its kind is said where it is decided", n03.kind == .staleTarget)
    }
    let unpinned = refusedBefore(pin: nil, conversation: uuidA, address: { _ in (socketPath, uuidB) }, dryRun: true)
    check("N03 CONTROL: without a pin the frame still names the conversation the window was chosen with, not the newer one",
          unpinned.rc == 0 && unpinned.said.isEmpty && unpinned.out.contains("\"session\":\"\(uuidA)\""))

    // P2 of 2b126bf: a monitoring-only Codex window named by its supervisor pid for `tally message claude` is a
    // provider mismatch in the document too, as it is when it is named by its short address. A damaged
    // registration is the monitoring-only case that needs no running Codex (sessionsendchecks.swift).
    let monitoredDir = fresh("monitored")
    try? Data("broken".utf8).write(to: monitoredDir.appendingPathComponent(String(getpid()) + SessionMonitoring.suffix))
    let monitoredIntent = SessionSendIntent(text: "", session: String(getpid()), json: true)
    let monitored = captureSendOutput {
        runNativeMessageAsJson(target: nil, provider: "claude") { trace in
            deliverAddressedMessage(MessageAddressRequest(provider: "claude", intent: monitoredIntent, body: .text("hi"), dryRun: true),
                                    intent: monitoredIntent, provider: "claude", trace: trace, dir: monitoredDir)
        }
    }
    check("P2: a monitoring-only Codex window named by pid for tally message claude is exit 3, provider_mismatch, not_sent",
          monitored.rc == 3 && monitored.out.contains("\"kind\":\"provider_mismatch\"") && monitored.out.contains("\"state\":\"not_sent\"")
              && monitored.out.contains("session \(getpid()) identifies a Codex window. tally message claude sends to Claude windows. Nothing was sent. To reach this window, run tally session list and use its REACH selector with tally message codex"))

    // …and the same for a Codex window that does take direct sends, which only the second provider check tells from a Claude one.
    let sleeper = Process()
    sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
    sleeper.arguments = ["30"]
    try? sleeper.run()
    defer { sleeper.terminate(); sleeper.waitUntilExit() }
    let directDir = fresh("direct")
    let supervisorGeneration = SessionMonitoring.generation(getpid())!
    var directCodex = SessionMonitoring(provider: "codex", supervisorPID: getpid(), supervisorStart: supervisorGeneration,
                                        childPID: sleeper.processIdentifier,
                                        childStart: SessionMonitoring.generation(sleeper.processIdentifier),
                                        inputTTY: "/dev/ttys001", nonce: "mismatch-by-pid", home: "/tmp/codex")
    try? directCodex.write(dir: directDir)
    try? (SessionMonitoring.presencePrefix + String(supervisorGeneration)).write(
        to: directDir.appendingPathComponent(String(getpid())), atomically: true, encoding: .utf8)
    let direct = captureSendOutput {
        runNativeMessageAsJson(target: nil, provider: "claude") { trace in
            deliverAddressedMessage(MessageAddressRequest(provider: "claude", intent: monitoredIntent, body: .text("hi"), dryRun: true),
                                    intent: monitoredIntent, provider: "claude", trace: trace, dir: directDir)
        }
    }
    check("P2: a Codex window that takes direct sends, named by pid for tally message claude, is exit 3, provider_mismatch, not_sent",
          namedSession(String(getpid()), dir: directDir) == .session(String(getpid()))
              && direct.rc == 3 && direct.out.contains("\"kind\":\"provider_mismatch\"") && direct.out.contains("\"state\":\"not_sent\"")
              && direct.out.contains("session \(getpid()) identifies a Codex window. tally message claude sends to Claude windows. Nothing was sent."))

    // MARK: - 3. Removing a request removes the one that was read, from the slot it was read in

    let queue3 = fresh("queue3")
    let plain = SessionInputRequest(epoch: nowMs, text: "plain", waitSeconds: 6)
    let exact = SessionInputRequest(epoch: nowMs + 1, text: "exact", waitSeconds: 6, pin: pin("req-1"))
    try? writeSessionInputRequest(plain, sessionKey: "4242", dir: queue3)
    var input3 = SessionInputState(sessionKey: "4242", servedEpoch: 0, dir: queue3)
    var exactBytes: Data?
    _ = applySessionInput(&input3, session: .idle, quiet: .quiet, turnEnded: { true }, keyboardIdle: true,
                          relaunchPlanned: false, draftSuspected: false, waitingOnPerson: false,
                          dir: queue3, log: scratch.appendingPathComponent("input3.log"), now: Date(),
                          inject: { _, _ in
        // A pinned sender publishes into the other slot while the plain line is being typed.
        stageSessionInputRequest(exact, sessionKey: "4242", dir: queue3)
        exactBytes = try? Data(contentsOf: sessionInputSlotFile(.exact, sessionKey: "4242", dir: queue3))
        return .done
    })
    check("serving a plain line removes the plain file and leaves the pinned request published meanwhile",
          exactBytes != nil && input3.servedEpoch == plain.epoch
              && !FileManager.default.fileExists(atPath: sessionInputFile(sessionKey: "4242", dir: queue3).path)
              && (try? Data(contentsOf: sessionInputSlotFile(.exact, sessionKey: "4242", dir: queue3))) == exactBytes)
    let queue3b = fresh("queue3b")
    try? writeSessionInputRequest(plain, sessionKey: "4242", dir: queue3b)
    stageSessionInputRequest(exact, sessionKey: "4242", dir: queue3b)
    let before3b = try? Data(contentsOf: sessionInputSlotFile(.exact, sessionKey: "4242", dir: queue3b))
    check("--no-queue withdrawal of the plain line is true once, false again, and never touches the pinned slot",
          sessionInputWithdraw(sessionKey: "4242", request: plain, dir: queue3b)
              && !sessionInputWithdraw(sessionKey: "4242", request: plain, dir: queue3b)
              && (try? Data(contentsOf: sessionInputSlotFile(.exact, sessionKey: "4242", dir: queue3b))) == before3b)
    let other = SessionInputRequest(epoch: exact.epoch, text: "exact", waitSeconds: 6, pin: pin("req-2"))
    check("a pinned slot now holding another requestId is not withdrawn by the first caller",
          !sessionInputWithdraw(sessionKey: "4242", request: other, dir: queue3b)
              && (try? Data(contentsOf: sessionInputSlotFile(.exact, sessionKey: "4242", dir: queue3b))) == before3b
              && sessionInputWithdraw(sessionKey: "4242", request: exact, dir: queue3b))

    // MARK: - 4. A stale pinned request left over a handoff is retired, and the plain resume line is typed once

    for (label, ageSeconds) in [("a request older than its deadline", 1_000), ("a live request with a newer epoch than the resume line", 0)] {
        let state4 = fresh("state4-\(ageSeconds)"), queue4 = fresh("queue4-\(ageSeconds)")
        let log4 = scratch.appendingPathComponent("input4-\(ageSeconds).log")
        let start: (pid_t) -> String? = { "S\($0)" }
        publishSendAddress(pid: "4242", provider: "codex", checkout: repo, phase: "idle", childPid: 505,
                           conversationID: "A", dir: state4, start: start)
        let old = exactPin(supervisorPid: 4242, dir: state4,
                           now: Date().addingTimeInterval(-Double(ageSeconds)), start: start)!
        // The handoff: the same supervisor pid, a new child.
        publishSendAddress(pid: "4242", provider: "codex", checkout: repo, phase: "idle", childPid: 506,
                           conversationID: "A", dir: state4, start: start)
        let epoch = nowMs - ageSeconds * 1000
        let stale = SessionInputRequest(epoch: ageSeconds == 0 ? nowMs + 10 : epoch, text: "stale", waitSeconds: 6, pin: old)
        _ = try? writeSessionInputExact(stale, sessionKey: "4242", dir: queue4,
                                        now: Date(timeIntervalSince1970: Double(stale.epoch) / 1000))
        // The new image seeds its state, THEN queues its resume line.
        var input = SessionInputState(sessionKey: "4242", dir: queue4)
        let resume = SessionInputRequest(epoch: nowMs, text: "continue")
        try? writeSessionInputRequest(resume, sessionKey: "4242", dir: queue4)
        var typed: [String] = []
        func tick(at now: Date) {
            _ = applySessionInput(&input, session: .idle, quiet: .quiet, turnEnded: { true }, keyboardIdle: true,
                                  relaunchPlanned: false, draftSuspected: false, waitingOnPerson: false,
                                  exact: { exactPinStale($0, dir: state4, start: start) },
                                  injectExact: { text, _, _ in typed.append(text); return .done },
                                  dir: queue4, log: log4, now: now,
                                  inject: { text, _ in typed.append(text); return .done })
        }
        let t0 = Date(timeIntervalSince1970: Double(nowMs) / 1000)
        tick(at: t0)
        let answer = readSessionInputResult(sessionKey: "4242", dir: queue4)
        check("\(label): the first tick types nothing, answers the ORIGINAL epoch stale-target and clears the pinned file",
              typed.isEmpty && answer?.outcome == "stale-target" && answer?.epoch == stale.epoch
                  && answer.map(sessionInputExitCode) == 4
                  && !FileManager.default.fileExists(atPath: sessionInputSlotFile(.exact, sessionKey: "4242", dir: queue4).path)
                  && readSessionInputRequest(sessionKey: "4242", dir: queue4) == resume)
        tick(at: t0.addingTimeInterval(1))
        if ageSeconds == 0 {
            check("\(label): while that answer is somebody's to collect the resume line waits and does not overwrite it",
                  typed.isEmpty && readSessionInputResult(sessionKey: "4242", dir: queue4)?.epoch == stale.epoch)
            clearSessionInputResult(sessionKey: "4242", dir: queue4)
        }
        tick(at: t0.addingTimeInterval(2))
        tick(at: t0.addingTimeInterval(3))
        check("\(label): once the answer is collected or expired the resume line is typed exactly once",
              typed == ["continue"] && readSessionInputRequest(sessionKey: "4242", dir: queue4) == nil)
    }
    let queue4b = fresh("queue4b")
    let leftover = SessionInputRequest(epoch: nowMs, text: "old", waitSeconds: 6, pin: pin("req-3"))
    _ = try? writeSessionInputExact(leftover, sessionKey: "9", dir: queue4b)
    check("a new image's state ignores the pinned slot when it seeds the plain stamp",
          SessionInputState(sessionKey: "9", dir: queue4b).servedEpoch == 0)

    // MARK: - 5. Claude asks about the pin before the first byte, not only before Return

    let plan = sessionInputInjectionPlan(text: "hello", draft: SessionInputDraftGuard(suspected: false, touching: true),
                                         gap: 0, pause: 0)
    var pushed: [UInt8] = []
    var asked = 0
    let expired = runSessionInputPlan(plan, sink: TtyInjectSink(push: { pushed.append($0); return true },
                                                                bound: { asked += 1; return false }),
                                      permit: unrequestedWritePermit(), sleep: { _ in })
    check("a pin gone before the first key: stale, nothing pushed, asked once",
          expired == .stale && pushed.isEmpty && asked == 1)
    pushed = []
    asked = 0
    let late = runSessionInputPlan(plan, sink: TtyInjectSink(push: { pushed.append($0); return true },
                                                             bound: { asked += 1; return asked == 1 }),
                                   permit: unrequestedWritePermit(), sleep: { _ in })
    check("a pin gone after the stash and paste: uncertain, and the Return is never pressed",
          late == .uncertain(.partial) && !pushed.isEmpty && !pushed.contains(sessionInputReturnByte))
    pushed = []
    check("CONTROL: a pin that stays good gets its Return last",
          runSessionInputPlan(plan, sink: TtyInjectSink(push: { pushed.append($0); return true }),
                              permit: unrequestedWritePermit(), sleep: { _ in }) == .done
              && pushed.last == sessionInputReturnByte)
    let queue5 = fresh("queue5"), log5 = scratch.appendingPathComponent("input5.log")
    let line = SessionInputRequest(epoch: nowMs, text: "hello", waitSeconds: 6, pin: pin("req-5"))
    _ = try? writeSessionInputExact(line, sessionKey: "4242", dir: queue5)
    var input5 = SessionInputState(sessionKey: "4242", servedEpoch: 0, dir: queue5)
    _ = applySessionInput(&input5, session: .idle, quiet: .quiet, turnEnded: { true }, keyboardIdle: true,
                          relaunchPlanned: false, draftSuspected: false, waitingOnPerson: false,
                          exact: { _ in nil }, injectExact: { _, _, _ in .stale }, dir: queue5, log: log5, now: Date())
    let result5 = readSessionInputResult(sessionKey: "4242", dir: queue5)
    check("a zero-key stale is answered stale-target (exit 4) and leaves no draft-stashed line",
          result5?.outcome == "stale-target" && result5.map(sessionInputExitCode) == 4
              && !((try? String(contentsOf: log5, encoding: .utf8)) ?? "").contains("draft-stashed"))

    // MARK: - 6. Every byte asks the permit before it is written (the per-byte cases: writepermitchecks.swift)

    // The tick, end to end (A5 and W6): the permit is granted while 60 ms are left, the deadline passes before
    // the first byte, and not one byte is written; the answer is refused-expired and nothing is left queued.
    let queue6 = fresh("queue6"), log6 = scratch.appendingPathComponent("input6.log")
    let t6 = Int64(Date().timeIntervalSince1970 * 1000)
    let late6 = SessionInputRequest(epoch: Int(t6), text: "hello", waitSeconds: 6, pin: pin("req-6"), deadlineMs: t6 + 60)
    _ = try? writeSessionInputExact(late6, sessionKey: "4242", dir: queue6)
    var input6 = SessionInputState(sessionKey: "4242", servedEpoch: 0, dir: queue6)
    let gate6 = SessionWritePermitBox()
    var pushed6: [UInt8] = []
    var entered6 = 0
    _ = applySessionInput(&input6, session: .idle, quiet: .quiet, turnEnded: { true }, keyboardIdle: true,
                          relaunchPlanned: false, draftSuspected: false, waitingOnPerson: false,
                          exact: { _ in nil },
                          injectExact: { text, draft, current in
        entered6 += 1
        usleep(150_000)
        return withoutActuallyEscaping(current) { bound in
            runSessionInputPlan(sessionInputInjectionPlan(text: text, draft: draft, gap: 0, pause: 0),
                                sink: TtyInjectSink(push: { pushed6.append($0); return true }, bound: bound),
                                permit: gate6.permit!, sleep: { _ in })
        }
    }, gate: gate6, dir: queue6, log: log6, now: Date())
    let answer6 = readSessionInputExactResult(sessionKey: "4242", request: late6, dir: queue6)
    check("a line whose deadline passes after begin_write and before the first byte writes nothing: refused-expired, spy bytes = []",
          entered6 == 1 && pushed6.isEmpty && answer6?.outcome == "refused-expired"
              && !FileManager.default.fileExists(atPath: sessionInputSlotFile(.exact, sessionKey: "4242", dir: queue6).path))
    let queue6b = fresh("queue6b")
    let t6b = Int64(Date().timeIntervalSince1970 * 1000)
    let past6 = SessionInputRequest(epoch: Int(t6b), text: "hello", waitSeconds: 6, pin: pin("req-6b"), deadlineMs: t6b - 1)
    _ = try? writeSessionInputExact(past6, sessionKey: "4242", dir: queue6b)
    var input6b = SessionInputState(sessionKey: "4242", servedEpoch: 0, dir: queue6b)
    var entered6b = 0
    _ = applySessionInput(&input6b, session: .idle, quiet: .quiet, turnEnded: { true }, keyboardIdle: true,
                          relaunchPlanned: false, draftSuspected: false, waitingOnPerson: false,
                          exact: { _ in nil }, injectExact: { _, _, _ in entered6b += 1; return .done },
                          dir: queue6b, log: log6, now: Date())
    check("a line already past its deadline is refused-expired before any writer is entered",
          entered6b == 0 && readSessionInputExactResult(sessionKey: "4242", request: past6, dir: queue6b)?.outcome == "refused-expired")

    // The answer says whether the terminal may hold bytes of this request (`writeMayHaveOccurred`): true when the
    // permit had a syscall accepted and the line did not end clean, and absent when nothing was written.
    func tickAnswer(_ name: String, bound: @escaping (Int) -> Bool = { _ in true }, push: @escaping (Int) -> Bool = { _ in true },
                    confirm: @escaping () -> Bool = { true }) -> (answer: SessionInputResult?, key: Bool?, present: Bool, log: String) {
        let dir = fresh(name), log = scratch.appendingPathComponent("input-\(name).log")
        let at = Int64(Date().timeIntervalSince1970 * 1000)
        let request = SessionInputRequest(epoch: Int(at), text: "hello", waitSeconds: 6, pin: pin("req-\(name)"))
        _ = try? writeSessionInputExact(request, sessionKey: "4242", dir: dir)
        var state = SessionInputState(sessionKey: "4242", servedEpoch: 0, dir: dir)
        let gate = SessionWritePermitBox()
        var asked = 0, pushes = 0
        _ = applySessionInput(&state, session: .idle, quiet: .quiet, turnEnded: { true }, keyboardIdle: true,
                              relaunchPlanned: false, draftSuspected: false, waitingOnPerson: false,
                              confirmInput: confirm,
                              exact: { _ in nil },
                              injectExact: { text, draft, _ in
            runSessionInputPlan(sessionInputInjectionPlan(text: text, draft: draft, gap: 0, pause: 0),
                                sink: TtyInjectSink(push: { _ in pushes += 1; return push(pushes) }, bound: { asked += 1; return bound(asked) }),
                                permit: gate.permit!, sleep: { _ in })
        }, gate: gate, dir: dir, log: log, now: Date())
        let answer = readSessionInputExactResult(sessionKey: "4242", request: request, dir: dir)
        let json = answer.flatMap { sessionInputData($0) }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return (answer, json?["writeMayHaveOccurred"] as? Bool, json?["writeMayHaveOccurred"] != nil,
                (try? String(contentsOf: log, encoding: .utf8)) ?? "")
    }
    let midway = tickAnswer("may-write-uncertain", bound: { $0 == 1 })
    check("an uncertain line the permit had bytes accepted for says writeMayHaveOccurred: true",
          midway.answer?.outcome == "unconfirmed-input" && midway.answer?.writeMayHaveOccurred == true && midway.key == true)
    let refusedLater = tickAnswer("may-write-failed", push: { $0 == 1 })
    check("a line the terminal refused after its first byte says failed-tty and writeMayHaveOccurred: true",
          refusedLater.answer?.outcome == "failed-tty" && refusedLater.answer?.writeMayHaveOccurred == true && refusedLater.key == true)
    let unconfirmed = tickAnswer("may-write-unconfirmed", confirm: { false })
    check("a line written whole whose native prompt never confirmed says unconfirmed-input and writeMayHaveOccurred: true",
          unconfirmed.answer?.outcome == "unconfirmed-input" && unconfirmed.answer?.writeMayHaveOccurred == true && unconfirmed.key == true)
    let confirmed = tickAnswer("may-write-confirmed")
    check("CONTROL: the same line confirmed is submitted and carries no writeMayHaveOccurred key",
          confirmed.answer?.outcome == "submitted" && confirmed.answer?.writeMayHaveOccurred == nil && !confirmed.present)
    let beforeFirst = tickAnswer("may-write-stale", bound: { _ in false })
    check("a line refused before its first byte leaves no writeMayHaveOccurred key in the answer",
          beforeFirst.answer?.outcome == "stale-target" && beforeFirst.answer?.writeMayHaveOccurred == nil && !beforeFirst.present)

    // THE WRITE STATE RIDES ON THE ANSWER (B-5936 pack B): the answer carries the permit's own state, and
    // input.log says what an undelivered line left. These are the four rows of the c017fe25 review summary
    // that Swift used to read from a counter: Codex written whole and never confirmed, a terminal that refused
    // after the first byte, an uncertain line, and the unconfirmed contrast.
    check("written: a line cut after its first byte says partial, and so does its log line",
          midway.answer?.written == "partial" && midway.log.contains(" wrote=partial ")
              && refusedLater.answer?.written == "partial" && refusedLater.log.contains(" wrote=partial "))
    check("written: Codex's line written whole and never confirmed says whole, in the answer and the log",
          unconfirmed.answer?.written == "whole" && unconfirmed.log.contains(" wrote=whole "))
    check("written CONTROL: a delivered line says whole in the answer and leaves the old log shape; one refused before its first byte says nothing",
          confirmed.answer?.written == "whole" && !confirmed.log.contains("wrote=")
              && beforeFirst.answer?.written == "nothing" && !beforeFirst.log.contains("wrote="))
    check("written: failed-tty after the first byte carries the permit's state, not a pressed count",
          refusedLater.answer?.outcome == "failed-tty" && refusedLater.answer?.writeMayHaveOccurred == true
              && refusedLater.answer?.written == "partial")

    // A MODEL PICK HAS NO `begin_write` PERMIT, yet it typed `/model`: its own written state must keep the
    // answer from being read as a withdrawn request (`claim.report(wrote:)`), and must reach the log.
    func pickAnswer(_ name: String, written: FfiWriteState, withdraw: Bool)
        -> (answer: SessionInputResult?, log: String) {
        let dir = fresh(name), log = scratch.appendingPathComponent("input-\(name).log")
        let at = Int(Date().timeIntervalSince1970 * 1000)
        try? writeSessionInputRequest(SessionInputRequest(epoch: at, text: "/model", waitSeconds: 6,
                                                          intent: sessionModelRequestIntent, composerOnly: true,
                                                          model: "opus"), sessionKey: "4242", dir: dir)
        var state = SessionInputState(sessionKey: "4242", servedEpoch: 0, dir: dir)
        _ = applySessionInput(&state, session: .idle, quiet: .quiet, turnEnded: { true }, turnSettled: { true },
                              keyboardIdle: true, relaunchPlanned: false, draftSuspected: false,
                              waitingOnPerson: false, composerOnlyDialog: false,
                              dir: dir, log: log, now: Date(), pickModel: { _, _ in
            if withdraw, let slot = readSessionInputSlot(sessionKey: "4242", dir: dir) { removeSessionInputRequest(slot, dir: dir) }
            return SessionModelPickOutcome(outcome: .refusedModelScreen, detail: "the menu did not redraw after a key",
                                           typed: true, written: written)
        })
        return (readSessionInputResult(sessionKey: "4242", dir: dir),
                (try? String(contentsOf: log, encoding: .utf8)) ?? "")
    }
    let cutPick = pickAnswer("pick-partial", written: .partial, withdraw: false)
    check("written: a model pick that left a key cut half-way answers partial, writeMayHaveOccurred, and wrote=partial in the log",
          cutPick.answer?.outcome == "refused-model-screen" && cutPick.answer?.written == "partial"
              && cutPick.answer?.writeMayHaveOccurred == true
              && cutPick.log.contains("input=refused-model-screen wrote=partial "))
    let withdrawnPick = pickAnswer("pick-withdrawn", written: .whole, withdraw: true)
    check("written: a pick that typed /model and then lost its request file still publishes its answer (not a withdrawn line)",
          withdrawnPick.answer?.outcome == "refused-model-screen" && withdrawnPick.answer?.written == "whole")
    let cleanPick = pickAnswer("pick-nothing", written: .nothing, withdraw: false)
    check("written CONTROL: a pick that wrote nothing leaves no writeMayHaveOccurred and the old log shape",
          cleanPick.answer?.written == "nothing" && cleanPick.answer?.writeMayHaveOccurred == nil
              && !cleanPick.log.contains("wrote="))

    // A pinned line's answer lives under its own id: a plain answer written afterwards leaves it alone (A4).
    let queue7 = fresh("queue7"), log7 = scratch.appendingPathComponent("input7.log")
    let one = SessionInputRequest(epoch: nowMs, text: "one", waitSeconds: 6, pin: pin("req-7a"))
    _ = try? writeSessionInputExact(one, sessionKey: "4242", dir: queue7)
    var input7 = SessionInputState(sessionKey: "4242", servedEpoch: 0, dir: queue7)
    _ = applySessionInput(&input7, session: .idle, quiet: .quiet, turnEnded: { true }, keyboardIdle: true,
                          relaunchPlanned: false, draftSuspected: false, waitingOnPerson: false,
                          exact: { _ in nil }, injectExact: { _, _, _ in .done }, dir: queue7, log: log7, now: Date())
    let before7 = readSessionInputExactResult(sessionKey: "4242", request: one, dir: queue7)
    _ = writeSessionInputResult(SessionInputResult(epoch: nowMs + 99, outcome: "submitted"), sessionKey: "4242", dir: queue7)
    check("a pinned answer is read by its request id and survives a plain answer written over the shared file",
          before7?.outcome == "submitted" && readSessionInputExactResult(sessionKey: "4242", request: one, dir: queue7) == before7)
    clearSessionInputAnswer(sessionKey: "4242", request: one, dir: queue7)
    check("clearing one pinned answer removes its own file and leaves a later line's shared answer alone",
          readSessionInputExactResult(sessionKey: "4242", request: one, dir: queue7) == nil
              && readSessionInputResult(sessionKey: "4242", dir: queue7)?.epoch == nowMs + 99)
    _ = writeSessionInputResult(SessionInputResult(epoch: nowMs, outcome: "submitted"), sessionKey: "4242", dir: queue7)
    clearSessionInputAnswer(sessionKey: "4242", request: one, dir: queue7)
    check("…and the shared answer is removed when it is this request's own",
          readSessionInputResult(sessionKey: "4242", dir: queue7) == nil)

    // A4: an old pinned request (epoch 900) never advances the plain watermark (100), the resumed plain line
    // (epoch 200) is typed once and moves it to 200, and a restart of the tick adds no write.
    let queue8 = fresh("queue8"), log8 = scratch.appendingPathComponent("input8.log")
    var input8 = SessionInputState(sessionKey: "4242", servedEpoch: 100, dir: queue8)
    let old8 = SessionInputRequest(epoch: 900, text: "stale", waitSeconds: 6, pin: pin("req-8"))
    _ = try? writeSessionInputExact(old8, sessionKey: "4242", dir: queue8,
                                    now: Date(timeIntervalSince1970: 0.9))
    var typed8: [String] = []
    func tick8(_ at: Date) {
        _ = applySessionInput(&input8, session: .idle, quiet: .quiet, turnEnded: { true }, keyboardIdle: true,
                              relaunchPlanned: false, draftSuspected: false, waitingOnPerson: false,
                              exact: { _ in "the window moved" }, injectExact: { t, _, _ in typed8.append(t); return .done },
                              dir: queue8, log: log8, now: at, inject: { t, _ in typed8.append(t); return .done })
    }
    let at8 = Date(timeIntervalSince1970: 1)
    tick8(at8)
    check("A4: the old pinned request is answered stale under its own id and the plain watermark stays at 100",
          typed8.isEmpty && input8.servedEpoch == 100
              && readSessionInputExactResult(sessionKey: "4242", request: old8, dir: queue8)?.outcome == "stale-target")
    try? writeSessionInputRequest(SessionInputRequest(epoch: 200, text: "continue"), sessionKey: "4242", dir: queue8)
    clearSessionInputAnswer(sessionKey: "4242", request: old8, dir: queue8)
    tick8(at8.addingTimeInterval(1))
    tick8(at8.addingTimeInterval(2))
    check("A4: the resumed plain line is typed exactly once and the watermark moves to 200",
          typed8 == ["continue"] && input8.servedEpoch == 200)
    var restarted = SessionInputState(sessionKey: "4242", servedEpoch: 200, dir: queue8)
    _ = applySessionInput(&restarted, session: .idle, quiet: .quiet, turnEnded: { true }, keyboardIdle: true,
                          relaunchPlanned: false, draftSuspected: false, waitingOnPerson: false,
                          dir: queue8, log: log8, now: at8.addingTimeInterval(3), inject: { t, _ in typed8.append(t); return .done })
    check("A4: a restarted tick adds no write for an already consumed request", typed8 == ["continue"])
}
