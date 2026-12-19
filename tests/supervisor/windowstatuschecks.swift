import Darwin
import Foundation

// The window-status verdict table (B-6051), cells A to K of docs/session-window-status.md, against
// files laid out the way the supervisor writes them and process start times injected per pid. The
// real supervisor, PTY and CLI path is rust/crates/ptycheck/src/window_status.rs; this file pins every reason the query
// can give, and the one rule the rest hangs on: only a supervisor-written `closed` record says closed.

private let wsSid = "11111111-1111-4111-8111-111111111111"
private let wsWindow = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
private let wsSupStart: Int64 = 1_700_000_000_000_001
private let wsChildStart: Int64 = 1_700_000_000_000_002

private final class WSFixture {
    let state: URL
    let windows: URL
    let rollout: URL
    var starts: [Int32: WindowProcessStart] = [401: .started(wsSupStart), 402: .started(wsChildStart)]
    var record: CodexWindowRecord
    var monitoring: SessionMonitoring
    var binding: CodexSessionBinding

    init(_ name: String) {
        let root = testScratchRoot.appendingPathComponent("windowstatus-\(name)")
        state = root.appendingPathComponent("supervisor-state")
        windows = root.appendingPathComponent("codex-windows/v1")
        rollout = root.appendingPathComponent("sessions/rollout-\(wsSid).jsonl")
        try! FileManager.default.createDirectory(at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try! Data("{\"type\":\"session_meta\"}\n".utf8).write(to: rollout)
        monitoring = SessionMonitoring(provider: "codex", supervisorPID: 401, supervisorStart: wsSupStart,
                                       childPID: 402, childStart: wsChildStart, inputTTY: "/dev/ttys999",
                                       windowId: wsWindow, nonce: "nonce-1", home: root.path)
        binding = CodexSessionBinding(nonce: "nonce-1", sessionID: wsSid, transcriptPath: rollout.path, directory: "/fixture/start")
        record = CodexWindowRecord(windowId: wsWindow, phase: .ready, supervisorPID: 401, supervisorStart: wsSupStart,
                                   childPID: 402, childStart: wsChildStart, sessionID: wsSid,
                                   rolloutInode: nil, rolloutSize: nil, updatedAt: Date())
        stampRollout()
    }

    func stampRollout() {
        var info = stat()
        _ = stat(rollout.path, &info)
        record.rolloutInode = UInt64(info.st_ino)
        record.rolloutSize = UInt64(info.st_size)
    }

    func save(record: Bool = true, monitoring: Bool = true, presence: Bool = true, binding: Bool = true) {
        if record { try! self.record.write(dir: windows) }
        if monitoring { try! self.monitoring.write(dir: state) }
        if presence {
            try! Data((SessionMonitoring.presencePrefix + String(self.monitoring.supervisorStart)).utf8)
                .write(to: state.appendingPathComponent("401"))
        }
        if binding { try! JSONEncoder().encode(self.binding).write(to: state.appendingPathComponent("401.codex-binding")) }
    }

    func verdict(_ id: String = wsWindow) -> WindowStatusVerdict {
        evaluateWindowStatus(windowID: id, stateDir: state, windowsDir: windows, processStart: { self.starts[$0] ?? .gone })
    }

    func reason(_ id: String = wsWindow) -> String { let v = verdict(id); return v.state + "/" + v.reason }
}

private func wsRequest(_ id: String? = wsWindow) -> WindowStatusRequest {
    WindowStatusRequest(sid: wsSid, cwd: "/fixture/repo/subdir", windowID: id, capture: false)
}

func runWindowStatusChecks() {
    runWindowStatusTableChecks()
    runWindowStatusUnknownChecks()
    runWindowStatusContractChecks()
    runWindowStatusSupervisorChecks()
    runWindowStatusFixtureChecks()
}

/// One fixture row with its placeholders filled: `"{name:n}"` (quotes included) becomes a bare number,
/// `{name}` anywhere else becomes the text. windowstatuscontract.py fills them the same way.
private func wsFixtureRow(_ line: String, _ values: [String: String]) -> [String: Any]? {
    var text = line
    for (name, value) in values {
        text = text.replacingOccurrences(of: "\"{\(name):n}\"", with: value)
            .replacingOccurrences(of: "{\(name)}", with: value)
    }
    return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
}

/// tests/supervisor/fixtures/window-status-v1.jsonl, the replay data windowstatuscontract.py runs
/// through the real CLI binary: each row laid out on disk with injected process start times (pid 401
/// the supervisor, 402 the child), then the parse, verdict and JSON the CLI entry prints. Consumer
/// rows are the caller's reading and belong to the Python side alone.
private func runWindowStatusFixtureChecks() {
    let path = "tests/supervisor/fixtures/window-status-v1.jsonl"
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
        check("window-status fixture: \(path) is readable", false)
        return
    }
    var replayed = 0
    for (index, line) in text.split(separator: "\n").enumerated() {
        let root = testScratchRoot.appendingPathComponent("windowstatus-fixture-\(index)")
        let state = root.appendingPathComponent("supervisor-state"), windows = root.appendingPathComponent("codex-windows/v1")
        let rollout = root.appendingPathComponent("rollout.jsonl")
        try! FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: windows, withIntermediateDirectories: true)
        try! Data("{\"type\":\"session_meta\"}\n".utf8).write(to: rollout)
        var info = stat()
        _ = stat(rollout.path, &info)
        let values = ["sid": wsSid, "cwd": "/fixture/repo/subdir", "windowId": wsWindow, "supervisorPid": "401",
                      "supervisorStart": String(wsSupStart), "childPid": "402", "childStart": String(wsChildStart),
                      "rollout": rollout.path, "rolloutInode": String(info.st_ino), "rolloutSize": String(info.st_size)]
        guard let row = wsFixtureRow(String(line), values), let name = row["case"] as? String else {
            check("window-status fixture: row \(index + 1) decodes", false)
            continue
        }
        if row["consumer"] as? Bool == true { continue }
        let setup = row["setup"] as? [String: Any] ?? [:]
        func lay(_ key: String, _ url: URL) {
            if let object = setup[key] { try! JSONSerialization.data(withJSONObject: object).write(to: url) }
        }
        lay("record", CodexWindowRecord.url(wsWindow, dir: windows))
        if let raw = setup["recordRaw"] as? String { try! Data(raw.utf8).write(to: CodexWindowRecord.url(wsWindow, dir: windows)) }
        lay("monitoring", state.appendingPathComponent("401" + SessionMonitoring.suffix))
        if let presence = setup["presence"] as? String { try! Data(presence.utf8).write(to: state.appendingPathComponent("401")) }
        lay("binding", state.appendingPathComponent("401.codex-binding"))
        if setup["removeRollout"] as? Bool == true { try! FileManager.default.removeItem(at: rollout) }
        let live = setup["live"] as? [String] ?? []
        var starts: [Int32: WindowProcessStart] = [:]
        if live.contains("supervisor") { starts[401] = .started(wsSupStart) }
        if live.contains("child") { starts[402] = .started(wsChildStart) }
        // The CLI entry's answer (runSessionWindowStatus, windowStatusAnswer) against this layout.
        let rc: Int, output: String
        switch parseWindowStatusArgs(Array((row["argv"] as? [String] ?? []).dropFirst(2))) {
        case .failure(let error):
            rc = 2
            output = #"{"version":1,"error":{"code":""# + error.rawValue + #""}}"#
        case .success(let request):
            var verdict: WindowStatusVerdict?, windowID = request.windowID
            if request.capture {
                switch captureWindowID(sid: request.sid, environment: [:], reporter: getpid(), stateDir: state) {
                case .failure(let stopped): verdict = stopped
                case .success(let id): windowID = id
                }
            }
            if verdict == nil, windowID == nil { verdict = .unknown("origin_id_missing") }
            let answer = verdict ?? evaluateWindowStatus(windowID: windowID!, stateDir: state, windowsDir: windows,
                                                         processStart: { starts[$0] ?? .gone })
            rc = 0
            output = windowStatusJSON(request, verdict: answer, windowID: verdict == nil ? windowID : nil)
        }
        let actual = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? NSDictionary
        let matched = rc == row["expectedExit"] as? Int && actual != nil
            && actual == (row["expectedJSON"] as? [String: Any]).map { NSDictionary(dictionary: $0) }
        check("window-status fixture \(name): exit \(row["expectedExit"] ?? "-") and the expected JSON", matched)
        if !matched { print("  actual: exit \(rc) \(output)") }
        replayed += 1
    }
    check("window-status fixture: the shared rows were replayed (\(replayed))", replayed > 0)
}

private func runWindowStatusTableChecks() {
    // A: every reading agrees.
    let a = WSFixture("a")
    a.save()
    let online = a.verdict()
    check("window-status A: a ready window whose every reading agrees is online/window_ready, home and cwd from the window",
          online.state == "online" && online.reason == "window_ready"
            && online.current == .init(sid: wsSid, childPid: 402, childStartedAt: wsChildStart, home: a.monitoring.home,
                                       cwd: "/fixture/start"))
    // B: the hand-off or clear has begun; the old child may be gone and the sidecars swept.
    let b = WSFixture("b")
    b.record.phase = .transitioning
    b.save(monitoring: false, presence: false, binding: false)
    b.starts[402] = .gone
    check("window-status B: a transitioning record with a live supervisor is unknown/transitioning, sidecars gone",
          b.reason() == "unknown/transitioning" && b.verdict().identity?.windowId == wsWindow)
    // C: the next generation proved itself: same window, new child.
    let c = WSFixture("c")
    c.monitoring.childPID = 405
    c.monitoring.childStart = 1_700_000_000_000_005
    c.record.childPID = 405
    c.record.childStart = 1_700_000_000_000_005
    c.starts = [401: .started(wsSupStart), 405: .started(1_700_000_000_000_005)]
    c.save()
    check("window-status C: the same window id online again on a new child generation",
          c.reason() == "online/window_ready" && c.verdict().current?.childPid == 405
            && c.verdict().identity?.windowId == wsWindow)
    // D: the supervisor recorded the end; nothing else about the machine changes that answer.
    let d = WSFixture("d")
    d.record.phase = .closed
    d.save(record: true, monitoring: false, presence: false, binding: false)
    d.starts = [:]
    check("window-status D: a supervisor-written closed record is confirmed_closed/window_ended, closed at its time",
          d.reason() == "confirmed_closed/window_ended"
            && d.verdict().closedAt == CodexWindowRecord.read(wsWindow, dir: d.windows)?.updatedAt && d.verdict().closedAt != nil)
    d.starts = [401: .started(wsSupStart + 9)]
    check("window-status D: …and stays so when the same pid later runs another process",
          d.reason() == "confirmed_closed/window_ended")
    // E: the rollout the window was proved on was replaced, truncated or revoked.
    let e = WSFixture("e")
    e.save()
    try! FileManager.default.removeItem(at: e.rollout)
    try! Data("{\"type\":\"session_meta\"}\n{}\n".utf8).write(to: e.rollout)
    check("window-status E: a replaced rollout (new inode) is unknown/binding_unverified, same window id",
          e.reason() == "unknown/binding_unverified" && e.verdict().identity?.windowId == wsWindow)
    e.stampRollout()
    e.record.rolloutSize = 1_000
    e.save(monitoring: false, presence: false, binding: false)
    check("window-status E: a rollout shorter than the observer had read is unknown/binding_unverified",
          e.reason() == "unknown/binding_unverified")
    e.stampRollout()
    e.monitoring.inputTTY = nil
    e.save()
    check("window-status E: a ready window whose receive capability was revoked is unknown/binding_unverified",
          e.reason() == "unknown/binding_unverified")
    e.monitoring.inputTTY = "/dev/ttys999"
    e.save()
    check("window-status E: re-proved on the new rollout, the same window id is online again",
          e.reason() == "online/window_ready")
    try! FileManager.default.removeItem(at: e.rollout)
    check("window-status E: a rollout that is gone is unknown/binding_unverified", e.reason() == "unknown/binding_unverified")
    // F: the same thread reopened in a new window after the old one ended.
    let f = WSFixture("f")
    f.record.phase = .closed
    f.save(monitoring: false, presence: false, binding: false)
    let newWindow = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
    f.record = CodexWindowRecord(windowId: newWindow, phase: .ready, supervisorPID: 401, supervisorStart: wsSupStart,
                                 childPID: 402, childStart: wsChildStart, sessionID: wsSid, rolloutInode: nil,
                                 rolloutSize: nil, updatedAt: Date())
    f.stampRollout()
    f.monitoring.windowId = newWindow
    f.save()
    check("window-status F: the new window answers online and the old one stays confirmed_closed",
          f.reason(newWindow) == "online/window_ready" && f.reason() == "confirmed_closed/window_ended")
    // H: a live current generation whose hook never bound it.
    let h = WSFixture("h")
    h.save(binding: false)
    check("window-status H: no hook binding for the current generation is unknown/binding_missing",
          h.reason() == "unknown/binding_missing")
}

private func runWindowStatusUnknownChecks() {
    // G: the monitor cannot vouch. Every one of these must stay unknown, never closed.
    func g(_ name: String, _ mutate: (WSFixture) -> Void) -> String {
        let fixture = WSFixture("g-" + name)
        mutate(fixture)
        return fixture.reason()
    }
    let gone = g("killed") { $0.save(); $0.starts = [:] }
    check("window-status G: a supervisor killed outright (record still ready, pid gone) is unknown/monitor_unavailable",
          gone == "unknown/monitor_unavailable")
    check("window-status G: a reused supervisor pid (other start time) is unknown/monitor_unavailable",
          g("reused") { $0.save(); $0.starts[401] = .started(wsSupStart + 1) } == "unknown/monitor_unavailable")
    check("window-status G: a transition whose exec failed (supervisor gone) is unknown/monitor_unavailable",
          g("execfail") { $0.record.phase = .transitioning; $0.save(); $0.starts = [:] } == "unknown/monitor_unavailable")
    check("window-status G: missing monitoring with a live supervisor is unknown/monitor_unavailable",
          g("nomonitor") { $0.save(monitoring: false) } == "unknown/monitor_unavailable")
    check("window-status G: missing presence is unknown/monitor_unavailable",
          g("nopresence") { $0.save(presence: false) } == "unknown/monitor_unavailable")
    check("window-status G: a presence naming another generation is unknown/monitor_unavailable",
          g("oldpresence") {
              $0.save(presence: false)
              try! Data("monitoring:1".utf8).write(to: $0.state.appendingPathComponent("401"))
          } == "unknown/monitor_unavailable")
    check("window-status G: a child that is gone is unknown/monitor_unavailable",
          g("childgone") { $0.save(); $0.starts[402] = .gone } == "unknown/monitor_unavailable")
    check("window-status G: a generation not yet proved ready (starting) is unknown/monitor_unavailable",
          g("starting") { $0.record.phase = .starting; $0.save() } == "unknown/monitor_unavailable")
    check("window-status G: no sidecars at all and a dead pid is still unknown, not closed",
          g("nothing") { $0.save(monitoring: false, presence: false, binding: false); $0.starts = [:] }
            == "unknown/monitor_unavailable")
    // I: what was needed could not be read.
    check("window-status I: an undecodable window record is unknown/read_failed",
          g("badrecord") {
              $0.save(record: false)
              try! FileManager.default.createDirectory(at: $0.windows, withIntermediateDirectories: true)
              try! Data("{".utf8).write(to: CodexWindowRecord.url(wsWindow, dir: $0.windows))
          } == "unknown/read_failed")
    check("window-status I: an unknown phase is unknown/read_failed, never a guess",
          g("badphase") {
              $0.save(record: false)
              try! FileManager.default.createDirectory(at: $0.windows, withIntermediateDirectories: true)
              let raw = String(decoding: try! JSONEncoder().encode($0.record), as: UTF8.self)
                  .replacingOccurrences(of: "\"ready\"", with: "\"ended\"")
              try! Data(raw.utf8).write(to: CodexWindowRecord.url(wsWindow, dir: $0.windows))
          } == "unknown/read_failed")
    check("window-status I: an unreadable window record (permissions) is unknown/read_failed",
          g("perm") { $0.save(); chmod(CodexWindowRecord.url(wsWindow, dir: $0.windows).path, 0) } == "unknown/read_failed")
    check("window-status I: undecodable monitoring is unknown/read_failed",
          g("badmonitor") {
              $0.save(monitoring: false)
              try! Data("[]".utf8).write(to: $0.state.appendingPathComponent("401.monitoring"))
          } == "unknown/read_failed")
    check("window-status I: an unreadable binding is unknown/read_failed",
          g("badbinding") { $0.save(); chmod($0.state.appendingPathComponent("401.codex-binding").path, 0) } == "unknown/read_failed")
    check("window-status I: a supervisor whose start time cannot be read is unknown/read_failed",
          g("procperm") { $0.save(); $0.starts[401] = .unreadable } == "unknown/read_failed")
    // J: nothing to look up, or nothing under that id.
    check("window-status J: a question stored without a window id is unknown/origin_id_missing",
          windowStatusAnswer(wsRequest(nil)).verdict == .unknown("origin_id_missing"))
    check("window-status J: an id that was never published is unknown/window_not_found",
          g("notfound") { $0.save(record: false) } == "unknown/window_not_found")
    let windows = testScratchRoot.appendingPathComponent("windowstatus-prune")
    let now = Date()
    func aged(_ id: String, _ phase: CodexWindowPhase, days: Double) {
        try! CodexWindowRecord(windowId: id, phase: phase, supervisorPID: 401, supervisorStart: wsSupStart,
                               updatedAt: now.addingTimeInterval(-days * 86_400)).write(dir: windows)
    }
    let expired = "cccccccc-cccc-4ccc-8ccc-cccccccccccc", recent = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
    let abandoned = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"
    aged(expired, .closed, days: 31)
    aged(recent, .closed, days: 29)
    aged(abandoned, .ready, days: 31)
    pruneClosedCodexWindows(dir: windows, now: now)
    let pruned = evaluateWindowStatus(windowID: expired, stateDir: windows, windowsDir: windows, processStart: { _ in .gone })
    check("window-status J: a closed record past 30 days is pruned and then unknown/window_not_found",
          pruned == .unknown("window_not_found")
            && CodexWindowRecord.read(recent, dir: windows)?.phase == .closed
            && CodexWindowRecord.read(abandoned, dir: windows) != nil)
    // K: readings that contradict each other.
    check("window-status K: monitoring naming another window id is unknown/identity_conflict",
          g("otherid") { $0.monitoring.windowId = "ffffffff-ffff-4fff-8fff-ffffffffffff"; $0.save() } == "unknown/identity_conflict")
    check("window-status K: monitoring from an older supervisor (no window id) is unknown/identity_conflict",
          g("oldmonitor") { $0.monitoring.windowId = nil; $0.save() } == "unknown/identity_conflict")
    check("window-status K: a binding from another launch (nonce) is unknown/identity_conflict",
          g("nonce") { $0.binding.nonce = "nonce-old"; $0.save() } == "unknown/identity_conflict")
    check("window-status K: a ready record for another child than the live one is unknown/identity_conflict",
          g("child") { $0.record.childStart = wsChildStart - 1; $0.save() } == "unknown/identity_conflict")
    let k = WSFixture("reread")
    k.save()
    var calls = 0
    let reread = evaluateWindowStatus(windowID: wsWindow, stateDir: k.state, windowsDir: k.windows, processStart: { pid in
        if pid == 401 { calls += 1; return .started(calls == 1 ? wsSupStart : wsSupStart + 1) }
        return .started(wsChildStart)
    })
    check("window-status K: a generation that changes between the two reads is unknown/identity_conflict",
          reread == .unknown("identity_conflict", reread.identity) && reread.identity != nil)
    // The decoder still reads a registration written before the window id existed.
    let legacy = #"{"provider":"codex","supervisorPID":1,"supervisorStart":2,"nonce":"n","home":"/h"}"#
    check("window-status: a monitoring file from an older supervisor still decodes, with no window id",
          (try? JSONDecoder().decode(SessionMonitoring.self, from: Data(legacy.utf8)))?.windowId == nil
            && (try? JSONDecoder().decode(SessionMonitoring.self, from: Data(legacy.utf8))) != nil)
}

private func runWindowStatusContractChecks() {
    func parsed(_ args: [String]) -> String {
        switch parseWindowStatusArgs(args) {
        case .success: return "ok"
        case .failure(let error): return error.rawValue
        }
    }
    let base = ["--version", "1", "--sid", wsSid, "--cwd", "/fixture/repo"]
    check("window-status args: the full form and the bare form parse",
          parsed(base + ["--window-id", wsWindow]) == "ok" && parsed(base) == "ok" && parsed(base + ["--capture"]) == "ok")
    let invalid: [[String]] = [
        Array(base.dropFirst(2)), ["--version", "one"] + Array(base.dropFirst(2)), base + ["--sid", wsSid],
        base + ["--capture", "--window-id", wsWindow], base + ["--capture", "--capture"],
        ["--version", "1", "--sid", "not-a-uuid", "--cwd", "/x"], base + ["--window-id", "nope"],
        base + ["--bogus"], base + ["--window-id"], ["--version", "1", "--sid", wsSid], ["--version", "1", "--sid", wsSid, "--cwd", ""],
    ]
    check("window-status args: missing, malformed, repeated, conflicting and unknown flags are invalid_arguments",
          invalid.allSatisfy { parsed($0) == "invalid_arguments" })
    check("window-status args: a version other than 1 is unsupported_version",
          parsed(["--version", "2"] + Array(base.dropFirst(2))) == "unsupported_version")
    // The four contract samples, byte for byte, in the order A, B, C, D.
    let identity = WindowStatusVerdict.Identity(windowId: wsWindow, supervisorPid: 401, supervisorStartedAt: wsSupStart)
    let origin = #"{"version":1,"#
    let head = #""origin":{"provider":"codex","sid":"11111111-1111-4111-8111-111111111111","cwd":"/fixture/repo/subdir","windowId":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"},"identity":{"windowId":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","supervisorPid":401,"supervisorStartedAt":"1700000000000001"}"#
    let samples: [(WindowStatusVerdict, String)] = [
        (.init(state: "online", reason: "window_ready", identity: identity, current: .init(sid: wsSid, childPid: 402, childStartedAt: 1_700_000_000_000_002)),
         origin + #""state":"online","reason":"window_ready","# + head + #","current":{"sid":"11111111-1111-4111-8111-111111111111","childPid":402,"childStartedAt":"1700000000000002"}}"#),
        (.unknown("transitioning", identity), origin + #""state":"unknown","reason":"transitioning","# + head + "}"),
        (.init(state: "online", reason: "window_ready", identity: identity, current: .init(sid: wsSid, childPid: 405, childStartedAt: 1_700_000_000_000_005)),
         origin + #""state":"online","reason":"window_ready","# + head + #","current":{"sid":"11111111-1111-4111-8111-111111111111","childPid":405,"childStartedAt":"1700000000000005"}}"#),
        (.init(state: "confirmed_closed", reason: "window_ended", identity: identity),
         origin + #""state":"confirmed_closed","reason":"window_ended","# + head + "}"),
    ]
    check("window-status JSON: the A, B, C and D contract samples are reproduced byte for byte",
          samples.allSatisfy { windowStatusJSON(wsRequest(), verdict: $0.0, windowID: wsWindow) == $0.1 })
    let added: [(WindowStatusVerdict, String)] = [
        (.init(state: "online", reason: "window_ready", identity: identity,
               current: .init(sid: wsSid, childPid: 402, childStartedAt: 1_700_000_000_000_002, home: "/h", cwd: "/start")),
         origin + #""state":"online","reason":"window_ready","# + head + #","current":{"sid":"11111111-1111-4111-8111-111111111111","childPid":402,"childStartedAt":"1700000000000002","home":"/h","cwd":"/start"}}"#),
        (.init(state: "confirmed_closed", reason: "window_ended", identity: identity,
               closedAt: Date(timeIntervalSince1970: 1_764_547_200.25)),
         origin + #""state":"confirmed_closed","reason":"window_ended","# + head
            + #","closedAt":"2025-12-01T00:00:00.250Z","evidence":"supervisor_closed_record"}"#),
    ]
    check("window-status JSON: home and cwd close current, closedAt and evidence follow identity, byte for byte",
          added.allSatisfy { windowStatusJSON(wsRequest(), verdict: $0.0, windowID: wsWindow) == $0.1 })
    check("window-status JSON: without a window id the origin carries none and no identity is printed",
          windowStatusJSON(wsRequest(nil), verdict: .unknown("origin_id_missing"), windowID: nil)
            == #"{"version":1,"state":"unknown","reason":"origin_id_missing","origin":{"provider":"codex","sid":"11111111-1111-4111-8111-111111111111","cwd":"/fixture/repo/subdir"}}"#)
    // Capture: proved from inside the window, against this process standing in for both generations.
    let root = testScratchRoot.appendingPathComponent("windowstatus-capture")
    let me = getpid(), start = SessionMonitoring.generation(getpid())!
    var monitoring = SessionMonitoring(provider: "codex", supervisorPID: me, supervisorStart: start, childPID: me,
                                       childStart: start, windowId: wsWindow, nonce: "cap-nonce", home: root.path)
    try! monitoring.write(dir: root)
    try! JSONEncoder().encode(CodexSessionBinding(nonce: "cap-nonce", sessionID: wsSid, transcriptPath: "/x"))
        .write(to: root.appendingPathComponent("\(me).codex-binding"))
    let env = ["TALLY_SUPERVISOR_PID": String(me), "TALLY_SUPERVISOR_STARTED_AT": String(start), "TALLY_CODEX_LAUNCH_NONCE": "cap-nonce"]
    func capture(_ sid: String = wsSid, env: [String: String] = env, belongs: Bool = true) -> Result<String, WindowStatusVerdict> {
        captureWindowID(sid: sid, environment: env, reporter: me, stateDir: root, belongs: { _, _, _ in belongs })
    }
    check("window-status capture: from inside the window it returns the window id", capture() == .success(wsWindow))
    check("window-status capture: outside any supervised window it is unknown/origin_id_missing",
          capture(env: [:]) == .failure(.unknown("origin_id_missing")))
    check("window-status capture: a caller not descended from the child is unknown/identity_conflict",
          capture(belongs: false) == .failure(.unknown("identity_conflict")))
    check("window-status capture: another launch's nonce is unknown/identity_conflict",
          capture(env: env.merging(["TALLY_CODEX_LAUNCH_NONCE": "other"]) { $1 }) == .failure(.unknown("identity_conflict")))
    check("window-status capture: a --sid the window is not bound to is unknown/identity_conflict",
          capture("22222222-2222-4222-8222-222222222222") == .failure(.unknown("identity_conflict")))
    monitoring.windowId = nil
    try! monitoring.write(dir: root)
    check("window-status capture: an older supervisor (no window id) is unknown/origin_id_missing",
          capture() == .failure(.unknown("origin_id_missing")))
}

private func runWindowStatusSupervisorChecks() {
    let dir = testScratchRoot.appendingPathComponent("windowstatus-start")
    let me = getpid(), start = SessionMonitoring.generation(getpid())!
    var first = codexWindowStart(pid: me, start: start, dir: dir)
    check("window-status start: a fresh window publishes a starting record under a new lowercase id",
          CodexWindowRecord.read(first.record.windowId, dir: dir)?.phase == .starting
            && first.record.windowId == first.record.windowId.lowercased())
    first.handOver()
    // The first turn ending can open the hand-over gate and first readiness on the same tick.
    first.ready(child: 7, childStart: 8, sessionID: wsSid, rollout: (inode: 1, size: 2))
    check("window-status hand-over: readiness after this image handed over leaves the record mid-transition",
          CodexWindowRecord.read(first.record.windowId, dir: dir)?.phase == .transitioning)
    setenv(codexWindowEnv, first.record.windowId, 1)
    var adopted = codexWindowStart(pid: me, start: start, dir: dir)
    check("window-status start: the next image of the same process adopts a transitioning window and clears the variable",
          adopted.record.windowId == first.record.windowId && getenv(codexWindowEnv) == nil)
    adopted.ready(child: 7, childStart: 8, sessionID: wsSid, rollout: (inode: 1, size: 2))
    check("window-status hand-over: the adopting image's own readiness promotes the record to ready",
          CodexWindowRecord.read(adopted.record.windowId, dir: dir)?.phase == .ready)
    setenv(codexWindowEnv, first.record.windowId, 1)
    let otherGeneration = codexWindowStart(pid: me, start: start + 1, dir: dir)
    check("window-status start: a hand-over naming another process generation is refused (new window id)",
          otherGeneration.record.windowId != first.record.windowId)
    setenv(codexWindowEnv, adopted.record.windowId, 1)
    check("window-status start: a hand-over whose record is not mid-transition is refused",
          codexWindowStart(pid: me, start: start, dir: dir).record.windowId != adopted.record.windowId)
    try! FileManager.default.removeItem(at: CodexWindowRecord.url(adopted.record.windowId, dir: dir))
    adopted.ready(child: 7, childStart: 8, sessionID: wsSid, rollout: (inode: 1, size: 2))
    check("window-status publish: an unchanged fact is not written again",
          CodexWindowRecord.read(adopted.record.windowId, dir: dir) == nil)
    adopted.close()
    check("window-status publish: close writes the closed phase", CodexWindowRecord.read(adopted.record.windowId, dir: dir)?.phase == .closed)
    // The reap evidence the closed record is written on.
    var spawned: pid_t = 0
    let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
    let rc = posix_spawn(&spawned, "/usr/bin/true", nil, nil, argv, environ)
    var own = ChildReaper(pid: spawned)
    _ = own.wait()
    var stranger = ChildReaper(pid: 1)
    _ = stranger.wait()
    check("window-status reap: waitpid returning the child is proof; ECHILD (not our child) is not",
          rc == 0 && own.reaped && !stranger.reaped && !stranger.isRunning)
}
