import Foundation

// ONE RULE, TWO EXITS: a conversation only ever moves FORWARD, and neither the scan nor a request may
// bind the watcher to a transcript written no later than the one it is already on.
//
// Split from requesttranscriptchecks.swift for file size, the way switchrequestchecks.swift is split
// from switchchecks.swift; the fixtures it leans on (`switchAccount`, `ForkFixture`) are shared from
// there and from forkchecks.swift.
//
// THE REGRESSION THIS FILE EXISTS FOR (cross-model review of 7d871a6, reproduced). The scan has
// always refused a candidate written no later than the file it is bound to, and says why: the
// process writes to exactly one transcript, so everything it left behind stopped growing. The
// request path did not, and one tick runs BOTH stations against BOTH request files:
//
//   /clear -> first, `/tally-model` (hook, no turn) -> model request names `first`
//   /clear -> second, `/tally-account` (hook, no turn) -> switch request names `second`
//
// The account station runs first and adopted `second`; the model station then dragged the watcher
// back to `first`, the execution point's forced scan saw `second` unresolved and newer, and the whole
// tick stood down. Nothing is consumed on a stand-down, so the next tick repeated it: two commands
// that never happen, for ever - the very symptom the request field was added to fix, reached through
// a different door.

func runRequestForwardChecks() {
    let onA = switchAccount("A")
    let toB = switchAccount("B", label: "Claude 2")
    var fleetPolicy = LaunchPolicy()
    fleetPolicy.mode = "auto"
    var fleetDefault = LaunchPolicy()
    fleetDefault.model = "fable"
    fleetDefault.effort = "high"
    let launched = ["--model", "fable", "--effort", "high"]
    let tickDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-request-forward-\(UUID().uuidString)")

    /// A session that has cleared TWICE with a hook-answered command after each: bound to the file
    /// both clears left behind, with two unresolvable candidates newer than it.
    func twiceCleared(_ label: String) -> (fixture: ForkFixture, watcher: TranscriptWatcher) {
        let fixture = ForkFixture(label)
        fixture.write("parent.jsonl", ["{}"], born: -3600, wrote: -580)
        fixture.write("first.jsonl", fixture.clearedLines(own: "first"), born: 30, wrote: 100)
        fixture.write("second.jsonl", fixture.clearedLines(own: "second"), born: 40, wrote: 200)
        return (fixture, fixture.watcher(pinnedTo: "parent"))
    }

    var (_, twice) = twiceCleared("monotonic")
    check("the newer of two clears is adopted",
          adoptRequestedTranscript("second", watcher: &twice, sessionKey: "4242"))
    check("and the older one is then refused, whoever names it",
          !adoptRequestedTranscript("first", watcher: &twice, sessionKey: "4242"))
    check("…so the watcher stays on the conversation that is still being written",
          twice.file?.lastPathComponent == "second.jsonl" && twice.resumeID == "second")
    // The rule is "newer than what is BOUND", not "the newest in the directory", which is the same
    // shape the scan has: a request naming a superseded clear still moves the watcher forward, and
    // the hold then keeps that from being acted on until the newest one resolves (asserted below).
    var (_, superseded) = twiceCleared("superseded")
    check("a superseded clear is still forward motion from the file before it",
          adoptRequestedTranscript("first", watcher: &superseded, sessionKey: "4242"))
    // A TIE IS NOT FORWARD MOTION, which is where the comparison being strict is decided. The scan
    // refuses to order two candidates written at the same moment and keeps its pin rather than
    // guessing (`forkAmbiguityWarned`, TranscriptFork.swift), because guessing is what orphaned the
    // turns in the first place; one measure, one boundary.
    let tied = ForkFixture("request-tied")
    tied.write("parent.jsonl", ["{}"], born: -3600, wrote: -580)
    tied.write("tie.jsonl", tied.clearedLines(own: "tie"), born: 30, wrote: 100)
    let tieMoment = Date().addingTimeInterval(-300)
    for name in ["parent.jsonl", "tie.jsonl"] {
        try! FileManager.default.setAttributes(
            [.modificationDate: tieMoment],
            ofItemAtPath: tied.dir.appendingPathComponent(name).path)
    }
    var tiedWatcher = tied.watcher(pinnedTo: "parent")
    tiedWatcher.locateFile()
    check("a candidate written at the same moment as the bound file is not forward motion",
          !adoptRequestedTranscript("tie", watcher: &tiedWatcher, sessionKey: "4242"))
    check("…so the watcher keeps the file it can still order itself against",
          tiedWatcher.file?.lastPathComponent == "parent.jsonl")
    // A BOUND FILE THAT HAS VANISHED orders nothing, and refusing to move on that would strand the
    // session on a path that no longer exists: a missing file reads as QUIET (`isBoundFileQuiet`
    // returns true when it cannot stat one), so the next relaunch would resume an id with nothing
    // behind it. The scan answers the same way from the same expression - an unreadable mtime is
    // `.distantPast`, so everything is forward of it - and this is the half of that parity a
    // conservative-looking `guard let` would quietly break.
    let vanished = ForkFixture("request-vanished-bound")
    vanished.write("parent.jsonl", ["{}"], born: -3600, wrote: -580)
    vanished.write("live.jsonl", vanished.clearedLines(own: "live"), born: 30, wrote: 100)
    var vanishedWatcher = vanished.watcher(pinnedTo: "parent")
    vanishedWatcher.locateFile()
    try! FileManager.default.removeItem(at: vanished.dir.appendingPathComponent("parent.jsonl"))
    check("a bound file that has vanished does not block the move",
          adoptRequestedTranscript("live", watcher: &vanishedWatcher, sessionKey: "4242"))
    check("…so the watcher lands on the conversation that is actually there",
          vanishedWatcher.file?.lastPathComponent == "live.jsonl")

    // MARK: - Forward FROM WHERE: an opening guess is not a time axis

    // The monotonic argument rests on the bound file being one THIS child wrote, and a first binding
    // does not always meet that. `bindFile` says so itself: with no id to resume it takes the newest
    // transcript in the directory, which "would otherwise pick the wrong file when the directory
    // holds a second session". Two fresh sessions in one project directory, the other one mid-turn,
    // and this watcher opens on somebody else's conversation - against which OUR file is "older",
    // so the gate refused the very id Claude Code reported and the request went on to be served on
    // the sibling. Resuming a stranger's conversation is worse than the hold this all exists to
    // release (cross-model review of 1382271, reproduced against its parent).

    /// A conversation somebody has actually USED: a prompt, an answer, and the prompt that runs the
    /// command. Every session looks like this within a minute of starting, and no fixture in this
    /// area had the shape - which is exactly how the refusal below survived three rounds of review
    /// with everything green.
    ///
    /// `stamped` picks which of the two ways a transcript can name itself, because the `.sibling`
    /// verdict has two independent halves and each has to be exercised: a file carrying its own
    /// launch id trips "that launch id is not ours", and one carrying none still trips "an assistant
    /// turn this child never took". Both shapes are real (49 of this machine's 367 recent transcripts
    /// hold turns and no `session_id` at all, TranscriptFork.swift).
    func usedConversation(_ fixture: ForkFixture, own: String, stamped: Bool) -> [String] {
        [#"{"type":"user","sessionId":"\#(own)","message":{"role":"user","content":"hello"}}"#,
         stamped ? fixture.marker(own: own, launched: own) : fixture.plainTurn(own: own),
         #"{"type":"user","sessionId":"\#(own)","message":{"role":"user","content":"/tally-account"}}"#]
    }

    /// Two fresh sessions in one project directory, neither resumed, the sibling written last - so
    /// the opening binding lands on the sibling's file. `ours` defaults to the shape a fresh session
    /// has when its first act was a hook-answered command (the command record, no turn at all); the
    /// arms below hand in a conversation that has been used instead.
    func crossedBinding(_ label: String, ours: [String]? = nil)
        -> (fixture: ForkFixture, watcher: TranscriptWatcher) {
        let fixture = ForkFixture(label)
        fixture.write("ours.jsonl", ours ?? fixture.clearedLines(own: "ours"), born: 10, wrote: 100)
        // An older unresolvable file of this session's own, for the arm below: nothing but the
        // monotonicity gate can refuse it, so it says which gate answered.
        fixture.write("earlier.jsonl", fixture.clearedLines(own: "earlier"), born: 5, wrote: 50)
        // Actively being used, which is exactly why it wins a race decided on mtime, and stamping
        // its own launch id the way a real second session does.
        fixture.write("sibling.jsonl", [fixture.marker(own: "sibling", launched: "sibling")],
                      born: 20, wrote: 200)
        var watcher = TranscriptWatcher(projectDir: fixture.dir, since: fixture.launchedAt)
        watcher.auditLog = testAuditLog
        watcher.locateFile()
        check("the opening binding really is the sibling's file (\(label))",
              watcher.file?.lastPathComponent == "sibling.jsonl" && !watcher.boundByEvidence)
        return (fixture, watcher)
    }

    var (_, crossed) = crossedBinding("guessed-origin")
    check("a guessed origin does not get to veto the conversation Claude Code named",
          adoptRequestedTranscript("ours", watcher: &crossed, sessionKey: "4242"))
    check("…so the watcher lands on our own conversation, older mtime and all",
          crossed.file?.lastPathComponent == "ours.jsonl" && crossed.resumeID == "ours")
    check("…and the binding is a fact from here on, so the gate applies again",
          crossed.boundByEvidence)
    // THE ORIGIN IS REPLACED, NOT JUST THE BINDING. The join key is latched from whatever the
    // watcher was bound to, so a guessed binding latches a guessed key - and the sibling's own
    // stamped turn then reads as OUR fork, handing the session straight back on the next scan.
    check("…and no join key is built from the guess, nor from the request (only a witness starts a chain)",
          crossed.launchKey(boundTo: "ours") == nil && crossed.launchID == nil)
    // AND THE GATE CLOSES BEHIND IT. A binding a request corrected is a binding somebody vouched
    // for, so the next request naming something older is refused exactly as it is after any other
    // adoption: starting from a guess cannot reopen the two-station interlock this file opened with.
    // `earlier` is unresolvable, so monotonicity is the only gate that can be answering here.
    check("…so a request naming something older than THAT is refused, interlock guard intact",
          !adoptRequestedTranscript("earlier", watcher: &crossed, sessionKey: "4242"))
    check("…and the watcher is still on our own conversation",
          crossed.file?.lastPathComponent == "ours.jsonl")
    crossed.locateFile(forceForkCheck: true)
    check("so the very next scan does not hand the session back to the sibling",
          crossed.file?.lastPathComponent == "ours.jsonl" && crossed.resumeID == "ours")

    // MARK: - The same guess, on a conversation that has been USED

    // THE THIRD LAYER (codex review of a9cf959). The guessed origin poisons the join key, and the
    // request path asked the file-evidence question with it: our own transcript stamps our real
    // launch id, which is not the marker, and it has answered at least once - so `.sibling` came back
    // on both of its independent halves, the adoption was refused, and the request was served on the
    // stranger's conversation after all. The feature therefore worked only for a session that had
    // never had a turn, WHICH IS THE ONLY SHAPE ANY FIXTURE HERE HAD.
    for stamped in [false, true] {
        let shape = stamped ? "stamping its own launch id" : "with no session_id at all"
        let used = ForkFixture("used-conversation-\(stamped)")
        var watcher = crossedBinding("used-\(stamped)",
                                     ours: usedConversation(used, own: "ours", stamped: stamped)).1
        check("a used conversation is adopted from a guessed origin, \(shape)",
              adoptRequestedTranscript("ours", watcher: &watcher, sessionKey: "4242"))
        check("…so the watcher leaves the stranger it was guessed onto, \(shape)",
              watcher.file?.lastPathComponent == "ours.jsonl" && watcher.resumeID == "ours")
        check("…and the origin it now dates from is ours, with no key built from a request, \(shape)",
              watcher.boundByEvidence && watcher.launchKey(boundTo: "ours") == nil && watcher.launchID == nil)
        watcher.locateFile(forceForkCheck: true)
        check("…and the next scan leaves it there, \(shape)",
              watcher.file?.lastPathComponent == "ours.jsonl")
    }

    // The same thing through a whole tick, on a used conversation: the switch is served on OUR
    // conversation and the relaunch resumes it, rather than continuing a stranger's.
    let usedFixture = ForkFixture("used-conversation-tick")
    var usedWatcher = crossedBinding("used-tick",
                                     ours: usedConversation(usedFixture, own: "ours",
                                                            stamped: true)).1
    let usedDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-used-\(UUID().uuidString)")
    try! writeSwitchRequest(accountID: "B", sessionKey: "4242", transcriptID: "ours",
                            now: Date(timeIntervalSince1970: 1_800_000_000), dir: usedDir)
    var usedMoves = ManualMoveState(sessionKey: "4242", servedEpoch: 100, dir: usedDir)
    var usedPlan: RelaunchPlan?
    var usedRecord: PendingSwitchConsumption?
    var usedPolicy = fleetPolicy
    applyManualMoves(plan: &usedPlan, state: &usedMoves, record: &usedRecord, policy: &usedPolicy,
                     account: onA, providerID: "claude", watcher: &usedWatcher, childAge: 9999,
                     keyboardIdle: { _ in true }, dir: usedDir,
                     request: { readSwitchRequest(sessionKey: $0, dir: usedDir) },
                     accounts: { [onA, toB] }, homeOnDisk: { _, _ in false },
                     quarantineIn: switchQuarantineDir)
    check("a used conversation's move happens too", usedPlan?.target.id == "B")
    check("…and the relaunch continues OUR conversation, not the stranger's",
          relaunchArgs(["--model", "fable"], sessionID: usedWatcher.resumeID, sameAccount: false)
              == ["--resume", "ours", "--model", "fable"])
    try? FileManager.default.removeItem(at: usedDir)

    // AND THE CHECK IS NOT WEAKENED WHERE IT MEANS SOMETHING. With an origin somebody vouched for,
    // a request naming a file full of another conversation's turns is refused exactly as before -
    // that is the arm requesttranscriptchecks.swift holds ("a request naming a conversation with
    // somebody else's turns in it is refused"), and it runs against a resumeID-bound watcher.
    // Restated here as the boundary of this change rather than repeated as an assertion.

    // The whole tick, which is where it matters: the request is served on OUR conversation, and the
    // relaunch it plans resumes ours rather than the stranger's.
    let (_, crossedStart) = crossedBinding("guessed-origin-tick")
    var crossedWatcher = crossedStart
    let crossedDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-crossed-\(UUID().uuidString)")
    try! writeSwitchRequest(accountID: "B", sessionKey: "4242", transcriptID: "ours",
                            now: Date(timeIntervalSince1970: 1_800_000_000), dir: crossedDir)
    var crossedMoves = ManualMoveState(sessionKey: "4242", servedEpoch: 100, dir: crossedDir)
    var crossedPlan: RelaunchPlan?
    var crossedRecord: PendingSwitchConsumption?
    var crossedPolicy = fleetPolicy
    applyManualMoves(plan: &crossedPlan, state: &crossedMoves, record: &crossedRecord,
                     policy: &crossedPolicy, account: onA, providerID: "claude",
                     watcher: &crossedWatcher, childAge: 9999, keyboardIdle: { _ in true },
                     dir: crossedDir,
                     request: { readSwitchRequest(sessionKey: $0, dir: crossedDir) },
                     accounts: { [onA, toB] }, homeOnDisk: { _, _ in false },
                     quarantineIn: switchQuarantineDir)
    check("the move a wrongly-bound session asked for still happens",
          crossedPlan?.target.id == "B")
    check("…on our own conversation rather than the sibling's",
          crossedWatcher.file?.lastPathComponent == "ours.jsonl")
    check("…so the relaunch resumes ours, which is the whole point of the id being carried",
          relaunchArgs(["--model", "fable"], sessionID: crossedWatcher.resumeID, sameAccount: false)
              == ["--resume", "ours", "--model", "fable"])
    crossedWatcher.locateFile(forceForkCheck: true)
    check("…and the execution point's own scan leaves it there",
          crossedWatcher.file?.lastPathComponent == "ours.jsonl"
              && !relaunchHeldByUnresolvedFork(reason: crossedPlan?.reason ?? "switch",
                                               unresolvedFork: crossedWatcher.hasUnresolvedFork))
    try? FileManager.default.removeItem(at: crossedDir)

    // jettoai/tally#30, the whole move: `tally account B` from a shell while the child still shows the
    // `--resume` menu, a sibling window writing in the same directory. The move happens (the same
    // child-age and keyboard gates as ever), and carries NOTHING: no conversation id, no per-
    // conversation pin, no file for the handoff to share - and the child that follows is the menu.
    func pickerTick(_ label: String, named: String?, childAge: TimeInterval = 9999)
        -> (plan: RelaunchPlan?, record: PendingSwitchConsumption?, watcher: TranscriptWatcher) {
        let scene = ForkFixture(label)
        scene.write("sibling.jsonl", [scene.marker(own: "sibling", launched: "sibling")],
                    born: 20, wrote: 200)
        var watcher = TranscriptWatcher(projectDir: scene.dir, since: scene.launchedAt)
        watcher.auditLog = testAuditLog
        watcher.bareResumePicker = true
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tally-picker-tick-\(UUID().uuidString)")
        try! writeSwitchRequest(accountID: "B", sessionKey: "4242", transcriptID: named,
                                now: Date(timeIntervalSince1970: 1_800_000_000), dir: dir)
        var moves = ManualMoveState(sessionKey: "4242", servedEpoch: 100, dir: dir)
        var plan: RelaunchPlan?
        var record: PendingSwitchConsumption?
        var policy = fleetPolicy
        applyManualMoves(plan: &plan, state: &moves, record: &record, policy: &policy,
                         account: onA, providerID: "claude", watcher: &watcher, childAge: childAge,
                         keyboardIdle: { _ in true }, dir: dir,
                         request: { readSwitchRequest(sessionKey: $0, dir: dir) },
                         accounts: { [onA, toB] }, homeOnDisk: { _, _ in false },
                         quarantineIn: switchQuarantineDir)
        try? FileManager.default.removeItem(at: dir)
        return (plan, record, watcher)
    }
    let shellPick = pickerTick("picker-shell", named: nil)
    check("a move asked for from a shell while the picker is open happens",
          shellPick.plan?.target.id == "B" && shellPick.plan?.reason == "switch")
    check("…without keying a pin or a resume by the sibling's newest file (observed, not a key)",
          shellPick.watcher.resumeID == nil && shellPick.watcher.sessionID(for: "pin") == nil
              && shellPick.record?.keeping?.conversation == nil
              && shellPick.record?.sessionPin == "B")
    check("…and the child that follows is the picker, not an empty window",
          relaunchArgs(["--resume", "--model", "sonnet"], sessionID: shellPick.watcher.sessionID(for: "pin"),
                       sameAccount: false) == ["--resume", "--model", "sonnet"])
    let hookPick = pickerTick("picker-hook-ghost", named: "ghost")
    check("a name the watcher could not verify is not a pin key either",
          hookPick.plan?.target.id == "B" && hookPick.record?.keeping?.conversation == nil
              && hookPick.watcher.sessionID(for: "pin") == nil)
    check("a child that launched seconds ago still waits for the ordinary gates",
          pickerTick("picker-young", named: nil, childAge: 1).plan == nil)

    // The order the two stations run in is a RULE rather than an arrangement, and this section's
    // whole-tick fixture below depends on it, so it is read off the source that owns it rather than
    // assumed.
    let directives = (try? String(contentsOfFile: "TallyCLI/SessionDirectives.swift",
                                  encoding: .utf8)) ?? ""
    check("the directives source is readable from the suite", !directives.isEmpty)
    if let accountStation = directives.range(of: "applyManualMoves("),
       let modelStation = directives.range(of: "applySessionModel(") {
        check("the account station really runs before the model station on one tick",
              accountStation.lowerBound < modelStation.lowerBound)
    } else {
        check("both stations were found in the directives source", false)
    }

    // The whole tick, in that order, against real request files so the consumption is real too.
    let (_, live) = twiceCleared("two-clears-one-tick")
    var liveWatcher = live
    // TWO DIRECTORIES, because that is what the product has: both request files are named for the
    // supervisor pid, and only the directory tells a switch from a model change (`switchRequestDir`
    // against `modelRequestDir`). Pointing this fixture at one directory made the second write
    // clobber the first, and the tick under test then had no model request at all - a green-looking
    // way to assert nothing.
    let raceRoot = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-two-clears-\(UUID().uuidString)")
    let raceDir = raceRoot.appendingPathComponent("switch")
    let raceModelDir = raceRoot.appendingPathComponent("model")
    let asked = Date(timeIntervalSince1970: 1_800_000_000)
    try! writeModelRequest(model: "opus", effort: "xhigh", sessionKey: "4242",
                           transcriptID: "first", now: asked, dir: raceModelDir)
    try! writeSwitchRequest(accountID: "B", sessionKey: "4242", transcriptID: "second",
                            now: asked, dir: raceDir)
    var raceMoves = ManualMoveState(sessionKey: "4242", servedEpoch: 100, dir: raceDir)
    var raceModel = SessionModelState(sessionKey: "4242", servedEpoch: 100, dir: raceModelDir)
    var raceFollow = FollowState(launchArgs: ["--model", "fable", "--effort", "high"])

    /// One whole tick of both stations, in the order `applySessionDirectives` runs them.
    func directiveTick() -> (plan: RelaunchPlan?, switchRecord: PendingSwitchConsumption?,
                             modelRecord: PendingModelConsumption?) {
        var plan: RelaunchPlan?
        var switchRecord: PendingSwitchConsumption?
        var modelRecord: PendingModelConsumption?
        var under = fleetPolicy
        applyManualMoves(plan: &plan, state: &raceMoves, record: &switchRecord, policy: &under,
                         account: onA, providerID: "claude", watcher: &liveWatcher, childAge: 9999,
                         keyboardIdle: { _ in true }, dir: raceDir,
                         request: { readSwitchRequest(sessionKey: $0, dir: raceDir) },
                         accounts: { [onA, toB] }, homeOnDisk: { _, _ in false },
                         quarantineIn: switchQuarantineDir)
        var planning = TickPlan(plan)
        applySessionModel(plan: &planning, state: &raceModel, record: &modelRecord,
                          follow: &raceFollow, policy: fleetDefault, account: onA,
                          providerID: "claude", launchArgs: launched,
                          accountPinned: raceMoves.sessionPin != nil || under.mode == "manual",
                          quarantine: [:], watcher: &liveWatcher, childAge: 9999,
                          keyboardIdle: { _ in true }, dir: raceModelDir,
                          request: readModelRequest(sessionKey: "4242", dir: raceModelDir),
                          snapshot: { (Snapshot(version: 2, generatedAt: Date(), accounts: [onA]),
                                       String?.none) })
        return (planning.plan, switchRecord, modelRecord)
    }

    let race = directiveTick()
    check("the account named by the newer request is planned",
          race.plan?.target.id == "B" && race.plan?.reason == "switch")
    check("…with the pair from the older request folded onto the same restart",
          race.plan?.model == "opus" && race.plan?.effort == "xhigh")
    check("THE FIX: the second station cannot drag the watcher back to the earlier clear",
          liveWatcher.file?.lastPathComponent == "second.jsonl"
              && liveWatcher.resumeID == "second")
    // THE ASSERTION THAT ENCODES THE LOOP. The execution point re-scans, forced, and stands the
    // tick down if anything newer than the bound file is still unresolvable. Bound to the earlier
    // clear, `second` is exactly that, so the relaunch is cancelled - and because nothing is
    // consumed on a stand-down, the next tick does it all again.
    liveWatcher.locateFile(forceForkCheck: true)
    check("…so the execution point does not stand the whole tick down",
          !relaunchHeldByUnresolvedFork(reason: race.plan?.reason ?? "switch",
                                        unresolvedFork: liveWatcher.hasUnresolvedFork))
    check("…which is what lets both requests be consumed rather than replayed for ever",
          race.switchRecord != nil && race.modelRecord != nil)
    race.switchRecord?.commit(&raceMoves)
    race.modelRecord?.commit(&raceModel)
    check("the account instruction is served and its pin recorded",
          raceMoves.servedEpoch == 1_800_000_000_000 && raceMoves.sessionPin == "B")
    check("…and so is the pair, on the same restart",
          raceModel.servedEpoch == 1_800_000_000_000
              && raceModel.pin == SessionModelPin(model: "opus", effort: "xhigh"))
    check("…with both request files gone, so nothing is replayed",
          readSwitchRequest(sessionKey: "4242", dir: raceDir) == nil
              && readModelRequest(sessionKey: "4242", dir: raceModelDir) == nil)
    let settled = directiveTick()
    check("and the tick after it plans nothing at all", settled.plan == nil)
    // THE PIN HAS TO BE RECORDED BEFORE THE ARGV IS BUILT, which is the last link of that chain and
    // the one this fixture cannot reach: `planLaunchArgs` falls back to the session's own pin for a
    // plan naming neither axis (`RelaunchPlan`), so a commit moved below it would build the new
    // child's command line from the pin the conversation had BEFORE the pick - a two-axis submit
    // that moves the account and quietly relaunches on the old depth. The tick body needs a running
    // supervisor, so the order is read off the source, like the self-update fold's is
    // (selfupdatefoldchecks).
    let tick = supervisorAllFiles()
    let recorded = tick.range(of: "modelRecord?.commit(&sessionModelState)")?.lowerBound
    let built = tick.range(of: "launchArgs = effectiveRelaunchArgs(")?.lowerBound
    check("the pair is recorded before the relaunch's arguments are built from it",
          recorded != nil && built != nil && recorded! < built!
              && tick.contains("pin: sessionModelState.pin)"))
    try? FileManager.default.removeItem(at: raceRoot)

    // WHAT HAPPENS TO A REQUEST WHOSE CONVERSATION HAS BEEN SUPERSEDED, which is the question the
    // rule above raises: the watcher moves forward onto the file that request named, and the newest
    // clear is STILL unresolvable, so the hold does what it has always done and the request waits.
    // That wait is the hold's documented cost rather than a deadlock of its own, and this asserts
    // both halves of why: nothing loops meanwhile, and the first turn the user types releases it
    // onto the conversation they are actually in.
    let (waiting, held) = twiceCleared("superseded-request")
    var heldWatcher = held
    var heldState = SessionModelState(sessionKey: "5502", servedEpoch: 100, dir: tickDir)
    var heldFollow = FollowState(launchArgs: launched)

    func heldTick() -> RelaunchPlan? {
        var planning = TickPlan(nil)
        var record: PendingModelConsumption?
        applySessionModel(plan: &planning, state: &heldState, record: &record, follow: &heldFollow,
                          policy: fleetDefault, account: onA, providerID: "claude",
                          launchArgs: launched, accountPinned: false, quarantine: [:],
                          watcher: &heldWatcher, childAge: 9999, keyboardIdle: { _ in true },
                          dir: tickDir,
                          request: ModelRequest(epoch: 200, model: "opus", effort: "xhigh",
                                                transcriptID: "first"),
                          snapshot: { (Snapshot(version: 2, generatedAt: Date(), accounts: [onA]),
                                       String?.none) })
        record?.commit(&heldState)
        return planning.plan
    }

    check("a request naming a superseded clear plans nothing while the newest one is unreadable",
          heldTick() == nil)
    check("…it waits, visibly, rather than being lost",
          heldState.waiting?.badge == sessionModelWaitingBadge && heldState.servedEpoch == 100)
    check("…and the wait is the hold's, not a watcher that keeps moving",
          heldWatcher.file?.lastPathComponent == "first.jsonl" && heldWatcher.hasUnresolvedFork)
    check("…and the tick after that does exactly the same thing, stably", heldTick() == nil)
    // The one thing that resolves it is the one thing these commands cannot spend: a turn. When the
    // user types in the conversation they are actually in, its first event stamps this child's
    // launch id, the scan adopts it, the hold lifts, and the instruction lands there.
    waiting.append("second.jsonl", [waiting.marker(own: "second", launched: "parent")], wrote: 300)
    let released = heldTick()
    check("the user's next turn in the live conversation releases the wait",
          released?.model == "opus" && released?.effort == "xhigh")
    check("…and the instruction lands on the conversation they are actually in",
          heldWatcher.resumeID == "second" && heldState.servedEpoch == 200)
    try? FileManager.default.removeItem(at: tickDir)
}
