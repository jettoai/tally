import Foundation

// jettoai/tally#10: `tally account GM` said "the conversation continues", then the relaunch found
// another head holding that conversation and opened an empty window. Three layers are asserted here:
// the request is refused while the person can still act (S3-S7), a holder that appears later holds
// the move at plan time instead of costing the conversation (S8-S9), and a fresh start that still
// happens says so on both surfaces (S11-S12).
//
// The holder is this test process, registered as an unmanaged head: certainly alive, and nothing
// here signals it.

func runSecondHeadSwitchChecks() {
    let tmp = FileManager.default.temporaryDirectory
    let stateDir = tmp.appendingPathComponent("tally-shs-state-\(UUID().uuidString)")
    let unmanagedDir = tmp.appendingPathComponent("tally-shs-unmanaged-\(UUID().uuidString)")
    let projectCwd = tmp.appendingPathComponent("tally-shs-cwd-\(UUID().uuidString)")
    for dir in [stateDir, unmanagedDir, projectCwd] {
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    let held = "530014d3-aaaa-bbbb-cccc-111111111111"
    let me = ConversationHolder(pid: String(getpid()), supervised: false)
    let myStamp = processStamp(getpid())!
    writeUnmanagedLaunch(UnmanagedLaunch(claudeCode: myStamp, cwd: realpathString(projectCwd.path),
                                         id: held), dir: unmanagedDir)
    func holders(excluding: String? = nil) -> [String: ConversationHolder] {
        conversationHolders(in: projectCwd.path, excluding: excluding, dir: stateDir,
                            unmanagedDir: unmanagedDir)
    }
    func live(excluding: String? = nil) -> Set<String> {
        liveConversations(in: projectCwd.path, excluding: excluding, dir: stateDir,
                          unmanagedDir: unmanagedDir)
    }

    // MARK: - S1, S2. The holder map, and the set that is exactly its keys

    check("S1 an unmanaged head holds its conversation under its own pid", holders()[held] == me)
    check("S2 the live set is the holders' keys (unmanaged only)", live() == Set(holders().keys)
          && live() == [held])
    let sibling = legacySupervisorFixture()
    defer { sibling.terminate(); sibling.waitUntilExit() }
    let siblingKey = String(sibling.processIdentifier)
    let siblingConversation = "66666666-7777-8888-9999-aaaaaaaaaaaa"
    markSupervisorLive(pid: siblingKey, dir: stateDir)
    writeSupervisorCwd(projectCwd.path, pid: siblingKey, dir: stateDir)
    if let stamp = processStamp(sibling.processIdentifier) {
        writeTranscriptIdentity(TranscriptIdentity(id: siblingConversation, claudeCode: stamp),
                                pid: siblingKey, dir: stateDir)
    }
    check("S2 a supervised sibling is held under its supervisor pid",
          holders()[siblingConversation] == ConversationHolder(pid: siblingKey, supervised: true))
    check("S2 both witnesses together", live() == [held, siblingConversation]
          && live() == Set(holders().keys))
    check("S2 excluding the sibling's own key drops only its conversation",
          live(excluding: siblingKey) == [held]
              && holders(excluding: siblingKey)[siblingConversation] == nil)

    // MARK: - S3 to S7. The request-time refusal

    let heldHolders = [held: me]
    let refusal = switchSecondHeadRefusal(conversation: held, holders: heldHolders, target: "GM")
    check("S3 a held conversation refuses the switch", refusal != nil)
    let text = refusal ?? ""
    check("S3 and names the conversation (cut), the holder pid, that Tally does not supervise it, "
          + "the target and that nothing was queued",
          text.contains(held.prefix(8)) && text.contains("pid \(getpid())")
              && text.contains("not supervised") && text.contains("GM")
              && text.contains("nothing was queued"))
    check("S3 without the full id, a promise of continuation or an em dash",
          !text.contains(held) && !text.contains("continues") && !text.contains("\u{2014}"))
    check("S4 nobody holding anything refuses nothing",
          switchSecondHeadRefusal(conversation: held, holders: [:], target: "GM") == nil)
    check("S4 a holder of a DIFFERENT conversation refuses nothing",
          switchSecondHeadRefusal(conversation: held, holders: [siblingConversation: me],
                                  target: "GM") == nil)
    check("S5 an unknown conversation is never refused",
          switchSecondHeadRefusal(conversation: nil, holders: heldHolders, target: "GM") == nil)

    let promptId = "11111111-1111-1111-1111-111111111111"
    let reportId = "22222222-2222-2222-2222-222222222222"
    let publishedId = "33333333-3333-3333-3333-333333333333"
    let good = TranscriptIdentity(id: reportId, claudeCode: myStamp)
    let stale = TranscriptIdentity(id: reportId, claudeCode: ProcessStamp(pid: myStamp.pid,
                                                                          startedAt: myStamp.startedAt + 1))
    check("S6 the prompt's own id outranks the report and the publish",
          sessionConversation(promptID: promptId, identity: good, published: publishedId) == promptId)
    check("S6 then a live process's report outranks the publish",
          sessionConversation(promptID: nil, identity: good, published: publishedId) == reportId)
    check("S6 a report from a process that is no longer the one running is ignored",
          sessionConversation(promptID: nil, identity: stale, published: publishedId) == publishedId)
    check("S6 nothing known is nil",
          sessionConversation(promptID: nil, identity: nil, published: nil) == nil)

    let command = (try? String(contentsOfFile: "TallyCLI/SwitchCommand.swift", encoding: .utf8)) ?? ""
    let checkAt = command.range(of: "switchSecondHeadRefusal(")?.lowerBound
    let writeAt = command.range(of: "try writeSwitchRequest(")?.lowerBound
    check("S7 the refusal is asked before the request is written",
          checkAt != nil && writeAt != nil && checkAt! < writeAt!)
    check("S7 and only for a real move (a target that is not already the session's account)",
          command.contains("if let target, !alreadyThere,"))
    check("S4 the queued message for an unheld conversation says the move waits for a confirmed conversation and claims no pin",
          command.contains("there when the current turn ends, once Tally can confirm which conversation this")
              && !command.contains("pinned this session to"))

    // MARK: - S8, S9. The plan-time hold, and the move once the holder is gone

    let watcherDir = tmp.appendingPathComponent("tally-shs-watch-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: watcherDir, withIntermediateDirectories: true)
    let transcript = watcherDir.appendingPathComponent("\(held).jsonl")
    try! #"{"type":"user","timestamp":"2026-01-01T00:00:00Z"}"#
        .write(to: transcript, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)],
                                           ofItemAtPath: transcript.path)
    var watcher = TranscriptWatcher(projectDir: watcherDir, file: transcript,
                                    since: Date().addingTimeInterval(-600))
    let onA = switchAccount("A")
    let toGM = switchAccount("GM", label: "GM")
    let tickDir = tmp.appendingPathComponent("tally-shs-tick-\(UUID().uuidString)")
    var state = ManualMoveState(sessionKey: "4242", servedEpoch: 100)
    let request = SwitchRequest(epoch: 200, accountID: "GM")
    func tick(_ heldElsewhere: @escaping (String) -> ConversationHolder?)
        -> (plan: RelaunchPlan?, record: PendingSwitchConsumption?) {
        var plan: RelaunchPlan?
        var record: PendingSwitchConsumption?
        var policy = LaunchPolicy()
        policy.mode = "auto"
        applyManualMoves(plan: &plan, state: &state, record: &record, policy: &policy,
                         account: onA, providerID: "claude", watcher: &watcher, childAge: 9999,
                         keyboardIdle: { _ in true }, dir: tickDir, request: { _ in request },
                         accounts: { [onA, toGM] }, homeOnDisk: { _, _ in false },
                         quarantineIn: switchQuarantineDir, heldElsewhere: heldElsewhere)
        return (plan, record)
    }
    let holding = tick { $0 == held ? me : nil }
    check("S8 a holder present at plan time plans no move", holding.plan == nil)
    check("S8 and consumes nothing", holding.record == nil && state.servedEpoch == 100)
    check("S8 the status line says the move is held",
          state.waiting?.badge == "switch: held, conversation open elsewhere"
              && state.waiting?.detail?.contains("pid \(getpid())") == true
              && state.waiting?.detail?.contains("staying on A") == true)
    let released = tick { _ in nil }
    check("S9 once the holder has exited the same request moves the session",
          released.plan?.reason == "switch" && released.plan?.target.id == "GM")
    check("S9 resuming the conversation, not starting fresh", released.plan?.fresh == false)
    check("S9 and the hold badge is gone", state.waiting?.badge != "switch: held, conversation open elsewhere")

    // MARK: - S10. The supervisor is wired to both

    let supervisor = supervisorAllFiles()
    check("S10 the tick hands the plan-time hold the live holders",
          supervisor.contains(
              "heldElsewhere: { conversationHolders(in: cwd, excluding: supervisorPID)[$0] }"))
    check("S10 a fresh start after the kill is noted on the status line too",
          supervisor.contains("manualMoves.noteFreshStart("))
    check("S10 the resume decision still asks the holders",
          supervisor.contains("secondHead = resumeForksConversation("))
    let carryingAt = supervisor.range(of: "let carrying = fresh || watcher.sessionID(for: \"carry\") == nil ? nil : sessionFile")?.lowerBound
    let resumedAt = supervisor.range(of: "switchResumedNotice(")?.lowerBound
    check("S10 a typed switch that continues the conversation says so after the decision",
          carryingAt != nil && resumedAt != nil && carryingAt! < resumedAt!
              && supervisor.contains("if reason == \"switch\", !secondHead, let id = carrying"))

    // MARK: - S11, S12. What a fresh start says, and how long the badge lives

    let notice = secondHeadNotice(conversation: held, target: "GM", holder: me)
    check("S11 the fork notice says so, names the holder and what ended with the window",
          notice.contains("in a fork of conversation") && notice.contains("pid \(getpid())")
              && notice.contains("Subagents") && notice.contains(held.prefix(8))
              && !notice.contains(held))
    let line = secondHeadHoldLine(conversation: held, pid: "4242", cwd: "/work", holder: "999")
    check("S11 the audit line names the holder before cwd and stays one line",
          line.contains("holder=999 cwd=/work") && line.contains("resume=forked") && line.hasSuffix("\n")
              && !line.dropLast().contains("\n"))
    let freshBadge = secondHeadFreshBadge(conversation: held, holder: me, target: "GM")
    check("S11 the badge starts 'forked:' and no surface has an em dash",
          freshBadge.badge.hasPrefix("forked:") && freshBadge.kind == secondHeadFreshNoticeKind
              && !notice.contains("\u{2014}") && !line.contains("\u{2014}")
              && !(freshBadge.detail ?? "").contains("\u{2014}"))

    var news = ManualMoveState(sessionKey: "1", servedEpoch: 0)
    let raised = Date(timeIntervalSince1970: 1_000)
    news.noteFreshStart(freshBadge, at: raised)
    check("S12 the fresh start shows on the status line", news.badge == freshBadge)
    news.expireCancellation(lastUserTurnAt: raised.addingTimeInterval(-5))
    check("S12 a prompt from before it does not clear it", news.badge == freshBadge)
    news.waiting = PendingBadge("switch: session busy")
    check("S12 a live wait outranks it", news.badge?.badge == "switch: session busy")
    news.waiting = nil
    news.expireCancellation(lastUserTurnAt: raised.addingTimeInterval(5))
    check("S12 the user's next prompt clears it", news.badge == nil)

    // MARK: - S13. The fork's watcher never binds the parent
    //
    // The parent is the file the holder is writing, so every idle gate, token reading and published
    // conversation id read off a watcher bound to it would describe somebody else's session. Both
    // ways a watcher binds are asserted: the `--resume` pin, and the mtime guess, which the fixture
    // gives the wrong answer to first (the parent is the NEWER file) and which cannot lean on
    // `isForeign` (the holder has exited, so it answers false).
    let fork = ForkFixture("shs")
    defer { try? FileManager.default.removeItem(at: fork.dir) }
    fork.write("\(held).jsonl", ["{}"], born: 0, wrote: 600)
    var forked = TranscriptWatcher(projectDir: fork.dir, since: fork.launchedAt, resumeID: held)
    forked.forkedFrom = forkParentID(["--resume", held, "--fork-session"])
    forked.locateFile()
    check("S13 the parent alone is never bound, pinned by --resume or guessed by mtime",
          forked.file == nil)
    let born = "7f7f7f7f-0000-1111-2222-333333333333"
    fork.write("\(born).jsonl", ["{}"], born: 0, wrote: 590)
    forked.locateFile()
    check("S13 the fork's own file is bound once it exists, though the parent is newer",
          forked.transcriptSessionID == born)

    // MARK: - S14. The relaunch is wired to all of it
    check("S14 the watcher is told its fork parent and the first child is not woken as a resume",
          supervisor.contains("watcher.forkedFrom = forkParentID(launchArgs)")
              && supervisor.contains("let resumesConversation = launchResumesConversation(launchArgs)"))
    check("S14 cap resume, switch resume and restart note stay unarmed for a fork",
          supervisor.components(separatedBy: "fresh: plan.fresh || secondHead").count == 4)

    // MARK: - S15. jettoai/tally#18: a wrapped status line must not make a session its own second head
    //
    // The chain is `sh -> agent-deck -> sh -> claude (the supervised child) -> supervisor`: a program
    // that is not a shell sits between the status line and Claude Code. Real processes stand in for the
    // live ones (a phantom record only shows if its pid is alive); fake hops use pids no machine hands out.
    let s15State = tmp.appendingPathComponent("tally-shs15-state-\(UUID().uuidString)")
    let s15Unmanaged = tmp.appendingPathComponent("tally-shs15-unmanaged-\(UUID().uuidString)")
    let s15InnerUnmanaged = tmp.appendingPathComponent("tally-shs15-inner-\(UUID().uuidString)")
    for dir in [s15State, s15Unmanaged, s15InnerUnmanaged] {
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    defer { for dir in [s15State, s15Unmanaged, s15InnerUnmanaged] {
        try? FileManager.default.removeItem(at: dir)
    } }
    func s15Sleeper() -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try! p.run()
        return p
    }
    let childProc = s15Sleeper(), wrapperProc = s15Sleeper(), innerProc = s15Sleeper()
    defer { for p in [childProc, wrapperProc, innerProc] { p.terminate(); p.waitUntilExit() } }
    let childPid = childProc.processIdentifier
    let wrapperPid = wrapperProc.processIdentifier
    let innerPid = innerProc.processIdentifier
    let supKey = String(getpid())
    markSupervisorLive(pid: supKey, dir: s15State)
    writeSupervisorCwd(projectCwd.path, pid: supKey, dir: s15State)
    writeSupervisorChild(childPid, pid: supKey, dir: s15State)
    check("S15 the supervised child is readable as the supervisor's child",
          readSupervisorChild(pid: supKey, dir: s15State) == Int(childPid))
    let s15Now = Int64(Date().timeIntervalSince1970 * 1_000_000)
    func s15Chain(_ rows: [pid_t: (parent: pid_t, name: String)])
        -> (pid_t) -> (parent: pid_t, name: String, startedAt: Int64)? {
        { pid in
            guard let row = rows[pid] else { return nil }
            return (row.parent, row.name, processIdentity(pid)?.startedAt ?? s15Now)
        }
    }
    let convS = "15151515-aaaa-bbbb-cccc-000000000001"
    let wrapped = s15Chain([991003: (wrapperPid, "sh"), wrapperPid: (991001, "agent-deck"),
                            991001: (childPid, "sh"), childPid: (getpid(), "2.1.283")])
    publishConversationIdentity(sessionID: convS, cwd: projectCwd.path,
                                claudeCode: claudeCodeThatRanUs(from: { 991003 }, process: wrapped),
                                marker: supKey, dir: s15State, unmanagedDir: s15Unmanaged)
    let s15Holders = conversationHolders(in: projectCwd.path, excluding: supKey, dir: s15State,
                                         unmanagedDir: s15Unmanaged)
    check("S15a a wrapped status line writes no unmanaged record under the wrapper",
          readUnmanagedLaunch(pid: wrapperPid, dir: s15Unmanaged) == nil
              && liveUnmanagedLaunches(dir: s15Unmanaged).isEmpty)
    check("S15a the report names the supervised child",
          readTranscriptIdentity(pid: supKey, dir: s15State)
              == TranscriptIdentity(id: convS, claudeCode: processStamp(childPid)!))
    check("S15a so the session holds nothing against itself",
          s15Holders[convS] == nil
              && switchSecondHeadRefusal(conversation: convS, holders: s15Holders, target: "GM") == nil)

    // A real second head: unsupervised, inside this session's tree, same conversation. Still refused.
    let nested = s15Chain([991013: (innerPid, "sh"), innerPid: (991011, "2.1.283"),
                           991011: (childPid, "zsh"), childPid: (getpid(), "2.1.283")])
    publishConversationIdentity(sessionID: convS, cwd: projectCwd.path,
                                claudeCode: claudeCodeThatRanUs(from: { 991013 }, process: nested),
                                marker: supKey, dir: s15State, unmanagedDir: s15Unmanaged)
    let nestedHolders = conversationHolders(in: projectCwd.path, excluding: supKey, dir: s15State,
                                            unmanagedDir: s15Unmanaged)
    check("S15b a nested unsupervised head on the same conversation still holds it",
          nestedHolders[convS] == ConversationHolder(pid: String(innerPid), supervised: false)
              && switchSecondHeadRefusal(conversation: convS, holders: nestedHolders, target: "GM")?
                  .contains("pid \(innerPid)") == true)
    check("S15b and does not overwrite the supervised child's report",
          readTranscriptIdentity(pid: supKey, dir: s15State)?.claudeCode.pid == childPid)

    // The inner session has a wrapper of its own: the walk stops at the inner Claude Code, never the outer.
    let convInner = "15151515-aaaa-bbbb-cccc-000000000002"
    let innerWrapped = s15Chain([991023: (991022, "sh"), 991022: (991021, "agent-deck"),
                                 991021: (innerPid, "sh"), innerPid: (991011, "2.1.283"),
                                 991011: (childPid, "zsh"), childPid: (getpid(), "2.1.283")])
    let innerFound = claudeCodeThatRanUs(from: { 991023 }, process: innerWrapped)
    check("S15c the walk stops at the inner Claude Code behind its own wrapper",
          innerFound == processStamp(innerPid))
    publishConversationIdentity(sessionID: convInner, cwd: projectCwd.path, claudeCode: innerFound,
                                marker: supKey, dir: s15State, unmanagedDir: s15InnerUnmanaged)
    check("S15c the inner session records itself and the outer report is untouched",
          readUnmanagedLaunch(pid: innerPid, dir: s15InnerUnmanaged)?.id == convInner
              && readTranscriptIdentity(pid: supKey, dir: s15State)?.id != convInner)
}
