import Foundation

// THE LAUNCH RECORD (TallyCLI/SessionLaunchRecord.swift) and the three host readings the reboot
// feature needs (Tally/Core/HostHealthReaders.swift: swapUsedBytes, bootTime, pressureLevel).
// Everything points at a temp directory; nothing touches ~/.tally/supervisor-state, and no real
// tmux or claude is started.

func runLaunchRecordChecks() {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-launchrecord-\(UUID().uuidString)")
    let alive: (pid_t) -> Bool = { _ in true }
    let dead: (pid_t) -> Bool = { _ in false }

    // MARK: the record

    let env = ["TMUX": "/private/tmp/tmux-501/default,123,0", "TERM_PROGRAM": "ghostty"]
    let record = SessionLaunchRecord.current(provider: "claude", args: ["-w", "line8", "--model", "opus", "do the thing"],
                                             cwd: "/tmp", environment: env, tmuxName: { "baton-line8" })
    check("a launch inside tmux records the tmux session, the terminal, the provider and the arguments",
          record.tmuxSession == "baton-line8" && record.terminal == "ghostty" && record.provider == "claude"
              && record.args == ["-w", "line8", "--model", "opus"])
    check("the directory is recorded as its real path", record.cwd == realpathString("/tmp") && record.cwd.hasPrefix("/private"))

    var asked = false
    let plain = SessionLaunchRecord.current(provider: "codex", args: [], cwd: "/tmp", environment: [:],
                                            tmuxName: { asked = true; return "x" })
    check("outside tmux nothing asks tmux and the name and terminal stay empty",
          !asked && plain.tmuxSession == "" && plain.terminal == "")
    let silent = SessionLaunchRecord.current(provider: "claude", args: [], cwd: "/tmp",
                                             environment: ["TMUX": "x"], tmuxName: { nil })
    check("a tmux that does not answer leaves the name empty", silent.tmuxSession == "")

    // B-5881 LR-1: the pane id the supervisor reads its screen through is recorded beside the name.
    let paned = SessionLaunchRecord.current(provider: "claude", args: [], cwd: "/tmp",
                                            environment: ["TMUX": "x", "TMUX_PANE": "%3"], tmuxName: { "s" })
    let unpaned = SessionLaunchRecord.current(provider: "claude", args: [], cwd: "/tmp",
                                              environment: ["TMUX": "x"], tmuxName: { "s" })
    check("LR-1: a launch records $TMUX_PANE, and an empty string when there is none",
          paned.tmuxPane == "%3" && unpaned.tmuxPane == "" && plain.tmuxPane == "")

    // B-5881 LR-2: a record an older build wrote has no `tmuxPane` key and still decodes, as nil.
    let oldJSON = Data(#"{"cwd":"/x","args":[],"tmuxSession":"","terminal":"ghostty","provider":"claude"}"#.utf8)
    let oldRecord = try? JSONDecoder().decode(SessionLaunchRecord.self, from: oldJSON)
    check("LR-2: a record written before the field decodes with tmuxPane == nil",
          oldRecord != nil && oldRecord?.tmuxPane == nil)

    // B-5881 LR-3: `sessionInTmux` answers each row of the plan's table (3.5), seven rows plus no record.
    func rec(pane: String?, session: String, terminal: String) -> SessionLaunchRecord {
        SessionLaunchRecord(cwd: "/x", args: [], tmuxSession: session, terminal: terminal,
                            provider: "claude", tmuxPane: pane)
    }
    check("LR-3 row 1: no record is no opinion", sessionInTmux(nil) == nil)
    check("LR-3 row 2: a pane id is exact: in tmux", sessionInTmux(rec(pane: "%3", session: "", terminal: "")) == true)
    check("LR-3 row 3: an empty pane id is exact: not in tmux",
          sessionInTmux(rec(pane: "", session: "s", terminal: "tmux")) == false)
    check("LR-3 row 4: no pane field but a tmux session name: in tmux",
          sessionInTmux(rec(pane: nil, session: "baton", terminal: "ghostty")) == true)
    check("LR-3 row 5: no pane field, no name, terminal is tmux: in tmux (tmux did not answer in time)",
          sessionInTmux(rec(pane: nil, session: "", terminal: "tmux")) == true)
    check("LR-3 row 6: no pane field, no name, another terminal program: no opinion (P2-of 8fdfd18: a tmux "
          + "window whose name query timed out looks the same under an outer TERM_PROGRAM)",
          sessionInTmux(rec(pane: nil, session: "", terminal: "ghostty")) == nil
              && sessionInTmux(rec(pane: nil, session: "", terminal: "Apple_Terminal")) == nil)
    check("LR-3 row 6b: a NEW record outside tmux under that same terminal is still exact: not in tmux",
          sessionInTmux(rec(pane: "", session: "", terminal: "ghostty")) == false)
    check("LR-3 row 7: no pane field, no name, no terminal: no opinion",
          sessionInTmux(rec(pane: nil, session: "", terminal: "")) == nil)

    record.write(pid: "4242", dir: dir)
    let file = sessionLaunchFile(pid: "4242", dir: dir)
    check("the file is named <pid>.launch", file.lastPathComponent == "4242.launch" && sessionLaunchSuffix == ".launch")
    check("a live supervisor's record reads back whole", SessionLaunchRecord.read(pid: "4242", dir: dir, isLive: alive) == record)
    check("a dead pid's record is not read", SessionLaunchRecord.read(pid: "4242", dir: dir, isLive: dead) == nil)
    check("a pid with no file reads as nothing", SessionLaunchRecord.read(pid: "9999", dir: dir, isLive: alive) == nil)
    let mode = (try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? 0
    check("the file is owner-only", mode == 0o600)
    // Created 0600, not chmodded afterwards: with the umask wide open the file still comes out 0600,
    // and the write path no longer has a chmod step or a default-mode write to leave a 0644 window.
    let oldMask = umask(0)
    record.write(pid: "4243", dir: dir)
    umask(oldMask)
    let openMode = (try? FileManager.default.attributesOfItem(atPath: sessionLaunchFile(pid: "4243", dir: dir).path)[.posixPermissions] as? Int) ?? 0
    let recordSource = (try? String(contentsOfFile: "TallyCLI/SessionLaunchRecord.swift", encoding: .utf8)) ?? ""
    check("the file is created owner-only even under umask 0, with no write-then-chmod window",
          openMode == 0o600 && recordSource.contains("0o600)") && !recordSource.contains("setAttributes")
              && !recordSource.contains("options: .atomic"))
    check("no temp file is left behind", !FileManager.default.fileExists(atPath: file.path + ".tmp"))

    // No credential can reach the file: a fake secret in every place a launch can carry one.
    let fake = "FAKE-SECRET-123"
    let claudeArgs = ["--mcp-config", "{\"mcpServers\":{\"x\":{\"env\":{\"K\":\"\(fake)\"}}}}", "--settings=\(fake)",
                      "--settings", "{\"env\":{\"T\":\"\(fake)\"}}", "--resume", "sid-1", "--effort=high", "-c", "-p", "say \(fake)"]
    let codexArgs = ["-c", "mcp_servers.x.env.K=\"\(fake)\"", "--config=a=\(fake)", "-ca=\(fake)", "resume", "thread-9",
                     "-m", "gpt-x", "--", "\(fake)"]
    for (index, pair) in [("claude", claudeArgs), ("codex", codexArgs)].enumerated() {
        let pid = String(7000 + index)
        publishSessionLaunch(provider: pair.0, args: pair.1, cwd: "/tmp", pid: pid, resumed: false, dir: dir)
        let raw = (try? String(contentsOf: sessionLaunchFile(pid: pid, dir: dir), encoding: .utf8)) ?? ""
        check("\(pair.0): the file holds no part of a credential, wherever the launch carried it",
              !raw.isEmpty && !raw.contains(fake) && !raw.contains("mcpServers"))
    }
    check("claude keeps what a reopen needs and nothing else",
          safeLaunchArgs(provider: "claude", claudeArgs) == ["--resume", "sid-1", "--effort=high", "-c"])
    check("codex keeps the model and the resumed thread, and drops every -c form and the prompt",
          safeLaunchArgs(provider: "codex", codexArgs) == ["resume", "thread-9", "-m", "gpt-x"])
    check("an option that takes an optional value keeps none that is itself an option",
          safeLaunchArgs(provider: "claude", ["-w", "--mcp-config", "x", "--continue"]) == ["-w", "--continue"])

    // A record from a build that knew fewer fields still decodes only if the missing ones are
    // optional (checked below); this holds the SHAPE: a damaged file is nil, not a crash.
    try? "{not json".write(to: sessionLaunchFile(pid: "5151", dir: dir), atomically: true, encoding: .utf8)
    check("a damaged file reads as nothing", SessionLaunchRecord.read(pid: "5151", dir: dir, isLive: alive) == nil)

    // No token or account id can be in it: the type has no such field.
    func keys(_ record: SessionLaunchRecord) -> Set<String> {
        let data = (try? JSONEncoder().encode(record)) ?? Data()
        return Set(((try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]).keys)
    }
    let five: Set<String> = ["cwd", "args", "tmuxSession", "terminal", "provider", "tmuxPane"]
    var marked = record
    marked.typedAxes = []
    check("an unknown typing and no pin leave both keys out", keys(record) == five)
    check("a marked record adds typedAxes, and pin only when something is pinned",
          keys(marked) == five.union(["typedAxes"]))

    // MARK: a self-update exec keeps the first image's record

    publishSessionLaunch(provider: "claude", args: ["-w", "first"], cwd: "/tmp", pid: "6001", resumed: false, dir: dir)
    publishSessionLaunch(provider: "claude", args: ["-w", "rewritten", "--resume", "abc"], cwd: "/tmp", pid: "6001",
                         resumed: true, dir: dir)
    check("a resumed image does not overwrite the launch record",
          SessionLaunchRecord.read(pid: "6001", dir: dir, isLive: alive)?.args == ["-w", "first"])
    publishSessionLaunch(provider: "claude", args: ["-w", "late"], cwd: "/tmp", pid: "6002", resumed: true, dir: dir)
    check("a resumed image writes one when the first image left none",
          SessionLaunchRecord.read(pid: "6002", dir: dir, isLive: alive)?.args == ["-w", "late"])
    publishSessionLaunch(provider: "claude", args: ["-w", "again"], cwd: "/tmp", pid: "6001", resumed: false, dir: dir)
    check("a fresh launch under a reused pid replaces the old record",
          SessionLaunchRecord.read(pid: "6001", dir: dir, isLive: alive)?.args == ["-w", "again"])

    runLaunchAxisRecordChecks(dir: dir)

    // MARK: the sweep and the registry

    check("the sweep suffix list names the file, so a dead supervisor's record is swept with the rest",
          supervisorStateSuffixes.contains(sessionLaunchSuffix) && supervisorStatePid(ofFile: "4242.launch") == 4242)
    let deadPid = deadFixturePid()
    SessionLaunchRecord.current(provider: "claude", args: [], cwd: "/tmp", environment: [:]).write(pid: String(deadPid), dir: dir)
    sweepDeadSupervisorState(dir: dir)
    check("sweeping a dead pid removes its launch record",
          !FileManager.default.fileExists(atPath: sessionLaunchFile(pid: String(deadPid), dir: dir).path))
    check("the launch file is not mistaken for a supervisor in the registry",
          !liveSupervisorPids(dir: dir).contains(4242))

    // MARK: the wiring, pinned off the source (the supervisors cannot be driven from a harness)

    let supervisor = supervisorAllFiles()
    let codex = (try? String(contentsOfFile: "TallyCLI/CodexSupervisor.swift", encoding: .utf8)) ?? ""
    check("both supervisors publish a launch record",
          // #623: the Claude supervisor records the typed args only (the axes that follow the profile
          // are dropped, reassertchecks.swift); Codex injects no launch default, so its args are typed.
          supervisor.contains("publishSessionLaunch(provider: provider.id, args: typedLaunchArgs(args, following: follow)")
              && codex.contains("publishSessionLaunch(provider: provider.id, args: args"))
    let loop = supervisor.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    check("the launch's pin seeds the session pin, reaches the record, and every tick keeps it current",
          loop.contains("pin: sessionModel ?? SessionModelPin())")
              && loop.contains("typed: typed, pin: sessionModel, cwd: cwd")
              // First thing inside the pooled tick, and the only call: it reads and decodes the
              // record, and outside the pool those temporaries stay for the life of the process.
              && loop.contains("func tick() -> TickOutcome { tickReadings()")
              && loop.contains("func tickReadings() { syncSessionLaunchPin(sessionModelState.pin, recorded: &recordedPin")
              && loop.components(separatedBy: "syncSessionLaunchPin(").count == 2
              // The pool round the tick is in SupervisorPump.swift (footprintchecks.swift pins it there).
              && loop.contains("pumpClaudeSupervisor(isRunning: { child.isRunning }, poll: { child.poll() }, terminated: { forwardSupervisorTermination(to: child) }, tick: tick)")
              && codex.contains("sessionModel: decision.restoredPin") && codex.contains("typed: decision.typed"))
    check("the Claude supervisor publishes it after it marks itself live",
          (supervisor.range(of: "markSupervisorLive(pid: supervisorPID)")?.lowerBound ?? supervisor.endIndex)
              < (supervisor.range(of: "publishSessionLaunch(")?.lowerBound ?? supervisor.startIndex))

    // MARK: running a program under a deadline

    check("a program that answers in time gives its output", runWithTimeout("/bin/echo", ["hi"], timeout: 2) == "hi")
    let began = Date()
    let slow = runWithTimeout("/bin/sleep", ["5"], timeout: 0.3)
    check("a program still running at the deadline gives nothing, and quickly",
          slow == nil && Date().timeIntervalSince(began) < 2)
    check("a program that fails gives nothing", runWithTimeout("/usr/bin/false", [], timeout: 2) == nil)
    check("a program that does not exist gives nothing", runWithTimeout("/nonexistent/tmux", [], timeout: 2) == nil)

    // MARK: the host readings

    let swap = HostHealthReaders.swapUsedBytes()
    check("swap in use reads on this machine, and zero is a number", swap != nil && swap! < (1 << 50))
    let boot = HostHealthReaders.bootTime()
    check("the boot time is in the past and after 2009", boot != nil && boot! < Date() && boot! > Date(timeIntervalSince1970: 1_230_000_000))
    let level = HostHealthReaders.pressureLevel()
    check("the pressure level is 1, 2 or 4", level.map { hostLoadPressureLevels.contains($0) } ?? false)
    // kern.boottime is wall-clock and follows clock corrections (47 s off the uptime clock when this
    // was written), so the agreement is held to an hour, not to the second.
    check("the boot time is no less far back than the uptime clock says, give or take clock corrections",
          boot.map { Date().timeIntervalSince($0) >= ProcessInfo.processInfo.systemUptime - 3600 } ?? false)

    try? FileManager.default.removeItem(at: dir)
}

/// Which model and effort flags a reopen may replay (B-5814): what was typed, and the pin.
private func runLaunchAxisRecordChecks(dir: URL) {
    let conversation = "b32dedd6-9bb6-40ad-8278-8126fadaa98f"
    func decode(_ json: String) -> SessionLaunchRecord? {
        try? JSONDecoder().decode(SessionLaunchRecord.self, from: Data(json.utf8))
    }
    func onDisk(_ pid: String) -> SessionLaunchRecord? {
        SessionLaunchRecord.read(pid: pid, dir: dir, isLive: { _ in true })
    }
    func intent(_ args: [String], environment: [String: String] = [:]) -> LaunchIntent {
        launchIntent(providers[0], args: args, accountFlag: nil, stdoutIsTTY: true,
                     environment: environment)
    }

    // The record a reboot replayed as Sonnet, verbatim: it predates both fields.
    let old = decode(#"{"cwd":"/tmp","args":["--model","sonnet","--effort","high","--resume","b32dedd6-9bb6-40ad-8278-8126fadaa98f"],"tmuxSession":"baton","terminal":"tmux","provider":"claude"}"#)
    check("a record from before the fields decodes, with nothing marked as typed and no pin",
          old != nil && old?.typedAxes == nil && old?.pin == nil)

    // What counts as typed.
    check("--model=x and --effort=x count as typed", intent(["--model=opus"]).typed == FollowAxes(model: true, effort: false)
          && intent(["--effort=low"]).typed == FollowAxes(model: false, effort: true))
    let unfollowed = [intent(["--no-follow"]), intent([], environment: ["TALLY_AUTO_FOLLOW": "0"])]
    check("with the follow off, by flag or environment, an injected pair is still not typed",
          unfollowed.allSatisfy { $0.follow == .none && $0.typed == .none })
    let carried = intent(["--pin-model", "opus", "--pin-effort", "xhigh", "--resume", conversation])
    check("--pin-model and --pin-effort leave the args and arrive as a pin that was not typed",
          carried.passthrough == ["--resume", conversation] && carried.typed == .none && carried.follow == .both
              && carried.restoredPin == SessionModelPin(model: "opus", effort: "xhigh")
              && carried.rejectedPinFlags.isEmpty)
    let bad = intent(["--pin-model", "a b", "--pin-effort", "--resume", conversation])
    check("a pin flag with no usable value is dropped and named, and takes no following flag",
          bad.restoredPin == nil && bad.passthrough == ["--resume", conversation]
              && bad.rejectedPinFlags == ["--pin-model", "--pin-effort"])

    // Which axes a record lists.
    func record(_ args: [String], typed: FollowAxes?) -> SessionLaunchRecord {
        SessionLaunchRecord.current(provider: "claude", args: args, cwd: "/tmp", typed: typed, environment: [:])
    }
    check("nothing typed lists no axis", record(["--model", "sonnet"], typed: FollowAxes.none).typedAxes == [])
    check("a typed model the record keeps is listed, in either spelling",
          record(["--model", "opus", "--effort", "high"], typed: FollowAxes(model: true, effort: false)).typedAxes == ["model"]
              && record(["--model=opus"], typed: FollowAxes(model: true, effort: false)).typedAxes == ["model"])
    check("a typed axis whose flag the record does not keep is not listed",
          record(["--", "--model", "opus"], typed: .both).typedAxes == [])
    check("a pin value that is not an axis value is not recorded",
          SessionLaunchPin(SessionModelPin(model: "a;b", effort: "nope")) == nil
              && SessionLaunchPin(SessionModelPin(model: "opus", effort: "a;b")) == SessionLaunchPin(model: "opus", effort: nil))

    // The writer's half of "two reboots end where one did": the launcher's own chain, from the
    // arguments a restore hands over to the record the new supervisor writes. tally-pro
    // tests/restart replays these two records back into these inputs and holds the same strings.
    let g1 = #"{"cwd":"/private/tmp","args":["--resume","b32dedd6-9bb6-40ad-8278-8126fadaa98f"],"tmuxSession":"baton","terminal":"tmux","provider":"claude","typedAxes":[],"tmuxPane":""}"#
    let g2 = #"{"cwd":"/private/tmp","args":["--resume","b32dedd6-9bb6-40ad-8278-8126fadaa98f"],"tmuxSession":"baton","terminal":"tmux","provider":"claude","typedAxes":[],"pin":{"model":"opus"},"tmuxPane":""}"#
    func written(_ args: [String]) -> SessionLaunchRecord {
        let asked = intent(args)
        let launched = applyLaunchDefaults(injectingRestoredPin(asked.passthrough, asked.restoredPin),
                                           policy: LaunchPolicy(model: "opus", effort: "high"),
                                           providerID: "claude")
        return SessionLaunchRecord.current(
            provider: "claude", args: typedLaunchArgs(launched, following: asked.follow), cwd: "/tmp",
            typed: asked.typed, pin: asked.restoredPin,
            environment: ["TMUX": "x", "TERM_PROGRAM": "tmux"], tmuxName: { "baton" })
    }
    check("a reopen that carries no flag writes a record with nothing to replay",
          written(["--resume", conversation]) == decode(g1))
    check("a reopen that carries a pin writes it as the pin and nowhere else",
          written(["--pin-model", "opus", "--resume", conversation]) == decode(g2))

    // A self-update image brings only the pin up to date.
    old?.write(pid: "6101", dir: dir)
    publishSessionLaunch(provider: "claude", args: ["--model", "opus"], pin: SessionModelPin(model: "opus"),
                         cwd: "/tmp", pid: "6101", resumed: true, dir: dir)
    check("a resumed image adds the pin and leaves the arguments and the missing mark alone",
          onDisk("6101")?.args == old?.args && onDisk("6101")?.typedAxes == nil
              && onDisk("6101")?.pin == SessionLaunchPin(model: "opus", effort: nil))
    publishSessionLaunch(provider: "claude", args: ["--model", "opus"], typed: .both, cwd: "/tmp",
                         pid: "6102", resumed: true, dir: dir)
    check("a resumed image with no record marks nothing as typed",
          onDisk("6102") != nil && onDisk("6102")?.typedAxes == nil)

    // The tick: written only when the pin changes.
    publishSessionLaunch(provider: "claude", args: ["-w", "x"], typed: FollowAxes.none, cwd: "/tmp",
                         pid: "6103", resumed: false, dir: dir)
    func inode() -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: sessionLaunchFile(pid: "6103", dir: dir).path))?[.systemFileNumber] as? Int
    }
    var recorded = SessionModelPin()
    let untouched = inode()
    syncSessionLaunchPin(SessionModelPin(), recorded: &recorded, pid: "6103", dir: dir)
    check("an unchanged pin is not written", inode() != nil && inode() == untouched)
    syncSessionLaunchPin(SessionModelPin(model: "opus"), recorded: &recorded, pid: "6103", dir: dir)
    check("a new pin is written, and the rest of the record stays",
          onDisk("6103")?.pin?.model == "opus" && onDisk("6103")?.args == ["-w", "x"]
              && onDisk("6103")?.typedAxes == [] && recorded.model == "opus")
    syncSessionLaunchPin(SessionModelPin(), recorded: &recorded, pid: "6103", dir: dir)
    check("a released pin leaves the record", onDisk("6103") != nil && onDisk("6103")?.pin == nil && recorded.isEmpty)

    // A restored pin is a real pin: it stands the follow down, and releasing it hands both axes
    // back to the defaults although the launch args carry the pinned pair.
    let restored = intent(["--pin-model", "opus"])
    let fleet = LaunchPolicy(model: "fable", effort: "high")
    for (policy, name) in [(fleet, "fable"), (LaunchPolicy(), "no declared model")] {
        let launched = applyLaunchDefaults(injectingRestoredPin(restored.passthrough, restored.restoredPin),
                                           policy: policy, providerID: "claude")
        let requests = dir.appendingPathComponent("model-requests")
        var state = SessionModelState(sessionKey: "6104", servedEpoch: 0,
                                      pin: restored.restoredPin ?? SessionModelPin(), dir: requests)
        check("restored pin (\(name)): shown as pinned, and the follow stands down",
              publishedSessionAxes(pin: state.pin, launchArgs: launched, observed: nil).pinnedModel == "opus"
                  && flagValue(launched, "--model") == "opus"
                  && followBeyondPin(restored.follow, state.pin) == FollowAxes(model: false, effort: true))
        var follow = FollowState(launchArgs: launched)
        var planning = TickPlan(nil)
        var consumption: PendingModelConsumption?
        var watcher = idleWatcher("restored-pin")
        let account = switchAccount("A", label: "Claude 1")
        applySessionModel(plan: &planning, state: &state, record: &consumption, follow: &follow,
                          policy: policy, account: account, providerID: "claude", launchArgs: launched,
                          accountPinned: true, quarantine: [:], watcher: &watcher, childAge: 600,
                          keyboardIdle: { _ in true }, dir: requests,
                          request: ModelRequest(epoch: 10, model: modelAutoRequest, effort: nil),
                          snapshot: { (nil, "no snapshot") })
        consumption?.commit(&state)
        let relaunched = planning.plan.map { planLaunchArgs(launched, plan: $0, sessionPin: state.pin) }
        check("restored pin (\(name)): --auto takes the pinned flag off and the follow resumes",
              !state.isPinned && relaunched != nil
                  && flagValue(relaunched ?? [], "--model") == policy.model
                  && flagValue(relaunched ?? [], "--effort") == policy.effort
                  && followBeyondPin(restored.follow, state.pin) == .both)
    }
}
