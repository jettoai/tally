import Foundation

runWindowStatusDispatchIfRequested()   // before the rest: its processes carry markers they do not know
runCodexPTYChildIfRequested()
runIdleSleepPTYFixtureIfRequested()   // idlesleeppty.py's supervisor process

// Child mode for runWaitSpoolChecks (waitspoolchecks.swift): ticks under CFFIXED_USER_HOME so the
// default emit writes a temp spool, never the user's ~/.tally/events.
if let waitSpoolRoot = ProcessInfo.processInfo.environment[waitSpoolChildEnvKey] {
    runWaitSpoolChild(root: URL(fileURLWithPath: waitSpoolRoot))
}

if ProcessInfo.processInfo.environment["TALLY_TEST_CODEX_RESUME_READER"] == "1" {
    runCodexResumeReader()
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--codex-resume-actions" {
    let actions = sessionSupportedActions(pid: CommandLine.arguments[2], dir: supervisorStateDir)
    let data = try! JSONSerialization.data(withJSONObject: actions)
    print(String(data: data, encoding: .utf8)!)
    exit(0)
}

// Assertion harness for the supervisor's transcript-model tracking, compiled against the real
// source. Regression for the 2026-07-19 live misfire: a continued session replays its whole
// history, and unguarded "model" scanning poisoned lastModel with old lines and "<synthetic>"
// error turns - the degradation rescue then ping-ponged the session between accounts unprompted.

// A separate live legacy owner with the same executable identity as the real CLI.
// It exits before loading fixtures, touching logs, or running the suite recursively.
if CommandLine.arguments.contains("--legacy-presence-fixture") {
    sleep(60)
    exit(0)
}

if CommandLine.arguments.contains("--codex-input-pty-reader") {
    runCodexInputPTYReader()
}
if CommandLine.arguments.contains("--codex-input-pty-fixture") {
    runCodexInputPTYFixture()
}
if CommandLine.arguments.contains("--codex-startup-pty-reader") {
    runCodexStartupPTYReader()
}
if CommandLine.arguments.contains("--codex-startup-pty-fixture") {
    runCodexStartupPTYFixture()
}
if CommandLine.arguments.contains("--codex-selfupdate-pty-reader") {
    runCodexSelfUpdatePTYReader()
}
if CommandLine.arguments.contains("--codex-selfupdate-pty-fixture") {
    runCodexSelfUpdatePTYFixture()
}
if CommandLine.arguments.contains("--codex-resume-pty-fixture") {
    runCodexResumePTYFixture()
}
if CommandLine.arguments.contains("--codex-image-pty-fixture") {
    runCodexImagePTYFixture()
}
// The stand-in codex of codexImagePTYFixture: a copy of this binary named `codex`.
if CommandLine.arguments.contains("--codex-image-stub-idle") {
    while true { pause() }
}
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--version",
   URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "codex" {
    print("codex-cli 0.174.2")
    exit(0)
}

func legacySupervisorFixture() -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = ["--legacy-presence-fixture"]
    try! process.run()
    return process
}

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print("\(condition ? "PASS" : "FAIL"): \(name)")
    if !condition { failures += 1 }
}

/// A pid THIS MACHINE IS NOT RUNNING, asked rather than assumed, for the fixtures whose subject is
/// what becomes of a DEAD supervisor's state: the sweeps reap a dead pid's documents and keep a live
/// one's, and `supervisorAlive` counts EPERM as alive too, so a fixture pid the machine happens to
/// be using reads as "kept" and the check fails for a reason that has nothing to do with the code.
/// The hard-coded one was 4242, squarely inside the range pids are handed out from, and a full
/// parallel run of these suites churns through hundreds of them: one failure in the commit gate
/// (2026-09-02), green every time the suite ran on its own.
///
/// The answer is always five digits, so it stays clear of the small literal pids the suites use as
/// distinct fixtures beside it (9999 and below). `?? 99_999` is a last resort rather than an answer:
/// a caller whose subject IS the pid being dead anchors it with its own liveness check.
func deadFixturePid() -> pid_t {
    pid_t((30_000 ... 99_999).first { !supervisorAlive(pid_t($0)) } ?? 99_999)
}

let launch = Date(timeIntervalSince1970: 1_800_000_000)
/// What the degradation movers are handed when nothing else owns the gap (the residual cause), and
/// when a capacity fallback does: the two readings the movers' old `driftActive`/`overloadActive`
/// flags stood for in the older suites.
let moversFree = ModelGapAttribution(declared: "sonnet", declaredSource: .app, executing: "sonnet",
                                     observed: nil, cause: .unexplained(quotaEvidence: true),
                                     owner: .degradationMovers)
let capacityGap = ModelGapAttribution(declared: "sonnet", declaredSource: .app, executing: "sonnet",
                                      observed: nil,
                                      cause: .capacity(eventKey: "fixture", at: launch),
                                      owner: .overloadRevert)
/// `adoptNativeModelChoice` as the tick calls it: the gap is the attribution of this ledger and this
/// watcher (what `tickModelGap` builds), so the cells that drive the adoption by watcher keep doing so.
@discardableResult
func adoptNativeModelChoice(state: inout SessionModelState, follow: inout FollowState,
                            watcher: TranscriptWatcher, primaryModel: String?, launchArgs: [String],
                            now: Date = Date(), log: URL = handoffLog) -> Bool {
    let gap = attributeModelGap(declared: primaryModel, source: .app, executing: primaryModel,
                                facts: ModelGapFacts(watcher: watcher, driftActive: false),
                                ledger: state.gap, quotaEvidence: { false }, now: now)
    return adoptNativeModelChoice(state: &state, follow: &follow, watcher: watcher, gap: gap,
                                  primaryModel: primaryModel, launchArgs: launchArgs, now: now, log: log)
}
let iso = ISO8601DateFormatter()
func stamp(_ offset: TimeInterval) -> String { iso.string(from: launch.addingTimeInterval(offset)) }

/// Where every audit line this suite provokes is sent. The supervisor's own default is
/// `~/.tally/handoff.log`, the USER's history, and a run that reached a logging path wrote invented
/// records straight into it (62 `model-pin=adopted` lines and 7 fork reports before this existed,
/// 2026-08-07). Same discipline as every other home-directory file the suites touch: injected,
/// under a per-run temporary path, and asserted at the end (`runAuditSinkChecks`).
let testAuditLog = FileManager.default.temporaryDirectory
    .appendingPathComponent("tally-audit-test-\(UUID().uuidString).log")

/// One scratch parent per run, removed at exit (B-5109). Every fixture directory below is created
/// under it: the nightly run used to leave about 13k of them in the temporary directory, none removed.
/// `atexit` rather than `defer`, because the suite ends in `exit(...)`, which skips `defer`.
let testScratchRoot: URL = {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-supervisor-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    atexit { try? FileManager.default.removeItem(at: testScratchRoot) }
    return root
}()

/// The transcript name this suite's logging fixtures run under, unique per RUN.
///
/// It used to be `session`, and the marker asserted against was a model pair - both of which a real
/// conversation can legitimately produce, so the check could go red on an honest log and, worse,
/// could not see a leak that happened to carry neither string (review, 2026-08-07).
///
/// THE ENTROPY HAS TO LAND IN THE CHARACTERS THAT ARE RECORDED. A log line carries
/// `String(sessionID.prefix(8))` and nothing more, so a sentinel built as `tf<pid>x<clock>` spent
/// all eight on the constant and the pid - two runs minutes apart, or a reused pid meeting a
/// leftover line, produced the same marker and the check could go red on a leak that was not this
/// run's (review, 2026-08-07). So the random part comes FIRST and is sized to fill what survives:
/// two letters of provenance, then six base-36 digits drawn from a range that cannot be shorter.
///
/// `tf` also keeps it out of the space of real ids: a Claude Code transcript is named for a UUID,
/// whose characters are hex, and `t` is not one of them.
func makeFixtureSessionID() -> String {
    // 36^5 ..< 36^6: every draw is exactly six base-36 digits, so none of them is padded away.
    "tf" + String(UInt64.random(in: 60_466_176 ..< 2_176_782_336), radix: 36)
}

let testFixtureSessionID = makeFixtureSessionID()

/// The 8 characters of it that reach a log line, which is what the assertions grep for.
let testAuditFixtureMarker = "session=\(testFixtureSessionID.prefix(8))"

/// What every fixture in every suite writes into a `session=` field, this run's and any other's.
/// Broader than the sentinel on purpose: the sentinel says "THIS run leaked", these say "a test
/// leaked", and the added-line check below wants both answers.
let testFixtureSessionShapes = ["session=tf", "session=session ", "session=parent "]

/// The user's own audit log, asked about rather than written to.
let realAuditLog = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/handoff.log")

/// How long it was BEFORE anything in this suite ran, so the end can read exactly what was appended
/// while the suite was running.
///
/// WHY NOT "THE FILE IS UNCHANGED", which is what this used to assert. That file is SHARED: on this
/// machine a real supervisor is always resident, and a handoff, a drift episode or a reload during
/// the twenty seconds the suite takes appends a legitimate line to it. The assertion was therefore
/// not a fact about the suite at all - it was a fact about whether the user happened to switch
/// accounts while it ran (review, 2026-08-07). No amount of care makes it obtainable: the property
/// "nobody else wrote here" cannot be established by the process that is not the only writer.
///
/// So the judgement is narrowed to what IS about this suite - were any of the lines added while it
/// ran written BY it - and the general "no path leaks anywhere" guarantee moves to where it can
/// actually be enforced: `appendHandoffLine` has no default sink, so the compiler requires every
/// call site to name one, and the source scans in the fork and safeguard checks pin the paths that
/// must not reach a terminal or a shared file at all.
let realAuditOffset: UInt64 = {
    (try? FileHandle(forReadingFrom: realAuditLog).seekToEnd()) ?? 0
}()

/// The lines appended to a log since `offset`, or nil when the file cannot be read from there (it
/// was rotated or truncated under us, which is not a leak and must not read as one).
func auditLinesAdded(to log: URL, since offset: UInt64) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: log) else { return offset == 0 ? "" : nil }
    defer { try? handle.close() }
    guard let end = try? handle.seekToEnd(), end >= offset else { return nil }
    try? handle.seek(toOffset: offset)
    return String(data: handle.readDataToEndOfFile(), encoding: .utf8)
}

/// Whether the lines a run added to a shared log are all somebody else's. Pure, so the two cases
/// that matter - a real supervisor writing while the suite runs, and the suite writing at all - can
/// both be asserted without either one having to actually happen.
func auditAdditionsAreClean(_ added: String, sentinel: String) -> Bool {
    !added.contains(sentinel) && !testFixtureSessionShapes.contains { added.contains($0) }
}

/// `sink` is set BEFORE the scan, which is the only order that works for a fixture whose scan
/// itself writes an audit line (the anchor canary): assigning it afterwards leaves that line in the
/// user's own log, which is what `runAuditSinkChecks` then catches.
func watcherAfterScanning(_ lines: [String], sink: URL? = nil, witnessed: Bool = false) -> TranscriptWatcher {
    let dir = testScratchRoot
        .appendingPathComponent("tally-watcher-test-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("\(testFixtureSessionID).jsonl")
    try! lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    // `witnessed`: the launch named this file, which is what lets the scan act on a cap line in it
    // (identity.rs `cap`); an unwitnessed one is the mtime guess a bare `claude` starts on.
    var watcher = TranscriptWatcher(projectDir: dir, file: file, since: launch,
                                    resumeID: witnessed ? testFixtureSessionID : nil)
    if let sink { watcher.auditLog = sink }
    _ = watcher.sawCapHit()
    return watcher
}

func watcherLocating(resumeID: String?, files: [String: TimeInterval]) -> TranscriptWatcher {
    let dir = testScratchRoot
        .appendingPathComponent("tally-locate-test-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for (name, offset) in files {
        let url = dir.appendingPathComponent(name)
        try! "{}".write(to: url, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes(
            [.modificationDate: launch.addingTimeInterval(offset)], ofItemAtPath: url.path)
    }
    var watcher = TranscriptWatcher(projectDir: dir, since: launch, resumeID: resumeID)
    watcher.locateFile()
    return watcher
}

func flagLine(_ offset: TimeInterval, uuid: String = "u-trigger", sidechain: Bool = false,
              from: String = "claude-fable-5", to: String = "claude-opus-4-8",
              category: String = "cyber") -> String {
    #"{"type":"system","subtype":"model_refusal_fallback","level":"warning","trigger":"refusal","direction":"retry","originalModel":"\#(from)","fallbackModel":"\#(to)","apiRefusalCategory":"\#(category)","refusedUserMessageUuid":"\#(uuid)","timestamp":"\#(stamp(offset))","isSidechain":\#(sidechain)}"#
}

func userLine(_ offset: TimeInterval, uuid: String, text: String, sidechain: Bool = false) -> String {
    #"{"parentUuid":"p-\#(uuid)","type":"user","uuid":"\#(uuid)","isSidechain":\#(sidechain),"timestamp":"\#(stamp(offset))","message":{"role":"user","content":"\#(text)"}}"#
}


func scanForCap(_ lines: [String]) -> (hit: Bool, watcher: TranscriptWatcher) {
    let dir = testScratchRoot
        .appendingPathComponent("tally-excl-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("session.jsonl")
    try! lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    var w = TranscriptWatcher(projectDir: dir, file: file, since: launch, resumeID: "session")
    return (w.sawCapHit(), w)
}


/// The CJK characters that MAY appear in a shipped source file, per file and verbatim.
///
/// Exact rather than by directory, because the point is that each one was looked at: a directory
/// exemption would have swallowed the next accident silently, and this check exists because exactly
/// that happened - a batch of review notes in Chinese reached production comments and a whole
/// package of self-checks did not see them (2026-08-07).
///
/// Two kinds, and both are deliberate. `SettingsView` names languages in their own script, which is
/// what a language picker is for. The rest quote something: an incident's terminal noise, a
/// requirement, a line of NORTH_STAR. They are grandfathered, not endorsed - prose in a shipped
/// comment should be English, and the four quoting ones are worth a pass of their own.
let cjkAllowances: [String: [String]] = [
    "TallyCLI/LaunchFlags.swift": ["tj3裡"],
    "Tally/Core/AppLocale.swift": ["預設當地 locale"],
    "Tally/Providers/Claude/ClaudeProvider.swift": ["不在範圍"],
    "Tally/Providers/ProviderModels.swift": ["預設顯示最高級模型"],
    // The language picker's own option names, which stay in their own language by definition.
    // They moved here with the Display pane when SettingsView.swift reached the 500-line cap.
    "Tally/Views/SettingsDisplayPane.swift": ["繁體中文", "简体中文", "日本語", "한국어"],
    "Tally/Views/TokenActivityHeatmapView.swift": ["週一"],
]

/// Whether a string carries a Han, kana or Hangul character.
func carriesCJK(_ text: String) -> Bool {
    text.unicodeScalars.contains { scalar in
        (0x3040 ... 0x30FF).contains(scalar.value)       // kana
            || (0x3400 ... 0x4DBF).contains(scalar.value)   // Han, extension A
            || (0x4E00 ... 0x9FFF).contains(scalar.value)   // Han
            || (0xAC00 ... 0xD7AF).contains(scalar.value)   // Hangul
    }
}

/// EVERY SHIPPED SOURCE FILE IS ENGLISH, asserted rather than remembered.
///
/// The rule is the repo's (AGENTS.md: everything that enters git is English), and it was broken by
/// the one thing a personal checklist cannot catch - the language of the conversation the work was
/// briefed in leaking into the comments written during it. A commit message claimed a scan had been
/// added to the closing checks; what had actually been added was an intention. This is the scan.
///
/// Sources only: `.xcstrings` catalogues are translations by definition, and the tests keep fixtures
/// of real terminal noise that must stay byte-for-byte what the incident produced.
func runLanguageChecks() {
    var scanned = 0
    var offenders: [String] = []
    for root in ["TallyCLI", "Tally"] {
        guard let walk = FileManager.default.enumerator(atPath: root) else { continue }
        for case let name as String in walk where name.hasSuffix(".swift") {
            let path = "\(root)/\(name)"
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            scanned += 1
            let allowed = cjkAllowances[path] ?? []
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false)
                .enumerated() {
                var rest = String(line)
                for allowance in allowed { rest = rest.replacingOccurrences(of: allowance, with: "") }
                if carriesCJK(rest) { offenders.append("\(path):\(number + 1)") }
            }
        }
    }
    // The corpus itself is asserted: a scan that walked nothing would otherwise pass loudest of all.
    check("the language scan reads the whole shipped source tree", scanned > 60)
    check("and every shipped source file is written in English",
          offenders.isEmpty || {
              print("   CJK outside the allowances: \(offenders.joined(separator: ", "))")
              return false
          }())
    // The allowances are exact, so one that stops being needed has to be noticed rather than left
    // to rot: every file named here still has to carry the text it is excused for.
    let stale = cjkAllowances.filter { path, allowances in
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return true }
        return !allowances.allSatisfy { text.contains($0) }
    }
    check("and no allowance outlives the line it was written for",
          stale.isEmpty || {
              print("   stale allowances: \(stale.keys.joined(separator: ", "))")
              return false
          }())
    // AppLocale.bundle resolves an lproj once per language, not on every L() (main-thread app
    // hangs, 2026-09-29). This harness ships no lproj, so every lookup lands on the main bundle and
    // the cache is asserted in source; the flip only exercises the replacement path under the lock.
    let locale = (try? String(contentsOfFile: "Tally/Core/AppLocale.swift", encoding: .utf8)) ?? ""
    let saved = UserDefaults.standard.string(forKey: AppLocale.overrideKey)
    UserDefaults.standard.set("en", forKey: AppLocale.overrideKey)
    let first = AppLocale.bundle, again = AppLocale.bundle
    UserDefaults.standard.set("ja", forKey: AppLocale.overrideKey)
    _ = AppLocale.bundle
    let cacheKey = locale.contains("cached.identifier == identifier { return cached.bundle }")
    if let saved { UserDefaults.standard.set(saved, forKey: AppLocale.overrideKey) }
    else { UserDefaults.standard.removeObject(forKey: AppLocale.overrideKey) }
    check("the locale bundle is looked up once per language and reused until the language changes",
          first === again && cacheKey)
    // The identifier is cached too (TALLY-1R, 2026-10-10: the hang moved into the preferences read
    // once the lookup was cached). A CFPreferences write posts no defaults notification, so only a
    // getter that skips the preferences read still answers "en" after it; a defaults write, as the
    // Settings picker makes, must land at once.
    UserDefaults.standard.set("en", forKey: AppLocale.overrideKey)
    _ = AppLocale.bundle
    CFPreferencesSetAppValue(AppLocale.overrideKey as CFString, "ko" as CFString,
                             kCFPreferencesCurrentApplication)
    let cachedRead = AppLocale.identifier
    UserDefaults.standard.set("ja", forKey: AppLocale.overrideKey)
    let switched = AppLocale.identifier
    if let saved { UserDefaults.standard.set(saved, forKey: AppLocale.overrideKey) }
    else { UserDefaults.standard.removeObject(forKey: AppLocale.overrideKey) }
    check("L() reads the language from memory, not from preferences, and a switch still lands at once",
          cachedRead == "en" && switched == "ja")
}

/// THE SUITE'S OWN FOOTPRINT, asserted last because it is about everything above it: a test that
/// reaches a code path which logs must write into its injected sink and nowhere else. Read from
/// disk rather than trusted, because the failure this closes was invisible for exactly as long as
/// nobody looked at the file.
func runAuditSinkChecks() {
    let written = (try? String(contentsOf: testAuditLog, encoding: .utf8)) ?? ""
    check("the suite's audit lines land in its own sink",
          written.contains(testAuditFixtureMarker) && written.contains("model-pin=adopted"))
    check("…and the fork report with them", written.contains("fork=ambiguous"))
    // THE PRIMARY JUDGEMENT: of the lines the user's own log gained while this suite ran, none was
    // written by it. Narrower than "it gained nothing" for a reason that cannot be engineered away
    // (see `realAuditOffset`): a resident supervisor shares that file and appends to it legitimately
    // while the suite runs.
    let added = auditLinesAdded(to: realAuditLog, since: realAuditOffset)
    check("the user's own audit log gained nothing this suite wrote",
          added.map { auditAdditionsAreClean($0, sentinel: testAuditFixtureMarker) } ?? true)
    // …and the two halves of that judgement, on synthetic input, so both are asserted whether or not
    // either happened during this run. A real handoff landing mid-run must pass;
    let concurrent = "2026-08-07T05:00:00Z session=9f2a1c04 pid=4242 Claude->Claude 2 "
        + "reason=manual-switch cwd=/Users/x/work\n"
    check("a real supervisor writing while the suite runs is not a leak",
          auditAdditionsAreClean(concurrent, sentinel: testAuditFixtureMarker))
    // …and anything this run wrote must not, whichever fixture wrote it.
    check("a line from this run's fixtures is",
          !auditAdditionsAreClean(concurrent + "… \(testAuditFixtureMarker) model-pin=adopted\n",
                                  sentinel: testAuditFixtureMarker))
    check("…as is one from a fixture that predates this run's naming",
          !auditAdditionsAreClean("2026-08-04T06:07:12Z session=session safeguard-restore=queued\n",
                                  sentinel: testAuditFixtureMarker))

    // THE SENTINEL ITSELF has to be new every run, and new in the eight characters a log line keeps:
    // everything past `prefix(8)` is thrown away by the writer, so entropy spent there is not spent
    // at all (review, 2026-08-07). Thirty-two draws rather than two: a composition whose variable
    // part is one character over would pass a pair often enough to look fine.
    let drawn = Set((0 ..< 32).map { _ in String(makeFixtureSessionID().prefix(8)) })
    check("every sentinel differs in the characters a log line actually records", drawn.count == 32)
    check("…and is eight characters long, so none of it is thrown away",
          testFixtureSessionID.count >= 8)
    try? FileManager.default.removeItem(at: testAuditLog)
}

// TALLY_SUPERVISOR_ONLY=Name[,Name] runs only those groups (names below, original function name minus
// run/Checks), in this order; unset or empty runs all of them. A partial run ends with `PARTIAL RUN`.
// Groups that read state an earlier group leaves behind and so fail alone (each group run alone, 2026-12-12): AuditSink.
let supervisorGroups: [(name: String, run: () -> Void)] = [
    ("SupervisorMain", { runSupervisorMainChecks() }),
    ("NativeModel", { runNativeModelChecks() }),
    ("NativeModelEffort", { runNativeModelEffortChecks() }),
    ("MenuClaim", { runMenuClaimChecks() }),
    ("OverloadRevert", { runOverloadRevertChecks() }),
    ("OverloadReplay", { runOverloadReplayChecks() }),
    ("ModelGap", { runModelGapChecks() }),
    ("DeclaredModel", { runDeclaredModelChecks() }),
    ("MCPPicker", { runMCPPickerChecks() }),
    ("AccountWindow", { runAccountWindowChecks() }),
    ("Picker", { runPickerChecks() }),
    ("PickGrace", { runPickGraceChecks() }),
    ("PickClaim", { runPickClaimChecks() }),
    ("PickHeight", { runPickHeightChecks() }),
    ("PickPalette", { runPickPaletteChecks() }),
    ("PickRow", { runPickRowChecks() }),
    ("PickCircle", { runPickCircleChecks() }),
    ("PickSurface", { runPickSurfaceChecks() }),
    ("PickModifier", { runPickModifierChecks() }),
    ("TallyPrompt", { runTallyPromptChecks() }),
    ("Backstop", { runBackstopChecks() }),
    ("Language", { runLanguageChecks() }),
    ("AuditSink", { runAuditSinkChecks() }),
    ("SessionState", { runSessionStateChecks() }),
    ("IdleSleepC", { runIdleSleepCChecks() }),
    ("LaunchRecord", { runLaunchRecordChecks() }),
    ("Reassert", { runReassertChecks() }),
    ("PinHeldValue", { runPinHeldValueChecks() }),
    ("PinConverge", { runPinConvergeChecks() }),
    ("PinTerminal", { runPinTerminalChecks() }),
    ("LoginSignal", { runLoginSignalChecks() }),
    ("LoginRenewal", { runLoginRenewalChecks() }),
    ("SupervisorFreshness", { runSupervisorFreshnessChecks() }),
    ("TerminalJump", { runTerminalJumpChecks() }),
    ("SessionBoardOrder", { runSessionBoardOrderChecks() }),
    ("ProcessTree", { runProcessTreeChecks() }),
    ("ProcessTreeLine", { runProcessTreeLineChecks() }),
    ("ProcessTreeCensus", { runProcessTreeCensusChecks() }),
    ("SessionGroup", { runSessionGroupChecks() }),
    ("MachineLoad", { runMachineLoadChecks() }),
    // The same rollup as the board now draws it: cards rather than a section above them
    // (ghostboardchecks.swift).
    ("GhostBoard", { runGhostBoardChecks() }),
    // The one suite here that drives a @MainActor store rather than a pure rule: the project rollup's
    // state BETWEEN two ticks is the half no pure function can hold (projectloadchecks.swift).
    ("ProjectLoad", { MainActor.assumeIsolated { runProjectLoadChecks() } }),
    // The same, one question further on: what the rollup finds, and whether it should still be running
    // (orphanchecks.swift). Drives a store too, for the same reason - a kill is a thing that happens
    // BETWEEN two rounds - and nothing in it touches a real process.
    ("Orphan", { MainActor.assumeIsolated { runOrphanChecks() } }),
    ("Footprint", { runFootprintChecks() }),
    ("FootprintPaint", { MainActor.assumeIsolated { runFootprintPaintChecks() } }),
    ("FootprintAlert", { runFootprintAlertChecks() }),
    ("FootprintTrend", { runFootprintTrendChecks() }),
    ("SessionCardEdge", { runSessionCardEdgeChecks() }),
    ("SessionTable", { runSessionTableChecks() }),
    ("AgentRoster", { runAgentRosterChecks() }),
    ("TurnEnd", { runTurnEndChecks() }),
    ("SteeringOff", { runSteeringOffChecks() }),
    ("TurnBoundary", { runTurnBoundaryChecks() }),
    ("WallForecast", { runWallForecastChecks() }),
    ("AutomaticInput", { runAutomaticInputChecks() }),
    ("Drought", { runDroughtChecks() }),
    ("PinPriority", { runPinPriorityChecks() }),
    ("CapResume", { runCapResumeChecks() }),
    ("CapReady", { runCapReadyChecks() }),
    ("CapResumeCarry", { runCapResumeCarryChecks() }),
    ("SelfSwitchResume", { runSelfSwitchResumeChecks() }),
    ("RestartWake", { runRestartWakeChecks() }),
    ("CapHandoffRunway", { runCapHandoffRunwayChecks() }),
    ("SelfUpdateBackground", { runSelfUpdateBackgroundChecks() }),
    ("SelfUpdatePacing", { runSelfUpdatePacingChecks() }),
    ("CapLimitReset", { runCapLimitResetChecks() }),
    ("SessionInput", { runSessionInputChecks() }),
    ("SessionSend", { runSessionSendChecks() }),
    ("SessionSendWait", { autoreleasepool { runSessionSendWaitChecks() } }),   // the Codex lookup spawns helpers whose pipes only a pool frees (fdleakchecks.swift counts pipes)
    ("SessionSendPhase", { autoreleasepool { runSessionSendPhaseChecks() } }),
    ("SessionProject", { runSessionProjectChecks() }),
    ("SendAddress", { runSendAddressChecks() }),
    ("TargetRefusal", { runTargetRefusalChecks() }),
    ("ControlRefusal", { runControlRefusalChecks() }),
    ("LineVerdict", { runLineVerdictChecks() }),
    ("ExactSend", { runExactSendChecks() }),
    ("ExactSendRace", { runExactSendRaceChecks() }),
    ("WritePermit", { runWritePermitChecks() }),
    ("InterruptServe", { runInterruptServeChecks() }),
    ("CodexInterruptServe", { runCodexInterruptServeChecks() }),
    ("TerminalHost", { runTerminalHostChecks() }),
    ("SessionSendVerb", { runSessionSendVerbChecks() }),
    ("SessionList", { runSessionListChecks() }),
    ("SessionStartRoster", { runSessionStartRosterChecks() }),
    ("SessionClear", { runSessionClearChecks() }),
    ("SessionModel", { runSessionModelChecks() }),
    ("SessionModelTmux", { runSessionModelTmuxChecks() }),
    ("SessionModelWait", { runSessionModelWaitChecks() }),
    ("SessionModelReceipt", { runSessionModelReceiptChecks() }),
    ("SessionModelRecord", { runSessionModelRecordChecks() }),
    ("ProviderReopen", { runProviderReopenChecks() }),
    ("CodexHandoff", { runCodexHandoffChecks() }),
    ("CodexSelfUpdate", { runCodexSelfUpdateChecks() }),
    ("CodexSelfUpdateEvidence", { runCodexSelfUpdateEvidenceChecks() }),
    ("CodexWall", { runCodexWallChecks() }),
    ("DraftStash", { runDraftStashChecks() }),
    ("QuotaKnock", { runQuotaKnockChecks() }),
    ("DialogGate", { runDialogGateChecks() }),
    ("DialogGateReading", { runDialogGateReadingChecks() }),
    ("ScreenMenu", { runScreenMenuChecks() }),
    ("OwnerDialog", { runOwnerDialogChecks() }),
    ("OwnerCopy", {
#if TALLY_OWNER_DIFF
        OwnerDiff.scope = "other"
#endif
        runOwnerCopyChecks()
    }),
    ("OwnerProof", {
#if TALLY_OWNER_DIFF
        OwnerDiff.scope = "proof.static"
#endif
        runOwnerProofChecks()
    }),
    ("OwnerCopyReplay", {
#if TALLY_OWNER_DIFF
        OwnerDiff.scope = "other"
#endif
        runOwnerCopyReplayChecks()
    }),
    ("OwnerCopyAddress", { runOwnerCopyAddressChecks() }),
    ("OwnerFirstLaunch", { runOwnerFirstLaunchChecks() }),
    ("OwnerCopyDefault", { runOwnerCopyDefaultChecks() }),
    ("ReserveMover", { runReserveMoverChecks() }),
    ("KnockChannel", { runKnockChannelChecks() }),
    ("KnockHook", { runKnockHookChecks() }),
    ("WaitTracker", { runWaitTrackerChecks() }),
    ("WaitAnswer", { runWaitAnswerChecks() }),
    ("WaitSpool", { runWaitSpoolChecks() }),
    ("CoalescingGate", { runCoalescingGateChecks() }),
    ("TaskListPin", { runTaskListPinChecks() }),
    ("FDLeak", { runFDLeakChecks() }),
    ("CodexPump", { runCodexPumpChecks() }),
    ("SupervisorDeathReport", { runSupervisorDeathReportChecks() }),
    // Every notification opens with the event's clock time (Tally/Core/SystemAlert.swift).
    ("SystemAlertStamp", {
        let alertAt = Date(timeIntervalSince1970: 23 * 3_600 + 59 * 60)
        check("an alert body opens with the event's clock time",
              SystemAlert.stampedBody("CPU 100%", at: alertAt).hasPrefix(AppLocale.shortTime(alertAt))
                  && SystemAlert.stampedBody("CPU 100%", at: alertAt).hasSuffix("CPU 100%"))
        check("and the one delivery path stamps every body before asking for authorization",
              ((try? String(contentsOfFile: "Tally/Core/SystemAlert.swift", encoding: .utf8)) ?? "")
                  .components(separatedBy: "requestAuthorization").first?
                  .contains("let body = stampedBody(body, at: at)") == true)
    }),
    ("WindowStatus", { runWindowStatusChecks() }),
    ("IdleSleep", { runIdleSleepChecks() }),
    // LAST, because it registers the capture flag in this process's defaults and everything after it
    // would then be running in demo mode (`demoboardchecks.swift` says so at its own head).
    ("CodexTerminalReply", { runCodexTerminalReplyChecks() }),
    ("CodexInput", { runCodexInputChecks() }),
    ("CodexWindowState", { runCodexWindowStateChecks() }),
    ("SessionPanel", { MainActor.assumeIsolated { runSessionPanelChecks() } }),
    ("DemoSessionBoard", { runDemoSessionBoardChecks() }),
    ("OwnerParity", { runOwnerParityChecks() }),
]

let onlyGroups = (ProcessInfo.processInfo.environment["TALLY_SUPERVISOR_ONLY"] ?? "")
    .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
let unknownGroups = onlyGroups.filter { wanted in !supervisorGroups.contains { $0.name == wanted } }
if !unknownGroups.isEmpty {
    print("unknown group(s) in TALLY_SUPERVISOR_ONLY: \(unknownGroups.joined(separator: ", "))")
    print("known groups: \(supervisorGroups.map { $0.name }.joined(separator: ", "))")
    exit(2)
}
var groupsRun = 0
for group in supervisorGroups where onlyGroups.isEmpty || onlyGroups.contains(group.name) {
    group.run()
    groupsRun += 1
}
if !onlyGroups.isEmpty {
    print("PARTIAL RUN: ran \(groupsRun) of \(supervisorGroups.count) groups, skipped \(supervisorGroups.count - groupsRun)")
}

exit(failures == 0 ? 0 : 1)
