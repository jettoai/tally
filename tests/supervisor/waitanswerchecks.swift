import Foundation

// What may resolve a Claude wait as `answered`, and what a structured question is reported as,
// driven through the whole tick (`syncSessionState`) against a transcript, a notice and Claude
// Code's session registry on disk. Only API the pre-fix tree already had is used here, so the same
// file run against that tree shows every defect it pins (H1 rerun O4 and O5, Claude Code 2.1.280).

/// One supervised session's files: `<root>/cfg/projects/p/session.jsonl` (so the registry is at
/// `<root>/cfg/sessions/<childPid>.json`, where the tick looks for it) and a state dir for notices.
private final class WaitRig {
    let pid: String
    /// A var so a check can replace the child the way a cap handoff does (the registry follows it).
    var childPid = 70001
    let home: URL
    let state: URL
    let file: URL
    /// Where the tick's audit lines land, never the user's own `~/.tally/handoff.log`.
    let audit: URL
    var registry: URL { home.appendingPathComponent("cfg/sessions/\(childPid).json") }
    let now = Date()
    var watcher: TranscriptWatcher
    var tracker = SessionWaitTracker()
    var writer = SessionStateWriter()

    init(_ root: URL, _ name: String, pid: String) {
        self.pid = pid
        home = root.appendingPathComponent(name)
        let projects = home.appendingPathComponent("cfg/projects/p")
        state = home.appendingPathComponent("state")
        audit = home.appendingPathComponent("audit.log")
        for dir in [projects, state, home.appendingPathComponent("cfg/sessions")] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        file = projects.appendingPathComponent("session.jsonl")
        try! Data().write(to: file)
        watcher = TranscriptWatcher(projectDir: projects, file: file, since: now.addingTimeInterval(-600))
        watcher.auditLog = audit
    }

    /// A tracker that keeps its seed on disk, rebuilt from it: what a supervisor `execv` self-update
    /// does to a live one (same pid, fresh image).
    func reseed() {
        tracker = SessionWaitTracker(pid: pid, dir: state)
    }

    /// Everything the ticks have written to `audit` so far, empty when nothing has.
    var auditText: String {
        (try? String(contentsOf: audit, encoding: .utf8)) ?? ""
    }

    func stamp(_ ago: TimeInterval) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: now.addingTimeInterval(-ago))
    }

    func append(_ line: String, mtimeAgo: TimeInterval) {
        let handle = try! FileHandle(forWritingTo: file)
        handle.seekToEndOfFile()
        handle.write(Data((line + "\n").utf8))
        try? handle.close()
        try? FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-mtimeAgo)],
                                               ofItemAtPath: file.path)
    }

    func notice(_ type: String, ago: TimeInterval, message: String) {
        writeUserNotice(UserNotice(message: message, at: now.addingTimeInterval(-ago), type: type),
                        pid: pid, dir: state)
    }

    /// `updatedAgo` writes `statusUpdatedAt` (epoch milliseconds, as Claude Code does); nil omits it.
    func registry(pid: Int? = nil, status: String, waitingFor: String?, updatedAgo: TimeInterval? = nil) {
        var object: [String: Any] = ["pid": pid ?? childPid, "status": status, "version": "2.1.280"]
        if let waitingFor { object["waitingFor"] = waitingFor }
        if let updatedAgo {
            object["statusUpdatedAt"] = Int((now.addingTimeInterval(-updatedAgo).timeIntervalSince1970 * 1000).rounded())
        }
        try! JSONSerialization.data(withJSONObject: object).write(to: registry)
    }

    /// `offset` moves the tick's own clock (the fixtures' stamps stay relative to `now`), so a
    /// check can put one tick before a notice and the next after it.
    func tick(burstAt: Date? = nil, at offset: TimeInterval = 0) -> [SessionWaitEvent] {
        _ = watcher.sawCapHit()
        var emitted: [SessionWaitEvent] = []
        syncSessionState(&writer, pid: pid, project: PickProject(name: "p", path: file.path),
                         accountID: "claude:.claude", childPid: childPid, model: nil,
                         supervisorVersion: nil, watcher: &watcher, keyboardBurstAt: burstAt,
                         tracker: &tracker, dir: state, now: now.addingTimeInterval(offset),
                         emit: { emitted += $0 })
        return emitted
    }

    /// A turn that ended with a plain text question two minutes ago: quiet, nothing open.
    func endedTurn() {
        append(#"{"parentUuid":"p0","isSidechain":false,"type":"assistant","uuid":"a1","timestamp":"\#(stamp(120))","message":{"model":"claude-opus-5","role":"assistant","content":[{"type":"text","text":"Which one?"}],"stop_reason":"end_turn"}}"#,
               mtimeAgo: 120)
    }

    /// A turn holding a tool call open, the shape a permission or question dialog stands over.
    func openCall(_ name: String) {
        append(#"{"parentUuid":"p0","isSidechain":false,"type":"assistant","uuid":"a1","timestamp":"\#(stamp(30))","message":{"model":"claude-opus-5","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"\#(name)","input":{}}],"stop_reason":"tool_use"}}"#,
               mtimeAgo: 30)
    }

    /// The stamped line Claude Code 2.1.280 wrote when auto mode was entered (H1 rerun A4b).
    func autoModeNotice(ago: TimeInterval) {
        append(#"{"parentUuid":"a1","isSidechain":false,"type":"system","subtype":"informational","level":"notice","content":"Auto mode lets Claude handle permission prompts automatically","uuid":"s1","timestamp":"\#(stamp(ago))"}"#,
               mtimeAgo: 0)
    }

    func typed(ago: TimeInterval) {
        append(#"{"parentUuid":"a1","isSidechain":false,"type":"user","promptSource":"typed","origin":{"kind":"human"},"uuid":"u1","timestamp":"\#(stamp(ago))","message":{"role":"user","content":"red"}}"#,
               mtimeAgo: 0)
    }

    /// A background task finishing: stamped and main-chain, but nobody typed it.
    func taskNotification(ago: TimeInterval) {
        append(#"{"parentUuid":"a1","isSidechain":false,"type":"user","promptSource":"system","origin":{"kind":"task-notification"},"uuid":"u2","timestamp":"\#(stamp(ago))","message":{"role":"user","content":"<task-notification>done</task-notification>"}}"#,
               mtimeAgo: 0)
    }

    /// A permission notice fired 20s ago over a dialog Claude Code's registry opened 6s before it
    /// (the lead measured in H1e O6), standing over an open call to `tool`.
    func heldDialog(_ tool: String, waitingFor: String = "permission prompt") -> [SessionWaitEvent] {
        openCall(tool)
        registry(status: "waiting", waitingFor: waitingFor, updatedAgo: 26)
        notice("permission_prompt", ago: 20, message: "Claude needs your permission")
        return tick()
    }

    /// The main turn running a tool of its own (no dialog) while another dialog stands: its call and
    /// its result, both main-chain, the result a `user` record with no origin (H1f B5t).
    func otherToolResult(ago: TimeInterval) {
        append(#"{"parentUuid":"a1","isSidechain":false,"type":"assistant","uuid":"a9","timestamp":"\#(stamp(ago + 0.5))","message":{"model":"claude-opus-5","role":"assistant","content":[{"type":"tool_use","id":"toolu_9","name":"Read","input":{}}],"stop_reason":"tool_use"}}"#,
               mtimeAgo: 0)
        append(#"{"parentUuid":"a9","isSidechain":false,"type":"user","uuid":"u9","timestamp":"\#(stamp(ago))","message":{"role":"user","content":[{"tool_use_id":"toolu_9","type":"tool_result","content":"ok"}]}}"#,
               mtimeAgo: 0)
    }

    func assistantText(ago: TimeInterval) {
        append(#"{"parentUuid":"a1","isSidechain":false,"type":"assistant","uuid":"a8","timestamp":"\#(stamp(ago))","message":{"model":"claude-opus-5","role":"assistant","content":[{"type":"text","text":"Still waiting on the agents."}],"stop_reason":"end_turn"}}"#,
               mtimeAgo: 0)
    }

    /// A refused agent carrying on: its own records, none of them main-chain.
    func sidechainWork(ago: TimeInterval) {
        append(#"{"parentUuid":"s0","isSidechain":true,"type":"assistant","uuid":"s7","timestamp":"\#(stamp(ago))","message":{"model":"claude-opus-5","role":"assistant","content":[{"type":"text","text":"Trying another way."}],"stop_reason":"end_turn"}}"#,
               mtimeAgo: 0)
    }

    func toolResult(ago: TimeInterval) {
        append(#"{"parentUuid":"a1","isSidechain":false,"type":"user","uuid":"u1","timestamp":"\#(stamp(ago))","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"ok"}]}}"#,
               mtimeAgo: 0)
    }
}

private func kinds(_ events: [SessionWaitEvent]) -> [String] { events.map(\.kind) }

func runWaitAnswerChecks() {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-waitanswer-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    // MARK: - O4: a stamped `system` line is not an answer, and an idle prompt is not a wait

    let idle = WaitRig(root, "idle", pid: "88901")
    idle.endedTurn()
    idle.registry(status: "idle", waitingFor: nil, updatedAgo: 90)
    idle.notice("idle_prompt", ago: 60, message: "Claude is waiting for your input")
    check("O4: an idle_prompt over a quiet transcript opens no wait: the floor being free is not a person being waited for",
          idle.tick().isEmpty)
    idle.autoModeNotice(ago: 1)
    check("O4: ...a stamped system/informational line changes nothing", idle.tick().isEmpty)
    idle.typed(ago: 0.5)
    check("O4: ...nor does the person typing, since there was no wait to answer", idle.tick().isEmpty)

    let permission = WaitRig(root, "permission", pid: "88902")
    check("O4: a permission notice over the registry's dialog opens a wait",
          kinds(permission.heldDialog("Bash")) == ["wait.opened"])
    permission.autoModeNotice(ago: 1)
    check("O4: a stamped system line newer than a permission notice resolves nothing",
          permission.tick().isEmpty)
    permission.toolResult(ago: 0.5)
    permission.registry(status: "busy", waitingFor: nil, updatedAgo: 0)
    let permissionAnswered = permission.tick()
    check("O4: the dialog closing in the registry resolves it as answered",
          kinds(permissionAnswered) == ["wait.resolved"] && permissionAnswered[0].resolution == "answered")

    // The conversation moving without a person: a background task finishing wakes an idle session.
    let woken = WaitRig(root, "woken", pid: "88903")
    woken.endedTurn()
    woken.registry(status: "idle", waitingFor: nil, updatedAgo: 90)
    woken.notice("idle_prompt", ago: 60, message: "Claude is waiting for your input")
    _ = woken.tick()
    woken.append(#"{"parentUuid":"a1","isSidechain":false,"type":"user","promptSource":"system","origin":{"kind":"task-notification"},"uuid":"u2","timestamp":"\#(woken.stamp(1))","message":{"role":"user","content":"<task-notification>done</task-notification>"}}"#,
                 mtimeAgo: 0)
    check("O4: a task notification after an idle prompt emits nothing either", woken.tick().isEmpty)

    // MARK: - O5: a structured question behind a permission_prompt

    let asked = WaitRig(root, "asked", pid: "88904")
    asked.append(#"{"parentUuid":"p0","isSidechain":false,"type":"user","promptSource":"typed","origin":{"kind":"human"},"uuid":"u0","timestamp":"\#(asked.stamp(40))","message":{"role":"user","content":"ask me"}}"#,
                 mtimeAgo: 40)
    asked.registry(status: "waiting", waitingFor: "input needed")
    asked.notice("permission_prompt", ago: 20, message: "Claude needs your permission")
    let askedOpened = asked.tick()
    check("O5: a permission_prompt over the registry's structured question dialog opens a question",
          kinds(askedOpened) == ["wait.opened"] && askedOpened[0].request?.kind == "question"
              && askedOpened[0].request?.confidence == "confirmed"
              && askedOpened[0].request?.tool == "AskUserQuestion"
              && askedOpened[0].request?.noticeType == "permission_prompt")
    asked.toolResult(ago: 0.5)
    asked.registry(status: "busy", waitingFor: nil)
    let askedAnswered = asked.tick()
    check("O5: its answer resolves the question as answered",
          kinds(askedAnswered) == ["wait.resolved"] && askedAnswered[0].resolution == "answered"
              && askedAnswered[0].request?.kind == "question")

    // The same question answered while the registry still says its dialog is up: not the answer.
    let unanswered = WaitRig(root, "asked-guard", pid: "88908")
    unanswered.registry(status: "waiting", waitingFor: "input needed")
    unanswered.notice("permission_prompt", ago: 20, message: "Claude needs your permission")
    _ = unanswered.tick()
    unanswered.toolResult(ago: 0.5)
    check("O5 guard: a question's tool result while the registry still says waiting resolves nothing",
          unanswered.tick().isEmpty)

    // The registry shows the dialog the moment it opens and the notification follows about six
    // seconds later: the second must not make a second wait, only lend its sentence to the first.
    let late = WaitRig(root, "late", pid: "88905")
    late.openCall("Bash")
    late.registry(status: "waiting", waitingFor: "permission prompt", updatedAgo: 2)
    let lateOpened = late.tick()
    check("O5: the registry alone opens the wait, as a confirmed permission",
          kinds(lateOpened) == ["wait.opened"] && lateOpened[0].request?.kind == "permission"
              && lateOpened[0].request?.confidence == "confirmed")
    late.notice("permission_prompt", ago: 0.5, message: "Claude needs your permission")
    let lateUpdated = late.tick()
    check("O5: the notification arriving later is the same wait, only described better",
          kinds(lateUpdated) == ["wait.updated"] && lateUpdated[0].request?.id == lateOpened.first?.request?.id)
    check("O5: ...and nothing changes after that", late.tick().isEmpty)

    let bash = WaitRig(root, "bash", pid: "88906")
    bash.openCall("Bash")
    bash.registry(status: "waiting", waitingFor: "permission prompt")
    bash.notice("permission_prompt", ago: 20, message: "Claude needs your permission")
    let bashOpened = bash.tick()
    check("O5: the registry's permission dialog stays a permission",
          kinds(bashOpened) == ["wait.opened"] && bashOpened[0].request?.kind == "permission")

    let stranger = WaitRig(root, "stranger", pid: "88907")
    stranger.openCall("Bash")
    stranger.registry(pid: 1, status: "waiting", waitingFor: "input needed")
    stranger.notice("permission_prompt", ago: 20, message: "Claude needs your permission")
    check("O5: a registry record naming another pid is not read, and a notice nothing confirms opens no wait",
          stranger.tick().isEmpty)

    runDialogHoldChecks(root)
}

/// H1e O6: a dialog Claude Code's registry says is still open is not closed by conversation
/// activity nobody typed. Rows are the O6 brief's state table.
private func runDialogHoldChecks(_ root: URL) {
    // Row 1: main-turn permission, a task notification lands while it stands.
    let main = WaitRig(root, "hold-main", pid: "88910")
    check("O6 row 1: a permission over a fresh registry dialog opens",
          kinds(main.heldDialog("Bash")) == ["wait.opened"])
    main.taskNotification(ago: 1)
    check("O6 row 1: a task notification does not resolve it", main.tick().isEmpty)
    check("O6 row 1: ...and its notice is still on disk", readUserNotice(pid: main.pid, dir: main.state) != nil)

    // Row 2: the O6 original, a background subagent's dialog under a main turn waiting on agents.
    let agent = WaitRig(root, "hold-agent", pid: "88911")
    let agentOpened = agent.heldDialog("Agent")
    agent.taskNotification(ago: 1)
    check("O6 row 2: the sibling agent's task notification does not resolve it", agent.tick().isEmpty)
    check("O6 row 2: ...nor on the tick after", agent.tick().isEmpty)
    agent.registry(status: "busy", waitingFor: nil, updatedAgo: 0)
    let agentResolved = agent.tick()
    check("O6 row 2: the registry leaving waiting resolves the same wait, as answered",
          kinds(agentResolved) == ["wait.resolved"] && agentResolved[0].resolution == "answered"
              && agentResolved[0].request?.id == agentOpened.first?.request?.id)

    // Row 3: a typed record while the registry still says waiting: the dialog is still on top, so
    // the person still has to answer it, and only the registry saying it closed ends the wait.
    let typed = WaitRig(root, "hold-typed", pid: "88912")
    _ = typed.heldDialog("Bash")
    typed.taskNotification(ago: 2)
    typed.typed(ago: 0.5)
    check("O6 row 3: a typed record while the registry still says waiting resolves nothing",
          typed.tick().isEmpty)
    typed.registry(status: "busy", waitingFor: nil, updatedAgo: 0)
    let typedResolved = typed.tick()
    check("O6 row 3: it resolves answered once the registry leaves waiting",
          kinds(typedResolved) == ["wait.resolved"] && typedResolved[0].resolution == "answered")

    // Row 5: the structured question kind of dialog is held the same way.
    let question = WaitRig(root, "hold-question", pid: "88913")
    let questionOpened = question.heldDialog("Agent", waitingFor: "input needed")
    question.taskNotification(ago: 1)
    check("O6 row 5: a held question survives a task notification",
          questionOpened.first?.request?.kind == "question" && question.tick().isEmpty)

    // Row 10: keys pressed while the dialog stays open (moving its selection) do not answer it.
    let keys = WaitRig(root, "hold-keys", pid: "88914")
    _ = keys.heldDialog("Bash")
    check("O6 row 10: a keyboard burst over a held dialog resolves nothing",
          keys.tick(burstAt: keys.now.addingTimeInterval(-1)).isEmpty)
    keys.registry(status: "busy", waitingFor: nil, updatedAgo: 0)
    let keysResolved = keys.tick(burstAt: keys.now.addingTimeInterval(-1))
    check("O6 row 10: once the registry leaves waiting the burst-era wait resolves as answered",
          kinds(keysResolved) == ["wait.resolved"] && keysResolved[0].resolution == "answered")

    // Row 8: a record naming another pid is no reading at all, so nothing confirms the notice and no
    // wait opens. The stamp is not an input to whether `waiting` holds: whatever `statusUpdatedAt`
    // says (or does not), this child's `waiting` is a dialog on screen.
    let fallbacks: [(String, Int?, TimeInterval?)] = [
        ("another pid", 1, 26), ("no statusUpdatedAt", nil, nil),
        ("a waiting stretch begun 61s before the notice", nil, 81),
        ("a status changed after the notice", nil, 10),
    ]
    for (index, (label, otherPid, updatedAgo)) in fallbacks.enumerated() {
        let rig = WaitRig(root, "hold-fallback-\(index)", pid: "8892\(index)")
        rig.openCall("Bash")
        rig.registry(pid: otherPid, status: "waiting", waitingFor: "permission prompt", updatedAgo: updatedAgo)
        rig.notice("permission_prompt", ago: 20, message: "Claude needs your permission")
        let first = rig.tick()
        rig.taskNotification(ago: 1)
        let after = rig.tick()
        if otherPid != nil {
            check("O6 row 8: with \(label) nothing confirms the dialog, so no wait opens and none changes",
                  first.isEmpty && after.isEmpty)
        } else {
            check("O6 row 8: with \(label) the registry's waiting opens the wait and a task notification does not close it",
                  kinds(first) == ["wait.opened"] && after.isEmpty)
        }
    }

    runRegistryCloserChecks(root)
}

/// H1f B5t and B1x: while Claude Code's registry can speak it alone decides whether the dialog is
/// open, both ways. Only the registry leaving `waiting` after having said it for this wait closes it.
private func runRegistryCloserChecks(_ root: URL) {
    // B5t: a background agent's dialog up, the main turn runs a Read of its own.
    let b5t = WaitRig(root, "b5t", pid: "88930")
    let b5tOpened = b5t.heldDialog("Agent")
    b5t.otherToolResult(ago: 0.5)
    check("B5t: a main-chain tool result of ANOTHER call while the registry still says waiting "
            + "resolves nothing, and the notice stays on disk",
          b5t.tick().isEmpty && readUserNotice(pid: b5t.pid, dir: b5t.state) != nil)
    b5t.registry(status: "busy", waitingFor: nil, updatedAgo: 0)
    let b5tResolved = b5t.tick()
    check("B5t: ...and the registry leaving waiting then resolves it as answered",
          kinds(b5tResolved) == ["wait.resolved"] && b5tResolved[0].resolution == "answered"
              && b5tResolved[0].request?.id == b5tOpened.first?.request?.id)

    // B1x: a lone agent's dialog refused with Esc; the agent keeps running and never finishes, the
    // main chain is not written and nobody presses a second key.
    let b1x = WaitRig(root, "b1x", pid: "88931")
    check("B1x: the agent's dialog opens", kinds(b1x.heldDialog("Agent")) == ["wait.opened"])
    check("B1x: ...and stands while the registry says waiting", b1x.tick().isEmpty)
    b1x.registry(status: "busy", waitingFor: nil, updatedAgo: 0)
    b1x.sidechainWork(ago: 0.2)
    let b1xResolved = b1x.tick()
    check("B1x: with nothing written to the main chain, no burst and the refused agent still running, "
            + "the registry leaving waiting resolves the wait on the next tick, as answered",
          kinds(b1xResolved) == ["wait.resolved"] && b1xResolved[0].resolution == "answered")
    check("B1x: ...once, with the notice taken off disk",
          b1x.tick().isEmpty && readUserNotice(pid: b1x.pid, dir: b1x.state) == nil)

    // Restart: a supervisor self-update (execv, same pid) mid-dialog, then the Esc.
    let restart = WaitRig(root, "restart", pid: "88932")
    restart.reseed()
    let restartOpened = restart.heldDialog("Agent")
    restart.reseed()
    check("restart: a re-seeded tracker still holds the dialog", restart.tick().isEmpty)
    restart.reseed()
    restart.registry(status: "busy", waitingFor: nil, updatedAgo: 0)
    let restartResolved = restart.tick()
    check("restart: a tracker re-seeded from disk mid-dialog still closes on the registry leaving "
            + "waiting, as answered",
          kinds(restartResolved) == ["wait.resolved"] && restartResolved[0].resolution == "answered"
              && restartResolved[0].request?.id == restartOpened.first?.request?.id)

    // Replaced child: the old child's dialog went away with it. Nobody answered it, and the new
    // child's own registry says nothing is waiting.
    let replaced = WaitRig(root, "replaced", pid: "88933")
    _ = replaced.heldDialog("Agent")
    replaced.childPid = 70002
    replaced.registry(status: "busy", waitingFor: nil, updatedAgo: 0)
    let replacedTick = replaced.tick()
    check("replaced child: the wait ends as unknown, never as answered",
          kinds(replacedTick) == ["wait.resolved"] && replacedTick[0].resolution == "unknown")

    // A notice with nothing behind it: a registry that never said waiting confirms nothing.
    let drift = WaitRig(root, "never-waiting", pid: "88934")
    drift.openCall("Bash")
    drift.registry(status: "busy", waitingFor: nil, updatedAgo: 30)
    drift.notice("permission_prompt", ago: 20, message: "Claude needs your permission")
    check("never waiting: a hard notice over a registry that never said waiting opens no wait",
          drift.tick().isEmpty)
    drift.taskNotification(ago: 1)
    check("never waiting: ...and nothing happens when the conversation moves", drift.tick().isEmpty)

    // A soft notice over a registry that says waiting: the dialog is the registry's, the notice is idle chatter.
    let soft = WaitRig(root, "soft-registry", pid: "88935")
    soft.endedTurn()
    soft.registry(status: "waiting", waitingFor: "permission prompt", updatedAgo: 70)
    soft.notice("idle_prompt", ago: 60, message: "Claude is waiting for your input")
    let softOpened = soft.tick()
    check("idle_prompt: the registry's dialog opens a permission wait; the soft notice lends no sentence to it",
          kinds(softOpened) == ["wait.opened"] && softOpened[0].request?.kind == "permission"
              && softOpened[0].request?.summary != "Claude is waiting for your input")

    // B5: the main turn's own reply while an agent's dialog stands.
    let reply = WaitRig(root, "b5-reply", pid: "88936")
    _ = reply.heldDialog("Agent")
    reply.assistantText(ago: 0.5)
    check("B5 guard: a main-chain assistant text while the registry says waiting resolves nothing",
          reply.tick().isEmpty)

    // The registry alone opens a wait, with no notice standing at all.
    let alone = WaitRig(root, "a5", pid: "88937")
    alone.endedTurn()
    alone.registry(status: "waiting", waitingFor: "permission prompt", updatedAgo: 5)
    let aloneOpened = alone.tick()
    check("A5: with no notice standing a registry saying waiting opens a confirmed permission wait",
          kinds(aloneOpened) == ["wait.opened"] && aloneOpened[0].request?.confidence == "confirmed")

    // A new dialog under a new registry stretch replaces the standing request: superseded, then opened.
    let swap = WaitRig(root, "swap", pid: "88938")
    let swapA = swap.heldDialog("Agent")
    swap.registry(status: "waiting", waitingFor: "permission prompt", updatedAgo: 3)
    let swapped = swap.tick()
    check("a second dialog in a new registry stretch supersedes the first and opens its own",
          kinds(swapped) == ["wait.resolved", "wait.opened"] && swapped[0].resolution == "superseded"
              && swapped[0].request?.id == swapA.first?.request?.id)

    // A dialog opened and closed inside one tick, whose notification arrives after it was gone: the
    // judge never saw it as confirmed, so nothing opens and nothing is reported as answered.
    let short = WaitRig(root, "short-frame", pid: "88939")
    short.openCall("Agent")
    short.registry(status: "busy", waitingFor: nil, updatedAgo: 1.4)
    short.notice("permission_prompt", ago: 1.5, message: "Claude needs your permission")
    check("short frame: a notice for a dialog the registry has already left opens nothing",
          short.tick().isEmpty && short.tick().isEmpty)

    // The dialog the judge DID see, closed before its notification arrived: one wait, answered once.
    let seen = WaitRig(root, "seen-then-closed", pid: "88940")
    seen.openCall("Agent")
    seen.registry(status: "waiting", waitingFor: "permission prompt", updatedAgo: 8)
    let seenOpened = seen.tick(at: -2)
    seen.registry(status: "busy", waitingFor: nil, updatedAgo: 1.4)
    seen.notice("permission_prompt", ago: 1.5, message: "Claude needs your permission")
    let seenClosed = seen.tick()
    check("seen then closed: opens once and resolves answered, and the late notification adds nothing",
          kinds(seenOpened) == ["wait.opened"] && kinds(seenClosed) == ["wait.resolved"]
              && seenClosed[0].resolution == "answered" && seen.tick().isEmpty)
}
