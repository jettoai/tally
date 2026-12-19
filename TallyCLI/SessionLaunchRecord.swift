import Foundation

/// HOW A SUPERVISED SESSION WAS LAUNCHED, kept beside its presence entry in `supervisorStateDir` as
/// `<supervisorPID>.launch` so a later build can open the same session again after a reboot: the
/// directory it ran in, the NON-SECRET arguments it was started with (`safeLaunchArgs`), the tmux
/// session it lived in and the terminal program it was typed into. Written once at start-up by both supervisors.
///
/// The same rules as every other document on that track: best-effort (a failed write costs the
/// restore, never the session), read only while the supervisor is alive (a dead pid's file is
/// swept with the rest by suffix, `supervisorStateSuffixes`), and fields are only ever ADDED. A
/// field added later must be optional, so a record an older build wrote still decodes.
///
/// A record that carries `typedAxes` says which model and effort flags in `args` the person typed.
/// One without it predates the field, and a reader treats every such flag in it as injected by Tally.
///
/// NO CREDENTIAL IS EVER HERE, by construction: `args` is an allow-list of the options a reopen needs
/// (session id, model, effort, worktree, continue). The prompt, `--mcp-config`, `--settings`, codex's
/// `-c key=value` and every option not named below are dropped with their values, because an inline
/// JSON or a config override can carry a token. The file is also created owner-only.
struct SessionLaunchRecord: Codable, Equatable {
    var cwd: String
    /// The allow-listed part of the arguments after `tally claude` / `tally codex` (`safeLaunchArgs`).
    var args: [String]
    /// `#S` of the tmux session the supervisor runs in; empty outside tmux or when tmux did not answer.
    var tmuxSession: String
    /// `$TERM_PROGRAM` (ghostty, Apple_Terminal, iTerm.app, tmux...); empty when unset.
    var terminal: String
    /// "claude" or "codex".
    var provider: String
    /// The axes ("model", "effort") whose flag in `args` the person typed at launch. nil means
    /// unknown (see the header); the Claude supervisor's fresh launch always writes it.
    var typedAxes: [String]? = nil
    /// The pair this session is pinned to (`tally model`, or an adopted `/model`); nil when none.
    var pin: SessionLaunchPin? = nil
    /// `$TMUX_PANE` of the supervisor, the key its screen reads go through (`tmuxPaneCapture`); ""
    /// outside tmux; nil for a record that predates the field, which `sessionInTmux` infers from the
    /// other two fields. A supervisor that self-updates keeps its first record (`publishSessionLaunch`),
    /// so one started before this field existed stays nil until that window is reopened.
    var tmuxPane: String? = nil
    /// `$HC_TERMINAL_ID` of the supervisor, the herdr terminal its screen reads go through when there
    /// is no tmux pane; nil outside herdr, so records written outside herdr (the restart replay strings
    /// tally-pro holds too) keep their exact shape.
    var herdrTerminal: String? = nil
}

struct SessionLaunchPin: Codable, Equatable {
    var model: String?
    var effort: String?
    /// `PinSource` raw values (B-6067), kept as text so a word a later build adds cannot make an
    /// older reader drop the whole record. nil is unknown, read as explicit.
    var modelSource: String? = nil
    var effortSource: String? = nil
    /// When each axis was chosen, epoch seconds (B-6067); nil is unknown.
    var modelSetAt: Double? = nil
    var effortSetAt: Double? = nil
}

extension SessionLaunchPin {
    /// nil when nothing usable is pinned. The values are held to the launch-axis rules, so the
    /// record cannot carry anything else into a reopen's command line.
    init?(_ pin: SessionModelPin?) {
        let model = pin?.model.flatMap { isLaunchAxisValue($0) ? $0 : nil }
        let effort = pin?.effort.flatMap { isClaudeEffortName($0) ? $0 : nil }
        guard model != nil || effort != nil else { return nil }
        self.init(model: model, effort: effort,
                  modelSource: model == nil ? nil : pin?.modelSource?.rawValue,
                  effortSource: effort == nil ? nil : pin?.effortSource?.rawValue,
                  modelSetAt: model == nil ? nil : pin?.modelSetAt,
                  effortSetAt: effort == nil ? nil : pin?.effortSetAt)
    }
}

/// Registered by literal in `supervisorStateSuffixes` (PendingNotice.swift), which keeps that list
/// free of a dependency on this file; a test holds the two spellings together.
let sessionLaunchSuffix = ".launch"

func sessionLaunchFile(pid: String, dir: URL = supervisorStateDir) -> URL {
    dir.appendingPathComponent(pid + sessionLaunchSuffix)
}

extension SessionLaunchRecord {
    /// Atomic and owner-only FROM CREATION: the temp file is opened with mode 0600 (a write-then-chmod
    /// leaves a 0644 window, measured), then renamed over the record. Best-effort: nothing is thrown.
    func write(pid: String, dir: URL = supervisorStateDir) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(self) else { return }
        let file = sessionLaunchFile(pid: pid, dir: dir)
        let temp = file.path + ".tmp"
        unlink(temp)
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        let wrote = (try? FileHandle(fileDescriptor: fd, closeOnDealloc: true).write(contentsOf: data)) != nil
        if !wrote || rename(temp, file.path) != 0 { unlink(temp) }
    }

    /// The record of a LIVE supervisor, or nil when there is none, it is damaged, or the pid is no
    /// longer a supervisor of ours. `isLive` is injectable so a test needs no real process.
    static func read(pid: String, dir: URL = supervisorStateDir,
                     isLive: ((pid_t) -> Bool)? = nil) -> SessionLaunchRecord? {
        guard let number = pid_t(pid) else { return nil }
        let live = isLive ?? { supervisorPresenceIsLive(pid: $0, dir: dir) }
        guard live(number),
              let data = try? Data(contentsOf: sessionLaunchFile(pid: pid, dir: dir)) else { return nil }
        return try? JSONDecoder().decode(SessionLaunchRecord.self, from: data)
    }

    /// The record for a launch happening now. `typed` is nil when what the person typed is not
    /// known; an axis is listed only when the kept arguments still carry its flag. `tmuxName` is
    /// asked only when `$TMUX` is set.
    static func current(provider: String, args: [String], cwd: String,
                        typed: FollowAxes? = nil, pin: SessionModelPin? = nil,
                        environment: [String: String] = ProcessInfo.processInfo.environment,
                        tmuxName: () -> String? = { sessionLaunchTmuxName() }) -> SessionLaunchRecord {
        let inTmux = !(environment["TMUX"] ?? "").isEmpty
        let kept = safeLaunchArgs(provider: provider, args)
        let typedAxes = typed.map { typed in
            [("model", typed.model), ("effort", typed.effort)]
                .filter { axis, wasTyped in wasTyped && carriesFlag(kept, "--" + axis) }.map(\.0)
        }
        return SessionLaunchRecord(cwd: realpathString(cwd), args: kept,
                                   tmuxSession: inTmux ? (tmuxName() ?? "") : "",
                                   terminal: environment["TERM_PROGRAM"] ?? "", provider: provider,
                                   typedAxes: typedAxes, pin: SessionLaunchPin(pin),
                                   tmuxPane: environment["TMUX_PANE"] ?? "",
                                   herdrTerminal: environment["HC_TERMINAL_ID"].flatMap { $0.isEmpty ? nil : $0 })
    }
}

/// Whether the window this record describes runs in tmux; nil when the record cannot say (none, or
/// too little in it). `tmuxPane` is exact. A record from before that field can only PROVE tmux: a
/// session name (set only when `$TMUX` was) or `TERM_PROGRAM` "tmux". It cannot prove the opposite,
/// because a tmux whose name query timed out leaves the same empty name, and an outer `TERM_PROGRAM`
/// (ghostty) is what tmux older than 3.2 keeps, so that record is nil rather than false.
func sessionInTmux(_ record: SessionLaunchRecord?) -> Bool? {
    guard let record else { return nil }
    if let pane = record.tmuxPane { return !pane.isEmpty }
    if !record.tmuxSession.isEmpty || record.terminal == "tmux" { return true }
    return nil
}

/// Options whose value is a plain name or id, so both are safe to keep: the conversation to resume, the
/// model, the effort and the worktree. `-m` is codex's model; claude has no `-m`.
private let safeLaunchValueOptions: Set<String> = [
    "--resume", "-r", "--model", "-m", "--effort", "--worktree", "-w",
]

/// The part of a launch worth keeping, as an ALLOW-LIST: everything not named here is dropped, with
/// its value, so a flag Tally has never heard of cannot carry a secret into the file. Kept: the
/// options in `safeLaunchValueOptions` (separated or `--opt=value`, a value only when it is not
/// itself an option, since `-w` takes an optional one), `--continue` / `--fork-session`, claude's
/// `-c` (codex's `-c` is a config override and goes, except the update-menu switch), and for codex a `resume` / `fork` subcommand
/// with the session id behind it. A bare `--` ends the options and the tail is the prompt.
func safeLaunchArgs(provider: String, _ args: [String]) -> [String] {
    var kept: [String] = []
    let session = provider == "codex" ? codexSubcommand(optionsOnly(args)) : nil
    var sessionKept = false
    var index = 0
    while index < args.count {
        let token = args[index]
        index += 1
        if token == "--" { break }
        let name = token.hasPrefix("--") ? String(token.split(separator: "=", maxSplits: 1)[0]) : token
        if safeLaunchValueOptions.contains(name) {
            kept.append(token)
            if name == token, index < args.count, !args[index].hasPrefix("-") { kept.append(args[index]); index += 1 }
        } else if token == "--continue" || token == "--fork-session" || (token == "-c" && provider == "claude") {
            kept.append(token)
        } else if provider == "codex", token == "-c", index < args.count, isUpdateCheckOverride(args[index]) {
            kept += [token, args[index]]
            index += 1
        } else if let session, !sessionKept, token == session, ["resume", "fork"].contains(token) {
            sessionKept = true
            kept.append(token)
            if index < args.count, !args[index].hasPrefix("-") { kept.append(args[index]); index += 1 }
        }
    }
    return kept
}

/// Publish this supervisor's launch record. A self-update exec (`resumed`) keeps the record the
/// first image wrote and brings only its pin up to date: the arguments it inherited were rewritten
/// for the new child, and the original launch is the one worth reopening. With no record to keep,
/// what those arguments hold was not typed as far as anyone can tell.
func publishSessionLaunch(provider: String, args: [String], typed: FollowAxes? = nil,
                          pin: SessionModelPin? = nil, cwd: String, pid: String,
                          resumed: Bool, dir: URL = supervisorStateDir) {
    if resumed, FileManager.default.fileExists(atPath: sessionLaunchFile(pid: pid, dir: dir).path) {
        rewriteSessionLaunchPin(pin, pid: pid, dir: dir)
        return
    }
    SessionLaunchRecord.current(provider: provider, args: args, cwd: cwd,
                                typed: resumed ? nil : typed, pin: pin).write(pid: pid, dir: dir)
}

/// Change the `pin` of the record on disk and nothing else. False when there is no readable record.
@discardableResult
private func rewriteSessionLaunchPin(_ pin: SessionModelPin?, pid: String, dir: URL) -> Bool {
    guard let data = try? Data(contentsOf: sessionLaunchFile(pid: pid, dir: dir)),
          var record = try? JSONDecoder().decode(SessionLaunchRecord.self, from: data) else { return false }
    let next = SessionLaunchPin(pin)
    if record.pin != next {
        record.pin = next
        record.write(pid: pid, dir: dir)
    }
    return true
}

/// The poll tick's half: write the record again when the session's pin is no longer the one it
/// holds, which covers `tally model`, an adopted `/model` and `--auto` in one place.
func syncSessionLaunchPin(_ pin: SessionModelPin, recorded: inout SessionModelPin, pid: String,
                          dir: URL = supervisorStateDir) {
    guard pin != recorded || pin.modelSetAt != recorded.modelSetAt
            || pin.effortSetAt != recorded.effortSetAt,
          rewriteSessionLaunchPin(pin, pid: pid, dir: dir) else { return }
    recorded = pin
}

/// The name of the tmux session this process runs in, or nil when tmux does not answer in time.
func sessionLaunchTmuxName(timeout: TimeInterval = 2) -> String? {
    let name = runWithTimeout("/usr/bin/env", ["tmux", "display-message", "-p", "#S"], timeout: timeout)
    return (name?.isEmpty ?? true) ? nil : name
}

/// How a short-lived program ended, with its trimmed standard output when it exited zero.
enum CommandRun: Equatable {
    case output(String), spawnFailed, timedOut, exited(Int32)
}

/// `runCommand` for a caller that does not care why there is no output.
func runWithTimeout(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> String? {
    guard case .output(let text) = runCommand(executable, arguments, timeout: timeout) else { return nil }
    return text
}

/// Run a program, terminating it if it is still running after `timeout` seconds. Output is read
/// after exit, which is safe only for the few bytes the callers here expect.
func runCommand(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> CommandRun {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let output = Pipe()
    let reader = output.fileHandleForReading
    defer { try? reader.close() }
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    guard (try? process.run()) != nil else { return .spawnFailed }
    if done.wait(timeout: .now() + timeout) == .timedOut {
        process.terminate()
        return .timedOut
    }
    guard process.terminationStatus == 0 else { return .exited(process.terminationStatus) }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    return .output(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}
