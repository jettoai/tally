import Darwin
import Foundation

// B-5936 package 3B: what `tally switch`, `tally model`, a Codex hand-off and `tally interrupt` say when they
// cannot tell which window is meant. The words, kinds and exit codes are the Rust crate's
// (rust/crates/session-send/src/control.rs, with its own tests); what is asserted here is that each command asks
// for its own verb's wording, prints what comes back, and holds none of its own. Every expected value is a literal
// copied from what these commands printed at 5c37a501, before the decision moved.

func runControlRefusalChecks() {
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-controlrefusal-\(getpid())-\(UUID().uuidString)")
    let dir = scratch.appendingPathComponent("supervisor-state")
    let queue = scratch.appendingPathComponent("queue")
    for url in [dir, queue] { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    defer { try? FileManager.default.removeItem(at: scratch) }
    let nowhere = scratch.appendingPathComponent("nowhere").path

    // MARK: - S01, S02, M01, M02: the session a control verb acts on

    func switched(_ here: [String], marker: SessionMarkerTrust = .trusted(nil)) -> SwitchAttempt {
        attemptSwitch(.auto, cwd: nowhere, marker: marker, here: { _ in here })
    }
    func changed(_ here: [String], marker: SessionMarkerTrust = .trusted(nil)) -> ModelAttempt {
        attemptModel(.auto, cwd: nowhere, marker: marker, here: { _ in here })
    }
    let s01 = switched([])
    check("S01: a shell with no supervised session here is refused in switch's words, exit 1",
          s01.result == .refused && s01.exitCode == 1
              && s01.message == "this session is not supervised, so there is nothing here to move it: it was launched "
                  + "bare, with --no-handoff, or with an --account pin. Sessions started with `tally claude` can be switched.")
    let m01 = changed([])
    check("M01: the same for tally model, in model's words, exit 1",
          m01.result == .refused && m01.exitCode == 1
              && m01.message == "this session is not supervised, so nothing here can change what it runs: it was "
                  + "launched bare, with --no-handoff, or with an --account pin. Sessions started with `tally claude` can be changed.")
    let s02 = switched(["3001", "3002"])
    check("S02: two supervised sessions and no marker is refused naming both pids, exit 1",
          s02.result == .refused && s02.exitCode == 1
              && s02.message == "2 supervised sessions are running in this directory, so this command cannot tell which "
                  + "one you mean (pids 3001, 3002). Run it inside the session you want to move - or ask the agent in "
                  + "that session to run it.")
    let m02 = changed(["3001", "3002", "3003"])
    check("M02: the same for tally model, three pids, in model's words, exit 1",
          m02.result == .refused && m02.exitCode == 1
              && m02.message == "3 supervised sessions are running in this directory, so this command cannot tell which "
                  + "one you mean (pids 3001, 3002, 3003). Run it inside the session you want to change - or ask the "
                  + "agent in that session to run it.")
    // Resolve the target directly: attemptSwitch/attemptModel would write into the real ~/.tally request directories.
    check("S02, M02: the session's own marker still wins over a crowded directory",
          controlSession(.switch, marker: .trusted("3002"), here: ["3001", "3002"]) == .named(key: "3002")
              && controlSession(.model, marker: .trusted("3002"), here: ["3001", "3002"]) == .named(key: "3002"))

    // MARK: - jettoai/tally#27: a dropped marker is named in the refusal, and nothing about WHO is chosen changes

    func said(_ target: FfiControlTarget) -> String? {
        if case .refused(let refusal) = target { return refusal.message }
        return nil
    }
    let nested = SessionMarkerTrust.corroborated(PromptOrigin(marker: "8974", promptSession: nil, claudeCodePID: nil))
    let named = said(controlSession(.switch, marker: nested, here: [], promptCwd: "/Users/me/proj/sub",
                                    arguments: ["FP"], markerCwd: { _ in "/Users/me/proj" }))
    check("#27: a dropped marker's refusal names the prompt's directory, the supervisor and a command that reaches it",
          named == "this session is not supervised, so there is nothing here to move it. The prompt came from "
              + "/Users/me/proj/sub, which no supervisor was launched in. The session marker names supervisor 8974 "
              + "(launched in /Users/me/proj), but this Claude Code was not started by it, so it is probably a session "
              + "started from a shell inside 8974. To move session 8974 instead, run `tally account FP --session 8974` "
              + "from any shell.")
    check("#27: the model verb's version gives the directory form",
          said(controlSession(.model, marker: nested, here: [], promptCwd: "/Users/me/proj/sub", arguments: ["opus"],
                              markerCwd: { _ in "/Users/me/proj" }))?
              .hasSuffix("run `cd /Users/me/proj && tally model opus` in a shell there.") == true)
    check("#27: a trusted marker, or a caller that passes no prompt directory, gets the old sentence",
          said(controlSession(.switch, marker: .trusted(nil), here: [], promptCwd: "/x", arguments: ["FP"]))
              == said(controlSession(.switch, marker: .trusted(nil), here: []))
              && said(controlSession(.switch, marker: nested, here: [], markerCwd: { _ in "/Users/me/proj" }))
              == said(controlSession(.switch, marker: .trusted(nil), here: [])))
    check("#27: the dropped marker changes the words only, never which session is chosen",
          controlSession(.switch, marker: nested, here: ["3001"], promptCwd: "/p", arguments: ["FP"]) == .named(key: "3001")
              && said(controlSession(.switch, marker: nested, here: ["3001", "3002"], promptCwd: "/p", arguments: ["FP"]))?
                  .hasPrefix("2 supervised sessions are running in this directory") == true)

    // MARK: - H01, H02, H03: a Codex hand-off names its window

    let claudeDir = scratch.appendingPathComponent("claude-state")
    try? FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    let pid = String(getpid())
    markSupervisorLive(pid: pid, dir: claudeDir)
    writeSupervisorCwd(scratch.path, pid: pid, dir: claudeDir)
    func refusal(_ address: FfiCodexAddress) -> (message: String, exit: Int32)? {
        if case .refused(let said) = address { return (said.message, said.exitCode) }
        return nil
    }
    let notCodex = "--session moves Codex windows only; run `tally account <name>` inside that Claude session instead"
    let h01 = refusal(codexSessionAddressed(sessionPID: pid, cwd: "/", marker: .trusted(nil), dir: claudeDir))
    check("H01: --session naming a live supervisor that is not Codex is refused, exit 1",
          h01?.message == notCodex && h01?.exit == 1)
    let monitoredClaude = scratch.appendingPathComponent("monitored-claude")
    try? FileManager.default.createDirectory(at: monitoredClaude, withIntermediateDirectories: true)
    if let identity = SessionMonitoring.generation(getpid()).map({
        SessionMonitoring(provider: "claude", supervisorPID: getpid(), supervisorStart: $0, nonce: "n", home: scratch.path)
    }) {
        try? identity.write(dir: monitoredClaude)
        try? (SessionMonitoring.presencePrefix + String(identity.supervisorStart)).write(
            to: monitoredClaude.appendingPathComponent(pid), atomically: true, encoding: .utf8)
    }
    check("H01: a monitoring-only supervisor whose provider is not Codex is refused the same way",
          refusal(codexSessionAddressed(sessionPID: pid, cwd: "/", marker: .trusted(nil), dir: monitoredClaude))?.message == notCodex)
    let strangers = [("a pid nobody runs", "999999"), ("a live process that is no supervisor", String(getppid()))]
    for (what, named) in strangers {
        let said = refusal(codexSessionAddressed(sessionPID: named, cwd: "/", marker: .trusted(nil), dir: claudeDir))
        check("H02: --session naming \(what) is refused, exit 1",
              said?.message == "that pid is not a session this machine supervises" && said?.exit == 1)
    }
    check("H03: without --session a window whose provider is not Codex leaves the Claude path to carry on",
          codexSessionAddressed(sessionPID: nil, cwd: scratch.path, marker: .trusted(pid), dir: claudeDir) == .notCodex
              && codexSessionAddressed(sessionPID: nil, cwd: nowhere, marker: .trusted(nil), dir: claudeDir) == .notCodex)

    // MARK: - I01, I02: tally interrupt names its window

    func interrupt(_ args: [String], roster: [SessionProjectCandidate], state: URL)
        -> (rc: Int32, out: String, warnings: [String]) {
        let run = captureSendOutput {
            runInterrupt(args: args, sessions: { roster }, stateDir: state, inputDir: queue, sleep: { _ in })
        }
        return (run.rc, run.out, run.warnings)
    }
    func document(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }
    let old = resolverFixture(dir: dir, supervisor: 8_100, child: 8_101, checkout: "/work/old", exact: false)
    let address = old.row.address ?? ""
    let noPin = interrupt(["--target", address], roster: [old.row], state: dir)
    check("I02: a window that never claimed pinned requests is refused as unsupported_state, exit 3, nothing pressed",
          noPin.rc == 3
              && noPin.warnings == ["unsupported_state: the window at \(address) predates pinned requests and cannot "
                  + "check which window it is, so nothing was pressed. Restart that session once"])
    let noPinJson = interrupt(["--target", address, "--json"], roster: [old.row], state: dir)
    let noPinError = document(noPinJson.out)?["error"] as? [String: Any]
    check("I02: --json keeps kind unsupported_transport beside state unsupported_state and exit 3",
          noPinJson.rc == 3 && noPinError?["kind"] as? String == "unsupported_transport"
              && document(noPinJson.out)?["state"] as? String == "unsupported_state"
              && document(noPinJson.out)?["dispatched"] as? Bool == false)
    let missing = interrupt(["--target", "t9x"], roster: [old.row], state: dir)
    check("I01: a well-formed address nobody holds says the resolver's sentence (nothing was queued), not the short gap",
          missing.rc == 3
              && missing.warnings == ["stale_target: No supervised window has the address t9x. Nothing was queued. "
                  + "Run tally session list to find its current name and address."])
    let missingJson = interrupt(["--target", "t9x", "--json"], roster: [old.row], state: dir)
    check("I01: --json says not_found in the interrupt schema, exit 3",
          missingJson.rc == 3 && (document(missingJson.out)?["error"] as? [String: Any])?["kind"] as? String == "not_found"
              && document(missingJson.out)?["state"] as? String == "stale_target")

    // A provider no supervisor presses a key for is refused by the Rust gate (`request_support`) before any
    // slot is written: nothing is queued for a supervisor to press.
    let gemini = resolverFixture(dir: dir, supervisor: 8_200, child: 8_201, provider: "gemini", checkout: "/work/gemini")
    let geminiRun = interrupt(["--target", gemini.row.address ?? "", "--json"], roster: [gemini.row], state: dir)
    check("I03: a provider nobody presses a key for is refused as provider_not_supported_yet, nothing queued",
          document(geminiRun.out)?["state"] as? String == "unsupported_state"
              && document(geminiRun.out)?["reason"] as? String == "provider_not_supported_yet"
              && document(geminiRun.out)?["dispatched"] as? Bool == false
              && ((try? FileManager.default.contentsOfDirectory(atPath: queue.path)) ?? ["<unreadable>"]).isEmpty)

    // MARK: - Scope 3: a window selector still says what it said for each verb (zero wording change)

    // Real directories, because a path names a checkout only when it exists (realpath, as the CLI resolves it).
    let crm = scratch.appendingPathComponent("crm"), empty = scratch.appendingPathComponent("empty")
    for url in [crm, empty] { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    let crmPath = realpathString(crm.path), emptyPath = realpathString(empty.path)
    let codex = resolverFixture(dir: dir, supervisor: 8_200, child: 8_201, provider: "codex", checkout: crmPath)
    let roster = [codex.row]
    func said(_ intent: SessionSendIntent, provider: String? = nil, surface: FfiSendSurface) -> String? {
        if case .refused(let r) = resolveSessionTarget(intent, sessions: roster, requiredProvider: provider,
                                                       cwd: "/work/elsewhere", dir: dir, surface: surface) { return r.message }
        return nil
    }
    check("scope 3: a short address nobody holds is Nothing was queued for type and Nothing was sent for message",
          said(SessionSendIntent(text: "", target: "t9x"), surface: .type)
              == "No supervised window has the address t9x. Nothing was queued. Run tally session list to find its "
                  + "current name and address."
              && said(SessionSendIntent(text: "", target: "t9x"), surface: .message)
              == "No supervised window has the address t9x. Nothing was sent. Run tally session list to find its "
                  + "current name and address.")
    check("scope 3: a window name nobody answers to says Nothing was sent for message",
          said(SessionSendIntent(text: "", target: "no/claude"), surface: .message)
              == "No supervised window is named no/claude. Nothing was sent. Run tally session list and copy the "
                  + "window's REACH selector. Window names use <checkout>/<provider>, with #<address> added when a name is shared.")
    check("scope 3: a valid path nothing was launched in says nothing was sent for message",
          said(SessionSendIntent(text: "", project: emptyPath), surface: .message)
              == "no supervised session was launched in \(emptyPath), so nothing there could be typed into and nothing was "
                  + "sent. `tally session list` lists the sessions this machine supervises and the directory each one is "
                  + "in; a parallel line of a repository keeps its own directory, so a worktree is not addressed by the "
                  + "trunk's path or the other way round")
    check("scope 3: a directory with no session of the asked provider says nothing was sent and what is running there",
          said(SessionSendIntent(text: "", project: crmPath, provider: "claude"), surface: .message)
              == "no supervised claude session was launched in \(crmPath), so nothing was sent. What is running there: "
                  + "\(codex.binding.address), pid 8201 (codex, idle). Drop --provider, or name the one you mean with "
                  + "--session <pid>")
    check("scope 3: a project name no directory ends in says nothing was sent for message",
          said(SessionSendIntent(text: "", project: "nosuch"), surface: .message)
              == "no supervised session is running in a directory called nosuch, so nothing was sent. A name is matched "
                  + "against the LAST component of the directory a session was launched in, exactly and with its case; "
                  + "pass a full path to --project to name a checkout precisely. `tally session list` lists every session "
                  + "and the directory it is in")
    // A live supervisor (this process stands in for one) whose window is Codex, named by its pid.
    let own = Int(getpid())
    let byPidFixture = resolverFixture(dir: dir, supervisor: own, child: own + 1, provider: "codex", checkout: crmPath)
    markSupervisorLive(pid: String(own), dir: dir)
    let byPid = resolveSessionWindow(SessionSendIntent(text: "", session: String(own)), marker: .trusted(nil),
                                     sessions: [byPidFixture.row], requiredProvider: "claude", dir: dir, surface: .message)
    if case .refused(let r) = byPid {
        check("scope 3: --session naming a Codex window for tally message claude is a provider mismatch that says nothing was sent",
              r.kind == .providerMismatch && r.message.contains("Nothing was sent."))
    } else {
        check("scope 3: --session naming a Codex window for tally message claude is a provider mismatch that says nothing was sent", false)
    }

    // MARK: - The four commands hold no wording of their own

    let held = ["TallyCLI/SessionInterruptCommand.swift", "TallyCLI/SwitchCommand.swift", "TallyCLI/ModelCommand.swift",
                "TallyCLI/CodexHandoffCommand.swift"]
        .map { (try? String(contentsOfFile: $0, encoding: .utf8)) ?? "<unreadable>" }
        .joined(separator: "\n")
        .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
    check("no window selector refusal sentence is built in the four commands: the files are readable and hold none of the fragments",
          !held.contains("<unreadable>") && held.contains("controlSession(") && held.contains("sendCodexHandoffAddress") && held.contains("sendInterruptGap")
              && ["is not supervised", "supervised sessions are running", "moves Codex windows only", "not a session this machine",
                  "no supervised window", "predates pinned requests", "cannot tell which one you mean", "launched bare"]
                  .allSatisfy { !held.contains($0) })
}
