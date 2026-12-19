import Darwin
import Foundation

// The Codex address in `tally status --json` (B-6070): `home` and `transcriptSessionID` on a Codex
// row come from that window's own native binding, both or neither, and only while the window can be
// messaged (`codex_route`: a bound thread whose rollout root is the window's own, never its terminal).
// Asserted through the whole assembly (`sessionReadings`), on real processes so the generation checks
// read real start times: this process is the supervisor, a fixture process the child.

private let icaThread = "01a23ea9-2919-7ef1-9dcb-455b74277440"
private let icaWindow = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"

/// The first record of a rollout, as Codex writes it (the fields the root rule reads).
private func icaRoot(source: String, parent: String? = nil, id: String = icaThread) -> String {
    let parentJSON = parent.map { "\"\($0)\"" } ?? "null"
    return "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\",\"session_id\":\"\(id)\",\"source\":\"\(source)\","
        + "\"parent_thread_id\":\(parentJSON)}}"
}

func runInventoryCodexAddressChecks() {
    let root = testScratchRoot.appendingPathComponent("inventory-codex-address")
    let dir = root.appendingPathComponent("supervisor-state")
    let windows = root.appendingPathComponent("codex-windows/v1")
    let home = root.appendingPathComponent("codex-home").path
    let rollout = URL(fileURLWithPath: home)
        .appendingPathComponent("sessions/2026/12/04/rollout-2026-12-04T09-26-43-\(icaThread).jsonl")
    let empty = "/tmp/tally-ica-none-\(UUID().uuidString.prefix(8))"
    let childProcess = legacySupervisorFixture()
    defer { childProcess.terminate(); childProcess.waitUntilExit() }
    let supervisor = getpid(), child = childProcess.processIdentifier
    guard let supStart = SessionMonitoring.generation(supervisor), let childStart = SessionMonitoring.generation(child) else {
        check("ICA: the fixture can read both process generations", false)
        return
    }
    let key = String(supervisor)
    var monitoring = SessionMonitoring(provider: "codex", supervisorPID: supervisor, supervisorStart: supStart,
                                       childPID: child, childStart: childStart, inputTTY: "/dev/ttys999",
                                       nonce: "ica-nonce", home: home)
    var binding = CodexSessionBinding(nonce: "ica-nonce", sessionID: icaThread, transcriptPath: rollout.path,
                                      directory: "/fixture/start")

    /// A fresh window, laid out the way the supervisor and the hook write it. `window` adds the
    /// B-6051 record a newer supervisor keeps, `ready` and stamped with the rollout's inode and size.
    func lay(window: Bool) {
        try? FileManager.default.removeItem(at: root)
        try! FileManager.default.createDirectory(at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data((icaRoot(source: "cli") + "\n").utf8).write(to: rollout)
        markSupervisorLive(pid: key, dir: dir)
        monitoring.inputTTY = "/dev/ttys999"
        monitoring.windowId = window ? icaWindow : nil
        binding.nonce = monitoring.nonce
        try! monitoring.write(dir: dir)
        try! Data((SessionMonitoring.presencePrefix + String(supStart)).utf8).write(to: dir.appendingPathComponent(key))
        try! JSONEncoder().encode(binding).write(to: dir.appendingPathComponent(key + ".codex-binding"))
        guard window else { return }
        var info = stat()
        _ = stat(rollout.path, &info)
        try! CodexWindowRecord(windowId: icaWindow, phase: .ready, supervisorPID: supervisor, supervisorStart: supStart,
                               childPID: child, childStart: childStart, sessionID: icaThread,
                               rolloutInode: UInt64(info.st_ino), rolloutSize: UInt64(info.st_size),
                               updatedAt: Date()).write(dir: windows)
    }
    func row() -> StatusReport.Session? {
        sessionReadings(dir: dir, socketDir: empty, windowsDir: windows, identity: { _ in (nil, nil) })
            .sessions.first { $0.supervisorPid == Int(supervisor) }
    }
    func json(_ session: StatusReport.Session?) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return session.flatMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
    func unaddressed(_ session: StatusReport.Session?) -> Bool {
        session?.provider == "codex" && session?.home == nil && session?.transcriptSessionID == nil
    }

    // U1: a supervisor from before window records, bound and with its terminal published.
    lay(window: false)
    let u1 = row()
    check("ICA-U1: a bound Codex window publishes its home and thread from its own binding",
          u1?.provider == "codex" && u1?.home == home && u1?.transcriptSessionID == icaThread)
    check("ICA-U1: …as two keys in the JSON roster",
          json(u1).contains("\"home\":\"\(home.replacingOccurrences(of: "/", with: "\\/"))\"")
              && json(u1).contains("\"transcriptSessionID\":\"\(icaThread)\""))

    // U2: a supervisor with a window record: the same pair the window-status query answers online with.
    lay(window: true)
    let u2 = row()
    let verdict = evaluateWindowStatus(windowID: icaWindow, stateDir: dir, windowsDir: windows)
    check("ICA-U2: a window the query calls online publishes the query's own home and thread",
          verdict.state == "online" && u2?.home == verdict.current?.home
              && u2?.transcriptSessionID == verdict.current?.sid && u2?.transcriptSessionID == icaThread)

    // U3: not bound yet: the row is there, the address is not.
    lay(window: false)
    try! FileManager.default.removeItem(at: dir.appendingPathComponent(key + ".codex-binding"))
    let u3 = row()
    check("ICA-U3: an unbound Codex window is listed with neither half of an address",
          unaddressed(u3) && !json(u3).contains("\"home\"") && !json(u3).contains("transcriptSessionID"))

    // U4 (hidtube t2p, 2026-12-17): the supervisor gave the rollout up and cleared its terminal; the binding stays.
    // A message needs the thread, not the terminal, so the window is still addressed and still takes a message,
    // and no longer a typed line.
    lay(window: false)
    monitoring.inputTTY = nil
    try! monitoring.write(dir: dir)
    let u4 = row()
    check("ICA-U4: a binding whose supervisor withdrew its terminal is still an address, for a message only",
          FileManager.default.fileExists(atPath: dir.appendingPathComponent(key + ".codex-binding").path)
              && u4?.home == home && u4?.transcriptSessionID == icaThread
              && u4?.sendCapabilities?.contains("native_message") == true
              && u4?.sendCapabilities?.contains("type") == false)

    // U5: the rollout the window was proved on is replaced (new inode), terminal still published. The TYPING verdict
    // (window status) still refuses it; the thread is unchanged, so a message still has somewhere to go.
    lay(window: true)
    let swap = rollout.appendingPathExtension("swap")
    try! FileManager.default.copyItem(at: rollout, to: swap)
    _ = rename(swap.path, rollout.path)
    let u5 = row()
    check("ICA-U5: a replaced rollout keeps the typing verdict at binding_unverified and the message address",
          evaluateWindowStatus(windowID: icaWindow, stateDir: dir, windowsDir: windows).reason == "binding_unverified"
              && u5?.home == home && u5?.transcriptSessionID == icaThread)

    // U6: a binding left by another generation.
    lay(window: false)
    binding.nonce = "ica-previous"
    try! JSONEncoder().encode(binding).write(to: dir.appendingPathComponent(key + ".codex-binding"))
    check("ICA-U6: a binding from another generation is not an address", unaddressed(row()))

    // U7: the rollout is gone.
    lay(window: false)
    try! FileManager.default.removeItem(at: rollout)
    check("ICA-U7: a binding whose rollout is gone is not an address", unaddressed(row()))

    // U8: a hand-off or Codex clear is in progress.
    lay(window: true)
    var record = CodexWindowRecord.read(icaWindow, dir: windows)!
    record.phase = .transitioning
    try! record.write(dir: windows)
    check("ICA-U8: a window mid-transition is not an address", unaddressed(row()))
    record.phase = .starting
    try! record.write(dir: windows)
    check("ICA-U8: …but a window record that never reached ready (typing never proved) does not stop a message",
          row()?.transcriptSessionID == icaThread)

    // B group (bigdata t37, auth-kit t39): the thread was opened by Claude Code's Codex plugin (source vscode) and
    // this window resumed it. The launch record is the independent fact that makes it the window's own.
    lay(window: false)
    try! Data((icaRoot(source: "vscode") + "\n").utf8).write(to: rollout)
    check("ICA-B1: a vscode thread with no launch record is not an address", unaddressed(row()))
    SessionLaunchRecord(cwd: "/fixture/start", args: ["resume", icaThread, "-m", "gpt-6.2-sol"], tmuxSession: "",
                        terminal: "ghostty", provider: "codex").write(pid: key, dir: dir)
    let b2 = row()
    check("ICA-B2: …and with `resume <this thread>` in the launch it is, with no terminal at all",
          b2?.home == home && b2?.transcriptSessionID == icaThread && b2?.sendCapabilities?.contains("native_message") == true)
    SessionLaunchRecord(cwd: "/fixture/start", args: ["resume", "01a23ea9-0000-7000-8000-000000000000"], tmuxSession: "",
                        terminal: "ghostty", provider: "codex").write(pid: key, dir: dir)
    check("ICA-B3: …but not when the launch resumed another thread", unaddressed(row()))
    SessionLaunchRecord(cwd: "/fixture/start", args: ["-m", "gpt-6.2-sol"], tmuxSession: "", terminal: "ghostty",
                        provider: "codex").write(pid: key, dir: dir)
    check("ICA-B4: …nor when the launch did not resume at all", unaddressed(row()))
    try! Data((icaRoot(source: "cli", parent: "01a23ea9-0000-7000-8000-000000000000") + "\n").utf8).write(to: rollout)
    check("ICA-B5: a thread with a parent (a sub-agent's) is never an address", unaddressed(row()))
    try! Data((icaRoot(source: "exec") + "\n").utf8).write(to: rollout)
    check("ICA-B6: an exec run's thread is never an address", unaddressed(row()))
    try? FileManager.default.removeItem(at: sessionLaunchFile(pid: key, dir: dir))

    // The note under `tally session list` for a window with no way in is its route's own reason, never the
    // typing path's ("ask the window owner to review /hooks").
    lay(window: false)
    try! FileManager.default.removeItem(at: dir.appendingPathComponent(key + ".codex-binding"))
    check("ICA-N1: an unbound window's list note is no_thread_yet's sentence",
          codexListRefusal(pid: key, dir: dir)?.hasPrefix("This Codex window has no conversation yet") == true)
    try! Data((icaRoot(source: "exec") + "\n").utf8).write(to: rollout)
    try! JSONEncoder().encode(binding).write(to: dir.appendingPathComponent(key + ".codex-binding"))
    check("ICA-N2: a refused root's list note says so",
          codexListRefusal(pid: key, dir: dir)?.contains("not started by this window's own Codex") == true)

    // A rollout outside this home, named for this thread, does not borrow it.
    lay(window: false)
    let stray = root.appendingPathComponent("elsewhere/sessions/rollout-\(icaThread).jsonl")
    try! FileManager.default.createDirectory(at: stray.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data("{}\n".utf8).write(to: stray)
    binding.transcriptPath = stray.path
    try! JSONEncoder().encode(binding).write(to: dir.appendingPathComponent(key + ".codex-binding"))
    check("ICA: a rollout outside the window's home is not an address", unaddressed(row()))

    try? FileManager.default.removeItem(at: root)
}
