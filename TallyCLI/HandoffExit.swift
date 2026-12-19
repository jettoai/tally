import Darwin
import Foundation

// What a supervisor says when the child it resumed on another account ends within two minutes, or
// never starts (jettoai/tally#29). Before this the pane stayed silent past ten seconds, a self-update
// dropped the move on the way, and Codex said nothing at all.
//
// Everything that DECIDES is Rust (rust/crates/terminal-host/src/handoff_exit.rs): whether the end
// is reported at all, the words, the two audit lines, and the one command that reopens the
// conversation on the account it was moved to. This file reads what only Swift can (the account
// matcher, the transcript file, the saved pin) and prints what comes back.

/// A monotonic reading in milliseconds that does not count machine sleep, so a laptop lid closed
/// inside the window does not turn a quick exit into a slow one.
func handoffClockMs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000 }

/// The audit file this report adds to, beside `handoff.log` (which keeps its own line as before).
let handoffResumeExitLog = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/logs/handoff-resume-exit.log")

/// The names `tally <provider> --account` would resolve to `account` alone, best first: the
/// config-dir name, then the label. The one matcher every surface shares (AccountPick.swift), so a
/// name that stops being unique in the meantime is simply not offered.
func uniqueAccountNames(for account: Snapshot.Account, in snapshot: Snapshot?) -> [String] {
    guard let home = account.launchHome else { return [] }
    var names: [String] = []
    for candidate in [URL(fileURLWithPath: home).lastPathComponent, account.label] {
        if case .one(let hit) = accountMatching(candidate, provider: account.provider, in: snapshot),
           hit.id == account.id, !names.contains(candidate) {
            names.append(candidate)
        }
    }
    return names
}

/// The environment's stand-ins for what a test cannot wait for or provoke: the elapsed time of the
/// child and a wait that came back ECHILD. Inert unless set, like `conversationPinBarrier`.
func handoffMeasured(elapsedMs: UInt64, reaped: Bool,
                     environment: [String: String] = ProcessInfo.processInfo.environment) -> (elapsedMs: UInt64, reaped: Bool) {
    (environment["TALLY_TEST_HANDOFF_ELAPSED_MS"].flatMap { UInt64($0) } ?? elapsedMs,
     reaped && environment["TALLY_TEST_HANDOFF_UNREAPED"] == nil)
}

/// The account the SAVED pin of `conversation` names, when it is this account's pin and the login
/// behind it is still the one that was pinned (Pack A's store judges it): `(account, unreadable)`.
func savedPinFact(account: Snapshot.Account, conversation: String, cwd: String,
                  dir: URL = conversationPinDir) -> (account: String?, unreadable: Bool) {
    let pin = conversationPinLoad(dir: dir.path, provider: account.provider, cwd: cwd, conversation: conversation)
    if pin.status == "unreadable" { return (nil, true) }
    guard pin.status == "found", pin.account == account.id else { return (nil, false) }
    let stateFile = account.launchHome.map { claudeStateFile(forConfigDir: URL(fileURLWithPath: $0, isDirectory: true)).path }
    let verdict = conversationPinJudge(dir: dir.path, provider: account.provider, cwd: cwd, conversation: conversation,
                                       inSnapshot: true, homeOnDisk: true, signedOut: account.launchHome == nil,
                                       stateFile: stateFile)
    return (verdict == "use" ? pin.account : nil, false)
}

/// Everything Rust is told about one resumed child; the caller supplies what only it can read.
func handoffExitFacts(provider: String, movedFrom: String, account: Snapshot.Account, resumeID: String,
                      forked: Bool, elapsedMs: UInt64, reaped: Bool, status: Int32, childPID: Int32,
                      deliberate: Bool, terminated: Bool, pin: (account: String?, unreadable: Bool),
                      transcriptReadable: Bool, otherWriter: Bool, cwd: String, supervisorPID: String) -> FfiHandoffExitFacts {
    let measured = handoffMeasured(elapsedMs: elapsedMs, reaped: reaped)
    return FfiHandoffExitFacts(
        provider: provider, fromAccount: movedFrom, toAccount: account.id, toLabel: account.label,
        resumeId: resumeID, forked: forked, elapsedMs: measured.elapsedMs, reaped: measured.reaped, status: status,
        terminated: terminated, deliberate: deliberate,
        savedPin: pin.account, pinUnreadable: pin.unreadable, transcriptReadable: transcriptReadable,
        otherWriter: otherWriter,
        names: uniqueAccountNames(for: account, in: loadSnapshot().0),
        supervisorPid: UInt32(supervisorPID) ?? 0, childPid: UInt32(max(childPID, 0)), cwd: cwd,
        stamp: ISO8601DateFormatter().string(from: Date()))
}

/// Say it on the terminal and in both logs, when Rust reports this end (`launchFailed`: the spawn that
/// did not happen). The terminal is ours at this point (the child is gone and nothing is drawing), so a
/// full-screen program that died without cleaning up is put away first, and the output flags are
/// restored in case it died in raw mode (a signal leaves them as they were). A log that cannot be
/// written changes nothing else: `appendHandoffLine` is best effort.
func printHandoffReport(_ facts: FfiHandoffExitFacts, launchFailed: Bool, log: URL, auditLog: URL) {
    guard let report = launchFailed ? terminalHostHandoffLaunchFailure(facts: facts)
                                    : terminalHostHandoffExit(facts: facts) else { return }
    if isatty(STDERR_FILENO) == 1 {
        var attributes = termios()
        if tcgetattr(STDERR_FILENO, &attributes) == 0 {
            attributes.c_oflag |= tcflag_t(OPOST | ONLCR)
            tcsetattr(STDERR_FILENO, TCSANOW, &attributes)
        }
        FileHandle.standardError.write(Data(childExitTerminalReset.utf8))
    }
    report.lines.forEach { warn($0) }
    // Alone and unprefixed, so a triple click copies exactly the command.
    if let command = report.command { FileHandle.standardError.write(Data("\(command)\n".utf8)) }
    appendHandoffLine(report.log, to: log)
    appendHandoffLine(report.audit, to: auditLog)
}

/// Why a strict resume (the retry command; `TALLY_STRICT_RESUME`) must not start: the conversation it
/// names is not readable where this launch landed (another folder, or a transcript that is gone).
func strictResumeRefusal(provider: Provider, account: Snapshot.Account, args: [String], cwd: String,
                         environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    guard provider.id == "claude", environment["TALLY_STRICT_RESUME"] != nil,
          let id = resumedConversationID(args) else { return nil }
    return terminalHostStrictResumeRefusal(
        label: account.label, conversation: id,
        transcriptReadable: claudeTranscriptReadable(account: account, slug: projectSlug(forCwd: cwd), id: id))
}

/// Whether conversation `id`'s transcript can be read in `account`'s project folder `slug`.
func claudeTranscriptReadable(account: Snapshot.Account, slug: String, id: String) -> Bool {
    guard let home = account.launchHome else { return false }
    return FileManager.default.isReadableFile(atPath: claudeProjectsDir(home: home).appendingPathComponent(slug)
        .appendingPathComponent("\(id).jsonl").path)
}

/// Claude: called once per pass, after the loop knows the child ended on its own: not for a relaunch,
/// an idle sleep, or a reopen. `launchFailed` is the spawn that did not happen.
@inline(never)
func reportHandoffResumeExit(movedFrom: String?, account: Snapshot.Account, resumeID: String?,
                             forked: Bool, elapsedMs: UInt64, child: ChildReaper?, status: Int32,
                             deliberate: Bool, slug: String, cwd: String, supervisorPID: String,
                             log: URL = handoffLog, auditLog: URL = handoffResumeExitLog) {
    guard let movedFrom, let resumeID else { return }
    let facts = handoffExitFacts(
        provider: "claude", movedFrom: movedFrom, account: account, resumeID: resumeID, forked: forked,
        elapsedMs: elapsedMs, reaped: child?.reaped ?? false, status: status, childPID: child?.pid ?? 0,
        deliberate: deliberate, terminated: supervisorTerminationSignal != 0,
        pin: savedPinFact(account: account, conversation: resumeID, cwd: cwd),
        transcriptReadable: claudeTranscriptReadable(account: account, slug: slug, id: resumeID),
        otherWriter: liveConversations(in: cwd, excluding: supervisorPID).contains(resumeID),
        cwd: cwd, supervisorPID: supervisorPID)
    printHandoffReport(facts, launchFailed: child == nil, log: log, auditLog: auditLog)
}
