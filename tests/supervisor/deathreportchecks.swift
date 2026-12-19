import Darwin
import Foundation

/// A supervisor that died without its exit path is reported once (B-5936): the pure selection cells,
/// then the same through real files in a scratch directory.
func runSupervisorDeathReportChecks() {
    let now = Date(timeIntervalSince1970: 2_000_000)
    let boot = now.addingTimeInterval(-3_600)
    let fresh = now.addingTimeInterval(-60)
    func pick(_ files: [(name: String, modified: Date)], alive: Set<pid_t> = [], boot: Date? = boot) -> [DiedSupervisor] {
        diedSupervisors(files: files, alive: { alive.contains($0) }, directory: { "/work/\($0)" }, now: now, boot: boot)
    }
    check("death report: a gone pid with its presence file is reported with its directory",
          pick([("4242", fresh)]) == [DiedSupervisor(pid: 4242, directory: "/work/4242")])
    check("death report: a live pid is not reported", pick([("4242", fresh)], alive: [4242]).isEmpty)
    check("death report: files that are not a bare pid are not presence files",
          pick([("4242.state", fresh), ("4242.monitoring", fresh), ("notes", fresh), ("0", fresh), ("-5", fresh)]).isEmpty)
    // Booted two days ago, so that the age window is what decides these two.
    let longUp = now.addingTimeInterval(-48 * 3600)
    check("death report: a presence file older than a day is left to the sweep",
          pick([("4242", now.addingTimeInterval(-24 * 3600 - 1))], boot: longUp).isEmpty)
    check("death report: a presence file exactly a day old is still reported",
          pick([("4242", now.addingTimeInterval(-24 * 3600))], boot: longUp).count == 1)
    check("death report: a presence file from before the boot is a reboot casualty",
          pick([("4242", boot.addingTimeInterval(-1))]).isEmpty)
    check("death report: an unreadable boot time does not hide a crash",
          pick([("4242", boot.addingTimeInterval(-1))], boot: nil).count == 1)
    check("death report: several deaths come out in pid order",
          pick([("9", fresh), ("3", fresh)]).map(\.pid) == [3, 9])

    // Real files. A pid that is certainly gone: a child that has exited and been reaped.
    var gone: pid_t = 0
    let argv: [UnsafeMutablePointer<CChar>?] = [strdup("true"), nil]
    precondition(posix_spawn(&gone, "/usr/bin/true", nil, nil, argv, environ) == 0)
    var status: Int32 = 0
    waitpid(gone, &status, 0)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("death-report-\(UUID().uuidString)")
    let state = root.appendingPathComponent("state"), log = root.appendingPathComponent("handoff.log")
    try? FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let work = root.appendingPathComponent("work").path
    try? FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
    markSupervisorLive(pid: String(gone), dir: state)
    _ = writeSessionState(SessionStateRecord(state: "idle", since: Date(), updatedAt: Date(), directory: work),
                          pid: String(gone), dir: state)
    func lines() -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    var said: [String] = []
    reportDiedSupervisors(cwd: work, quiet: false, dir: state, now: Date(), log: log, say: { said.append($0) })
    check("death report: exactly one handoff.log line for the dead supervisor",
          lines().count == 1 && lines()[0].contains(" pid=\(gone) ") && lines()[0].contains("reason=supervisor-died")
              && lines()[0].hasSuffix(" cwd=\(work)"))
    check("death report: exactly one terminal line, the English one", said == [supervisorDeathTerminalLine])
    sweepDeadSupervisorState(dir: state)
    reportDiedSupervisors(cwd: work, quiet: false, dir: state, now: Date(), log: log, say: { said.append($0) })
    check("death report: after the sweep the same death is not reported again", lines().count == 1 && said.count == 1)

    // Two dead supervisors of one directory: both are logged, the terminal hears it once.
    var second: pid_t = 0
    precondition(posix_spawn(&second, "/usr/bin/true", nil, nil, argv, environ) == 0)
    waitpid(second, &status, 0)
    for pid in [gone, second] {
        markSupervisorLive(pid: String(pid), dir: state)
        _ = writeSessionState(SessionStateRecord(state: "idle", since: Date(), updatedAt: Date(), directory: work),
                              pid: String(pid), dir: state)
    }
    let beforeTwo = lines().count
    var toldTwice: [String] = []
    reportDiedSupervisors(cwd: work, quiet: false, dir: state, now: Date(), log: log, say: { toldTwice.append($0) })
    check("death report: two dead supervisors of one directory log twice and say it once",
          lines().count == beforeTwo + 2 && toldTwice == [supervisorDeathTerminalLine])
    sweepDeadSupervisorState(dir: state)

    // The exec'd image of a live session logs but does not draw on the terminal; another directory neither.
    for (name, cwd, quiet) in [("quiet", work, true), ("other directory", root.path, false)] {
        markSupervisorLive(pid: String(gone), dir: state)
        _ = writeSessionState(SessionStateRecord(state: "idle", since: Date(), updatedAt: Date(), directory: work),
                              pid: String(gone), dir: state)
        let before = lines().count
        var told: [String] = []
        reportDiedSupervisors(cwd: cwd, quiet: quiet, dir: state, now: Date(), log: log, say: { told.append($0) })
        check("death report: \(name): logged, no terminal line", lines().count == before + 1 && told.isEmpty)
        sweepDeadSupervisorState(dir: state)
    }
    check("death report: the terminal line is English with no em dash",
          supervisorDeathTerminalLine.hasPrefix("[tally] ") && !supervisorDeathTerminalLine.contains("\u{2014}"))
}
