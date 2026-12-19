import Darwin
import Foundation

// Process endpoints for rust/crates/ptycheck/src/window_status.rs (B-6051). The supervisor is the real `runCodexSupervised`,
// started once by the runner and started AGAIN by the real hand-off exec (`tally codex --account <b>
// resume <thread> ...`), which this binary answers by supervising the same way on account b's home.
// The child is a fake native Codex: it reports SessionStart through the real hook recorder, writes one
// fresh turn so the supervisor can prove receive capability, captures its window id from inside the
// window through the real query, and then waits. Two files under the isolated home steer it:
// `ws-hold` (present: do not start yet, the hand-off latch) and `ws-child-exit` (present: exit 0).

private let wsThreadEnv = "TALLY_TEST_WS_THREAD"
private let wsSupervisorEnv = "TALLY_TEST_WS_SUPERVISOR"
private let wsChildEnv = "TALLY_TEST_WS_CHILD"

/// main.swift's first call. The query answers itself; then the PTY trampoline, so the fake child runs
/// as the program it execs, on its controlling terminal; then the two fixture halves.
func runWindowStatusDispatchIfRequested() {
    let args = CommandLine.arguments
    if args.count >= 3, args[1] == "session", args[2] == "window-status" {
        exit(runSessionWindowStatus(args: Array(args.dropFirst(3))))
    }
    // The session rows `tally status --json` prints (B-6070), with that encoder's settings.
    if args.count == 2, args[1] == "--status-sessions-json" {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try! encoder.encode(sessionReadings(identity: { _ in (nil, nil) }).sessions)
        print(String(decoding: data, as: UTF8.self))
        exit(0)
    }
    runCodexPTYChildIfRequested()
    runWindowStatusPTYSupervisorIfRequested()
    runFirstPromptPTYChildIfRequested()
    runWindowStatusPTYChildIfRequested()
}

/// The supervisor half: the runner's first launch, or the image a hand-off exec'd into.
private func runWindowStatusPTYSupervisorIfRequested() {
    let args = CommandLine.arguments
    var name = "ws-a"
    var codexArgs: [String] = []
    if args.count == 3, args[1] == "--window-status-pty-fixture", UUID(uuidString: args[2]) != nil {
        setenv(wsThreadEnv, args[2], 1)
        setenv(wsSupervisorEnv, "1", 1)
        setenv(wsChildEnv, "1", 1)
    } else if getenv(wsSupervisorEnv) != nil, args.count >= 4, args[1] == "codex", args[2] == "--account" {
        name = args[3]
        codexArgs = Array(args.dropFirst(4))
    } else if args.count == 2, args[1] == fpSupervisorArg {
        // The first-prompt driver (rust/crates/ptycheck/src/codex_first_prompt.rs): the same real supervisor
        // around a fresh fake Codex; the child's mode and byte log come in its environment.
    } else {
        return
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("ws-accounts/" + name).path
    let account = Snapshot.Account(id: "codex:" + name, provider: "codex", label: name, plan: nil, launchHome: home,
        sessionRemaining: 100, weeklyRemaining: 100, modelRemaining: nil, sessionResetsAt: nil, weeklyResetsAt: nil,
        modelResetsAt: nil, modelWindowName: nil, resetCreditsAvailable: nil, isStale: false, error: nil,
        refreshedAt: Date(), lastRefreshFailed: false)
    runCodexSupervised(Provider(id: "codex", cli: Bundle.main.executableURL!.path, envKey: "CODEX_HOME", modelEnvKey: nil),
                       account: account, args: codexArgs)
}

private func wsLine(_ type: String, _ payload: [String: Any], at date: Date) -> Data {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var data = try! JSONSerialization.data(withJSONObject: ["type": type, "payload": payload,
                                                            "timestamp": formatter.string(from: date)])
    data.append(10)
    return data
}

/// The fake native Codex binds through the real hook recorder and writes one turn into its rollout.
/// Returns the rollout's path.
@discardableResult
private func wsBindFakeSession(home: String, thread: String, env: [String: String], turnText: String) -> URL {
    let transcript = URL(fileURLWithPath: home).appendingPathComponent("sessions/rollout-\(thread).jsonl")
    if !FileManager.default.fileExists(atPath: transcript.path) {
        try! FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! wsLine("session_meta", ["id": thread, "session_id": thread, "source": "cli"],
                    at: Date(timeIntervalSince1970: 1_700_000_000)).write(to: transcript)
    }
    let cwd = FileManager.default.currentDirectoryPath
    recordCodexSessionHook(["hook_event_name": "SessionStart", "session_id": thread, "transcript_path": transcript.path,
                            "cwd": cwd], environment: env, reporterPID: getpid(), dir: supervisorStateDir)
    wsAppendTurn(transcript, text: turnText, after: 1)
    return transcript
}

private func wsAppendTurn(_ transcript: URL, text: String, after delay: TimeInterval) {
    let turn = UUID().uuidString, at = Date().addingTimeInterval(delay)
    let handle = try! FileHandle(forWritingTo: transcript)
    try! handle.seekToEnd()
    try! handle.write(contentsOf: wsLine("event_msg", ["type": "task_started", "turn_id": turn], at: at)
        + wsLine("event_msg", ["type": "item_completed", "turn_id": turn, "item": ["type": "UserMessage",
            "content": [["type": "text", "text": text, "text_elements": []]]]], at: at)
        + wsLine("event_msg", ["type": "task_complete", "turn_id": turn], at: at))
    try! handle.close()
}

// MARK: - the first-prompt fake Codex (rust/crates/ptycheck/src/codex_first_prompt.rs)

private let fpSupervisorArg = "--codex-first-prompt-fixture"
private let fpChildEnv = "TALLY_TEST_FP_CHILD"   // the child's mode: fresh, dialog, bound, late-picker or late-draft
private let fpLogEnv = "TALLY_TEST_FP_LOG"       // the file every byte this window is sent is appended to

/// A fake Codex that opens the way a fresh window does: bracketed paste on, the composer drawn, the first
/// idle report, and nothing bound. It appends every byte it is sent to `TALLY_TEST_FP_LOG`, writes
/// `<log>.ready` once it has drawn, and leaves when `<log>.exit` exists. `bound` also binds through the
/// real hook recorder and, when it is sent a pasted line and a Return, records that line as a native turn,
/// which is the receipt a bound window's send waits for. No mode types, clicks or sends anywhere.
private func runFirstPromptPTYChildIfRequested() {
    let env = ProcessInfo.processInfo.environment
    guard let mode = env[fpChildEnv], let log = env[fpLogEnv] else { return }
    var transcript: URL?
    if mode == "bound", let home = env["CODEX_HOME"] {
        transcript = wsBindFakeSession(home: home, thread: "22222222-2222-4222-8222-222222222222", env: env,
                                       turnText: "first prompt fixture")
    }
    var attributes = termios()
    guard tcgetattr(STDIN_FILENO, &attributes) == 0 else { exit(52) }
    cfmakeraw(&attributes)
    guard tcsetattr(STDIN_FILENO, TCSANOW, &attributes) == 0 else { exit(53) }
    let idle = "\u{1B}]7501;state=idle:app=codex\u{1B}\\"
    let dialog = "\u{1B}]7501;state=blocked:app=codex:kind=permission:id=startup/trust\u{1B}\\"
    print("\u{1B}[?2004h" + "Ask Codex to do anything\r\n" + idle + (mode == "dialog" ? dialog : ""), terminator: "")
    fflush(stdout)
    FileManager.default.createFile(atPath: log, contents: nil)
    FileManager.default.createFile(atPath: log + ".ready", contents: nil)
    let sink = try! FileHandle(forWritingTo: URL(fileURLWithPath: log))
    _ = fcntl(STDIN_FILENO, F_SETFL, O_NONBLOCK)
    var buffer = [UInt8](repeating: 0, count: 4096)
    var heard: [UInt8] = []
    var redrawn = false
    while !FileManager.default.fileExists(atPath: log + ".exit") {
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        if count > 0 {
            try! sink.write(contentsOf: Data(buffer.prefix(count)))
            heard += buffer.prefix(count)
            let text = String(decoding: heard, as: UTF8.self)
            // Once the paste is in, the screen changes the way a real one does: the placeholder goes and the draft
            // is drawn (late-draft), or a usage-limit menu is drawn over the composer with no report (late-picker).
            if !redrawn, mode.hasPrefix("late-"), let start = text.range(of: "\u{1B}[200~"), let end = text.range(of: "\u{1B}[201~") {
                redrawn = true
                usleep(100_000)
                print(mode == "late-picker"
                    ? "\r\nUsage limit reached\r\n› 1. Add credits\r\n  2. Continue with a different model\r\nenter select · esc back\r\n"
                    : "\u{1B}[2J\u{1B}[H› " + String(text[start.upperBound..<end.lowerBound]), terminator: "")
                fflush(stdout)
            }
            if let transcript, let start = text.range(of: "\u{1B}[200~"), let end = text.range(of: "\u{1B}[201~"),
               text.hasSuffix("\r") || text[end.upperBound...].contains("\r") {
                wsAppendTurn(transcript, text: String(text[start.upperBound..<end.lowerBound]), after: 0)
                heard = []
            }
        } else {
            usleep(10_000)
        }
    }
    exit(0)
}

/// The fake native child.
private func runWindowStatusPTYChildIfRequested() {
    let env = ProcessInfo.processInfo.environment
    guard env[wsChildEnv] != nil, let home = env["CODEX_HOME"], let thread = env[wsThreadEnv] else { return }
    let user = FileManager.default.homeDirectoryForCurrentUser
    while FileManager.default.fileExists(atPath: user.appendingPathComponent("ws-hold").path) { usleep(20_000) }
    let cwd = FileManager.default.currentDirectoryPath
    wsBindFakeSession(home: home, thread: thread, env: env, turnText: "window status fixture")
    var mode = termios()
    guard tcgetattr(STDIN_FILENO, &mode) == 0 else { exit(52) }
    cfmakeraw(&mode)
    guard tcsetattr(STDIN_FILENO, TCSANOW, &mode) == 0 else { exit(53) }
    print("\u{1b}[?2004h", terminator: "")
    fflush(stdout)
    // The capture a question would make from inside this window, through the real query.
    let query = Process()
    let out = Pipe()
    query.executableURL = Bundle.main.executableURL
    query.arguments = ["session", "window-status", "--version", "1", "--sid", thread, "--cwd", cwd, "--capture"]
    query.standardOutput = out
    try! query.run()
    let printed = out.fileHandleForReading.readDataToEndOfFile()
    query.waitUntilExit()
    let record = try! JSONSerialization.data(withJSONObject: ["rc": Int(query.terminationStatus),
        "stdout": String(decoding: printed, as: UTF8.self)])
    try! record.write(to: user.appendingPathComponent("ws-capture-\(getpid()).json"), options: .atomic)
    while !FileManager.default.fileExists(atPath: user.appendingPathComponent("ws-child-exit").path) { usleep(50_000) }
    // The moment this child ends, for the closed answer's `closedAt` to be compared against.
    try? Data(String(Date().timeIntervalSince1970).utf8).write(to: user.appendingPathComponent("ws-child-exited-at"))
    exit(0)
}
