import Foundation

// A RESTARTED CLAUDE THAT HERDR NEVER HEARD FROM, noticed and restarted once at an idle moment.
//
// Claude Code asks the terminal one question when it starts (an OSC 7501 probe) and gives it two
// seconds. A late answer is ignored and the question is never asked again, so the window then
// shows no status in Herdr for the rest of its life. 2026-12-07 19:42: a self-update restarted four
// windows in the same second on a machine at load 35, and the `.claude` window stayed blank until a
// manual reload. Tally restarts children, so Tally is where "the restart cost the window its
// status" can be seen and undone. It does NOT answer the probe itself: it does not own the pty, and
// its own escape sequence could land in the middle of Claude's output.
//
// Ten seconds after a spawn, a supervisor inside a Herdr terminal (HC_TERMINAL_ID) reads that
// terminal once with `hc get --json`. `status` null together with a title that starts with the
// idle spinner glyph is the lost-probe signature (a non-Claude terminal has a null status too, but
// not that title). A lost one plans an ordinary relaunch behind the same quiet bar a self-update
// waits for (`reloadQuiet`: transcript, keyboard), so it never costs a keystroke or a turn.
// Bounded: one reading per child, and a child that THIS relaunch started is never read.
// Everything unreadable (not in Herdr, no `hc`, timeout, bad JSON) means no action.
//
// Written against hc 0.1.x output: `status` is null or an object, `title` a string (herdr-core
// changes need this re-checked).

let herdrRecheckReason = "herdr-recheck"
let herdrRecheckDelay: TimeInterval = 10
let herdrRecheckTimeout: TimeInterval = 3

/// The verdict on one `hc get --json` answer: a null `status` AND a title opening with the "✳"
/// glyph. A missing key, a non-string title or damaged JSON is "not lost".
func herdrStatusLost(_ json: Data) -> Bool {
    guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
          object["status"] is NSNull, let title = object["title"] as? String else { return false }
    return title.hasPrefix("✳")
}

/// One child's recheck state. The terminal is nil when no reading may be taken at all.
struct HerdrStatusRecheck: Codable, Equatable {
    let terminal: String?
    private(set) var probed = false
    private(set) var lost = false

    /// `restartReason` is why this child was started (its restart note): a child this recheck
    /// started is never read, so a window that stays blank costs one extra restart, not a loop.
    init(environment: [String: String], restartReason: String?) {
        let id = environment["HC_TERMINAL_ID"].flatMap { $0.isEmpty ? nil : $0 }
        terminal = restartReason == herdrRecheckReason ? nil : id
    }

    /// True exactly once per child, the first time it is old enough.
    mutating func probeDue(childAge: TimeInterval) -> Bool {
        guard terminal != nil, !probed, childAge >= herdrRecheckDelay else { return false }
        probed = true
        return true
    }

    mutating func record(lost: Bool) { self.lost = lost }
}

/// The relaunch this tick should plan, if any: reads the terminal once when due, and plans only
/// while the verdict stands AND the quiet bar a self-update waits for says yes. Never an urgent
/// relaunch: the gate is `reloadQuiet` at `followIdleSeconds`, the keyboard term included.
///
/// TWO READINGS THE TRANSCRIPT CANNOT GIVE HOLD IT OFF FOR AS LONG AS THEY LAST, with no cap: a
/// background shell or Monitor is a tool call already answered, and a question dialog reaches the
/// transcript only once answered, so both look like 120 quiet seconds, and the restart ends them.
/// What this recovers is a status display, which can wait indefinitely for either to finish.
func herdrRecheckPlan(_ state: inout HerdrStatusRecheck, account: Snapshot.Account, pid: String,
                      childAge: TimeInterval, transcriptQuiet: Bool, hasTranscript: Bool,
                      keyboardQuiet: Bool, backgroundWorking: Bool, dialogHeld: Bool,
                      now: Date = Date(),
                      read: (String) -> Data? = { readHerdrTerminal($0) },
                      log: (String) -> Void) -> RelaunchPlan? {
    if state.probeDue(childAge: childAge), let terminal = state.terminal {
        let lost = read(terminal).map(herdrStatusLost) ?? false
        state.record(lost: lost)
        if lost {
            log("\(ISO8601DateFormatter().string(from: now)) pid=\(pid) \(herdrRecheckReason) "
                + "terminal=\(terminal) verdict=lost\n")
        }
    }
    guard state.lost, !backgroundWorking, !dialogHeld,
          reloadQuiet(transcriptQuiet: transcriptQuiet, hasTranscript: hasTranscript,
                      childAge: childAge, bar: followIdleSeconds, keyboardQuiet: keyboardQuiet)
    else { return nil }
    return RelaunchPlan(target: account, reason: herdrRecheckReason, countsFuse: false)
}

/// What `hc get <terminal> --json` prints, read over the core's own socket (`HC_TERMINAL_SOCKET`), or
/// nil when no core answers inside `timeout`. No process is run: `hc get` starts a core when none is
/// listening, and a recheck must never bring one back.
func readHerdrTerminal(_ terminal: String, timeout: TimeInterval = herdrRecheckTimeout,
                       environment: [String: String] = ProcessInfo.processInfo.environment) -> Data? {
    guard let socket = environment["HC_TERMINAL_SOCKET"], !socket.isEmpty else { return nil }
    let answer = terminalHostHerdrGet(socket: socket, terminal: terminal, timeoutMs: UInt32(timeout * 1000))
    return answer.status == "ok" ? Data(answer.text.utf8) : nil
}
