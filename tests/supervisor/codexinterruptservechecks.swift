import Foundation

// `tally interrupt` for a Codex window, the supervisor's half (CodexInterruptServe.swift). As for Claude,
// each refusal is asserted twice, by the answer the caller reads and by the press count staying at zero.
// What the key stopped is the Rust crate's verdict (rust/crates/claude-state/tests/codex_interrupt.rs).

func runCodexInterruptServeChecks() {
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-codexinterrupt-\(getpid())-\(UUID().uuidString)")
    let state = scratch.appendingPathComponent("state")
    let queue = scratch.appendingPathComponent("queue")
    for dir in [state, queue] { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    defer { try? FileManager.default.removeItem(at: scratch) }
    let start: (pid_t) -> String? = { "S\($0)" }
    let thread = "th-1"
    let rollout = scratch.appendingPathComponent("rollout.jsonl")
    func event(_ payload: String) -> String { "{\"type\":\"event_msg\",\"payload\":\(payload)}\n" }
    func head(version: String = "0.174.0") -> String {
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(thread)\",\"cli_version\":\"\(version)\",\"source\":\"cli\"}}\n"
    }
    let started = event("{\"type\":\"task_started\",\"turn_id\":\"A\",\"root_turn_id\":\"A\"}")
    let prompt = event("{\"type\":\"item_completed\",\"thread_id\":\"\(thread)\",\"turn_id\":\"A\",\"item\":{\"type\":\"UserMessage\"}}")
    let finished = event("{\"type\":\"task_complete\",\"turn_id\":\"A\",\"root_turn_id\":\"A\"}")
    func write(_ text: String) { try? Data(text.utf8).write(to: rollout) }

    publishSendAddress(pid: "4343", provider: "codex", checkout: "/work/repo", phase: "idle", childPid: 77,
                       conversationID: nil, dir: state, start: start)
    guard let pin = exactPin(supervisorPid: 4343, dir: state, start: start) else { fatalError("no codex pin") }
    check("a Codex supervisor's sidecar claims the interrupt slot", interruptRequestSupport(
        provider: "codex", stateDir: state.path, supervisorPid: 4343, supervisorStart: "S4343") == nil)
    let current: (SessionInputPin) -> String? = { exactPinStale($0, dir: state, start: start) }
    let now = Date()

    func reading(_ edit: (inout CodexInterruptReading) -> Void = { _ in }) -> CodexInterruptReading {
        var r = CodexInterruptReading(thread: thread, rollout: rollout.path, working: true, dialogPending: false,
                                      terminalReady: true, inputPending: false, draftSuspected: false,
                                      lastHumanInput: now.addingTimeInterval(-60), relaunchPlanned: false,
                                      codexVersion: "0.174.1")
        edit(&r)
        return r
    }
    func serve(_ r: CodexInterruptReading, expect: String? = nil, pinned: SessionInputPin? = nil, keymap: Bool = false,
               keymapCheck: (() -> Bool)? = nil, press: SessionInputInjection = .done,
               stale: ((SessionInputPin) -> String?)? = nil) -> (pressed: Int, answer: [String: Any]?, slotLeft: Bool) {
        let target = pinned ?? pin
        let bytes = interruptRequestMake(pin: target.ffi, expectTurn: expect, timeoutSecs: 10,
                                         nowMs: Int64(now.timeIntervalSince1970 * 1000))
        let slot = queue.appendingPathComponent(sendSlotName(kind: .interrupt, supervisorKey: "4343"))
        try? bytes.write(to: slot)
        var pressed = 0
        let sent = serveCodexInterrupt(supervisorKey: "4343", reading: r, keymapCustomized: { keymapCheck?() ?? keymap }, dir: queue,
                                       stale: stale ?? current,
                                       press: { permit, bound in
                                           pressEscapeThroughPermit(permit, sink: escapeTestSink(press, bound: bound) { pressed += 1 })
                                       }, now: { now })
        let answerFile = queue.appendingPathComponent(interruptResultName(requestId: target.requestId))
        let answer = (try? Data(contentsOf: answerFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        try? FileManager.default.removeItem(at: answerFile)
        check("a Codex serve answers true exactly when the key reached the terminal (\(pressed) attempt)",
              sent == (pressed == 1 && press == .done))
        return (pressed, answer, FileManager.default.fileExists(atPath: slot.path))
    }
    func refused(_ r: (pressed: Int, answer: [String: Any]?, slotLeft: Bool), _ state: String, _ reason: String) -> Bool {
        r.pressed == 0 && r.answer?["state"] as? String == state && r.answer?["reason"] as? String == reason && !r.slotLeft
    }

    let before = head() + started + prompt
    write(before)
    let ok = serve(reading())
    check("every gate open: exactly one Esc, the slot claimed, the answer names the turn, the cursor and the thread",
          ok.pressed == 1 && ok.answer?["state"] is NSNull && ok.answer?["requestedTurnId"] as? String == "A"
              && (ok.answer?["cursor"] as? Int) == before.utf8.count && ok.answer?["thread"] as? String == thread
              && !ok.slotLeft)

    check("a permission or question waiting: nothing pressed",
          refused(serve(reading { $0.dialogPending = true }), "unsupported_state", "dialog_open"))
    check("a terminal the relay no longer owns (or no relay at all): nothing pressed",
          refused(serve(reading { $0.terminalReady = false }), "unsupported_state", "terminal_unavailable"))
    check("a suspected draft: nothing pressed", refused(serve(reading { $0.draftSuspected = true }), "unsupported_state", "draft_suspected"))
    check("a half-read key sequence: nothing pressed", refused(serve(reading { $0.inputPending = true }), "unsupported_state", "keyboard_active"))
    check("a person's key a second ago: nothing pressed",
          refused(serve(reading { $0.lastHumanInput = now.addingTimeInterval(-1) }), "unsupported_state", "keyboard_active"))
    check("a hand-off or reopen under way: nothing pressed",
          refused(serve(reading { $0.relaunchPlanned = true }), "unsupported_state", "window_changing"))
    check("a window the pin no longer names: nothing pressed",
          refused(serve(reading(), stale: { _ in "moved" }), "stale_target", "window_changed"))
    check("an observer that reads the turn as not moving while the rollout shows it open: nothing pressed",
          refused(serve(reading { $0.working = false }), "unsupported_state", "window_not_working"))
    check("no verified rollout: nothing pressed", refused(serve(reading { $0.rollout = nil }), "unsupported_state", "record_unknown"))
    check("no bound conversation: nothing pressed", refused(serve(reading { $0.thread = nil }), "unsupported_state", "record_unknown"))
    check("a rollout of another conversation than the one the observer is bound to: nothing pressed",
          refused(serve(reading { $0.thread = "th-2" }), "unsupported_state", "thread_mismatch"))
    check("a running Codex of another build than the rollout head's: nothing pressed",
          refused(serve(reading { $0.codexVersion = "0.175.0" }), "unsupported_state", "codex_version_unverified"))
    check("a running Codex whose version cannot be established: nothing pressed",
          refused(serve(reading { $0.codexVersion = nil }), "unsupported_state", "codex_version_unverified"))
    check("the interrupt key may be remapped: nothing pressed",
          refused(serve(reading(), keymap: true), "unsupported_state", "codex_keymap_customized"))
    var looks = 0
    check("a window that moved between the first look and the last: nothing pressed",
          refused(serve(reading(), stale: { _ in looks += 1; return looks >= 2 ? "moved" : nil }), "stale_target", "window_changed"))
    // The refusal names what the GATE saw (the second look): a third look that finds the window fine again must not
    // turn it into a terminal failure (exit 3 instead of 4).
    var gateLooks = 0
    check("a window that moved only at the gate, and is fine again afterwards: still stale_target/window_changed",
          refused(serve(reading(), stale: { _ in gateLooks += 1; return gateLooks == 2 ? "moved" : nil }), "stale_target", "window_changed"))
    check("--expect-turn naming another turn: nothing pressed",
          refused(serve(reading(), expect: "B"), "stale_target", "expect_turn_mismatch"))
    check("--expect-turn naming the running turn presses once", serve(reading(), expect: "A").pressed == 1)

    // K3: a profile that unbinds the key stops the Esc however the profile option was typed, at the top and
    // after `resume <uuid>`; the words after a bare `--` are the prompt, not options.
    let profileHome = scratch.appendingPathComponent("profile-home")
    try? FileManager.default.createDirectory(at: profileHome, withIntermediateDirectories: true)
    try? Data("[tui.keymap.chat]\ninterrupt_turn = []\n".utf8).write(to: profileHome.appendingPathComponent("work.config.toml"))
    let resumeID = "019e0000-0000-7000-8000-000000000001"
    func profileServe(_ args: [String]) -> (pressed: Int, answer: [String: Any]?, slotLeft: Bool) {
        serve(reading(), keymapCheck: { codexKeymapCustomized(home: profileHome.path, directories: [], args: args, system: [], managed: []) })
    }
    for spelling in [["-p", "work"], ["--profile", "work"], ["--profile=work"], ["-pwork"], ["-p=work"]] {
        for args in [spelling, ["resume", resumeID] + spelling] {
            check("a profile that unbinds the key stops the Esc (\(args.joined(separator: " ")))",
                  refused(profileServe(args), "unsupported_state", "codex_keymap_customized"))
        }
    }
    check("a profile that does not unbind the key, in every spelling, lets the Esc go (an unreadable name must not pass for it)",
          [["-pplay"], ["-p=play"], ["-p", "play"], ["--profile=play"], ["resume", resumeID, "-pplay"]]
              .allSatisfy { profileServe($0).pressed == 1 })
    check("a profile word after a bare -- is the prompt: the Esc goes",
          profileServe(["resume", resumeID, "--", "-pwork"]).pressed == 1)
    // K1: every configuration source alone, and every shape that cannot be read, stops the Esc; comments and
    // unrelated strings do not. Each case is its own tree with the files Codex would layer.
    let remap = "[tui.keymap.chat]\ninterrupt_turn = []\n"
    var k1Cases = 0
    func k1(_ name: String, files: [String: String], args: [String] = [], unreadable: String? = nil,
            managedPresent: Bool = false) -> (pressed: Int, answer: [String: Any]?, slotLeft: Bool) {
        k1Cases += 1
        let base = scratch.appendingPathComponent("k1-\(k1Cases)")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        for (rel, text) in files {
            let url = base.appendingPathComponent(rel)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: url)
        }
        if let unreadable { chmod(base.appendingPathComponent(unreadable).path, 0) }
        defer { if let unreadable { chmod(base.appendingPathComponent(unreadable).path, 0o600) } }
        let system = ["etc/config.toml", "etc/managed_config.toml"].map { base.appendingPathComponent($0) }
        let managed = managedPresent ? [base.appendingPathComponent("managed.plist")] : []
        if managedPresent { try? Data("x".utf8).write(to: managed[0]) }
        return serve(reading(), keymapCheck: {
            codexKeymapCustomized(home: base.appendingPathComponent("home").path,
                                  directories: [base.appendingPathComponent("repo/pkg/sub").path], args: args,
                                  system: system, managed: managed)
        })
    }
    let stops = "codex_keymap_customized"
    check("K1 account config (CRLF, comment first) remapping the key: no Esc",
          refused(k1("account", files: ["home/config.toml": "# by hand\r\n" + remap.replacingOccurrences(of: "\n", with: "\r\n")]),
                  "unsupported_state", stops))
    check("K1 the selected profile's config remapping the key: no Esc",
          refused(k1("profile", files: ["home/work.config.toml": remap], args: ["-p", "work"]), "unsupported_state", stops))
    check("K1 a project config between the real cwd and the checkout root: no Esc",
          refused(k1("project", files: ["repo/pkg/.codex/config.toml": remap]), "unsupported_state", stops))
    check("K1 the system config: no Esc", refused(k1("system", files: ["etc/config.toml": remap]), "unsupported_state", stops))
    check("K1 the managed config: no Esc",
          refused(k1("managed file", files: ["etc/managed_config.toml": remap]), "unsupported_state", stops))
    check("K1 a -C that moves the project walk onto a remapping config: no Esc",
          refused(k1("cd", files: ["repo/pkg/sub/moved/.codex/config.toml": remap], args: ["-C", "moved"]), "unsupported_state", stops))
    check("K1 invalid TOML: no Esc", refused(k1("invalid", files: ["home/config.toml": "[tui\nbroken"]), "unsupported_state", stops))
    check("K1 a config that exists and cannot be read: no Esc",
          refused(k1("unreadable", files: ["home/config.toml": "[tui]\n"], unreadable: "home/config.toml"), "unsupported_state", stops))
    check("K1 a managed preference that is present and unreadable here: no Esc",
          refused(k1("managed preference", files: [:], managedPresent: true), "unsupported_state", stops))
    check("K1 control: comments and unrelated strings in every layer still give exactly one Esc",
          k1("control", files: [
              "home/config.toml": "# [tui.keymap.chat]\r\n[tui]\r\ntheme = \"keymap\"\r\nnote = \"interrupt_turn\"\r\n",
              "repo/pkg/.codex/config.toml": "# interrupt_turn = []\n", "etc/config.toml": "[tui]\nname = \"keymap\"\n",
          ]).pressed == 1)

    // K2: the build the Esc is judged against is the live image's own, not the rollout head's and not an update
    // candidate cache. The rollout head says 0.174.0 throughout; nothing writes a version.json or a stamp.
    let live = scratch.appendingPathComponent("live-codex")
    let fixedMtime = Date(timeIntervalSince1970: 1_700_000_000)
    installCodexFixture(at: live, banner: "codex-cli 0.174.0", mtime: fixedMtime)
    let liveImage = codexImageIdentity(of: live.path)
    func liveVersion() -> String? { codexRunningVersion(executable: live.path, spawned: liveImage) }
    check("live image 0.174.0, no update candidate anywhere: exactly one Esc",
          serve(reading { $0.codexVersion = liveVersion() }).pressed == 1)
    installCodexFixture(at: live, banner: "codex-cli 0.175.0", mtime: fixedMtime)
    check("the rollout says 0.174.0 but the file at the path is another image (same path, size, mtime, new inode): no Esc",
          refused(serve(reading { $0.codexVersion = liveVersion() }), "unsupported_state", "codex_version_unverified"))
    let newerImage = codexImageIdentity(of: live.path)
    installCodexFixture(at: live, banner: "codex-cli 0.174.0", mtime: fixedMtime)
    check("the child runs the 0.175.0 image, the path now holds a 0.174.0 file (same size and mtime, new inode): no Esc",
          refused(serve(reading { $0.codexVersion = codexRunningVersion(executable: live.path, spawned: newerImage) }),
                  "unsupported_state", "codex_version_unverified"))
    installCodexFixture(at: live, banner: "codex-cli 0.175.0", mtime: fixedMtime)
    let newerImage2 = codexImageIdentity(of: live.path)
    check("a live image of 0.175.0 under a rollout of 0.174.0: no Esc",
          refused(serve(reading { $0.codexVersion = codexRunningVersion(executable: live.path, spawned: newerImage2) }),
                  "unsupported_state", "codex_version_unverified"))
    check("an image that cannot be proven live: no Esc",
          refused(serve(reading { $0.codexVersion = codexRunningVersion(executable: nil, spawned: liveImage) }),
                  "unsupported_state", "codex_version_unverified"))

    check("a profile option with no readable name stops the Esc (-p --last, -p=)",
          refused(profileServe(["-p", "--last"]), "unsupported_state", "codex_keymap_customized")
              && refused(profileServe(["-p="]), "unsupported_state", "codex_keymap_customized"))
    let failedWrite = serve(reading(), press: .failed(EAGAIN, .nothing))
    check("a write that returned EAGAIN is a refusal, pressed once and never retried",
          failedWrite.pressed == 1 && failedWrite.answer?["state"] as? String == "unsupported_state"
              && failedWrite.answer?["reason"] as? String == "terminal_write_failed" && !failedWrite.slotLeft)
    let held = serve(reading(), press: .held)
    check("a key waiting on the outer terminal at the write is a refusal, not a send",
          held.answer?["state"] as? String == "unsupported_state" && held.answer?["cursor"] is NSNull)

    write(before)
    // The deadline passes inside the last window check (the 2nd `stale` look, made inside the permit's gate).
    let lateBytes = interruptRequestMake(pin: pin.ffi, expectTurn: nil, timeoutSecs: 10, nowMs: Int64(now.timeIntervalSince1970 * 1000))
    let lateDeadline = interruptRequestParse(bytes: lateBytes)!.deadlineMs
    try? lateBytes.write(to: queue.appendingPathComponent(sendSlotName(kind: .interrupt, supervisorKey: "4343")))
    var asked = 0, pressedLate = 0
    let lateSent = serveCodexInterrupt(
        supervisorKey: "4343", reading: reading(), keymapCustomized: { false }, dir: queue,
        stale: { _ in asked += 1; if asked == 2 { usleep(600_000) }; return nil },
        press: { permit, bound in pressEscapeThroughPermit(permit, sink: escapeTestSink(.done, bound: bound) { pressedLate += 1 }) },
        now: { Date(timeIntervalSince1970: Double(lateDeadline - 300) / 1000) })
    let lateFile = queue.appendingPathComponent(interruptResultName(requestId: pin.requestId))
    let lateAnswer = (try? Data(contentsOf: lateFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    try? FileManager.default.removeItem(at: lateFile)
    check("a Codex interrupt whose deadline passes inside the last window check answers dispatch_expired and writes nothing",
          !lateSent && pressedLate == 0 && asked == 2 && lateAnswer?["reason"] as? String == "dispatch_expired")

    write(head(version: "0.173.9") + started + prompt)
    check("a build other than 0.174.x: nothing pressed",
          refused(serve(reading()), "unsupported_state", "codex_version_unverified"))
    write(head() + started + prompt + finished)
    check("nothing open: not_running, nothing pressed", refused(serve(reading()), "not_running", "no_open_turn"))
    write(head() + started)
    check("a turn whose prompt is not proved: nothing pressed",
          refused(serve(reading()), "unsupported_state", "user_message_missing"))
    write(head() + started + prompt + event("{\"type\":\"task_started\",\"turn_id\":\"B\",\"root_turn_id\":\"B\"}"))
    check("two root turns open: nothing pressed", refused(serve(reading()), "unsupported_state", "ambiguous_open_turns"))

    // A Claude pin is never served by a Codex supervisor, and another supervisor's pin is refused too.
    publishSendAddress(pid: "4344", provider: "claude", checkout: "/work/c", phase: "idle", childPid: 78,
                       conversationID: "sess-9", dir: state, start: start)
    write(before)
    if let claude = exactPin(supervisorPid: 4344, dir: state, start: start) {
        check("a pin of another supervisor: stale, nothing pressed",
              refused(serve(reading(), pinned: claude), "stale_target", "other_supervisor"))
    }
    // This supervisor's own sidecar now says Claude: a pin taken from it is never served as a Codex one.
    publishSendAddress(pid: "4343", provider: "claude", checkout: "/work/repo", phase: "idle", childPid: 77,
                       conversationID: "sess-4", dir: state, start: start)
    if let asClaude = exactPin(supervisorPid: 4343, dir: state, start: start) {
        check("a Claude pin of this supervisor: nothing pressed",
              refused(serve(reading(), pinned: asClaude), "stale_target", "other_provider"))
    }
    publishSendAddress(pid: "4343", provider: "codex", checkout: "/work/repo", phase: "idle", childPid: 77,
                       conversationID: nil, dir: state, start: start)
    // A pin that names a conversation the observer is not bound to.
    publishSendAddress(pid: "4343", provider: "codex", checkout: "/work/repo", phase: "idle", childPid: 77,
                       conversationID: "th-else", dir: state, start: start)
    if let other = exactPin(supervisorPid: 4343, dir: state, start: start) {
        check("a pin naming another conversation than the observer's: nothing pressed",
              refused(serve(reading(), pinned: other), "unsupported_state", "record_unknown"))
    }

    // No request waiting: nothing pressed, nothing answered, and the reading is never taken.
    var taken = 0
    var pressedIdle = 0
    let idle = serveCodexInterrupt(supervisorKey: "4343", reading: { taken += 1; return reading() }(), keymapCustomized: { false },
                                   dir: queue, stale: current, press: { _, _ in pressedIdle += 1; return .done }, now: { now })
    check("no request waiting: nothing pressed and the reading is never taken", !idle && pressedIdle == 0 && taken == 0)

    runCodexKeymapChecks(scratch: scratch)
    runCodexRunningVersionChecks(scratch: scratch)
    runCodexPressEscapeSourceChecks()
    runCodexSupervisorWiringChecks()
}

/// The supervisor loop cannot be driven here, so what it hands the gates is locked as source: the window's
/// real directory first, and the version of the executable the child is running read at serve time.
private func runCodexSupervisorWiringChecks() {
    let path = #filePath.replacingOccurrences(of: "tests/supervisor/codexinterruptservechecks.swift",
                                              with: "TallyCLI/CodexSupervisor.swift")
    guard let source = try? String(contentsOfFile: path, encoding: .utf8) else {
        check("CodexSupervisor.swift is readable", false); return
    }
    check("the keymap scan starts from the window's real working directory (the observer's binding)",
          source.contains("directories: [observer?.binding.directory, identity.directory, cwd]"))
    check("the version gate reads the executable of the child process at serve time, against the image it started from",
          source.contains("codexVersion: codexRunningVersion(executable: handoffExecutablePath(child), spawned: childImage)")
              && source.contains("let childImage = terminal?.spawnedImage"))
    check("the image is not taken from the process right after the spawn, which is still the trampoline",
          !source.contains("handoffExecutablePath(child).flatMap(codexImageIdentity(of:))"))
}

/// Whether this launch's interrupt key may have been changed, from the files and arguments Codex reads.
private func runCodexKeymapChecks(scratch: URL) {
    let home = scratch.appendingPathComponent("codex-home")
    let project = scratch.appendingPathComponent("repo/pkg")
    for dir in [home, project.appendingPathComponent(".codex"), scratch.appendingPathComponent("repo/.codex")] {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    let config = home.appendingPathComponent("config.toml")
    let repoConfig = scratch.appendingPathComponent("repo/.codex/config.toml")
    func customized(args: [String] = [], directories: [String]? = nil, system: [URL] = []) -> Bool {
        codexKeymapCustomized(home: home.path, directories: directories ?? [project.path], args: args, system: system, managed: [])
    }
    check("no config file anywhere is the default Esc", !customized())
    try? Data("[tui]\ntheme = \"dark\"\n".utf8).write(to: config)
    check("a config with no keymap setting is the default Esc", !customized())
    try? Data("# [tui.keymap.chat]\n  # interrupt_turn = \"f12\"\n".utf8).write(to: config)
    check("a commented-out keymap is not a setting", !customized())
    try? Data("[tui.keymap.chat]\ninterrupt_turn = \"f12\"\n".utf8).write(to: config)
    check("the account's config remapping the key refuses", customized())
    try? Data("[tui.other]\ninterrupt_turn = \"f12\"\n".utf8).write(to: config)
    check("the key's own name alone refuses", customized())
    try? Data("[tui]\nkeymap = { chat = { interrupt_turn = [] } }\n".utf8).write(to: config)
    check("an inline keymap table refuses", customized())
    try? FileManager.default.removeItem(at: config)
    try? Data("[profiles.fast.tui.keymap.chat]\ninterrupt_turn = \"f9\"\n".utf8).write(to: repoConfig)
    check("a project config above the window's directory refuses", customized())
    try? FileManager.default.removeItem(at: repoConfig)
    check("with the project config gone it is the default again", !customized())
    check("a -c override naming the key refuses", customized(args: ["-c", "tui.keymap.chat.interrupt_turn=\"f12\""]))
    check("a -c override naming only the key's name refuses", customized(args: ["-c", "interrupt_turn=[]"]))
    check("an unrelated -c override does not", !customized(args: ["-c", "model=\"gpt-6\""]))
    try? Data("[tui]\n".utf8).write(to: config)
    chmod(config.path, 0)
    check("a config that exists and cannot be read refuses", customized())
    chmod(config.path, 0o600)
    try? FileManager.default.removeItem(at: config)

    // CRLF line ends with a comment first: the file is not one comment.
    try? Data("# managed by hand\r\n[tui.keymap.chat]\r\ninterrupt_turn = \"f12\"\r\n".utf8).write(to: config)
    check("a CRLF config whose first line is a comment still refuses", customized())
    try? Data("# [tui.keymap.chat]\r\n[tui]\r\ntheme = \"dark\"\r\n".utf8).write(to: config)
    check("a CRLF config with the keymap only in a comment is the default", !customized())
    try? FileManager.default.removeItem(at: config)

    // A profile file: Codex lays <home>/<name>.config.toml over the account's when -p / --profile names it.
    let profile = home.appendingPathComponent("work.config.toml")
    try? Data("[tui.keymap.chat]\ninterrupt_turn = []\n".utf8).write(to: profile)
    for args in [["-p", "work"], ["--profile", "work"], ["--profile=work"], ["resume", "-p", "work", "--last"]] {
        check("a profile file that remaps the key refuses (\(args.joined(separator: " ")))", customized(args: args))
    }
    // Codex 0.174.0 reads work.config.toml for each of these spellings (probe: `codex <flag> mcp list`).
    check("an attached profile (-pwork) refuses", customized(args: ["-pwork"]))
    check("a joined profile (-p=work) refuses", customized(args: ["-p=work"]))
    check("an attached profile after resume (resume -pwork --last) refuses", customized(args: ["resume", "-pwork", "--last"]))
    check("an attached profile that is not the remapped one is the default", !customized(args: ["-pplay"]) && !customized(args: ["-p=play"]))
    check("the profile file of a profile nobody selected is not read", !customized())
    check("another profile than the remapped one is the default", !customized(args: ["--profile", "play"]))
    check("a profile flag with no name refuses", customized(args: ["--profile"]) && customized(args: ["--profile="]))
    check("a profile name that is a path refuses", customized(args: ["-p", "../elsewhere"]))
    try? FileManager.default.removeItem(at: profile)

    // The window's real directory is below the checkout root: Codex walks up from there.
    let sub = project.appendingPathComponent("sub/deeper")
    try? FileManager.default.createDirectory(at: sub.appendingPathComponent(".codex"), withIntermediateDirectories: true)
    try? Data("[tui.keymap.chat]\ninterrupt_turn = []\n".utf8).write(to: sub.appendingPathComponent(".codex/config.toml"))
    check("the checkout root alone does not see a .codex below it", !customized(directories: [project.path]))
    check("the window's real working directory does", customized(directories: [project.path, sub.path]))
    check("the real directory alone does", customized(directories: [sub.path]))

    // The system file and the legacy managed file, injected here so the machine's own are not read.
    let system = scratch.appendingPathComponent("etc-codex")
    try? FileManager.default.createDirectory(at: system, withIntermediateDirectories: true)
    let systemFiles = ["config.toml", "managed_config.toml"].map { system.appendingPathComponent($0) }
    check("no system file is the default", !customized(system: systemFiles))
    for file in systemFiles {
        try? Data("[tui.keymap.chat]\ninterrupt_turn = []\n".utf8).write(to: file)
        check("a system file that remaps the key refuses (\(file.lastPathComponent))", customized(system: systemFiles))
        chmod(file.path, 0)
        check("a system file that cannot be read refuses (\(file.lastPathComponent))", customized(system: systemFiles))
        chmod(file.path, 0o600)
        try? FileManager.default.removeItem(at: file)
    }
}

/// Install a fixture `codex` that prints `banner` for `--version`, by writing a temp file and renaming it over
/// `path`, so every install is a new inode. Nothing here runs a real codex.
private func installCodexFixture(at path: URL, banner: String, mtime: Date) {
    let temp = path.deletingLastPathComponent().appendingPathComponent(path.lastPathComponent + ".tmp")
    try? Data("#!/bin/sh\necho \"\(banner)\"\n".utf8).write(to: temp)
    chmod(temp.path, 0o755)
    try? FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: temp.path)
    _ = rename(temp.path, path.path)
}

/// The version of the Codex build a child runs: what the live image itself prints for `--version`, accepted
/// only while the file at that path is still the image the child was started from (path, inode, size, mtime),
/// and never from a recorded stamp.
private func runCodexRunningVersionChecks(scratch: URL) {
    let bin = scratch.appendingPathComponent("bin")
    try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let codex = bin.appendingPathComponent("codex")
    let fixed = Date(timeIntervalSince1970: 1_700_000_000)
    installCodexFixture(at: codex, banner: "codex-cli 0.174.2", mtime: fixed)
    let image = codexImageIdentity(of: codex.path)
    check("the fixture image has an identity", image != nil)
    check("the live image names its own version", codexRunningVersion(executable: codex.path, spawned: image) == "0.174.2")
    var runs = 0
    check("the answer is cached by image identity: a second ask runs nothing",
          codexRunningVersion(executable: codex.path, spawned: image, run: { _ in runs += 1; return nil }) == "0.174.2" && runs == 0)
    check("no executable path (the process answers nothing): no version", codexRunningVersion(executable: nil, spawned: image) == nil)
    check("no identity from the start: no version", codexRunningVersion(executable: codex.path, spawned: nil) == nil)
    check("an executable that is gone: no version",
          codexRunningVersion(executable: bin.appendingPathComponent("gone").path, spawned: image) == nil)
    let link = bin.appendingPathComponent("codex-link")
    try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: codex)
    check("a symlink to the image is the same image", codexRunningVersion(executable: link.path, spawned: image) == "0.174.2")

    // Same path, same size, same modification time, a new file: only the inode says so.
    installCodexFixture(at: codex, banner: "codex-cli 0.174.3", mtime: fixed)
    let swapped = codexImageIdentity(of: codex.path)
    check("premise: the swapped file differs from the image in its inode alone",
          image != nil && swapped != nil && image?.inode != swapped?.inode && image?.size == swapped?.size
              && image?.modifiedNs == swapped?.modifiedNs && image?.path == swapped?.path)
    check("same path, size and mtime but another inode: not the image the child runs, no version",
          codexRunningVersion(executable: codex.path, spawned: image) == nil)

    // What the image prints must be exactly `codex-cli <version>`.
    for (banner, name) in [("hello", "garbage"), ("v22.1.0", "a launcher's own version"), ("codex-cli 0.174", "a short version")] {
        installCodexFixture(at: codex, banner: banner, mtime: fixed)
        check("\(name) is no evidence", codexRunningVersion(executable: codex.path, spawned: codexImageIdentity(of: codex.path)) == nil)
    }
    // The file replaced while `--version` runs: the answer is about a file that is no longer there.
    installCodexFixture(at: codex, banner: "codex-cli 0.174.9", mtime: fixed)
    let during = codexImageIdentity(of: codex.path)
    check("an image swapped during the run is no evidence",
          codexRunningVersion(executable: codex.path, spawned: during, run: { _ in
              installCodexFixture(at: codex, banner: "codex-cli 0.174.9", mtime: fixed)
              return "codex-cli 0.174.9"
          }) == nil)
}

/// `pressEscape` cannot be driven without a real PTY and a controlling terminal, so its shape is locked as
/// source: one 0x1B through the permit (the sink is driven in writepermitchecks.swift), no waiting, no Return.
private func runCodexPressEscapeSourceChecks() {
    let path = #filePath.replacingOccurrences(of: "tests/supervisor/codexinterruptservechecks.swift",
                                              with: "TallyCLI/CodexInputRelay.swift")
    guard let source = try? String(contentsOfFile: path, encoding: .utf8),
          let from = source.range(of: "func pressEscape(")
    else { check("CodexInputRelay.swift defines pressEscape", false); return }
    let rest = source[from.lowerBound...]
    let body = String(rest[..<(rest.range(of: "\n    }\n")?.upperBound ?? rest.endIndex)])
    check("pressEscape writes its single byte only through the permit, on a master sink that never waits",
          body.components(separatedBy: "pressEscapeThroughPermit(permit").count == 2 && body.contains("waits: false")
              && !body.contains("Darwin.write("))
    check("pressEscape re-checks the terminal, pending input and waiting outer input at the write",
          body.contains("terminalReady(child: child, startedAt: startedAt)") && body.contains("!inputPending")
              && body.contains("!outerInputIsReady()") && body.contains("canSend"))
    // The order is run for real in writepermitchecks.swift (`codexEscapeBound`); this locks that pressEscape uses it
    // with the relay's own checks last, the outer keyboard poll being the final item.
    let relayClosure = body.components(separatedBy: "relay: {").dropFirst().first?.components(separatedBy: "}").first ?? ""
    check("pressEscape asks the pinned window first and the relay's checks last, the outer keyboard the very last",
          body.contains("codexEscapeBound(pinned: pinned, relay: {")
              && relayClosure.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("!outerInputIsReady()"))
    check("pressEscape never retries, waits or presses anything else",
          !body.contains("writeAll") && !body.contains("while") && !body.contains("for ") && !body.contains("usleep")
              && !body.contains("poll(") && !body.contains("EINTR") && !body.contains("sessionReturnByte"))
}
