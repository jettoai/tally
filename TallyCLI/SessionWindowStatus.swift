import Darwin
import Foundation

// `tally session window-status`: whether the Codex window a question was asked in is still there,
// read-only and versioned (B-6051, docs/session-window-status.md).
//
// Three answers. `confirmed_closed` comes from ONE source only: the window record the supervisor
// itself wrote `closed` after reaping its own child (CodexWindowRecord.swift). A roster that does not
// list the window, a sidecar that is gone, a dead pid: each of those is `unknown`, never closed.
// `online` needs every current reading to agree (record, monitoring, presence, both process
// generations, the binding and the rollout it names) and the record and monitoring to read the same
// twice, so no answer is stitched together from two generations.
// Nothing here writes: no state, no logs, no caches (main.swift dispatches before the git cache).
// Its usage text sits beside the other session verbs' in SessionInputCommand.swift.

struct WindowStatusRequest: Equatable {
    var sid: String
    var cwd: String
    var windowID: String?
    var capture: Bool
}

enum WindowStatusArgumentError: String, Error { case invalid = "invalid_arguments", unsupported = "unsupported_version" }

func parseWindowStatusArgs(_ args: [String]) -> Result<WindowStatusRequest, WindowStatusArgumentError> {
    var values: [String: String] = [:]
    var capture = false
    var index = 0
    while index < args.count {
        let flag = args[index]
        if flag == "--capture" {
            if capture { return .failure(.invalid) }
            capture = true
            index += 1
            continue
        }
        guard ["--version", "--sid", "--cwd", "--window-id"].contains(flag), index + 1 < args.count,
              values[flag] == nil else { return .failure(.invalid) }
        values[flag] = args[index + 1]
        index += 2
    }
    guard let version = values["--version"], let number = Int(version) else { return .failure(.invalid) }
    guard number == 1 else { return .failure(.unsupported) }
    guard let sid = values["--sid"], UUID(uuidString: sid) != nil,
          let cwd = values["--cwd"], !cwd.isEmpty,
          values["--window-id"].map({ UUID(uuidString: $0) != nil }) ?? true,
          !(capture && values["--window-id"] != nil) else { return .failure(.invalid) }
    return .success(WindowStatusRequest(sid: sid, cwd: cwd, windowID: values["--window-id"]?.lowercased(),
                                        capture: capture))
}

/// An `Error` only so a capture can hand back the verdict that stopped it as a `Result` failure.
struct WindowStatusVerdict: Equatable, Error {
    struct Identity: Equatable { var windowId: String; var supervisorPid: Int32; var supervisorStartedAt: Int64 }
    /// `home` is the account home the window runs on (monitoring), `cwd` the directory the child's own
    /// SessionStart hook reported (binding), never the caller's `--cwd`.
    struct Current: Equatable {
        var sid: String; var childPid: Int32; var childStartedAt: Int64; var home: String? = nil; var cwd: String? = nil
    }
    var state: String
    var reason: String
    var identity: Identity?
    var current: Current?
    /// When the supervisor wrote the `closed` record: the only evidence `confirmed_closed` rests on.
    var closedAt: Date? = nil

    static func unknown(_ reason: String, _ identity: Identity? = nil) -> Self {
        Self(state: "unknown", reason: reason, identity: identity)
    }
}

/// A process's kernel start time, or why there is none.
enum WindowProcessStart: Equatable { case started(Int64), gone, unreadable }

func windowProcessStart(_ pid: Int32) -> WindowProcessStart {
    guard pid > 0 else { return .gone }
    if let start = SessionMonitoring.generation(pid) { return .started(start) }
    return kill(pid, 0) == -1 && errno == ESRCH ? .gone : .unreadable
}

/// A file read that tells "not there" apart from "could not read".
enum WindowFileRead { case missing, failed, data(Data) }

func readWindowFile(_ url: URL) -> WindowFileRead {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { return errno == ENOENT ? .missing : .failed }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    guard let data = try? handle.readToEnd() else { return .failed }
    return .data(data)
}

private enum Decoded<T> { case missing, failed, value(T) }

private func decodeWindowFile<T: Decodable>(_ type: T.Type, _ url: URL) -> Decoded<T> {
    switch readWindowFile(url) {
    case .missing: return .missing
    case .failed: return .failed
    case .data(let data): return (try? JSONDecoder().decode(type, from: data)).map { .value($0) } ?? .failed
    }
}

/// The verdict for one window id. Every outcome other than a `closed` record is `online` only when
/// each reading checks out, and `unknown` with the first reason that stopped it otherwise.
func evaluateWindowStatus(windowID: String, stateDir: URL = supervisorStateDir, windowsDir: URL = codexWindowsDir,
                          processStart: (Int32) -> WindowProcessStart = windowProcessStart) -> WindowStatusVerdict {
    let id = windowID.lowercased()
    let record: CodexWindowRecord
    switch decodeWindowFile(CodexWindowRecord.self, CodexWindowRecord.url(id, dir: windowsDir)) {
    case .missing: return .unknown("window_not_found")
    case .failed: return .unknown("read_failed")
    case .value(let value): record = value
    }
    guard record.windowId == id else { return .unknown("identity_conflict") }
    let identity = WindowStatusVerdict.Identity(windowId: id, supervisorPid: record.supervisorPID,
                                                supervisorStartedAt: record.supervisorStart)
    func unknown(_ reason: String) -> WindowStatusVerdict { .unknown(reason, identity) }
    /// Why `pid` is not the process started at `start`, or nil when it is.
    func notRunning(_ pid: Int32, since start: Int64) -> WindowStatusVerdict? {
        switch processStart(pid) {
        case .started(start): return nil
        case .unreadable: return unknown("read_failed")
        case .gone, .started: return unknown("monitor_unavailable")
        }
    }
    if record.phase == .closed {
        return WindowStatusVerdict(state: "confirmed_closed", reason: "window_ended", identity: identity,
                                   closedAt: record.updatedAt)
    }
    if let stop = notRunning(record.supervisorPID, since: record.supervisorStart) { return stop }
    if record.phase == .transitioning { return unknown("transitioning") }
    let pid = String(record.supervisorPID)
    let monitoringURL = stateDir.appendingPathComponent(pid + SessionMonitoring.suffix)
    let monitoring: SessionMonitoring
    switch decodeWindowFile(SessionMonitoring.self, monitoringURL) {
    case .missing: return unknown("monitor_unavailable")
    case .failed: return unknown("read_failed")
    case .value(let value): monitoring = value
    }
    guard monitoring.provider == "codex", monitoring.supervisorPID == record.supervisorPID,
          monitoring.supervisorStart == record.supervisorStart, monitoring.windowId == id else {
        return unknown("identity_conflict")
    }
    switch readWindowFile(stateDir.appendingPathComponent(pid)) {
    case .missing: return unknown("monitor_unavailable")
    case .failed: return unknown("read_failed")
    case .data(let data):
        guard data == Data((SessionMonitoring.presencePrefix + String(record.supervisorStart)).utf8) else {
            return unknown("monitor_unavailable")
        }
    }
    guard let childPID = monitoring.childPID, let childStart = monitoring.childStart else {
        return unknown("monitor_unavailable")
    }
    if let stop = notRunning(childPID, since: childStart) { return stop }
    let binding: CodexSessionBinding
    switch decodeWindowFile(CodexSessionBinding.self, stateDir.appendingPathComponent(pid + ".codex-binding")) {
    case .missing: return unknown("binding_missing")
    case .failed: return unknown("read_failed")
    case .value(let value): binding = value
    }
    guard binding.nonce == monitoring.nonce else { return unknown("identity_conflict") }
    // A generation that has not yet proved it can receive (`starting`, or adopted mid-transition and
    // not yet re-proved) is the monitor's to vouch for, and it has not.
    guard record.phase == .ready else { return unknown("monitor_unavailable") }
    guard record.childPID == childPID, record.childStart == childStart, record.sessionID == binding.sessionID else {
        return unknown("identity_conflict")
    }
    var info = stat()
    if stat(binding.transcriptPath, &info) != 0 {
        return unknown(errno == ENOENT ? "binding_unverified" : "read_failed")
    }
    guard UInt64(info.st_ino) == record.rolloutInode, info.st_size >= 0,
          UInt64(info.st_size) >= record.rolloutSize ?? .max, monitoring.inputTTY != nil else {
        return unknown("binding_unverified")
    }
    // Read again: an answer must describe one generation, not the halves of two.
    guard CodexWindowRecord.read(id, dir: windowsDir) == record,
          (try? Data(contentsOf: monitoringURL))
              .flatMap({ try? JSONDecoder().decode(SessionMonitoring.self, from: $0) }) == monitoring,
          processStart(record.supervisorPID) == .started(record.supervisorStart),
          processStart(childPID) == .started(childStart) else {
        return unknown("identity_conflict")
    }
    return WindowStatusVerdict(state: "online", reason: "window_ready", identity: identity,
                               current: .init(sid: binding.sessionID, childPid: childPID, childStartedAt: childStart,
                                             home: monitoring.home, cwd: binding.directory))
}

/// The window id of the supervised Codex window the CALLER runs in, proved the way the session hook
/// proves its reporter (CodexSessionHook.swift): the supervisor's live generation and nonce from the
/// inherited environment, the caller descending from that generation's child, and the child's binding
/// naming `sid`. Returns the id, or the verdict saying why there is none.
func captureWindowID(sid: String, environment: [String: String], reporter: pid_t, stateDir: URL = supervisorStateDir,
                     belongs: (pid_t, pid_t, pid_t) -> Bool = { codexHookBelongsToChild($0, child: $1, supervisor: $2) })
    -> Result<String, WindowStatusVerdict> {
    guard let pid = environment["TALLY_SUPERVISOR_PID"], let supervisor = Int32(pid),
          let start = environment["TALLY_SUPERVISOR_STARTED_AT"].flatMap(Int64.init),
          let nonce = environment["TALLY_CODEX_LAUNCH_NONCE"] else { return .failure(.unknown("origin_id_missing")) }
    let monitoring: SessionMonitoring
    switch decodeWindowFile(SessionMonitoring.self, stateDir.appendingPathComponent(pid + SessionMonitoring.suffix)) {
    case .missing: return .failure(.unknown("monitor_unavailable"))
    case .failed: return .failure(.unknown("read_failed"))
    case .value(let value): monitoring = value
    }
    guard monitoring.isLive, monitoring.provider == "codex", monitoring.supervisorPID == supervisor,
          monitoring.supervisorStart == start else { return .failure(.unknown("monitor_unavailable")) }
    guard monitoring.nonce == nonce, let child = monitoring.childPID,
          belongs(reporter, child, supervisor) else { return .failure(.unknown("identity_conflict")) }
    let binding: CodexSessionBinding
    switch decodeWindowFile(CodexSessionBinding.self, stateDir.appendingPathComponent(pid + ".codex-binding")) {
    case .missing: return .failure(.unknown("binding_missing"))
    case .failed: return .failure(.unknown("read_failed"))
    case .value(let value): binding = value
    }
    guard binding.nonce == nonce, binding.sessionID.lowercased() == sid.lowercased() else {
        return .failure(.unknown("identity_conflict"))
    }
    guard let id = monitoring.windowId, UUID(uuidString: id) != nil else { return .failure(.unknown("origin_id_missing")) }
    return .success(id.lowercased())
}

/// The full v1 answer for one request.
func windowStatusAnswer(_ request: WindowStatusRequest, environment: [String: String] = ProcessInfo.processInfo.environment,
                        reporter: pid_t = getpid()) -> (verdict: WindowStatusVerdict, windowID: String?) {
    var windowID = request.windowID
    if request.capture {
        switch captureWindowID(sid: request.sid, environment: environment, reporter: reporter) {
        case .failure(let verdict): return (verdict, nil)
        case .success(let id): windowID = id
        }
    }
    guard let windowID else { return (.unknown("origin_id_missing"), nil) }
    return (evaluateWindowStatus(windowID: windowID), windowID)
}

// MARK: - JSON (keys in contract order)

private func windowJSONString(_ value: String) -> String {
    let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
    return data.flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
}

private func windowJSONObject(_ pairs: [(String, String)]) -> String {
    "{" + pairs.map { windowJSONString($0.0) + ":" + $0.1 }.joined(separator: ",") + "}"
}

func windowStatusJSON(_ request: WindowStatusRequest, verdict: WindowStatusVerdict, windowID: String?) -> String {
    var origin = [("provider", windowJSONString("codex")), ("sid", windowJSONString(request.sid)),
                  ("cwd", windowJSONString(request.cwd))]
    if let windowID { origin.append(("windowId", windowJSONString(windowID))) }
    var pairs = [("version", "1"), ("state", windowJSONString(verdict.state)),
                 ("reason", windowJSONString(verdict.reason)), ("origin", windowJSONObject(origin))]
    if let identity = verdict.identity {
        pairs.append(("identity", windowJSONObject([("windowId", windowJSONString(identity.windowId)),
            ("supervisorPid", String(identity.supervisorPid)),
            ("supervisorStartedAt", windowJSONString(String(identity.supervisorStartedAt)))])))
    }
    if let current = verdict.current {
        var fields = [("sid", windowJSONString(current.sid)), ("childPid", String(current.childPid)),
                      ("childStartedAt", windowJSONString(String(current.childStartedAt)))]
        if let home = current.home { fields.append(("home", windowJSONString(home))) }
        if let cwd = current.cwd { fields.append(("cwd", windowJSONString(cwd))) }
        pairs.append(("current", windowJSONObject(fields)))
    }
    if let closedAt = verdict.closedAt {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        pairs.append(("closedAt", windowJSONString(formatter.string(from: closedAt))))
        pairs.append(("evidence", windowJSONString("supervisor_closed_record")))
    }
    return windowJSONObject(pairs)
}

func runSessionWindowStatus(args: [String]) -> Int32 {
    let output: String
    let code: Int32
    switch parseWindowStatusArgs(args) {
    case .failure(let error):
        if error == .invalid { fputs(sessionWindowStatusUsage + "\n", stderr) }
        output = windowJSONObject([("version", "1"), ("error", windowJSONObject([("code", windowJSONString(error.rawValue))]))])
        code = 2
    case .success(let request):
        let answer = windowStatusAnswer(request)
        output = windowStatusJSON(request, verdict: answer.verdict, windowID: answer.windowID)
        code = 0
    }
    let line = output + "\n"
    guard fputs(line, stdout) >= 0, fflush(stdout) == 0 else { return 1 }
    return code
}

// MARK: - The status inventory's Codex address

/// The address `tally message codex --home --thread` takes for one live Codex supervisor, from that
/// window's own native binding, or nil when the window cannot be addressed right now. Both halves or
/// neither: the home is the one this generation launched on (`.monitoring`), the thread the one its
/// child's SessionStart hook recorded (`.codex-binding`), never a guess from an account id or from
/// the newest rollout. Read-only, like the rest of this file.
///
/// A binding file outlives the binding: the supervisor drops a rollout it can no longer follow in
/// memory and leaves the file on disk. What it does publish is the terminal it may still write to,
/// cleared the moment its observer gives up (CodexSupervisor.swift), so a supervisor without a
/// window record is addressable only while that terminal stands. One with a window record answers
/// through the window-status query itself, which also sees a replaced or shortened rollout.
func codexStatusAddress(pid: String, dir: URL = supervisorStateDir, windowsDir: URL = codexWindowsDir,
                        processStart: (Int32) -> WindowProcessStart = windowProcessStart)
    -> (home: String, thread: String)? {
    // The live generation, its presence and a verified terminal: what `tally session send` needs.
    guard SessionMonitoring.supportsDirectSend(pid: pid, dir: dir),
          let monitoring = SessionMonitoring.read(pid: pid, dir: dir),
          case .value(let binding) = decodeWindowFile(CodexSessionBinding.self, dir.appendingPathComponent(pid + ".codex-binding")),
          binding.nonce == monitoring.nonce, UUID(uuidString: binding.sessionID) != nil,
          // The rollout it names is under this home and carries this thread (codexHandoffSource's rule).
          let rollout = codexTranscriptURL(path: binding.transcriptPath, home: monitoring.home),
          rollout.lastPathComponent.lowercased().hasSuffix("-" + binding.sessionID.lowercased() + ".jsonl"),
          FileManager.default.fileExists(atPath: rollout.path) else { return nil }
    if let window = monitoring.windowId {
        let verdict = evaluateWindowStatus(windowID: window, stateDir: dir, windowsDir: windowsDir,
                                           processStart: processStart)
        guard verdict.state == "online", let current = verdict.current, current.sid == binding.sessionID,
              current.home == monitoring.home, current.childPid == monitoring.childPID else { return nil }
    }
    // One generation: the registration read again is the one the answer came from.
    guard SessionMonitoring.read(pid: pid, dir: dir) == monitoring else { return nil }
    return (monitoring.home, binding.sessionID)
}
