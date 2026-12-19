import Foundation

// Stands in for `handoffLog` (TallyCLI/SupervisorRuntime.swift), the default audit sink of
// `TranscriptWatcher`, so the closure does not pull the supervisor runtime in for one constant. Never
// the user's own ~/.tally/handoff.log; the rig points each watcher at a temp file anyway.
let handoffLog = URL(fileURLWithPath: "/dev/null")

/// Stands in for `SessionInputSeen` (TallyCLI/SessionInputAutomatic.swift), which `SessionTick.seen`
/// builds. The replay never reads `seen`; the real file would pull the whole input-gate closure.
struct SessionInputSeen: Equatable {
    var state: SupervisedState
    var wait: UserWait?
    var registry: Bool?
}

/// Stands in for `appendHandoffLine` (TallyCLI/SupervisorRuntime.swift): same body, so the tracker's
/// drift line lands in the temp audit file the rig names.
func appendHandoffLine(_ line: String, to log: URL) {
    try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
    let fd = open(log.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    guard fd >= 0 else { return }
    _ = line.withCString { write(fd, $0, strlen($0)) }
    close(fd)
}

/// Stands in for `parseISO` (TallyCLI/Snapshot.swift), same body: `OpenTurn` ages the open tool call
/// with it, which the quiet reading depends on, so this one is a copy rather than a simplification.
func parseISO(_ string: String) -> Date? {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: string) { return date }
    return ISO8601DateFormatter().date(from: string)
}

/// Stands in for `warn` (TallyCLI/Snapshot.swift), which `SendAddressPublish` calls when a herdr pane's
/// restore record is declined. A tick never reaches that path, and the real file drags the launch policy in.
func warn(_ message: String) {}

/// Stands in for `supervisorStatePid` (TallyCLI/PendingNotice.swift), which `DriftMonitor`'s
/// stale-file sweep calls. The sweep is not part of a tick, and the real file would pull the whole
/// pending-badge closure (launch policy, task list, chrome notices) in for it.
func supervisorStatePid(ofFile name: String) -> pid_t? { pid_t(name) }

/// Stands in for `modelsAgree` (TallyCLI/SafeguardDrift.swift), same body: the watcher's model
/// tracking calls it, and the file around it is the supervisor's relaunch machinery.
func modelsAgree(_ one: String?, _ other: String?) -> Bool {
    guard let one = one?.lowercased(), let other = other?.lowercased(),
          !one.isEmpty, !other.isEmpty else { return false }
    return one.contains(other) || other.contains(one)
}

/// Stands in for `forkAmbiguityLine` (TallyCLI/SupervisorRuntime.swift), same body.
func forkAmbiguityLine(boundID: String, now: Date = Date()) -> String {
    "\(ISO8601DateFormatter().string(from: now)) session=\(boundID.prefix(8)) fork=ambiguous "
        + "action=staying-on-parent\n"
}

/// Stands in for `processIdentity` (TallyCLI/TranscriptIdentity.swift), same body: the hook stamp and
/// the sync's default child start time read it, and that file's closure is the transcript identity track.
func processIdentity(_ pid: pid_t) -> (parent: pid_t, name: String, startedAt: Int64)? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    let name = withUnsafeBytes(of: info.kp_proc.p_comm) {
        String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
    }
    let started = info.kp_proc.p_un.__p_starttime
    return (info.kp_eproc.e_ppid, name, Int64(started.tv_sec) * 1_000_000 + Int64(started.tv_usec))
}

/// Stands in for `ProcessStamp` (TallyCLI/TranscriptIdentity.swift), same fields.
struct ProcessStamp: Equatable {
    let pid: pid_t
    let startedAt: Int64
}

/// Stands in for `TranscriptIdentity` (TallyCLI/TranscriptIdentity.swift), with the fields the send address reads.
struct TranscriptIdentity: Equatable {
    let id: String
    let claudeCode: ProcessStamp
}

/// Stands in for `readTranscriptIdentity` (TallyCLI/TranscriptIdentity.swift). The captured fixtures carry no
/// status line `.transcript` report, so nil means "no report": the address can only come from the transcript
/// being tracked.
func readTranscriptIdentity(pid: String, dir: URL = supervisorStateDir) -> TranscriptIdentity? { nil }

/// Stands in for `readTrustedTranscriptIdentity` (same file); no report, so nothing to trust.
func readTrustedTranscriptIdentity(pid: String, dir: URL = supervisorStateDir) -> TranscriptIdentity? { nil }
