import Darwin
import Foundation

// ROUTINE SELF-UPDATE (TallyCLI/SelfUpdateRoutine.swift, B-6049 follow-up). The decision table is Rust
// (claude-state `self_update`, its own tests); what is here is the Swift half: the settings file, the
// readings, the command, the pacer that never forces, the Codex trigger and the supervisor wiring. The
// expected values are written out by hand.

func runSelfUpdateRoutineChecks() {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("tally-routine-\(UUID().uuidString)")
    try? files.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    func settingsFile(_ body: String?) -> URL {
        let url = root.appendingPathComponent(UUID().uuidString + ".json")
        if let body { try? body.write(to: url, atomically: true, encoding: .utf8) }
        return url
    }
    func read(_ body: String?) -> SelfUpdateRoutineSettings { readSelfUpdateRoutineSettings(file: settingsFile(body)) }

    // MARK: - the settings file

    check("routine: no file preserves running sessions",
          read(nil) == SelfUpdateRoutineSettings(routine: true, shadow: true, excludePM: true) && !read(nil).allowsRestart)
    check("routine: an empty object is the default too", read("{}") == read(nil))
    check("routine: on with no shadow key preserves running sessions", read(#"{"routine": true}"#).shadow)
    check("only enabled live settings permit a restart",
          read(#"{"routine":true,"shadow":false}"#).allowsRestart
              && !read(#"{"routine":false,"shadow":false}"#).allowsRestart
              && !read(#"{"routine":true,"shadow":true}"#).allowsRestart
              && !read("{broken").allowsRestart)
    check("routine: off is off", read(#"{"routine": false}"#).routine == false)
    check("routine: shadow only logs", read(#"{"routine": true, "shadow": true}"#).shadow)
    check("routine: excludePM can be turned off", read(#"{"excludePM": false}"#).excludePM == false)
    check("routine: a file that cannot be parsed turns it OFF (fail closed)",
          read("{not json").routine == false && read("[1,2]").routine == false && read("").routine == false)
    check("routine: a key of the wrong type reads as that key's cautious value",
          read(#"{"routine": "yes"}"#).routine == false && read(#"{"routine": 1}"#).routine == false
              && read(#"{"shadow": "no"}"#).shadow && read(#"{"excludePM": 0}"#).excludePM)
    let unreadable = settingsFile("{}")
    try? files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
    check("routine: a file that exists and cannot be read turns it off (a missing one does not)",
          readSelfUpdateRoutineSettings(file: unreadable).routine == false)
    try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path)

    // MARK: - the command

    let cmdFile = settingsFile(nil), cmdLog = root.appendingPathComponent("handoff.log")
    func cmd(_ args: [String]) -> Int32 { runSessionSelfUpdate(args: args, file: cmdFile, log: cmdLog) }
    check("command: off writes routine=false", cmd(["off"]) == 0 && read(try? String(contentsOf: cmdFile, encoding: .utf8)).routine == false)
    check("command: on --shadow writes both, keeping excludePM",
          cmd(["on", "--shadow"]) == 0 && readSelfUpdateRoutineSettings(file: cmdFile)
              == SelfUpdateRoutineSettings(routine: true, shadow: true, excludePM: true))
    try? #"{"routine": false, "other": 7}"#.write(to: cmdFile, atomically: true, encoding: .utf8)
    _ = cmd(["on", "--no-shadow", "--include-pm"])
    let kept = (try? JSONSerialization.jsonObject(with: Data(contentsOf: cmdFile))) as? [String: Any]
    check("command: a key it does not know survives a write", (kept?["other"] as? Int) == 7)
    check("command: and the three it knows are set",
          readSelfUpdateRoutineSettings(file: cmdFile) == SelfUpdateRoutineSettings(routine: true, shadow: false, excludePM: false))
    try? "{broken".write(to: cmdFile, atomically: true, encoding: .utf8)
    check("command: `on` repairs a file that could not be parsed", cmd(["on"]) == 0 && readSelfUpdateRoutineSettings(file: cmdFile).routine)
    check("command: no verb, an unknown verb and a stray flag are usage errors (2)",
          cmd([]) == 2 && cmd(["now"]) == 2 && cmd(["on", "--bogus"]) == 2 && cmd(["status", "--shadow"]) == 2)
    try? ("2026-12-19T01:00:00Z pid=7 self-update-routine=hold target=0.85.151 reason=dialog\n"
        + "2026-12-19T01:01:00Z pid=8 self-update deferred running=0.85.150\n"
        + "2026-12-19T01:02:00Z pid=7 self-update-routine=restart target=0.85.151 reason=idle\n"
        + "2026-12-19T01:03:00Z pid=9 self-update-routine=hold target=0.85.151 reason=keyboard\n")
        .write(to: cmdLog, atomically: true, encoding: .utf8)
    let last = selfUpdateRoutineLastLines(log: cmdLog)
    check("status: one line per window, the newest, and only the routine ones",
          last.count == 2 && last[0].contains("pid=7") && last[0].contains("=restart")
              && last[1].contains("pid=9") && last[1].contains("reason=keyboard"))
    check("status: a missing log is no lines", selfUpdateRoutineLastLines(log: root.appendingPathComponent("none.log")).isEmpty)
    check("status: the command answers 0", cmd(["status"]) == 0)

    // MARK: - the log line and the station

    check("log: the line names the pid, the event, the target and the reason",
          selfUpdateRoutineLine(pid: "7", event: "would-restart", target: "0.85.151", reason: "idle",
                                now: Date(timeIntervalSince1970: 0))
            == "1970-01-01T00:00:00Z pid=7 self-update-routine=would-restart target=0.85.151 reason=idle\n")
    var station = SelfUpdateRoutineStation(settingsFile: settingsFile(#"{"shadow": true}"#))
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    check("station: looks once, then not for ten seconds, then again",
          station.due(now: t0) && !station.due(now: t0.addingTimeInterval(9)) && station.due(now: t0.addingTimeInterval(10)))
    check("station: the same line is new once", station.isNew("hold|a|dialog") && !station.isNew("hold|a|dialog") && station.isNew("hold|a|draft"))
    check("station: the settings are read once a minute, not on every look",
          station.current(now: t0).shadow)
    try? #"{"shadow": false}"#.write(to: station.settingsFile, atomically: true, encoding: .utf8)
    check("station: a change inside the minute is not seen yet, one after it is",
          station.current(now: t0.addingTimeInterval(59)).shadow && !station.current(now: t0.addingTimeInterval(61)).shadow)

    // MARK: - the readings

    check("composer: no tmux pane or herdr terminal is no screen, not a refusal", routineComposer(.outsideTmux) == .noScreen)
    check("composer: a screen that should have been readable and was not is a refusal",
          routineComposer(.unreadable("timeout")) == .unreadable && routineComposer(.partial("x")) == .unreadable)
    check("composer: text that holds no whole empty prompt is not empty", routineComposer(.text("some output")) == .notEmpty)
    let transcriptDir = root.appendingPathComponent("transcripts")
    try? files.createDirectory(at: transcriptDir, withIntermediateDirectories: true)
    func transcript(callAge: TimeInterval, answered: Bool) -> TranscriptWatcher {
        let fmt = ISO8601DateFormatter(); fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let file = transcriptDir.appendingPathComponent(UUID().uuidString + ".jsonl")
        var body = "{\"isSidechain\":false,\"type\":\"assistant\",\"uuid\":\"a1\",\"timestamp\":\"\(fmt.string(from: Date().addingTimeInterval(-callAge)))\","
            + "\"message\":{\"id\":\"msg1\",\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_r1\",\"name\":\"Bash\",\"input\":{}}]}}\n"
        if answered {
            body += "{\"isSidechain\":false,\"type\":\"user\",\"uuid\":\"u1\",\"timestamp\":\"\(fmt.string(from: Date().addingTimeInterval(-callAge + 1)))\","
                + "\"message\":{\"role\":\"user\",\"content\":[{\"tool_use_id\":\"toolu_r1\",\"type\":\"tool_result\",\"content\":\"ok\"}]}}\n"
        }
        try? body.write(to: file, atomically: true, encoding: .utf8)
        try? files.setAttributes([.modificationDate: Date().addingTimeInterval(-callAge)], ofItemAtPath: file.path)
        return TranscriptWatcher(projectDir: transcriptDir, file: file, since: .distantPast)
    }
    let pasted = t0.addingTimeInterval(1)
    check("one unaccounted paste remains a draft without a readable screen",
          !updateComposerClear(.noScreen, stamp: pasted, launchedAt: t0, userTurnAt: nil)
              && !updateComposerClear(.noScreen, stamp: pasted, launchedAt: t0, userTurnAt: t0))
    check("a subsequent turn or visible empty prompt accounts for the paste",
          updateComposerClear(.noScreen, stamp: pasted, launchedAt: t0, userTurnAt: t0.addingTimeInterval(2))
              && updateComposerClear(.empty, stamp: pasted, launchedAt: t0, userTurnAt: nil))
    check("missing terminal evidence, unreadable panes and visible drafts hold",
          !updateComposerClear(.empty, stamp: nil, launchedAt: t0, userTurnAt: nil)
              && !updateComposerClear(.unreadable, stamp: pasted, launchedAt: t0, userTurnAt: nil)
              && !updateComposerClear(.notEmpty, stamp: pasted, launchedAt: t0, userTurnAt: nil))

    var longOpen = transcript(callAge: 1800, answered: false)
    check("open call: an unanswered call half an hour old is open here",
          longOpen.hasOpenToolCall() == true)
    check("open call: and the floor path's ceiling would have let it go (that is the difference)",
          !openTurnHoldsSession(openedAt: Date().addingTimeInterval(-1800)))
    var answered = transcript(callAge: 1800, answered: true)
    check("open call: one that came back is not open", answered.hasOpenToolCall() == false)
    var gone = TranscriptWatcher(projectDir: transcriptDir, file: transcriptDir.appendingPathComponent("gone.jsonl"), since: .distantPast)
    check("open call: a transcript that cannot be read is unknown, not closed", gone.hasOpenToolCall() == nil)

    let parallelFile = transcriptDir.appendingPathComponent("parallel.jsonl")
    let parallel = """
    {"type":"assistant","message":{"id":"m","content":[{"type":"tool_use","id":"a"}]}}
    {"type":"assistant","message":{"id":"m","content":[{"type":"tool_use","id":"b"}]}}
    {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"b"}]}}

    """
    try? parallel.write(to: parallelFile, atomically: true, encoding: .utf8)
    check("open call: parallel calls retain an unanswered sibling", routineOpenToolCall(of: parallelFile) == true)
    let bigResult = "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"a\",\"content\":\"" + String(repeating: "x", count: 300 * 1024) + "\"}]}}\n"
    try? (parallel + bigResult).write(to: parallelFile, atomically: true, encoding: .utf8)
    check("open call: a result larger than the tail is unknown", routineOpenToolCall(of: parallelFile) == nil)

    // MARK: - the rule through the FFI (the table itself is Rust's)

    func input(_ edit: (inout FfiRoutineInput) -> Void = { _ in }) -> FfiRoutineVerdict {
        var i = FfiRoutineInput(enabled: true, excludePm: true, pmWindow: .clear, transcriptQuiet: true, working: false,
                                openToolCall: false, keyboardIdleSecs: selfUpdateRoutineIdleSeconds(),
                                draftSinceSend: false, composer: .noScreen, dialogHeld: false,
                                rosterRunning: 0, ranTurn: true, caughtUp: true, liveTasks: false, liveCron: false)
        edit(&i)
        return selfUpdateRoutine(input: i)
    }
    check("rule: an idle window is allowed", input().allowed && input().reason == "idle")
    check("rule: working holds even after transcript silence", input { $0.working = true }.reason == "working")
    check("rule: the bar is fifteen minutes", selfUpdateRoutineIdleSeconds() == 900)
    check("rule: a dialog, a draft, a cron and a roster that cannot be read each hold, by name",
          input { $0.dialogHeld = true }.reason == "dialog" && input { $0.draftSinceSend = true }.reason == "draft"
              && input { $0.liveCron = true }.reason == "cron" && input { $0.rosterRunning = nil }.reason == "roster-unknown")

    // MARK: - a cron the restart would end is still recognised in what Claude Code writes

    var live = RestartLiveWork()
    live.fold("Scheduled one-shot task 8e584121 (2 9 5 10 *). Session-only (not written to disk, dies when Claude exits). It will fire once then auto-delete.",
              at: Date(timeIntervalSince1970: 1_780_000_000), notice: false, toolResult: true)
    check("contract: Claude Code's session-only schedule sentence is still the one the routine path refuses on",
          live.crons["8e584121"] != nil && live.liveCron(now: Date(timeIntervalSince1970: 1_700_000_000)))

    // MARK: - the pacer never forces a routine update

    func lockedDir() -> (URL, Int32) {
        let dir = root.appendingPathComponent(UUID().uuidString)
        try? files.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent("self-update-slots.lock").path, O_CREAT | O_RDWR, 0o600)
        _ = flock(fd, LOCK_EX | LOCK_NB)
        return (dir, fd)
    }
    let noConfig = root.appendingPathComponent("no-config.json")
    func firstAdmitted(allowForce: Bool, dir: URL, span: Int) -> Int? {
        var pacer = SelfUpdatePacer()
        for second in stride(from: 0, through: span, by: 2) {
            if pacer.admit(target: "2.0", pid: "67853", now: t0.addingTimeInterval(Double(second)), dir: dir,
                           configURL: noConfig, allowForce: allowForce).admit { return second }
        }
        return nil
    }
    let (stuck, holder) = lockedDir()
    defer { close(holder) }
    check("pacer: a floor update on a ledger nobody can take is forced after 20 minutes and its own delay",
          firstAdmitted(allowForce: true, dir: stuck, span: 3000) == 1282)
    check("pacer: a routine one is not, however long it waits", firstAdmitted(allowForce: false, dir: stuck, span: 6000) == nil)
    let sealed = root.appendingPathComponent("sealed")
    try? files.createDirectory(at: sealed, withIntermediateDirectories: true)
    try? files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sealed.path)
    defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sealed.path) }
    check("pacer: an unwritable ledger lets a floor update go on its own delay, and holds a routine one",
          firstAdmitted(allowForce: true, dir: sealed, span: 600) != nil && firstAdmitted(allowForce: false, dir: sealed, span: 600) == nil)
    let freeDir = root.appendingPathComponent("free")
    try? files.createDirectory(at: freeDir, withIntermediateDirectories: true)
    check("pacer: with a slot free a routine update is admitted at once", firstAdmitted(allowForce: false, dir: freeDir, span: 10) == 0)

    // MARK: - the pending cap rides a routine restart, as it rides the floor one

    let capped = PendingCapRecovery(cappedAccountID: "acct-1", cappedAt: t0, primaryModel: "fable",
                                    recoveryResetsAt: nil, nextRetry: t0, reason: "waiting")
    check("cap: a routine restart carries the pending cap, a cap handoff does not",
          capCarriedAcrossRelaunch(capped, reason: selfUpdateRoutineReason)?.cappedAccountID == "acct-1"
              && capCarriedAcrossRelaunch(capped, reason: "cap") == nil)

    // MARK: - the Codex trigger

    runCodexRoutineChecks(root: root, t0: t0)

    // MARK: - the supervisor wiring (source, as the fold checks do: the tick cannot be driven without a child)

    let loop = supervisorAllFiles()
    let planning = (try? String(contentsOfFile: "TallyCLI/SupervisorPlanning.swift", encoding: .utf8)) ?? ""
    let routine = (try? String(contentsOfFile: "TallyCLI/SelfUpdateRoutine.swift", encoding: .utf8)) ?? ""
    check("wiring: the sources are readable from this suite", !loop.isEmpty && !planning.isEmpty && !routine.isEmpty)
    let floorAt = planning.range(of: "reason: \"self-update\", countsFuse: false)")?.lowerBound
    let routineAt = planning.range(of: "routineSelfUpdatePlan(")?.lowerBound
    check("wiring: the routine station comes after the floor one, and only when no relaunch is planned and the floor is not required",
          floorAt != nil && routineAt != nil && floorAt! < routineAt!
              && planning.contains("if plan == nil, !selfUpdateRequired(captured: supervisorVersion, floor: installedFloor) {"))
    check("wiring: it asks the dialog and the roster, which the floor station reads too",
          planning.contains("dialogHeld: board.holdsIdleRestart, roster: roster,"))
    check("wiring: a routine update has no background deadline and no forced slot",
          !routine.contains("selfUpdateHeldByBackground") && !routine.contains("selfUpdateBackgroundHoldLimit")
              && routine.contains("allowForce: false"))
    check("wiring: shadow stops before the slot is claimed and before a plan is made",
          { () -> Bool in
              guard let shadow = routine.range(of: "if settings.shadow {"), let slot = routine.range(of: "selfUpdatePacer.admits("),
                    let made = routine.range(of: "return RelaunchPlan(") else { return false }
              return shadow.lowerBound < slot.lowerBound && slot.lowerBound < made.lowerBound
          }())
    check("wiring: the plan carries its own reason, which the restart-owed line records",
          routine.contains("RelaunchPlan(target: account, reason: selfUpdateRoutineReason, countsFuse: false)")
              && selfUpdateRoutineReason == "self-update-routine")
    check("wiring: the idle reading is fifteen minutes of both the transcript and the keyboard",
          routine.contains("watcher.quietness(bar)") && routine.contains("let stamp = lastKeyboardInput()")
              && routine.contains("keyboardIdleSecs: stamp.map { now.timeIntervalSince($0) }")
              && routine.contains("guard stamp == lastKeyboardInput()"))
    check("a single key cannot count as fifteen minutes, even when the burst gate has opened",
          input { $0.keyboardIdleSecs = 16 }.reason == "keyboard" && input { $0.keyboardIdleSecs = nil }.reason == "keyboard")
    check("background counts cover the last answer and the active child",
          routine.contains("routineRosterRunning(roster, launchedAt: launchedAt, lastAssistantAt: lastAnswer)")
              && planning.contains("working: board.state != .idle"))
    check("wiring: the draft has no expiry and the screen is read only when everything else said go",
          routine.contains("life: .infinity") && routine.contains("if answer.allowed { answer = verdict(routineComposer(tmuxPaneCapture())) }"))
}

/// The Codex window's routine trigger: the same gate order as the floor one, a different bar, no forced
/// slot, and a shadow mode that stops before the slot.
func runCodexRoutineChecks(root: URL, t0: Date) {
    let thread = "0199aaaa-bbbb-cccc-dddd-eeeeffff0001"
    let mine = Snapshot.Account(id: "codex:one", provider: "codex", label: "one", launchHome: "/tmp/cu-homes/.codex1",
                                sessionRemaining: nil, weeklyRemaining: nil, modelRemaining: nil, sessionResetsAt: nil,
                                weeklyResetsAt: nil, modelResetsAt: nil, modelWindowName: nil, resetCreditsAvailable: nil,
                                isStale: false, error: nil)
    func launch(_ mode: CodexRoutineMode, installed: String = "0.85.151", floor: String? = "0.85.143", captured: String? = "0.85.150",
                floorQuiet: Bool = false, routineQuiet: Bool = true, attempted: String? = nil,
                slots: inout [String], log: inout [String], state: inout CodexSelfUpdateState,
                at now: Date = t0.addingTimeInterval(1000)) -> CodexSelfUpdateLaunch? {
        var slotsSeen: [String] = [], lines: [String] = []
        defer { slots += slotsSeen; log += lines }
        state.attempted = attempted
        return codexSelfUpdateLaunch(&state, now: now, captured: captured, pid: "1", launchedAt: now.addingTimeInterval(-3000),
            account: mine, args: ["-m", "x"], spendReserve: false, cwd: "/tmp/cu-work", installed: (installed, floor), binary: "/bin/ls",
            evidence: { CodexSelfUpdateEvidence(quiet: floorQuiet, thread: thread, directory: nil, routineQuiet: routineQuiet) },
            launchable: { _ in true }, finalCheck: { true },
            slot: { _, _, _, _ in slotsSeen.append("floor"); return true },
            routine: mode,
            routineSlot: { _, _, _, _ in slotsSeen.append("routine"); return true },
            routineLog: { lines.append($0) })
    }
    var slots: [String] = [], log: [String] = []
    var state = CodexSelfUpdateState()
    let live = launch(.live, slots: &slots, log: &log, state: &state)
    check("codex routine: a newer build and a window quiet for fifteen minutes restarts, on the routine slot only",
          live?.target == "0.85.151" && slots == ["routine"] && log.count == 1 && log[0].contains("self-update-routine=restart"))
    var off = CodexSelfUpdateState(); var offSlots: [String] = [], offLog: [String] = []
    check("codex routine: off does nothing, and does not even read the evidence for an unfloored build",
          launch(.off, slots: &offSlots, log: &offLog, state: &off) == nil && offSlots.isEmpty && offLog.isEmpty)
    var shadow = CodexSelfUpdateState(); var shSlots: [String] = [], shLog: [String] = []
    check("codex routine: shadow writes one would-restart line and claims no slot",
          launch(.shadow, slots: &shSlots, log: &shLog, state: &shadow) == nil && shSlots.isEmpty
              && shLog.count == 1 && shLog[0].contains("self-update-routine=would-restart target=0.85.151"))
    _ = launch(.shadow, slots: &shSlots, log: &shLog, state: &shadow, at: t0.addingTimeInterval(1010))
    check("codex routine: and says it once per target, not once per look", shLog.count == 1)
    var quiet = CodexSelfUpdateState(); var qSlots: [String] = [], qLog: [String] = []
    check("codex routine: a window quiet for two minutes but not fifteen waits",
          launch(.live, floorQuiet: true, routineQuiet: false, slots: &qSlots, log: &qLog, state: &quiet) == nil && qSlots.isEmpty)
    var same = CodexSelfUpdateState(); var sSlots: [String] = [], sLog: [String] = []
    check("codex routine: the build already running, or an older one, is no update",
          launch(.live, installed: "0.85.150", slots: &sSlots, log: &sLog, state: &same) == nil
              && launch(.live, installed: "0.85.149", slots: &sSlots, log: &sLog, state: &same, at: t0.addingTimeInterval(2000)) == nil
              && sSlots.isEmpty)
    var tried = CodexSelfUpdateState(); var tSlots: [String] = [], tLog: [String] = []
    check("codex routine: the target an earlier image already aimed at is not tried again",
          launch(.live, attempted: "0.85.151", slots: &tSlots, log: &tLog, state: &tried) == nil)
    for mode in [CodexRoutineMode.off, .shadow] {
        var protected = CodexSelfUpdateState()
        var claimed: [String] = [], notes: [String] = []
        check("a floor cannot restart a protected Codex window or claim a slot (\(mode))",
              launch(mode, floor: "0.85.151", floorQuiet: true, routineQuiet: true,
                     slots: &claimed, log: &notes, state: &protected) == nil && claimed.isEmpty)
    }
    var floored = CodexSelfUpdateState(); var fSlots: [String] = [], fLog: [String] = []
    let floorLaunch = launch(.live, floor: "0.85.151", floorQuiet: true, routineQuiet: false, slots: &fSlots, log: &fLog, state: &floored)
    check("codex routine: a floor-required window takes the floor path and its slot, with the routine bar not asked",
          floorLaunch?.target == "0.85.151" && fSlots == ["floor"] && fLog.isEmpty)
    var settings = CodexSelfUpdateState(); settings.routineStation = SelfUpdateRoutineStation(settingsFile: root.appendingPathComponent("none-codex.json"))
    check("codex routine: with no settings file the window's mode is preview", settings.routineMode(cwd: "/tmp/cu-work", now: t0) == .shadow)
    let pm = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path
    check("codex routine: the PM window (cwd ~/.claude) is kept out", settings.routineMode(cwd: pm, now: t0) == .off)
}
