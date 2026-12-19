import Darwin
import Foundation

// `tally message codex` by name (codex_route): the hook that binds a thread, the one queue that delivers it,
// and the receipt read back from the target's own rollout. The route's judgement is tested in Rust
// (rust/crates/session-send/tests/codex_route.rs); what is asserted here is that the files and the process
// table reach it and that what it answers is what the verb does. Real files, a real `true`/`false` as the
// stand-in for `codex`, a real rollout the receipt reads; no window, no terminal, nothing typed anywhere.

private let crThread = "01a24c96-ba7f-7c73-9b49-ebdc6fbcf8d5"
private let crOther = "01a26311-fba2-7a23-a8e9-3edd6848c328"
private let crQueueTurn = "01a2890d-4bdb-7ca1-8321-7eae7398997e"

private func crRoot(_ source: String, id: String = crThread) -> String {
    "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\",\"session_id\":\"\(id)\",\"source\":\"\(source)\",\"parent_thread_id\":null}}"
}

/// The two records a queued message leaves in the target's rollout (shapes of 2026-12-18 12:07:59, text shortened).
private func crQueuedLines(_ text: String, trigger: String = "queue", turn: String = crQueueTurn) -> String {
    let body = (try? JSONSerialization.data(withJSONObject: [text])).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    let quoted = String(body.dropFirst().dropLast())
    return "{\"timestamp\":\"2026-12-18T12:07:59.733Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\","
        + "\"turn_attribution\":{\"turn_id\":\"\(turn)\",\"turn_trigger\":\"\(trigger)\"},\"turn_id\":\"\(turn)\"}}\n"
        + "{\"timestamp\":\"2026-12-18T12:07:59.955Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\","
        + "\"turn_id\":\"\(turn)\",\"item\":{\"type\":\"UserMessage\",\"content\":[{\"type\":\"text\",\"text\":\(quoted)}]}}}\n"
}

func runCodexRouteChecks() {
    let base = testScratchRoot.appendingPathComponent("codex-route")
    let home = base.appendingPathComponent("codex")
    let dir = base.appendingPathComponent("state")
    let rollout = home.appendingPathComponent("sessions/rollout-2026-12-18T11-00-00-\(crThread).jsonl")
    try? FileManager.default.removeItem(at: base)
    try! FileManager.default.createDirectory(at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)

    // MARK: - the hook binds the window's own thread

    let supervisor = getppid()
    let pid = String(supervisor)
    guard let generation = SessionMonitoring.generation(supervisor) else {
        check("CR: the fixture can read its supervisor's generation", false)
        return
    }
    let identity = SessionMonitoring(provider: "codex", supervisorPID: supervisor, supervisorStart: generation,
                                     childPID: getpid(), childStart: SessionMonitoring.generation(getpid()),
                                     nonce: "cr-launch", home: home.path)
    try! identity.write(dir: dir)
    let env = ["TALLY_SUPERVISOR_PID": pid, "TALLY_SUPERVISOR_STARTED_AT": String(generation),
               "TALLY_CODEX_LAUNCH_NONCE": "cr-launch"]
    let bindingFile = dir.appendingPathComponent(pid + ".codex-binding")
    func payload(_ event: String, session: String = crThread, turn: Bool = false) -> [String: Any] {
        var p: [String: Any] = ["hook_event_name": event, "session_id": session, "transcript_path": rollout.path]
        if turn { p["turn_id"] = UUID().uuidString }
        return p
    }
    func bound() -> String? {
        (try? JSONDecoder().decode(CodexSessionBinding.self, from: Data(contentsOf: bindingFile)))?.sessionID
    }
    func writeRoot(_ line: String) { try! Data((line + "\n").utf8).write(to: rollout) }
    func launch(_ args: [String]?) {
        guard let args else { try? FileManager.default.removeItem(at: sessionLaunchFile(pid: pid, dir: dir)); return }
        SessionLaunchRecord(cwd: "/fixture", args: args, tmuxSession: "", terminal: "ghostty", provider: "codex")
            .write(pid: pid, dir: dir)
    }
    func fresh() { try? FileManager.default.removeItem(at: bindingFile) }

    writeRoot(crRoot("vscode"))
    launch(nil)
    recordCodexSessionHook(payload("SessionStart"), environment: env, reporterPID: getpid(), dir: dir)
    check("CR-H1: a vscode thread with no resume in the launch cannot bind", bound() == nil)
    launch(["resume", crOther])
    recordCodexSessionHook(payload("SessionStart"), environment: env, reporterPID: getpid(), dir: dir)
    check("CR-H2: …nor one the launch resumed another thread than", bound() == nil)
    launch(["resume", crThread, "-m", "gpt-6.2-sol"])
    recordCodexSessionHook(payload("SessionStart"), environment: env, reporterPID: getpid(), dir: dir)
    check("CR-H3: …but the vscode thread this window resumed binds (bigdata t37)", bound() == crThread)

    fresh()
    writeRoot(crRoot("cli"))
    launch([])
    recordCodexSessionHook(payload("PermissionRequest", turn: true), environment: env, reporterPID: getpid(), dir: dir)
    check("CR-H4: a PermissionRequest never builds a binding", bound() == nil)
    var staleEnv = env
    staleEnv["TALLY_CODEX_LAUNCH_NONCE"] = "an-older-launch"
    recordCodexSessionHook(payload("UserPromptSubmit", turn: true), environment: staleEnv, reporterPID: getpid(), dir: dir)
    check("CR-H5: a UserPromptSubmit of another launch builds nothing", bound() == nil)
    var subagent = payload("UserPromptSubmit", turn: true)
    subagent["agent_id"] = "child-agent"
    recordCodexSessionHook(subagent, environment: env, reporterPID: getpid(), dir: dir)
    check("CR-H6: a sub-agent's UserPromptSubmit builds nothing", bound() == nil)
    recordCodexSessionHook(payload("UserPromptSubmit", turn: true), environment: env, reporterPID: getpid(), dir: dir)
    check("CR-H7: a UserPromptSubmit builds the binding when SessionStart left none (the window's next turn heals it)",
          bound() == crThread)
    writeRoot(crRoot("cli", id: crOther))
    var other = payload("UserPromptSubmit", session: crOther, turn: true)
    other["transcript_path"] = rollout.path
    recordCodexSessionHook(other, environment: env, reporterPID: getpid(), dir: dir)
    check("CR-H8: …and never over a binding that exists", bound() == crThread)
    fresh()
    writeRoot(crRoot("exec"))
    recordCodexSessionHook(payload("UserPromptSubmit", turn: true), environment: env, reporterPID: getpid(), dir: dir)
    check("CR-H9: an exec run's thread cannot bind through a prompt either", bound() == nil)
    writeRoot(crRoot("cli"))

    // MARK: - the verb: no route, nothing sent; a route, one queue and a receipt read back

    let work = base.appendingPathComponent("work")
    try! FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    // A stand-in for `codex` that records how it was called and exits as told; never exec's anything.
    var executableAsked = 0
    let ranFile = work.appendingPathComponent("ran")
    func stand(_ code: Int) -> () -> String {
        let script = work.appendingPathComponent("codex-stand-in-\(code)")
        try! Data("#!/bin/sh\nprintf '%s|%s|%s|%s|%s' \"$1\" \"$2\" \"$3\" \"$4\" \"$CODEX_HOME\" > '\(ranFile.path)'\nexit \(code)\n".utf8)
            .write(to: script)
        chmod(script.path, 0o755)
        return { executableAsked += 1; return script.path }
    }
    let ready: (String) -> FfiCodexRoute = { _ in .ready(home: work.path, thread: crThread) }
    let notReady: (String) -> FfiCodexRoute = { _ in .notReady(code: "no_thread_yet", note: "THE ROUTE SAYS WHY. Nothing was sent.") }

    let refused = captureSendOutput {
        deliverCodexToChosenWindow(pin: nil, sessionKey: "1", body: .text("hi"), dryRun: false, route: notReady,
                                   rollout: { _ in rollout }, executable: stand(0))
    }
    check("CR-V1: a window with no route is refused rc 3 with the route's own sentence, and no queue is started",
          refused.rc == 3 && refused.warnings.contains { $0.contains("THE ROUTE SAYS WHY") } && executableAsked == 0)

    let dry = captureSendOutput {
        deliverCodexToChosenWindow(pin: nil, sessionKey: "1", body: .text("hi"), dryRun: true, route: ready,
                                   rollout: { _ in rollout }, executable: stand(0))
    }
    check("CR-V2: a dry run names the thread and starts no queue",
          dry.rc == 0 && dry.out.contains("\"state\":\"dry-run\"") && dry.out.contains(crThread)
              && !FileManager.default.fileExists(atPath: ranFile.path))

    // delivered: the target starts a turn of its own on exactly this text while the send waits
    writeRoot(crRoot("cli"))
    let text = "hello from another window"
    var rested = 0
    let got = captureSendOutput {
        deliverCodexToChosenWindow(pin: nil, sessionKey: "1", body: .text(text), dryRun: false, route: ready,
                                   rollout: { _ in rollout }, receiptWait: 30,
                                   receiptRest: {
                                       rested += 1
                                       if rested == 1, let handle = try? FileHandle(forWritingTo: rollout) {
                                           handle.seekToEndOfFile()
                                           handle.write(Data(crQueuedLines(codexQueuedMessage(text)).utf8))
                                           try? handle.close()
                                       }
                                   },
                                   executable: stand(0))
    }
    check("CR-V3: a queue whose text the target started a turn on is received, with the turn",
          got.rc == 0 && got.out.contains("\"received\":true") && got.out.contains("\"receiptState\":\"delivered\"")
              && got.out.contains("\"turnId\":\"\(crQueueTurn)\"") && rested == 1)
    check("CR-V3: …through `codex queue --thread <the route's thread>` on the route's home",
          (try? String(contentsOf: ranFile, encoding: .utf8)) == "queue|--thread|\(crThread)|--message|\(work.path)")

    // pending: nothing taken yet when the wait is over
    let pending = captureSendOutput {
        deliverCodexToChosenWindow(pin: nil, sessionKey: "1", body: .text(text), dryRun: false, route: ready,
                                   rollout: { _ in rollout }, receiptWait: 0, receiptRest: {},
                                   executable: stand(0))
    }
    check("CR-V4: a queue the target has not taken is pending, not received, and still rc 0",
          pending.rc == 0 && pending.out.contains("\"received\":false") && pending.out.contains("\"receiptState\":\"pending\""))

    // a person's own turn with the same words is no receipt
    try! Data((crRoot("cli") + "\n").utf8).write(to: rollout)
    var typedRested = 0
    let typed = captureSendOutput {
        deliverCodexToChosenWindow(pin: nil, sessionKey: "1", body: .text(text), dryRun: false, route: ready,
                                   rollout: { _ in rollout }, receiptWait: 1,
                                   receiptRest: {
                                       typedRested += 1
                                       if typedRested == 1, let handle = try? FileHandle(forWritingTo: rollout) {
                                           handle.seekToEndOfFile()
                                           handle.write(Data(crQueuedLines(codexQueuedMessage(text), trigger: "user").utf8))
                                           try? handle.close()
                                       }
                                   },
                                   executable: stand(0))
    }
    check("CR-V5: the same words in a turn a person started are not a receipt",
          typed.rc == 0 && typed.out.contains("\"received\":false") && typed.out.contains("\"receiptState\":\"pending\""))

    let failed = captureSendOutput {
        deliverCodexToChosenWindow(pin: nil, sessionKey: "1", body: .text(text), dryRun: false, route: ready,
                                   rollout: { _ in rollout }, receiptWait: 0, executable: stand(1))
    }
    check("CR-V6: a queue Codex refused keeps its exit code and claims no receipt",
          failed.rc == 1 && failed.out.contains("\"nativeExitCode\":1") && !failed.out.contains("receiptState")
              && failed.out.contains("\"received\":false"))

    // the `--json` document: `received` only with the evidence, `unconfirmed` otherwise
    func document(delivering: Bool) -> (rc: Int32, out: String) {
        try! Data((crRoot("cli") + "\n").utf8).write(to: rollout)
        var seen = false
        var once = 0
        let ran = captureSendOutput {
            runNativeMessageAsJson(target: nil, provider: "codex", promptSeen: { seen }) { trace in
                deliverCodexToChosenWindow(pin: nil, sessionKey: "1", body: .text(text), dryRun: false, trace: trace,
                                           route: ready, rollout: { _ in rollout }, receiptWait: delivering ? 30 : 0,
                                           receiptRest: {
                                               once += 1
                                               if once == 1, delivering, let handle = try? FileHandle(forWritingTo: rollout) {
                                                   handle.seekToEndOfFile()
                                                   handle.write(Data(crQueuedLines(codexQueuedMessage(text)).utf8))
                                                   try? handle.close()
                                               }
                                           },
                                           executable: stand(0), delivered: { seen = $0 })
            }
        }
        return (ran.rc, ran.out)
    }
    let received = document(delivering: true)
    check("CR-D1: the document says received, with Codex's own prompt as the evidence",
          received.rc == 0 && received.out.contains("\"state\":\"received\"") && received.out.contains("codex_native_prompt"))
    let unconfirmed = document(delivering: false)
    check("CR-D2: …and unconfirmed while the target has not taken it",
          unconfirmed.rc == 0 && unconfirmed.out.contains("\"state\":\"unconfirmed\"") && !unconfirmed.out.contains("codex_native_prompt"))

    try? FileManager.default.removeItem(at: base)
}
