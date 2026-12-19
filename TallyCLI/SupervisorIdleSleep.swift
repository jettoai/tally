import Darwin
import Foundation

// IDLE SLEEP, THE SUPERVISOR'S HALF (idle-sleep pack B; pack A's `IdleSleepEvidence` decides).
//
// WHAT HAPPENS. About once a minute, at the END of a poll tick and only when nothing else in that tick
// is pending (a relaunch, a typed line, a queued reload, a pin), the station asks A's decision for this
// window and writes the answer to the shadow log. With `enabled` false that is all it does. With it
// true and an `eligible` answer it reads everything again, asks `confirm` (same child, start time,
// session and generations), and only then sends ONE SIGTERM to its own child. It never sends a second,
// never KILLs, and a child that outlives the grace is logged once and left alone.
//
// WHEN THE CHILD IS GONE the supervisor stays (the caller's loop tail calls `sleep` instead of leaving):
// it puts the terminal back, drops what the dead child left queued, prints
// `Sleeping after <n> hours idle. Press Enter to resume.`, publishes `state: sleeping` and waits for a
// line. Enter resumes the SAME session id on the SAME account (`claude --resume <id>`) unless another
// live window holds that conversation; any failure keeps the prompt so Enter can be pressed again. An
// external TERM or HUP, or the terminal closing, ends the supervisor through the ordinary exit path.
//
// WHAT IT DOES NOT DO. No SIGKILL, no TERM to anything but its own child, no self-update while asleep
// (the next tick of the resumed child plans it), and no second sleep until a full threshold has passed
// since the wake (a resume does not move the conversation clock, so without that the window would go
// straight back down a minute after Enter).
//
// NAMED BLIND SPOTS. (1) The descendants gate recognises an MCP server by the word `mcp` or
// `modelcontextprotocol` in its command line and refuses everything else under the child; a wrapper that
// hides that text blocks sleep (safe side). (2) The draft gate is the supervisor's keystroke heuristic,
// no pane read. (3) A child that exits by itself between `confirm` and the TERM is treated as asleep.

/// How long a TERMed child may take before the station says so (once; nothing is resent).
let idleSleepTermGrace: TimeInterval = 20

/// What one tick reads from the supervisor's own scope, taken fresh every time the station asks.
struct IdleSleepSample {
    var sessionID: String?
    var transcript: URL?
    var quiet: Bool
    var keyboardIdle: Bool
    var draftSuspected: Bool
}

/// Test seam: the supervisor test fixture replaces the decision and the cadence. Nil in production, and
/// there is no environment switch that sets it.
struct IdleSleepSeam {
    var interval: TimeInterval
    var termGrace: TimeInterval = idleSleepTermGrace
    var decide: (IdleSleepReadings) -> IdleSleepDecision
    var confirm: (FfiSleepToken, IdleSleepReadings) -> Bool
}
nonisolated(unsafe) var idleSleepSeam: IdleSleepSeam?

struct IdleSleepIntent: Equatable {
    let token: FfiSleepToken
    let sessionID: String
    let hours: Double
    let sentAt: Date
}

/// One supervisor's sleep station. Lives outside the child loop; `arm` resets it for each child.
struct IdleSleepStation {
    private(set) var intent: IdleSleepIntent?
    private var active = false
    private var childPID: pid_t = 0
    private var childStart: String?
    private var windowClass: FfiWindowClass = .unresolved
    private var pmWindow: IdleSleepGate = .unknown
    private var evidence: IdleSleepEvidence?
    private var nextCheck = Date.distantPast
    private var shadowKey: String?
    private var termLogged = false
    private var wokeAt: Date?
    private let savedTermios: termios?
    private let settingsFile: URL
    private let shadowFile: URL
    private let logFile: URL
    var terminate: (pid_t) -> Void = { kill($0, SIGTERM) }

    init(settingsFile: URL = idleSleepSettingsFile, shadowFile: URL = idleSleepShadowFile,
         logFile: URL = handoffLog) {
        var attributes = termios()
        savedTermios = isatty(STDIN_FILENO) == 1 && tcgetattr(STDIN_FILENO, &attributes) == 0 ? attributes : nil
        self.settingsFile = settingsFile
        self.shadowFile = shadowFile
        self.logFile = logFile
    }

    /// A new child: forget everything that belonged to the last one.
    mutating func arm(child: pid_t, judge: ClaudeWindowJudge, cwd: String, project: PickProject,
                      enabled: Bool = true, now: Date = Date()) {
        active = enabled
        intent = nil
        termLogged = false
        shadowKey = nil
        childPID = child
        childStart = processIdentity(child).map { String($0.startedAt) }
        evidence = IdleSleepEvidence(judge: judge)
        windowClass = project.worktree != nil ? .line : (gitCheckout(cwd: cwd) != nil ? .main : .unresolved)
        pmWindow = idleSleepIsPMWindow(cwd: cwd)
        // Spread the first look of a fleet of supervisors started together.
        nextCheck = now.addingTimeInterval(Double(getpid()).truncatingRemainder(dividingBy: checkInterval))
    }

    /// How often the station looks: once a minute, unless the test seam says otherwise.
    private var checkInterval: TimeInterval { idleSleepSeam?.interval ?? 60 }

    private func hours(_ policy: IdleSleepPolicy) -> Double {
        windowClass == .main ? policy.mainHours : policy.lineHours
    }

    private func readings(_ policy: IdleSleepPolicy, _ sample: IdleSleepSample, _ now: Date,
                          expensive: Bool) -> IdleSleepReadings {
        let identity: IdleSleepGate
        if let seen = processIdentity(childPID), let childStart, isatty(STDIN_FILENO) == 1 {
            identity = String(seen.startedAt) == childStart && seen.parent == getpid() ? .clear : .blocked
        } else {
            identity = .unknown
        }
        return IdleSleepReadings(
            now: now, policy: policy, windowClass: windowClass, pmWindow: pmWindow, childPid: Int(childPID),
            childStart: childStart, sessionID: sample.sessionID, identity: identity,
            transcriptQuiet: sample.quiet, transcriptModifiedAt: nil,
            descendants: expensive ? idleSleepDescendants(of: childPID) : .clear,
            keyboard: sample.keyboardIdle ? .clear : .blocked, draft: sample.draftSuspected ? .blocked : .clear,
            pendingAction: .clear)
    }

    private func decide(_ r: IdleSleepReadings, _ sample: IdleSleepSample) -> IdleSleepDecision {
        if let seam = idleSleepSeam { return seam.decide(r) }
        return evidence?.decide(r, transcript: sample.transcript) ?? .deferred(reason: "no_evidence")
    }

    private mutating func record(_ decision: IdleSleepDecision, _ r: IdleSleepReadings, enabled: Bool) {
        let key = "\(decision.reason)|\(enabled)"
        guard key != shadowKey else { return }
        shadowKey = key
        let age = evidence?.lastClock?.at.map { r.now.timeIntervalSince($0) / 3600 }
        appendIdleSleepShadowLine(
            idleSleepShadowLine(at: r.now, window: idleSleepWindowName(r.sessionID), windowClass: windowClass,
                                ageHours: age, decision: decision, enabled: enabled), to: shadowFile)
    }

    /// One poll tick. `busy` is true when anything else in the tick has work pending: the station yields.
    mutating func tick(now: Date = Date(), busy: Bool, sample: () -> IdleSleepSample) {
        guard active else { return }
        if let intent {
            if !termLogged, now.timeIntervalSince(intent.sentAt) > (idleSleepSeam?.termGrace ?? idleSleepTermGrace) {
                termLogged = true
                appendHandoffLine(idleSleepLine("term-timeout", intent), to: logFile)
            }
            return
        }
        guard !busy, now >= nextCheck else { return }
        nextCheck = now.addingTimeInterval(checkInterval)
        let policy = readIdleSleepPolicy(file: settingsFile)
        // Cheap evidence first; the process table is only walked for a window that could sleep.
        var first = sample()
        var r = readings(policy, first, now, expensive: false)
        var decision = decide(r, first)
        if case .eligible = decision {
            first = sample()
            r = readings(policy, first, now, expensive: true)
            decision = decide(r, first)
        }
        if case .eligible = decision, let woke = wokeAt, now.timeIntervalSince(woke) < hours(policy) * 3600 {
            decision = .refused(reason: "woken_recently")
        }
        record(decision, r, enabled: policy.enabled)
        guard policy.enabled, case .eligible(let token) = decision, let id = r.sessionID else { return }
        // The last look, on fresh readings and a freshly read policy, right before the signal.
        let again = readIdleSleepPolicy(file: settingsFile)
        let last = sample()
        let fresh = readings(again, last, Date(), expensive: true)
        let confirmed = idleSleepSeam?.confirm(token, fresh)
            ?? evidence?.confirm(token, readings: fresh, transcript: last.transcript) ?? false
        guard again.enabled, confirmed else {
            record(.deferred(reason: "confirm_failed"), fresh, enabled: again.enabled)
            return
        }
        let sent = IdleSleepIntent(token: token, sessionID: id, hours: hours(again), sentAt: Date())
        intent = sent
        appendHandoffLine(idleSleepLine("term-sent", sent), to: logFile)
        terminate(childPID)
    }

    private func idleSleepLine(_ event: String, _ intent: IdleSleepIntent) -> String {
        "\(ISO8601DateFormatter().string(from: Date())) idle-sleep \(event) pid=\(getpid()) child=\(childPID) "
            + "window=\(idleSleepWindowName(intent.sessionID))\n"
    }

    // MARK: - Asleep

    /// The child ended after our TERM. Keep the terminal and the supervisor, wait for Enter, and return the
    /// launch arguments of the resumed session; nil when the supervisor should leave instead.
    mutating func sleep(account: Snapshot.Account, project: PickProject, cwd: String, slug: String,
                        cli: String, launchArgs: [String], supervisorVersion: String?,
                        state: inout SessionStateWriter) -> [String]? {
        guard let slept = intent else { return nil }
        intent = nil
        active = false
        let pid = String(getpid())
        // What belonged to the child that is gone.
        try? FileManager.default.removeItem(at: supervisorChildFile(pid: pid))
        clearTranscriptIdentity(pid: pid)
        clearStatuslineModel(pid: pid)
        clearDriftState(pid: pid)
        restoreTerminalForSleep()
        let hours = String(format: "%g", slept.hours)
        state.sync(.sleeping, reason: nil,
                   identity: SessionIdentity(accountID: account.id, directory: project.path, project: project.name,
                                             worktree: project.worktree, model: nil, childPid: nil,
                                             supervisorVersion: supervisorVersion), pid: pid)
        // The state is written before the prompt is printed, so a reader that sees the prompt finds `sleeping` on disk.
        say("\r\nSleeping after \(hours) hours idle. Press Enter to resume.\r\n")
        let file = URL(fileURLWithPath: account.launchHome ?? "").appendingPathComponent("projects/\(slug)")
            .appendingPathComponent("\(slept.sessionID).jsonl")
        while idleSleepWaitForEnter() {
            let holders = Set(conversationHolders(in: cwd, excluding: pid).keys)
            let resolvable = FileManager.default.isExecutableFile(atPath: resolveProviderExecutable(cli))
            if let reason = idleSleepResumeBlocker(sessionID: slept.sessionID, cwd: cwd, transcript: file,
                                                   holders: holders, cliResolvable: resolvable) {
                say("Cannot resume: \(reason). Press Enter to try again.\r\n")
                continue
            }
            wokeAt = Date()
            appendHandoffLine(idleSleepLine("wake", slept), to: logFile)
            return relaunchArgs(launchArgs, sessionID: slept.sessionID, sameAccount: true)
        }
        return nil
    }

    private func restoreTerminalForSleep() {
        guard isatty(STDIN_FILENO) == 1 else { return }
        say(childExitTerminalReset)
        var attributes = savedTermios ?? termios()
        if savedTermios == nil || attributes.c_lflag & tcflag_t(ICANON) == 0 {
            tcgetattr(STDIN_FILENO, &attributes)
            attributes.c_lflag |= tcflag_t(ICANON | ISIG | ECHO | ECHOE | ECHOK | IEXTEN)
            attributes.c_iflag |= tcflag_t(ICRNL | BRKINT | IXON)
            attributes.c_oflag |= tcflag_t(OPOST | ONLCR)
        }
        tcsetattr(STDIN_FILENO, TCSANOW, &attributes)
        // Whatever the dead child left queued (terminal answers, stray keys) must not count as an Enter.
        drainTerminalInput()
    }
}

/// What a terminal needs after a full-screen program ended without cleaning up (the same bytes
/// WorktreeKill.swift sends, which keeps its own copy private): mouse tracking, bracketed paste and focus
/// reporting off, out of the alternate screen, cursor back, attributes reset.
let childExitTerminalReset = "\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l"
    + "\u{1B}[?2004l\u{1B}[?1004l\u{1B}[?1049l\u{1B}[?47l\u{1B}[?25h\u{1B}[0m"

private func say(_ text: String) {
    _ = text.withCString { write(STDOUT_FILENO, $0, strlen($0)) }
}

/// Block until a line arrives on the terminal. False when the supervisor should leave: a termination
/// signal, the terminal hanging up or reaching end of input.
@inline(never)   // a resident loop: kept a symbol of its own so tests/supervisor-stackgate can name it
func idleSleepWaitForEnter(fd: Int32 = STDIN_FILENO) -> Bool {
    var watched = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    while supervisorTerminationSignal == 0 {
        watched.revents = 0
        let ready = poll(&watched, 1, 1000)
        if ready < 0 { if errno == EINTR { continue }; return false }
        if ready == 0 { continue }
        if watched.revents & Int16(POLLIN) != 0 {
            var buffer = [UInt8](repeating: 0, count: 256)
            let count = read(fd, &buffer, buffer.count)
            if count > 0 { if buffer[..<count].contains(where: { $0 == 10 || $0 == 13 }) { return true }; continue }
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            return false
        }
        if watched.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { return false }
    }
    return false
}

/// Why this session cannot be resumed right now, or nil when it can.
func idleSleepResumeBlocker(sessionID: String, cwd: String, transcript: URL, holders: Set<String>,
                            cliResolvable: Bool) -> String? {
    var isDirectory: ObjCBool = false
    if !FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory) || !isDirectory.boolValue {
        return "the folder is gone"
    }
    if !FileManager.default.isReadableFile(atPath: transcript.path) { return "the conversation file is gone" }
    if holders.contains(sessionID) { return "another window holds this conversation" }
    if !cliResolvable { return "claude cannot be found" }
    return nil
}

/// The PM window is the one whose real directory is `~/.claude`.
func idleSleepIsPMWindow(cwd: String) -> IdleSleepGate {
    let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path
    return realpathString(cwd) == realpathString(home) ? .blocked : .clear
}

// MARK: - Descendants

/// Whether anything under the child other than recognised MCP servers (and what they started) is
/// alive. `.unknown` when the table or a needed command line cannot be read.
func idleSleepDescendantsGate(child: pid_t, table: [HandoffProcess],
                              arguments: (pid_t) -> [String]?) -> IdleSleepGate {
    guard !table.isEmpty else { return .unknown }
    let below = childTreeDescendants(of: child, in: table)
    var benign = Set<pid_t>()
    var unreadable = false
    for root in below where root.parent == child {
        guard let argv = arguments(root.pid) else { unreadable = true; continue }
        guard idleSleepIsMCPServer(argv) else { return .blocked }
        benign.insert(root.pid)
        for process in childTreeDescendants(of: root.pid, in: table) { benign.insert(process.pid) }
    }
    if below.contains(where: { !benign.contains($0.pid) }) { return unreadable ? .unknown : .blocked }
    return .clear
}

func idleSleepIsMCPServer(_ argv: [String]) -> Bool {
    let text = argv.joined(separator: " ").lowercased()
    return text.contains("mcp") || text.contains("modelcontextprotocol")
}

private func idleSleepDescendants(of child: pid_t) -> IdleSleepGate {
    idleSleepDescendantsGate(child: child, table: handoffProcessTable(), arguments: idleSleepArguments)
}

/// A process's argument vector, from `KERN_PROCARGS2`; it never leaves the caller's boolean test.
func idleSleepArguments(_ pid: pid_t) -> [String]? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
    return idleSleepArguments(procargs: Array(buffer.prefix(size)))
}

/// The argument vector inside a `KERN_PROCARGS2` buffer: a little-endian count, the executable path, NUL
/// padding, then that many NUL-terminated arguments (the environment follows and is not read).
func idleSleepArguments(procargs data: [UInt8]) -> [String]? {
    guard data.count > 4 else { return nil }
    let count = Int(data[0]) | Int(data[1]) << 8 | Int(data[2]) << 16 | Int(data[3]) << 24
    var index = 4
    while index < data.count, data[index] != 0 { index += 1 }
    while index < data.count, data[index] == 0 { index += 1 }
    var arguments: [String] = []
    while arguments.count < count, index < data.count {
        var end = index
        while end < data.count, data[end] != 0 { end += 1 }
        arguments.append(String(decoding: data[index..<end], as: UTF8.self))
        index = end + 1
    }
    return arguments.count == count ? arguments : nil
}

// Never checkpoint a sleep that has already signalled its child. Rebind to
// the restored judge and re-read the conversation clock on the next check.
extension IdleSleepStation: Codable {
    private struct Checkpoint: Codable {
        enum Window: String, Codable { case line, main, unresolved }
        enum Gate: String, Codable { case clear, blocked, unknown }

        let active: Bool
        let childPID: pid_t
        let childStart: String?
        let window: Window
        let pm: Gate
        let nextCheck: Date
        let shadowKey: String?
        let wokeAt: Date?
        let mode: Data?
        let settingsFile: URL
        let shadowFile: URL
        let logFile: URL
    }

    func encode(to encoder: Encoder) throws {
        guard intent == nil else {
            throw EncodingError.invalidValue(childPID, .init(codingPath: encoder.codingPath,
                                                              debugDescription: "Sleep in progress"))
        }
        let window: Checkpoint.Window = switch windowClass {
        case .line: .line
        case .main: .main
        case .unresolved: .unresolved
        }
        let pm: Checkpoint.Gate = switch pmWindow {
        case .clear: .clear
        case .blocked: .blocked
        case .unknown: .unknown
        }
        let mode = savedTermios.map { value in withUnsafeBytes(of: value) { Data($0) } }
        try Checkpoint(active: active, childPID: childPID, childStart: childStart, window: window,
                       pm: pm, nextCheck: nextCheck, shadowKey: shadowKey, wokeAt: wokeAt, mode: mode,
                       settingsFile: settingsFile, shadowFile: shadowFile, logFile: logFile).encode(to: encoder)
    }

    init(from decoder: Decoder) throws {
        let saved = try Checkpoint(from: decoder)
        active = saved.active
        childPID = saved.childPID
        childStart = saved.childStart
        windowClass = switch saved.window {
        case .line: .line
        case .main: .main
        case .unresolved: .unresolved
        }
        pmWindow = switch saved.pm {
        case .clear: .clear
        case .blocked: .blocked
        case .unknown: .unknown
        }
        nextCheck = saved.nextCheck
        shadowKey = saved.shadowKey
        wokeAt = saved.wokeAt
        if let data = saved.mode {
            guard data.count == MemoryLayout<termios>.size else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                        debugDescription: "Incompatible terminal attributes"))
            }
            var attributes = termios()
            _ = withUnsafeMutableBytes(of: &attributes) { data.copyBytes(to: $0) }
            savedTermios = attributes
        } else {
            savedTermios = nil
        }
        settingsFile = saved.settingsFile
        shadowFile = saved.shadowFile
        logFile = saved.logFile
    }

    mutating func rebindAfterUpgrade(judge: ClaudeWindowJudge) {
        evidence = IdleSleepEvidence(judge: judge)
    }
}
