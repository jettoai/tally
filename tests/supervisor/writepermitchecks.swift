import Darwin
import Foundation

// Every write for a request goes through the Rust permit (`FfiWritePermit.write`), which asks the deadline,
// the sink's proof the target is still the bound one, and the deadline again before EACH syscall. These
// drive the production writers (`runSessionInputPlan`, `codexPasteThenReturn`) with a test-build clock whose
// k-th write gate expires the permit (`FfiTestClock.permit(windowMs:expireAtGate:)`), so the clock goes
// through the production gate code and not through a parameter of the function under test. A build without
// the `test-clock` feature has no such clock: the first check fails loudly rather than letting this
// whole file pass vacuously.

/// A `FfiWriteSink` that records what reached it. `accept` is the most one syscall takes; `fail` maps a
/// syscall number (1-based) to the errno it fails with; `boundAnswer` is asked inside every gate.
final class SpyWriteSink: FfiWriteSink, @unchecked Sendable {
    var log: [UInt8] = []
    var calls = 0
    var accept = 1
    var fail: [Int: Int32] = [:]
    var boundAnswer: (UInt64) -> Bool = { _ in true }
    var onWait: () -> Void = {}
    var writable = true

    func bound(written: UInt64) -> Bool { boundAnswer(written) }

    func write(bytes: Data) -> Int64 {
        calls += 1
        if let errno = fail[calls] { return -Int64(errno) }
        let taken = min(accept, bytes.count)
        log += bytes.prefix(taken)
        return Int64(taken)
    }

    func waitWritable(maxMs: Int64) -> Bool {
        onWait()
        return writable
    }
}

func runWritePermitChecks() {
    let start: Int64 = 1_000
    guard sendTestClock(startMs: start) != nil else {
        check("the supervisor suite is built with the test-clock feature (tests/run-supervisor-tests.sh)", false)
        return
    }
    check("the supervisor suite is built with the test-clock feature (tests/run-supervisor-tests.sh)", true)
    func permit(_ k: UInt32) -> (FfiTestClock, FfiWritePermit) {
        let clock = sendTestClock(startMs: start)!
        return (clock, clock.permit(windowMs: 60_000, expireAtGate: k))
    }

    // MARK: - A5, Claude: the first stash key, the first paste byte and the Return are each refused at the deadline

    let plan = sessionInputInjectionPlan(text: "hi", draft: SessionInputDraftGuard(suspected: false, touching: true),
                                         gap: 0, pause: 0)
    let planBytes: [UInt8] = plan.compactMap { if case .press(let b) = $0 { return b } else { return nil } }
    let n = UInt32(planBytes.count)
    let m = UInt32(planBytes.count - 1 - "hi".utf8.count)
    check("the plan stashes a draft before the paste (m > 0) and ends in Return", m > 0 && planBytes.last == sessionInputReturnByte)
    func claude(k: UInt32, bound: ((UInt64) -> Bool)? = nil) -> (SessionInputInjection, SpyWriteSink, FfiWritePermit) {
        let (_, p) = permit(k)
        let spy = SpyWriteSink()
        if let bound { spy.boundAnswer = bound }
        return (runSessionInputPlan(plan, sink: spy, permit: p, sleep: { _ in }), spy, p)
    }
    let first = claude(k: 1)
    check("claude: expired before the first stash key writes nothing and is a clean expiry",
          first.0 == .expired && first.1.log.isEmpty && first.1.calls == 0 && first.2.bytesOut() == 0)
    let firstPaste = claude(k: m + 1)
    check("claude: expired before the first paste byte leaves the stash only, uncertain, no Return",
          firstPaste.0 == .uncertain(.partial) && firstPaste.1.log == Array(planBytes.prefix(Int(m))) && firstPaste.1.calls == Int(m))
    let atReturn = claude(k: n)
    check("claude: expired at the Return keeps stash and paste, presses no Return and publishes no lower bound",
          atReturn.0 == .uncertain(.partial) && atReturn.1.log == Array(planBytes.dropLast())
              && !atReturn.1.log.contains(sessionInputReturnByte) && atReturn.2.returnAtMs() == nil)
    let control = claude(k: 0)
    check("claude CONTROL: with time left every byte goes out, the Return once and last, its bound read before it",
          control.0 == .done && control.1.log == planBytes && control.1.log.filter { $0 == sessionInputReturnByte }.count == 1
              && control.2.returnAtMs() == start)
    let replacedMid = claude(k: 0, bound: { $0 < UInt64(m) })
    check("claude: a window replaced after the stash writes no paste byte and no Return",
          replacedMid.0 == .uncertain(.partial) && replacedMid.1.log == Array(planBytes.prefix(Int(m))))
    let replacedFirst = claude(k: 0, bound: { _ in false })
    check("claude: a window replaced before the first key is stale and nothing was typed",
          replacedFirst.0 == .stale && replacedFirst.1.log.isEmpty && replacedFirst.2.bytesOut() == 0)
    let (refusedClock, refusedPermit) = permit(0)
    let refusing = SpyWriteSink()
    refusing.fail[Int(n)] = EIO
    refusedClock.setMs(ms: start)
    let refused = runSessionInputPlan(plan, sink: refusing, permit: refusedPermit, sleep: { _ in })
    check("claude: a Return the terminal refused publishes no lower bound",
          refused == .failed(EIO, .partial) && refusedPermit.returnAtMs() == nil)
    let (lateClock, queued) = permit(0)
    lateClock.setMs(ms: start + 500)
    _ = runSessionInputPlan([.press(sessionInputReturnByte)], sink: SpyWriteSink(), permit: queued, sleep: { _ in })
    check("the Return's lower bound is the clock at the Return, not when the permit was made",
          queued.returnAtMs() == start + 500)

    // MARK: - A5, Codex: the first paste segment, a later one and the Return are each refused at the deadline

    let payload = Array("0123456789".utf8)
    func codex(k: UInt32, prepare: (SpyWriteSink, FfiTestClock) -> Void = { _, _ in })
        -> (SessionInputInjection, SpyWriteSink, FfiWritePermit) {
        let (clock, p) = permit(k)
        let spy = SpyWriteSink()
        spy.accept = 4
        prepare(spy, clock)
        return (codexPasteThenReturn(payload: payload, permit: p, paste: spy, enter: spy, settle: { true }), spy, p)
    }
    let c1 = codex(k: 1)
    check("codex: expired before the first paste segment writes nothing and is a clean expiry",
          c1.0 == .expired && c1.1.log.isEmpty && c1.1.calls == 0)
    let c2 = codex(k: 2)
    check("codex: expired after the first segment keeps those 4 bytes, writes no later segment and no Return",
          c2.0 == .uncertain(.partial) && c2.1.log == Array(payload.prefix(4)) && c2.1.calls == 1 && c2.2.returnAtMs() == nil)
    let c4 = codex(k: 4)
    check("codex: expired at the Return keeps the whole paste, presses no Return and publishes no lower bound",
          c4.0 == .uncertain(.partial) && c4.1.log == payload && c4.1.calls == 3 && c4.2.returnAtMs() == nil)
    let c0 = codex(k: 0)
    check("codex CONTROL: the paste goes out in segments, then one Return whose bound is the clock before it",
          c0.0 == .done && c0.1.log == payload + [sessionInputReturnByte] && c0.2.returnAtMs() == start)
    let wait = codex(k: 0) { spy, clock in
        spy.fail[2] = EAGAIN
        spy.onWait = { clock.setMs(ms: start + 60_000) }
    }
    check("codex: a full master whose poll runs out the deadline sends nothing after the poll",
          wait.0 == .uncertain(.partial) && wait.1.calls == 2 && wait.1.log == Array(payload.prefix(4)))
    let ran = codex(k: 0) { spy, clock in
        spy.fail[1] = EAGAIN
        spy.writable = false
        spy.onWait = { clock.setMs(ms: start + 60_000) }
    }
    check("codex: a first paste segment whose poll ran out the deadline is a clean expiry (`.expired`, which leaves `submissionUncertain` unset)",
          ran.0 == .expired && ran.1.calls == 1 && ran.1.log.isEmpty && ran.2.returnAtMs() == nil)
    let late = codex(k: 0) { spy, clock in
        spy.fail[4] = EAGAIN
        spy.onWait = { clock.setMs(ms: start + 3_500) }
    }
    check("codex: a Return that waited for a writable master takes its bound at the try that went out",
          late.0 == .done && late.2.returnAtMs() == start + 3_500)

    // B-5936: the Codex stop is read once (`sessionInputInjection(after:)`) and worded for a relay with no pin.
    // A paste refused at its first gate is a lost terminal and nothing was typed; refused after bytes went in,
    // whatever the cause (deadline, ownership, an errno), it is uncertain and carries what the permit holds.
    let lost = codex(k: 0) { spy, _ in spy.boundAnswer = { _ in false } }
    check("codex: a paste whose ownership proof fails at the first gate is failed(ENOTTY, nothing), never stale",
          lost.0 == .failed(ENOTTY, .nothing) && lost.1.calls == 0)
    let firstErr = codex(k: 0) { spy, _ in spy.fail[1] = EIO }
    check("codex: a first paste byte the master refused with an errno is failed with nothing written",
          firstErr.0 == .failed(EIO, .nothing) && firstErr.1.log.isEmpty)
    let midErr = codex(k: 0) { spy, _ in spy.fail[2] = EIO }
    check("codex: an errno after the first segment is uncertain(partial): the relay stays shut to direct sends",
          midErr.0 == .uncertain(.partial) && midErr.1.log == Array(payload.prefix(4)))
    let returnErr = codex(k: 0) { spy, _ in spy.fail[4] = EIO }
    check("codex: a Return refused after the whole paste is uncertain(partial), the paste being pasted but not committed",
          returnErr.0 == .uncertain(.partial) && returnErr.1.log == payload)
    check("codex CONTROL: the whole line written is `done`, which says whole",
          c0.0 == .done && c0.0.written == .whole && c0.2.state() == .whole)

    // MARK: - Interrupt Esc: one 0x1B through the request's permit, on both providers

    func claudeEsc(windowMs: Int64, gate: UInt32, bound: @escaping (FfiTestClock) -> Bool = { _ in true })
        -> (result: SessionInputInjection, pushed: [UInt8], asked: Int) {
        let c = sendTestClock(startMs: start)!
        var pushed: [UInt8] = [], asked = 0
        let sink = TtyInjectSink(push: { pushed.append($0); return true }, bound: { asked += 1; return bound(c) })
        return (pressEscapeThroughPermit(c.permit(windowMs: windowMs, expireAtGate: gate), sink: sink), pushed, asked)
    }
    let e1 = claudeEsc(windowMs: 1_000, gate: 1)
    check("claude esc: expired at its gate presses nothing", e1.result == .expired && e1.pushed.isEmpty)
    let e2 = claudeEsc(windowMs: 1, gate: 0) { $0.setMs(ms: start + 2); return true }
    check("claude esc: a deadline crossed during the window check presses nothing (deadline 1001, press at 1002)",
          e2.result == .expired && e2.pushed.isEmpty && e2.asked == 1)
    let e3 = claudeEsc(windowMs: 1_000, gate: 0)
    check("claude esc CONTROL: with time left exactly one 0x1B goes out", e3.result == .done && e3.pushed == [0x1B])
    let e4 = claudeEsc(windowMs: 1_000, gate: 0) { _ in false }
    check("claude esc: a window replaced at the gate is stale and presses nothing", e4.result == .stale && e4.pushed.isEmpty)

    /// The relay's PTY master stands in as a pipe: nonblocking both ends, optionally full before the Esc.
    func masterEsc(windowMs: Int64, gate: UInt32, fill: Bool = false, bound: @escaping (FfiTestClock) -> Bool = { _ in true })
        -> (result: SessionInputInjection, readable: Int, filled: Int) {
        let c = sendTestClock(startMs: start)!
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return (.failed(EMFILE, .nothing), -1, -1) }
        defer { close(fds[0]); close(fds[1]) }
        for fd in fds { _ = fcntl(fd, F_SETFL, O_NONBLOCK) }
        var filled = 0, junk: UInt8 = 0x20
        while fill && Darwin.write(fds[1], &junk, 1) == 1 { filled += 1 }
        let result = pressEscapeThroughPermit(c.permit(windowMs: windowMs, expireAtGate: gate),
                                              sink: CodexMasterSink(master: fds[1], bound: { bound(c) }, waits: false))
        var readable = 0, buf = [UInt8](repeating: 0, count: 4096)
        while true { let n = Darwin.read(fds[0], &buf, buf.count); if n <= 0 { break }; readable += n }
        return (result, readable, filled)
    }
    let m5 = masterEsc(windowMs: 1, gate: 0) { $0.setMs(ms: start + 2); return true }
    check("codex esc: a deadline crossed during the ownership check writes nothing to the master (deadline 1001, press at 1002)",
          m5.result == .expired && m5.readable == 0)
    let m6 = masterEsc(windowMs: 1_000, gate: 1)
    check("codex esc: expired at its gate writes nothing", m6.result == .expired && m6.readable == 0)
    let m7 = masterEsc(windowMs: 1_000, gate: 0)
    check("codex esc CONTROL: one 0x1B reaches the master", m7.result == .done && m7.readable == 1)
    let m8 = masterEsc(windowMs: 60_000, gate: 0, fill: true)
    check("codex esc: a full master is one failed try and never a second write",
          m8.filled > 0 && m8.result == .failed(EAGAIN, .nothing) && m8.readable == m8.filled)

    /// THE ORDER OF THE ESC'S LAST LOOK. `arrive` runs inside the pinned-window read, which in production reads
    /// process info and a registry file: it plays a key a person presses on the outer terminal (a real pipe, polled
    /// the way `outerInputIsReady` polls) or the child losing the terminal. The relay's checks must come after it.
    func escAfterPinRead(arrive: @escaping (_ outerKey: Int32, _ owned: inout Bool) -> Void) -> (result: SessionInputInjection, master: [UInt8]) {
        let c = sendTestClock(startMs: start)!
        var master: [Int32] = [0, 0], outer: [Int32] = [0, 0]
        guard pipe(&master) == 0, pipe(&outer) == 0 else { return (.failed(EMFILE, .nothing), []) }
        defer { for fd in master + outer { close(fd) } }
        for fd in master + outer { _ = fcntl(fd, F_SETFL, O_NONBLOCK) }
        var owned = true
        let result = pressEscapeThroughPermit(c.permit(windowMs: 60_000, expireAtGate: 0), sink: CodexMasterSink(master: master[1], bound: {
            codexEscapeBound(pinned: { arrive(outer[1], &owned); return true }, relay: {
                var waiting = pollfd(fd: outer[0], events: Int16(POLLIN), revents: 0)
                return owned && !(poll(&waiting, 1, 0) > 0 && waiting.revents != 0)
            })
        }, waits: false))
        var out = [UInt8](), buf = [UInt8](repeating: 0, count: 64)
        while true { let n = Darwin.read(master[0], &buf, buf.count); if n <= 0 { break }; out += buf[..<n] }
        return (result, out)
    }
    let keyDuringPin = escAfterPinRead { key, _ in var k: UInt8 = 0x61; _ = Darwin.write(key, &k, 1) }
    check("codex esc: a key pressed while the pinned window is being read writes nothing to the master",
          keyDuringPin.result == .stale && keyDuringPin.master.isEmpty)
    let lostDuringPin = escAfterPinRead { _, owned in owned = false }
    check("codex esc: the terminal lost while the pinned window is being read writes nothing to the master",
          lostDuringPin.result == .stale && lostDuringPin.master.isEmpty)
    let quietPin = escAfterPinRead { _, _ in }
    check("codex esc CONTROL: with no key and the terminal still owned, exactly one 0x1B reaches the master",
          quietPin.result == .done && quietPin.master == [0x1B])

    // MARK: - A marker an earlier boot left under a running pid is swept with its request

    let sweepDir = FileManager.default.temporaryDirectory.appendingPathComponent("tally-boot-sweep-\(getpid())")
    try? FileManager.default.removeItem(at: sweepDir)
    try? FileManager.default.createDirectory(at: sweepDir, withIntermediateDirectories: true)
    let live = String(getpid())
    func leaveMarker(_ kind: FfiSlotKind, request: String, id: String, modified: Date) -> (slot: URL, marker: URL) {
        let slot = sweepDir.appendingPathComponent(sendSlotName(kind: kind, supervisorKey: live))
        let marker = sweepDir.appendingPathComponent(slot.lastPathComponent + sendSlotMarkerSuffix())
        try? Data(request.utf8).write(to: slot)
        try? Data(id.utf8).write(to: marker)
        try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: marker.path)
        return (slot, marker)
    }
    let earlier = leaveMarker(.exact, request: "{\"epoch\":1,\"text\":\"x\",\"pin\":{\"requestId\":\"R1\"}}", id: "R1",
                              modified: Date(timeIntervalSince1970: 0))
    let thisBoot = leaveMarker(.interrupt, request: "{\"epoch\":1,\"requestId\":\"R2\"}", id: "R2", modified: Date())
    sweepDeadSessionInputResults(dir: sweepDir)
    let fm = FileManager.default
    check("a marker older than this boot under a running pid is swept with its request",
          !fm.fileExists(atPath: earlier.slot.path) && !fm.fileExists(atPath: earlier.marker.path))
    check("a marker of this boot under a running pid is left alone, with its request",
          fm.fileExists(atPath: thisBoot.slot.path) && fm.fileExists(atPath: thisBoot.marker.path))
    try? fm.removeItem(at: sweepDir)

    // MARK: - Source locks: no default permit, no test clock in a shipped build

    let root = #filePath.replacingOccurrences(of: "tests/supervisor/writepermitchecks.swift", with: "")
    func source(_ path: String) -> String { (try? String(contentsOfFile: root + path, encoding: .utf8)) ?? "<unreadable \(path)>" }
    let cliFiles = ((try? FileManager.default.contentsOfDirectory(atPath: root + "TallyCLI")) ?? []).filter { $0.hasSuffix(".swift") }
    check("only SessionInputPin.swift issues the TIOCSTI ioctl",
          cliFiles.filter { f in let t = source("TallyCLI/" + f); return t.contains("ioctl(") && t.contains("sessionInputInjectRequest") }
              .sorted() == ["SessionInputPin.swift"])
    check("no interrupt writer checks the permit itself or writes the Esc to the master directly",
          !source("TallyCLI/SessionInterruptServe.swift").contains("permit.check()")
              && !source("TallyCLI/CodexInterruptServe.swift").contains("permit.check()")
              && !source("TallyCLI/CodexInputRelay.swift").contains("Darwin.write(master, &byte"))
    for file in ["TallyCLI/SessionInput.swift", "TallyCLI/CodexInputRelay.swift", "TallyCLI/CodexSubmitWrites.swift",
                 "TallyCLI/SessionInputPin.swift", "TallyCLI/SessionInputTick.swift"] {
        let text = source(file)
        check("\(file) has no open gate and no default permit",
              !text.contains("= .open") && !text.contains("SessionWriteGate") && !text.contains("permit: FfiWritePermit = "))
    }
    for file in ["scripts/build-rust-core.sh", "scripts/gen-uniffi.sh", "project.yml"] {
        check("\(file) never builds the test clock", !source(file).contains("test-clock"))
    }
}
