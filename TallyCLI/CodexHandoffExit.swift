import Foundation

// The Codex half of what a supervisor says when the child it resumed on another account ends within
// two minutes (jettoai/tally#29; the Claude half and the shared printing are in HandoffExit.swift).
// A Codex window moves by exec: the old supervisor ends its child and execs `tally codex --account
// <target> resume <thread>`, so the new image knows nothing of the move unless it is handed over. It
// travels in the environment (as the usage-wall fuse does), is removed on arrival, and is claimed once
// by the child it describes: the same account, the same thread in the argv, the same folder. Every
// decision (what is said, whether the command is printed) is Rust's (handoff_exit.rs).

let codexMovedEnv = "TALLY_CODEX_MOVED"

/// The thread the launch resumes: the word after the `resume` subcommand.
func codexResumedThread(_ args: [String]) -> String? {
    guard let index = args.firstIndex(of: "resume"), index + 1 < args.count else { return nil }
    return args[index + 1]
}

/// What the old image hands the new one, or nil when the plan does not name its target account.
func codexMovedToken(plan: CodexHandoffPlan, from: String) -> String? {
    let target = plan.wall?.toID ?? plan.targetID
    guard !target.isEmpty else { return nil }
    return terminalHostHandoffCarry(from: from, to: target, resume: plan.threadID, cwd: realpathString(plan.directory))
}

/// Whether the thread's rollout can be read in this account's home (the target shares the history).
func codexRolloutReadable(home: String, thread: String) -> Bool {
    let root = URL(fileURLWithPath: home).appendingPathComponent("sessions").resolvingSymlinksInPath().path
    guard let walk = FileManager.default.enumerator(atPath: root) else { return false }
    let suffix = "-\(thread.lowercased()).jsonl"
    for case let path as String in walk where path.lowercased().hasSuffix(suffix) {
        return FileManager.default.isReadableFile(atPath: root + "/" + path)
    }
    return false
}

/// Said once, after the child is gone and the terminal is drained. `child` nil is a spawn that failed.
@inline(never)
func reportCodexHandoffExit(movedFrom: String?, account: Snapshot.Account, thread: String?, elapsedMs: UInt64,
                            child: ChildReaper?, status: Int32, terminated: Bool, cwd: String,
                            supervisorPID: String, log: URL = handoffLog, auditLog: URL = handoffResumeExitLog) {
    guard let movedFrom, let thread, let home = account.launchHome else { return }
    let facts = handoffExitFacts(
        provider: "codex", movedFrom: movedFrom, account: account, resumeID: thread, forked: false,
        elapsedMs: elapsedMs, reaped: child?.reaped ?? false, status: status, childPID: child?.pid ?? 0,
        deliberate: false, terminated: terminated, pin: (nil, false),
        transcriptReadable: codexRolloutReadable(home: home, thread: thread),
        otherWriter: liveCodexConversationOwners().contains { $0.thread == thread && $0.pid != supervisorPID },
        cwd: cwd, supervisorPID: supervisorPID)
    printHandoffReport(facts, launchFailed: child == nil, log: log, auditLog: auditLog)
}

/// Replaces this process with the launch on the target account, in the conversation's directory.
/// The old child is already gone and its state swept; on a failed exec the window has ended, so the
/// way to carry on by hand is printed (a path and an id, nothing secret).
func execCodexHandoff(_ plan: CodexHandoffPlan, spendReserve: Bool, autoMoves: [Date] = [], from: String? = nil) -> Never {
    if let binary = selfUpdateBinary() {
        // The next image reports how the child it starts ends (CodexHandoffExit.swift).
        if let from, let token = codexMovedToken(plan: plan, from: from) { setenv(codexMovedEnv, token, 1) }
        if let move = plan.wall {
            warn(codexWallNotice(move))
            appendSessionInputLine(codexWallAuditLine(pid: String(getpid()), result: "moved", move: move),
                                   to: sessionInputLog)
            logHandoff(sessionID: plan.threadID, from: move.fromID, to: move.toID, reason: "cap",
                       pid: String(getpid()), cwd: plan.directory)
            if let line = move.resumeLine { setenv(codexWallResumeEnv, line, 1) }
        } else {
            warn("moving this Codex conversation to \(URL(fileURLWithPath: plan.targetHome).lastPathComponent)")
        }
        if !autoMoves.isEmpty { setenv(codexWallFuseEnv, encodeRecoveryFuse(autoMoves), 1) }
        _ = FileManager.default.changeCurrentDirectoryPath(plan.directory)
        var argv: [UnsafeMutablePointer<CChar>?] = codexHandoffArgv(
            targetHome: plan.targetHome, threadID: plan.threadID,
            spendReserve: spendReserve || plan.spendReserve).map { strdup($0) } + [nil]
        execv(binary, &argv)
        unsetenv(codexMovedEnv)
    }
    warn("could not move this window; resume it with: CODEX_HOME=\(plan.targetHome) codex resume \(plan.threadID)")
    exit(1)
}
