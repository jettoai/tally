import Darwin
import Foundation

// A SUPERVISOR THAT DIED WITHOUT AN EXIT PATH LEAVES NO TRACE, and the window just drops back to a
// shell. Seen 2026-12-08: 25 supervisors ran out of stack within one minute, and the only account of
// it was a user who read the shell prompt as "the self-update killed my session" (B-5936).
//
// Reported AFTER the fact, by the next supervisor that starts, not by the dying one: a crash handler
// can not do I/O safely, and a stack-exhaustion crash has no stack left to run it on. The evidence
// is what the exit path would have removed: the presence file `<pid>` (written at start by
// `markSupervisorLive`, unlinked by `removeSupervisorState` on every orderly end). A pid that is gone
// while its presence file stays is a supervisor that never reached its exit path. This runs just
// before `sweepDeadSupervisorState`, which deletes that file, so each death is reported once.

/// One supervisor that is gone and left its presence file behind.
struct DiedSupervisor: Equatable {
    let pid: pid_t
    /// The directory it supervised, from its state record; nil when it died before writing one.
    let directory: String?
}

/// A presence file this old is not the window the user is looking at; sweeping it is enough.
let supervisorDeathReportWindow: TimeInterval = 24 * 3600

func systemBootTime() -> Date? {
    var boot = timeval()
    var size = MemoryLayout<timeval>.stride
    var name: [Int32] = [CTL_KERN, KERN_BOOTTIME]
    guard sysctl(&name, 2, &boot, &size, nil, 0) == 0 else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(boot.tv_sec))
}

/// The supervisors to report, from the presence files in `files` (name, last write). Pure: liveness,
/// the state record's directory and the clock come in as arguments, so each cell is assertable.
/// A file from before the last boot is a reboot casualty, not a crash, and is left to the sweep.
func diedSupervisors(files: [(name: String, modified: Date)], alive: (pid_t) -> Bool,
                     directory: (pid_t) -> String?, now: Date, boot: Date?) -> [DiedSupervisor] {
    files.compactMap { file in
        guard let pid = pid_t(file.name), pid > 0, !alive(pid) else { return nil }
        guard now.timeIntervalSince(file.modified) <= supervisorDeathReportWindow else { return nil }
        if let boot, file.modified < boot { return nil }
        return DiedSupervisor(pid: pid, directory: directory(pid))
    }.sorted { $0.pid < $1.pid }
}

/// The line the terminal gets when the supervisor that died was in this window's directory.
let supervisorDeathTerminalLine = "[tally] the previous supervisor in this window crashed; resume with: tally claude"

/// Writes one handoff.log line per dead supervisor and, unless this is an exec'd image of a live
/// session (`quiet`), one terminal line when one of them supervised `cwd`. Call it right before
/// `sweepDeadSupervisorState`, which removes what it reads.
func reportDiedSupervisors(cwd: String, quiet: Bool, dir: URL = supervisorStateDir, now: Date = Date(),
                           log: URL, say: (String) -> Void = { warn($0) }) {   // `log` has no default: SupervisorRuntime.swift, appendHandoffLine
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    let files = names.compactMap { name -> (name: String, modified: Date)? in
        guard pid_t(name) != nil,
              let attributes = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return (name, modified)
    }
    let died = diedSupervisors(files: files, alive: supervisorAlive,
                               directory: { readSessionState(pid: String($0), dir: dir)?.directory },
                               now: now, boot: systemBootTime())
    var told = false
    for one in died {
        let last = one.directory.flatMap { readLastConversation(cwd: $0) }
        logHandoff(sessionID: last, from: "supervisor", to: "gone", reason: "supervisor-died", pid: String(one.pid),
                   cwd: one.directory ?? "unknown", now: now, log: log)
        if !quiet, !told, one.directory.map(realpathString) == realpathString(cwd) {
            say(supervisorDeathTerminalLine)
            told = true
        }
    }
}
