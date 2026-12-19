import Foundation

// SessionWaitTracker's §4.3 restart path (SessionStateSync.swift): a seed file whose
// `identity.key` does not match this generation's own is a STALE leftover from a previous
// supervisor generation for the same pid, and the tracker's first `reconcile` must resolve it
// `session-ended` under its OWN (stale) identity - never silently adopted as this generation's
// `open`. Regression for the mutation this file's own header used to prove (§4.3, flipping
// `seed.identity.key == identity.key` to `!=`): the flipped comparison wrongly adopts the stale
// seed as `open`, so the first tick resolves it through the ORDINARY path (the tracker's
// `.unknown` for a request opened under another generation, stamped under the NEW identity) instead of the forced stale-restart path. This was
// P3's own scratch probe (`p3-findings.md`'s "Variant self-proof"); this file is that probe made
// permanent, per the follow-up brief's own instruction.
//
// The second half (seed file's key MATCHES this generation's own) is the ordinary seed-recovery
// path: a self-update `execv` keeps the pid, so the new process image has to recover a standing
// wait from disk rather than start blind (`SessionWaitTracker`'s own header states why).

func runWaitTrackerChecks() {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-waittracker-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let now = Date(timeIntervalSince1970: 1_800_000_500)

    /// The private `SessionWaitTracker.SessionWaitSeed` shape, reproduced field-for-field (that
    /// type is private to `SessionStateSync.swift`): `{identity: SessionWaitIdentity, request:
    /// SessionWaitRequest}`, encoded with the same `sessionWaitEventEncoder()` every writer on this
    /// track uses.
    struct SeedProbe: Codable {
        var identity: SessionWaitIdentity
        var request: SessionWaitRequest
    }

    func writeSeed(pid: String, identity: SessionWaitIdentity, request: SessionWaitRequest) {
        let file = dir.appendingPathComponent("\(pid).waitopen")
        let data = try! sessionWaitEventEncoder().encode(SeedProbe(identity: identity, request: request))
        try! data.write(to: file, options: .atomic)
    }

    /// What the state judge publishes for a window nobody is being waited for.
    let nobodyWaited = FfiWindowSnapshot(
        revision: 1, windowGeneration: 1, conversationGeneration: 1, card: .idleReady, foreground: .idle,
        background: .unknown, backgroundCount: nil, frame: nil, interventionConfirmed: false,
        interventionSince: nil, loginFailed: false, waitingOnPerson: false, dialogPossible: false, reasonCode: "evidence_unavailable", turnEnds: [])

    /// A tick with nothing standing at all: no notice, no open question, quiet. The one shape every
    /// assertion below drives `reconcile` with, because what is under test is what a tracker DOES
    /// with a seed it read at construction, not any particular live signal.
    func reconcileNoWait(_ tracker: inout SessionWaitTracker) -> [SessionWaitEvent] {
        tracker.reconcile(childPid: nil, transcriptSessionId: nil, accountID: nil, directory: nil,
                          project: nil, worktree: nil, notice: nil, verdict: nobodyWaited, question: nil,
                          registryWaitingFor: nil, now: now)
    }

    // MARK: - A seed for a DIFFERENT generation of the same pid (the stale-restart path)

    let stalePid = "88881"
    let staleIdentity = SessionWaitIdentity(key: "claude:1:111", supervisorPid: 1, supervisorStartedAt: 111,
                                            childPid: nil, transcriptSessionId: nil, launchNonce: nil,
                                            account: nil, directory: nil, project: nil, worktree: nil)
    let staleRequest = SessionWaitRequest(id: sessionWaitRequestID(sessionKey: staleIdentity.key,
                                                                    kind: "permission", noticeType: "permission_prompt",
                                                                    since: now.addingTimeInterval(-30)),
                                          kind: "permission", confidence: "suspected",
                                          since: now.addingTimeInterval(-30), noticeType: "permission_prompt",
                                          tool: "Bash", summary: "test permission")
    writeSeed(pid: stalePid, identity: staleIdentity, request: staleRequest)

    // A fresh generation (pid 88881, but a NEW supervisorPid/supervisorStartedAt) constructing over
    // that file: its own identity.key ("claude:2:222") does not match the seed's ("claude:1:111"),
    // so the seed is read as `staleSeed`, not adopted as `open`.
    var staleTracker = SessionWaitTracker(pid: stalePid, supervisorPid: 2, supervisorStartedAt: 222, dir: dir)
    let firstTick = reconcileNoWait(&staleTracker)
    check("a stale seed resolves as exactly one session-ended event on the first tick",
          firstTick.count == 1 && firstTick[0].kind == "wait.resolved" && firstTick[0].resolution == "session-ended")
    check("...stamped under the STALE seed's own key, not the new generation's",
          firstTick[0].session.key == "claude:1:111")
    check("...and carries no wait.updated alongside it",
          !firstTick.contains { $0.kind == "wait.updated" })

    let secondTick = reconcileNoWait(&staleTracker)
    check("the same tracker's next tick, with nothing standing, emits nothing",
          secondTick.isEmpty)

    // MARK: - A seed for THIS generation of a different pid (the ordinary seed-recovery path)

    let recoverPid = "88882"
    let recoverIdentity = SessionWaitIdentity(key: "claude:2:222", supervisorPid: 2, supervisorStartedAt: 222,
                                              childPid: nil, transcriptSessionId: nil, launchNonce: nil,
                                              account: nil, directory: nil, project: nil, worktree: nil)
    let recoverRequest = SessionWaitRequest(id: sessionWaitRequestID(sessionKey: recoverIdentity.key,
                                                                      kind: "permission", noticeType: "permission_prompt",
                                                                      since: now.addingTimeInterval(-10)),
                                            kind: "permission", confidence: "suspected",
                                            since: now.addingTimeInterval(-10), noticeType: "permission_prompt",
                                            tool: "Read", summary: "another permission")
    writeSeed(pid: recoverPid, identity: recoverIdentity, request: recoverRequest)

    // Constructed with the SAME supervisorPid/supervisorStartedAt the seed itself carries, so
    // `identity.key` matches and the seed is adopted as `open` rather than treated as stale.
    var recoverTracker = SessionWaitTracker(pid: recoverPid, supervisorPid: 2, supervisorStartedAt: 222, dir: dir)
    let recoverTick = reconcileNoWait(&recoverTracker)
    check("a same-generation seed with nothing standing now resolves as exactly one event",
          recoverTick.count == 1 && recoverTick[0].kind == "wait.resolved")
    check("...under this generation's own key, not a stale one",
          recoverTick[0].session.key == "claude:2:222")
    check("...as answered: a recovered request belongs to the same child, and only a person closes a dialog",
          recoverTick[0].resolution == "answered")

    // MARK: - What answers a wait: a stamped conversation event, not the file's mtime

    // THE DEFECT THIS PINS (H1 sandbox, Claude Code 2.1.280): an idle Claude Code appends an
    // unstamped `cost-state` record with nobody at the keyboard, the file's mtime passes the notice,
    // and the tick read that as the answer (`wait.resolved` answered, 16s later, nobody there).
    // Driven through the whole tick in the supervisor's own order (scan, then publish) against a
    // transcript on disk, so it is the clock the tick READS that is under test, not a value fed in.
    let clockHome = dir.appendingPathComponent("clock-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: clockHome, withIntermediateDirectories: true)
    let clockFile = clockHome.appendingPathComponent("session.jsonl")
    let realNow = Date()
    let stamper = ISO8601DateFormatter()
    stamper.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func stamp(_ ago: TimeInterval) -> String { stamper.string(from: realNow.addingTimeInterval(-ago)) }
    func append(_ line: String, mtimeAgo: TimeInterval) {
        let handle = try! FileHandle(forWritingTo: clockFile)
        handle.seekToEndOfFile()
        handle.write(Data((line + "\n").utf8))
        try? handle.close()
        try? FileManager.default.setAttributes([.modificationDate: realNow.addingTimeInterval(-mtimeAgo)],
                                               ofItemAtPath: clockFile.path)
    }
    // The turn that asked: a Bash call still open, written before the permission notice fired.
    try! Data().write(to: clockFile)
    append(#"{"parentUuid":"p0","isSidechain":false,"type":"assistant","uuid":"a1","timestamp":"\#(stamp(30))","message":{"model":"claude-opus-5","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{}}],"stop_reason":"tool_use"}}"#,
           mtimeAgo: 30)
    let clockPid = "88890"
    let clockNotice = UserNotice(message: "Claude needs your permission to use Bash",
                                 at: realNow.addingTimeInterval(-20), type: "permission_prompt")
    writeUserNotice(clockNotice, pid: clockPid, dir: dir)
    var clockWatcher = TranscriptWatcher(projectDir: clockHome, file: clockFile,
                                         since: realNow.addingTimeInterval(-600))
    var clockTracker = SessionWaitTracker()
    var clockWriter = SessionStateWriter()
    func clockTick() -> [SessionWaitEvent] {
        _ = clockWatcher.sawCapHit()
        var emitted: [SessionWaitEvent] = []
        syncSessionState(&clockWriter, pid: clockPid,
                         project: PickProject(name: "p", path: clockHome.path),
                         accountID: "claude:.claude", childPid: nil, model: nil,
                         supervisorVersion: nil, watcher: &clockWatcher, keyboardBurstAt: nil,
                         tracker: &clockTracker, dir: dir, now: realNow, emit: { emitted += $0 })
        return emitted
    }
    let opened = clockTick()
    check("a permission notice nothing has confirmed opens no wait: only the registry confirms a dialog",
          opened.isEmpty)
    check("...and the session is not called blocked on a notice alone",
          readSessionState(pid: clockPid, dir: dir)?.supervised != .blocked)

    // (a) Bookkeeping only: the mtime passes the notice, no stamped event does.
    append(#"{"type":"cost-state","sessionId":"s1","totalCostUSD":0.4,"totalDuration":128853}"#, mtimeAgo: 5)
    let afterBookkeeping = clockTick()
    check("an unstamped cost-state record newer than the notice resolves nothing",
          afterBookkeeping.isEmpty)
    check("...the notice is left on disk, because the conversation has not moved past it",
          readUserNotice(pid: clockPid, dir: dir) != nil)
    check("...and the clock the tick reads says the conversation has not moved past the notice",
          userNoticeStillOpen(clockNotice, conversationMovedAt: clockWatcher.lastConversationEventAt,
                              keyboardBurstAt: nil))

    // (b) The conversation moves: a stamped main-chain tool result newer than the notice.
    append(#"{"parentUuid":"a1","isSidechain":false,"type":"user","uuid":"u1","timestamp":"\#(stamp(2))","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"ok"}]}}"#,
           mtimeAgo: 1)
    let afterAnswer = clockTick()
    check("a stamped tool result newer than the notice emits nothing", afterAnswer.isEmpty)
    check("...and the notice the conversation moved past is taken away",
          readUserNotice(pid: clockPid, dir: dir) == nil)

    // MARK: - Who counts as a person (`lineIsPersonInput`), row by row of its census

    let personRows: [(String, Bool, String)] = [
        (#"{"type":"user","promptSource":"typed","origin":{"kind":"human"},"message":{"content":"hi"}}"#, true, "a typed prompt"),
        (#"{"type":"user","promptSource":"queued","origin":{"kind":"human"},"message":{"content":"hi"}}"#, true, "a queued prompt"),
        (#"{"type":"user","promptSource":"sdk","message":{"content":"hi"}}"#, true, "an SDK host's prompt"),
        (#"{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}"#, true, "a tool result"),
        (#"{"type":"user","message":{"content":"<command-name>/model</command-name>"}}"#, true, "a slash command"),
        (#"{"type":"user","message":{"content":"[Request interrupted by user]"}}"#, true, "an interrupt"),
        (#"{"type":"user","isMeta":true,"message":{"content":"Stop hook feedback"}}"#, false, "an isMeta record"),
        (#"{"type":"user","isCompactSummary":true,"message":{"content":"summary"}}"#, false, "a compact summary"),
        (#"{"type":"user","promptSource":"system","origin":{"kind":"task-notification"},"message":{"content":"<task-notification>x</task-notification>"}}"#, false, "a task notification"),
        (#"{"type":"user","origin":{"kind":"auto-continuation"},"message":{"content":"go on"}}"#, false, "an origin other than human"),
        (#"{"type":"user","promptSource":"hook","message":{"content":"x"}}"#, false, "an unknown promptSource"),
        (#"{"type":"user","isSidechain":true,"message":{"content":"hi"}}"#, false, "a subagent's record"),
        (#"{"type":"system","subtype":"informational","content":"Auto mode"}"#, false, "a system notice"),
        (#"{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}]}}"#, false, "an assistant record"),
    ]
    for (line, person, name) in personRows {
        check("lineIsPersonInput: \(name) is \(person ? "" : "not ")a person", lineIsPersonInput(line) == person)
    }

    // MARK: - SIGHUP/SIGTERM end a Claude supervisor through its exit path (SupervisorTermination.swift)

    // The handler and the forward, against a real child: the whole supervisor loop spawns a real
    // Claude Code and cannot be driven here, so the loop's use of them is locked on the source below.
    var sleeperPid: pid_t = 0
    var sleeperArgv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("30"), nil]
    let spawnResult = posix_spawn(&sleeperPid, "/bin/sleep", nil, nil, &sleeperArgv, environ)
    var sleeper = ChildReaper(pid: sleeperPid)
    check("with no termination signal, nothing is forwarded",
          spawnResult == 0 && !forwardSupervisorTermination(to: sleeper))
    installSupervisorTerminationHandlers()
    raise(SIGTERM)
    check("a SIGTERM is recorded rather than killing the supervisor",
          supervisorTerminationSignal == SIGTERM)
    check("...and is forwarded to the child still running",
          forwardSupervisorTermination(to: sleeper))
    let sleeperStatus = sleeper.wait()
    check("...which the child dies of", (sleeperStatus & 0x7f) == SIGTERM)
    let endReason = supervisorEndReason(sleeperStatus)
    check("session.ended's reason names the signal the supervisor got and the one the child died of",
          endReason == SessionEndReason(supervisorSignal: SIGTERM, childStatus: SIGTERM)
              && endReason.supervisorSignal == Int(SIGTERM)
              && endReason.childSignal == Int(SIGTERM)
              && endReason.childExitCode == nil)
    let selfExit = SessionEndReason(supervisorSignal: 0, childStatus: 3 << 8)
    check("a child that exited on its own reads as no signal received, plus its exit code",
          selfExit.supervisorSignal == 0 && selfExit.childExitCode == 3 && selfExit.childSignal == nil)
    // The keeper (rust/crates/sys/src/keeper.rs) is the supervisor's parent; one that was killed leaves
    // this process to launchd, which the poll reads as a hangup.
    let keeperEnv = ["TALLY_KEEPER_PID": "4242"]
    check("a keeper is watched only while it is the parent at start-up",
          keeperToWatch(environment: keeperEnv, parent: 4242) == 4242
              && keeperToWatch(environment: keeperEnv, parent: 77) == nil   // `tally claude -p` inside a session inherits the variable
              && keeperToWatch(environment: [:], parent: 4242) == nil
              && keeperToWatch(environment: ["TALLY_KEEPER_PID": "1"], parent: 1) == nil
              && keeperToWatch(environment: ["TALLY_KEEPER_PID": "x"], parent: 4242) == nil)
    let stamped = ["TALLY_KEEPER_PID": "4242", "TALLY_KEEPER_STARTED_AT": "7000001"]
    check("a keeper already gone when the supervisor registers (parent is launchd) is still watched, so the first poll ends it",
          keeperToWatch(environment: stamped, parent: 1, startOf: { _ in nil }) == 4242
              && keeperToWatch(environment: stamped, parent: 1, startOf: { _ in 7000002 }) == 4242
              && keeperIsGone(watching: keeperToWatch(environment: stamped, parent: 1, startOf: { _ in nil }) ?? 0, parent: 1))
    check("...but a live keeper with the same start, a marker without a start, or a parent that is not launchd is left alone",
          keeperToWatch(environment: stamped, parent: 1, startOf: { _ in 7000001 }) == nil
              && keeperToWatch(environment: keeperEnv, parent: 1, startOf: { _ in nil }) == nil
              && keeperToWatch(environment: ["TALLY_KEEPER_PID": "4242", "TALLY_KEEPER_STARTED_AT": "x"], parent: 1, startOf: { _ in nil }) == nil
              && keeperToWatch(environment: stamped, parent: 77, startOf: { _ in nil }) == nil
              && keeperToWatch(environment: [:], parent: 1, startOf: { _ in nil }) == nil)
    check("...and is gone once the parent is somebody else, never when nothing is watched",
          keeperIsGone(watching: 4242, parent: 1) && keeperIsGone(watching: 4242, parent: 99)
              && !keeperIsGone(watching: 4242, parent: 4242) && !keeperIsGone(watching: 0, parent: 1))
    // A SIGTERM that arrives while the parent is being asked (the handler writes the flag) stays a TERM.
    var flag: Int32 = 0
    let termDuringParent = terminationSignalPoll(keeper: 4242, parent: { flag = SIGTERM; return 1 },
                                                 flag: { flag }, hangup: { flag = SIGHUP })
    var quiet: Int32 = 0
    let lostKeeper = terminationSignalPoll(keeper: 4242, parent: { 1 }, flag: { quiet }, hangup: { quiet = SIGHUP })
    var already: Int32 = SIGTERM
    let termThenLost = terminationSignalPoll(keeper: 4242, parent: { 1 }, flag: { already }, hangup: { already = SIGHUP })
    check("a SIGTERM arriving during the parent query is not overwritten by the synthetic hangup",
          termDuringParent == SIGTERM && flag == SIGTERM && lostKeeper == SIGHUP && quiet == SIGHUP
              && termThenLost == SIGTERM)
    let codexSource = (try? String(contentsOfFile: "TallyCLI/CodexSupervisor.swift", encoding: .utf8)) ?? ""
    check("both supervisors poll through terminationSignalPoll, none keeps the old read-then-query form",
          codexSource.contains("terminationSignalPoll(keeper: codexWatchedKeeper")
              && !codexSource.contains("if codexSupervisorSignal == 0, keeperIsGone")
              && (try? String(contentsOfFile: "TallyCLI/SupervisorTermination.swift", encoding: .utf8))?.contains("terminationSignalPoll(keeper: watchedKeeperPID") == true)
    check("the poll reads the keeper through supervisorTerminationSignal, so the idle sleep and the forward both see it",
          (try? String(contentsOfFile: "TallyCLI/SupervisorTermination.swift", encoding: .utf8))?.contains("let received = supervisorTerminationSignal") == true)
    signal(SIGTERM, SIG_DFL)
    signal(SIGHUP, SIG_DFL)
    let loopSource = supervisorAllFiles()
    // The poll loop lives in SupervisorPump.swift; Supervisor.swift hands it the flag check as `terminated`.
    let pumpSource = (try? String(contentsOfFile: "TallyCLI/SupervisorPump.swift", encoding: .utf8)) ?? ""
    let forwardAt = pumpSource.range(of: "if terminated() { break }")
    let tickAt = pumpSource.range(of: "if autoreleasepool(invoking: tick) == .childReplaced { break }")
    check("the Claude loop installs the handlers and checks the flag before every tick",
          loopSource.contains("installSupervisorTerminationHandlers()")
              && loopSource.contains("terminated: { forwardSupervisorTermination(to: child) }")
              && forwardAt != nil && tickAt != nil && forwardAt!.lowerBound < tickAt!.lowerBound)
    check("...and a signalled supervisor does not relaunch, it takes the exit path",
          loopSource.contains("if handoff, supervisorTerminationSignal == 0 { continue }"))
    check("...where session.ended is given the reason built from the child's wait status",
          loopSource.contains("sessionWaits.finish(now: Date(), reason: supervisorEndReason(status))"))

    // MARK: - Which evidence stands is Rust's call: the transcript's question outranks the notice that came
    // with it, and a registry dialog silences it (the order the plan's table gives).
    func waitingVerdict() -> FfiWindowSnapshot {
        FfiWindowSnapshot(revision: 1, windowGeneration: 1, conversationGeneration: 1, card: .question,
                          foreground: .running, background: .unknown, backgroundCount: nil, frame: nil,
                          interventionConfirmed: true, interventionSince: now.timeIntervalSince1970,
                          loginFailed: false, waitingOnPerson: true, dialogPossible: true,
                          reasonCode: "transcript_question", turnEnds: [])
    }
    func firstRequest(registryWaitingFor: String?) -> SessionWaitRequest? {
        var tracker = SessionWaitTracker(pid: nil, supervisorPid: 5, supervisorStartedAt: 55)
        return tracker.reconcile(childPid: nil, transcriptSessionId: nil, accountID: nil, directory: nil,
                                 project: nil, worktree: nil,
                                 notice: UserNotice(message: "Claude needs your permission", at: now,
                                                    type: "permission_prompt", sessionID: nil),
                                 verdict: waitingVerdict(), question: "AskUserQuestion",
                                 registryWaitingFor: registryWaitingFor, now: now).first?.request
    }
    let fromTranscript = firstRequest(registryWaitingFor: nil)
    check("a transcript question with a notice beside it opens a confirmed question, not a permission",
          fromTranscript?.kind == "question" && fromTranscript?.confidence == "confirmed"
              && fromTranscript?.tool == "AskUserQuestion" && fromTranscript?.noticeType == nil)
    let fromRegistry = firstRequest(registryWaitingFor: "permission prompt")
    check("...and while the registry names a permission dialog the same question reads as that permission",
          fromRegistry?.kind == "permission" && fromRegistry?.tool == nil
              && fromRegistry?.noticeType == "permission_prompt")

    // MARK: - A `.waitopen` and a `.state` exactly as an installed 0.85.x build wrote them (read-only copies
    // of real files, ids and paths unchanged): both must read back under the Rust-decided tracker.
    let installedSeed = """
    {"request":{"confidence":"suspected","noticeType":"idle_prompt","summary":"Claude is waiting for your input","since":"2026-10-23T14:59:10.434Z","id":"ee069491fdc39b7f","kind":"unknown"},"identity":{"supervisorPid":11133,"project":"ui-kit","key":"claude:11133:1792035136611333","childPid":9318,"transcriptSessionId":"9334e934-d579-422c-bc47-52a564553b8d","account":"claude:.claude6","directory":"\\/Users\\/albertliu\\/workspace\\/taiwanbigdata\\/ui-kit","supervisorStartedAt":1792035136611333}}
    """
    for (pid, started, expect) in [("88891", 1792035136611333, "answered"), ("88892", 5, "session-ended")] {
        try? Data(installedSeed.utf8).write(to: dir.appendingPathComponent("\(pid).waitopen"))
        var installed = SessionWaitTracker(pid: pid, supervisorPid: 11133, supervisorStartedAt: started, dir: dir)
        let closed = reconcileNoWait(&installed)
        check("an installed build's .waitopen reads back and closes as \(expect) (request id kept)",
              closed.count == 1 && closed[0].kind == "wait.resolved" && closed[0].resolution == expect
                  && closed[0].request?.id == "ee069491fdc39b7f"
                  && closed[0].request?.kind == "unknown" && closed[0].request?.noticeType == "idle_prompt")
    }
    let installedState = """
    {"updatedAt":"2026-12-07T08:10:46Z","since":"2026-12-07T08:10:46Z","directory":"\\/Users\\/albertliu\\/workspace\\/taiwanbigdata\\/bigdata","project":"bigdata","childPid":23916,"supervisorVersion":"0.85.139","accountID":"codex:.codex","state":"idle","model":"gpt-6.2-sol"}
    """
    try? Data(installedState.utf8).write(to: sessionStateFile(pid: "88893", dir: dir))
    let oldRecord = readSessionState(pid: "88893", dir: dir)
    check("an installed build's .state reads back, with no reasonCode, and the status row says evidence_unavailable",
          oldRecord?.state == "idle" && oldRecord?.childPid == 23916 && oldRecord?.reasonCode == nil
              && StatusReport.Session.StateObservation(recorded: oldRecord != nil, codex: true, detailCode: oldRecord?.card,
                                                       reasonCode: oldRecord?.reasonCode).reasonCode == "evidence_unavailable")

    try? FileManager.default.removeItem(at: dir)
}
