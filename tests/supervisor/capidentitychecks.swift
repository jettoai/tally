import Foundation

// Two things a window may do only once SOMEBODY vouched for its conversation, and the one way a
// named resume gets vouched for.
//
// P2-1: a cap line in a file that is only GUESSED at (newest by mtime, maybe a sibling's) is the wall
// of whoever wrote it. Reading it as this window's raised a recovery for this window's account and
// wrote that account into the quarantine every session shares, on a sibling's say-so. The scan now
// stops in front of such a line (offset not advanced) and reads it once the file is vouched for.
// P2-2: `--resume daily` names a conversation by NAME. Claude Code writes `<uuid>.jsonl`, so the
// watcher used to wait for a `daily.jsonl` that never came, and no request could ever name the file.
//
// Expected values are hand-counted from the fixtures below: the offset is the byte length of the
// one line in front of the cap, the quarantine directory is empty or holds one file.

func runCapIdentityChecks() {
    let account = Snapshot.Account(
        id: "A", provider: "claude", label: "A", launchHome: "/tmp/A", sessionRemaining: 90,
        weeklyRemaining: 90, modelRemaining: 90, sessionResetsAt: nil, weeklyResetsAt: nil,
        modelResetsAt: nil, modelWindowName: nil, resetCreditsAvailable: nil, isStale: false, error: nil)
    let stateDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-cap-identity-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: stateDir) }
    let uuid = "d41a1a1a-0000-4000-8000-0000000000d1"

    /// One `observeCapHit` tick against a fresh quarantine directory; what it left behind.
    struct Tick {
        var pending: PendingCapRecovery?
        var local: [String: (model: String?, until: Date)] = [:]
        let shared = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tally-cap-identity-q-\(UUID().uuidString)")
        var sharedFiles: Int { (try? FileManager.default.contentsOfDirectory(atPath: shared.path))?.count ?? 0 }
        mutating func observe(_ watcher: inout TranscriptWatcher, _ account: Snapshot.Account) {
            observeCapHit(pendingCap: &pending, quarantine: &local, watcher: &watcher, account: account,
                          primaryModel: nil, now: Date(), quarantineIn: shared, snapshotAccounts: { [] })
        }
    }

    // MARK: - 1. P2-1 as the reviewer's probe wrote it

    // Window A on the bare picker, no status line. Sibling B (another account) wrote a newer file with a
    // wall in it. A's first look lands on B's file and the scan reads B's cap.
    let probe = ForkFixture("capid-probe")
    probe.write("sibling.jsonl", [probe.plainTurn(own: "sibling", at: 20), probe.capLine(40)], born: 20, wrote: 200)
    var windowA = TranscriptWatcher(projectDir: probe.dir, since: probe.launchedAt)
    windowA.bareResumePicker = true
    var tick = Tick()
    tick.observe(&windowA, account)
    check("the reviewer's probe: A is observed on the sibling's file and its scan met the wall there",
          windowA.file?.lastPathComponent == "sibling.jsonl" && windowA.capWithheld)
    check("…and that wall is nobody's to write down: no recovery, no session quarantine, no shared file",
          tick.pending == nil && tick.local.isEmpty && tick.sharedFiles == 0)
    let first = (probe.plainTurn(own: "sibling", at: 20) + "\n").utf8.count
    check("…the scan stopped IN FRONT of the wall, so it is still unread (offset = the one line before it)",
          windowA.offset == UInt64(first) && !windowA.caughtUp)
    tick.observe(&windowA, account)
    check("…and it stays held on the next tick, still nothing written",
          windowA.capWithheld && windowA.offset == UInt64(first) && tick.pending == nil && tick.sharedFiles == 0)

    // THE SAME WALL, once the file is the window's own (the launch named it): recovery and quarantine.
    var vouched = TranscriptWatcher(projectDir: probe.dir, since: probe.launchedAt, resumeID: "sibling")
    var raised = Tick()
    raised.observe(&vouched, account)
    check("the same wall in a file the launch NAMED raises the recovery and quarantines the account",
          raised.pending?.cappedAccountID == "A" && raised.local["A"] != nil && raised.sharedFiles == 1
              && !vouched.capWithheld)

    // MARK: - 2. Read once, when vouched for; never when the window left the file first

    let later = ForkFixture("capid-late")
    later.write("chosen.jsonl", [later.plainTurn(own: "chosen", at: 30), later.capLine(40)], born: -3600, wrote: 100)
    var picker = TranscriptWatcher(projectDir: later.dir, since: later.launchedAt)
    picker.bareResumePicker = true
    var late = Tick()
    late.observe(&picker, account)
    check("a wall met before any witness is held, not read", picker.capWithheld && late.pending == nil)
    check("a prompt typed in this window names the file (a request): the witness arrives",
          adoptRequestedTranscript("chosen", watcher: &picker, sessionKey: "9701", dir: stateDir)
              && picker.sessionID(for: "cap") == "chosen")
    late.observe(&picker, account)
    check("…and the NEXT scan reads the wall that was held: recovery and quarantine for A",
          late.pending?.cappedAccountID == "A" && late.sharedFiles == 1 && !picker.capWithheld)
    late.pending = nil
    late.observe(&picker, account)
    check("…once: the wall is consumed, so a later tick raises nothing again",
          late.pending == nil && !picker.capWithheld)

    // The window moved to another file before anybody vouched: the held wall is never read.
    let moved = ForkFixture("capid-moved")
    moved.write("sibling.jsonl", [moved.plainTurn(own: "sibling", at: 20), moved.capLine(40)], born: 20, wrote: 100)
    var mover = TranscriptWatcher(projectDir: moved.dir, since: moved.launchedAt)
    mover.bareResumePicker = true
    var gone = Tick()
    gone.observe(&mover, account)
    moved.write("chosen.jsonl", [moved.plainTurn(own: "chosen", at: 300)], born: -3600, wrote: 400)
    gone.observe(&mover, account)
    check("the picker re-guesses onto the conversation the person chose", mover.file?.lastPathComponent == "chosen.jsonl")
    check("…and confirming THAT file reads nothing of the sibling's wall",
          adoptRequestedTranscript("chosen", watcher: &mover, sessionKey: "9702", dir: stateDir))
    gone.observe(&mover, account)
    check("…so the sibling's wall is never read: no recovery, no quarantine anywhere",
          gone.pending == nil && gone.local.isEmpty && gone.sharedFiles == 0 && !mover.capWithheld)

    // OLD DATA: a wall written before this child launched is history (a resumed conversation replays the
    // one that caused the handoff). It is not a held wall: the scan reads past it, and the turn after it.
    let history = ForkFixture("capid-history")
    history.write("sibling.jsonl", [history.capLine(-120), history.plainTurn(own: "sibling", at: 30)],
                  born: -3600, wrote: 100)
    var replayed = TranscriptWatcher(projectDir: history.dir, since: history.launchedAt)
    var replayTick = Tick()
    replayTick.observe(&replayed, account)
    check("a wall from before the launch is history in a guessed file, not a held wall",
          !replayed.capWithheld && replayed.lastMainChainEventAt != nil && replayTick.pending == nil
              && replayTick.sharedFiles == 0)

    // A reply from a guessed file does not end a recovery that belongs to the window's own conversation.
    let reply = ForkFixture("capid-reply")
    reply.write("own.jsonl", [reply.plainTurn(own: "own", at: 100)], born: 20, wrote: 150)
    let raisedAt = reply.launchedAt.addingTimeInterval(10)
    let carried = PendingCapRecovery(cappedAccountID: "A", cappedAt: raisedAt, primaryModel: nil,
                                     recoveryResetsAt: reply.launchedAt.addingTimeInterval(100_000),
                                     nextRetry: .distantPast, reason: "")
    var guessedReply = TranscriptWatcher(projectDir: reply.dir, since: reply.launchedAt)
    var kept = Tick()
    kept.pending = carried
    kept.observe(&guessedReply, account)
    check("an assistant turn found in a guessed file leaves a standing recovery in place",
          guessedReply.lastMainChainEventAt != nil && kept.pending != nil)
    var namedReply = TranscriptWatcher(projectDir: reply.dir, since: reply.launchedAt, resumeID: "own")
    var cleared = Tick()
    cleared.pending = carried
    cleared.observe(&namedReply, account)
    check("…while the same turn in the window's own file ends it",
          namedReply.lastMainChainEventAt != nil && cleared.pending == nil)

    // MARK: - 3. The reset sentence of a wall is read under the same rule

    let reset = ForkFixture("capid-reset")
    let notice = "You've hit your session limit · resets 4:20pm (Asia/Taipei) · /limit-reset to reset your 5-hour limit now · uses weekly limit · 1/week"
    let wallLine = #"{"timestamp":"\#(reset.stamp(40))","isApiErrorMessage":true,"message":{"content":"\#(notice)"}}"#
    reset.write("sibling.jsonl", [reset.plainTurn(own: "sibling", at: 20), wallLine], born: 20, wrote: 100)
    var vouchedReset = TranscriptWatcher(projectDir: reset.dir, since: reset.launchedAt, resumeID: "sibling")
    _ = vouchedReset.sawCapHit()
    check("control: in the window's own file the wall's reset sentence is read, and handed on",
          vouchedReset.lastLimitReset != nil && vouchedReset.confirmedLimitReset != nil)
    var guessedReset = TranscriptWatcher(projectDir: reset.dir, since: reset.launchedAt)
    _ = guessedReset.sawCapHit()
    check("in a guessed file it is not read at all, and what the watcher was told earlier is not handed on",
          guessedReset.lastLimitReset == nil && guessedReset.confirmedLimitReset == nil)
    guessedReset.lastLimitReset = vouchedReset.lastLimitReset
    check("a reading that is there but under a guess reaches none of the three consumers",
          guessedReset.confirmedLimitReset == nil)

    // A READING BELONGS TO THE FILE IT WAS READ IN (line review of 94b782d..b7653ca, C4). The guess read a
    // sibling's `/limit-reset` answer; a request then names the window's own file, which says nothing of a
    // reset. What the window is told about this account's reset must not be the sibling's.
    let resetMove = ForkFixture("capid-reset-move")
    resetMove.write("own.jsonl", [resetMove.plainTurn(own: "own", at: 60)], born: 50, wrote: 110)
    resetMove.write("sibling.jsonl", [resetMove.plainTurn(own: "sibling", at: 20), catchUpLimitReset(resetMove.stamp(40))],
                born: 20, wrote: 120)
    var movedGuess = TranscriptWatcher(projectDir: resetMove.dir, since: resetMove.launchedAt)
    _ = movedGuess.sawCapHit()
    check("the guess did read the sibling's answer, and nothing hands it on while it is only a guess",
          movedGuess.file?.lastPathComponent == "sibling.jsonl" && movedGuess.lastLimitReset != nil
              && movedGuess.confirmedLimitReset == nil)
    movedGuess.moveTo(resetMove.dir.appendingPathComponent("own.jsonl"), evidence: "request")
    check("moved onto the window's own file by a request, the sibling's reading is gone: nothing to hand on",
          movedGuess.lastLimitReset == nil && movedGuess.confirmedLimitReset == nil)
    resetMove.append("own.jsonl", [catchUpLimitReset(resetMove.stamp(70))], wrote: 130)
    _ = movedGuess.sawCapHit()
    check("...while an answer the window's own file gives afterwards is read and handed on",
          movedGuess.lastLimitReset != nil && movedGuess.confirmedLimitReset != nil)

    // MARK: - 4. P2-2: a name is not an id

    check("Rust reads `--resume daily` as a name and a full uuid as an id",
          terminalHostStartMode(args: ["--resume", "daily"]).kind == "search"
              && terminalHostStartMode(args: ["--resume", uuid]).kind == "by_id"
              && terminalHostIsSessionUuid(id: uuid) && !terminalHostIsSessionUuid(id: "daily"))
    let child = supervisorAllFiles()
    check("the supervisor builds the watcher from that reading: no resume id for a name, the flag set",
          child.contains("terminalHostStartMode(args: launchArgs).kind == \"search\"")
              && child.contains("resumeID: resumedByName ? nil : resumeID")
              && child.contains("watcher.resumedByName = resumedByName"))

    func named(_ fixture: ForkFixture) -> TranscriptWatcher {
        var watcher = TranscriptWatcher(projectDir: fixture.dir, since: fixture.launchedAt)
        watcher.resumedByName = true
        watcher.auditLog = testAuditLog
        return watcher
    }
    let asked = { (fixture: ForkFixture) in fixture.launchedAt.addingTimeInterval(30) }

    // The failing sample: the conversation `daily` names was created last week and is written again by
    // this child. The old reading waited for `daily.jsonl` and left every later step blind.
    let blind = ForkFixture("capid-blind")
    blind.write("\(uuid).jsonl", [blind.plainTurn(own: uuid, at: 30), blind.capLine(40)], born: -3600, wrote: 100)
    var waiting = TranscriptWatcher(projectDir: blind.dir, since: blind.launchedAt, resumeID: "daily")
    waiting.locateFile()
    check("what the old reading did: a name taken for an id waits for `daily.jsonl`, and nothing is observed",
          waiting.file == nil && !waiting.sawCapHit())

    // GUESSED RIGHT: the only file written since launch is the conversation itself.
    var hit = named(blind)
    check("a resume by name is OBSERVED on the file written since launch, without a key",
          hit.sawCapHit() == false && hit.file?.lastPathComponent == "\(uuid).jsonl" && hit.capWithheld
              && hit.resumeID == nil && hit.sessionID(for: "pin") == nil && !hit.boundByEvidence)
    check("a request from this child naming that file confirms it: the key, and the wall held behind it is read",
          adoptRequestedTranscript(uuid, watcher: &hit, sessionKey: "9703", dir: stateDir, requestedAt: asked(blind))
              && hit.resumeID == uuid && hit.sessionID(for: "carry") == uuid && hit.evidenceKind == "request"
              && hit.sawCapHit() && hit.capHitScope == .session)

    // GUESSED WRONG: a sibling wrote later, so the first look is the sibling's file.
    let wrong = ForkFixture("capid-wrong")
    wrong.write("\(uuid).jsonl", [wrong.plainTurn(own: uuid, at: 30)], born: -3600, wrote: 100)
    wrong.write("sibling.jsonl", [wrong.plainTurn(own: "sibling", at: 50)], born: 50, wrote: 300)
    var miss = named(wrong)
    miss.locateFile()
    check("the first look can be a sibling's newer file", miss.file?.lastPathComponent == "sibling.jsonl")
    check("the request names the real one: it is adopted although it was born before launch",
          adoptRequestedTranscript(uuid, watcher: &miss, sessionKey: "9704", dir: stateDir, requestedAt: asked(wrong))
              && miss.file?.lastPathComponent == "\(uuid).jsonl" && miss.sessionID(for: "carry") == uuid)
    miss.locateFile()
    check("…and a later look does not walk it back to the sibling", miss.file?.lastPathComponent == "\(uuid).jsonl")

    // NOTHING TO BIND: the file named was not written since launch, so no witness may bind it.
    let idle = ForkFixture("capid-idle")
    idle.write("\(uuid).jsonl", [idle.plainTurn(own: uuid, at: -3000)], born: -3600, wrote: -3000)
    var nothing = named(idle)
    check("a conversation nothing has written since the launch is refused, and nothing is bound",
          !adoptRequestedTranscript(uuid, watcher: &nothing, sessionKey: "9705", dir: stateDir, requestedAt: asked(idle))
              && nothing.file == nil && nothing.sessionID(for: "carry") == nil)

    // THE NAME COLLIDES WITH A FILE NAME: `daily.jsonl` exists, unrelated, and is the newest.
    let clash = ForkFixture("capid-clash")
    clash.write("\(uuid).jsonl", [clash.plainTurn(own: uuid, at: 30)], born: -3600, wrote: 100)
    clash.write("daily.jsonl", [clash.plainTurn(own: "daily", at: 60)], born: -7200, wrote: 200)
    var collided = named(clash)
    collided.locateFile()
    check("a file that happens to be called `daily.jsonl` is a candidate to look at, never the key",
          collided.file?.lastPathComponent == "daily.jsonl" && collided.resumeID == nil
              && collided.sessionID(for: "pin") == nil)
    check("…and a request cannot name the NAME: only a full session id is taken",
          !adoptRequestedTranscript("daily", watcher: &collided, sessionKey: "9706", dir: stateDir, requestedAt: asked(clash))
              && collided.resumeID == nil)
    check("…while the real id moves it onto the conversation",
          adoptRequestedTranscript(uuid, watcher: &collided, sessionKey: "9706", dir: stateDir, requestedAt: asked(clash))
              && collided.resumeID == uuid)

    // WHICH REQUESTS COUNT: this child's, typed since it began, naming a file nobody else holds.
    var early = named(blind)
    check("a request written before this child began is the previous child's and is refused",
          !adoptRequestedTranscript(uuid, watcher: &early, sessionKey: "9707", dir: stateDir,
                                    requestedAt: blind.launchedAt.addingTimeInterval(-1)) && early.resumeID == nil)
    var undated = named(blind)
    check("…and so is one that cannot say when it was written",
          !adoptRequestedTranscript(uuid, watcher: &undated, sessionKey: "9708", dir: stateDir) && undated.resumeID == nil)
    let rival = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-cap-identity-rival-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: rival, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rival) }
    let neighbour = String(getpid())
    try! "".write(to: rival.appendingPathComponent(neighbour), atomically: true, encoding: .utf8)
    writeSessionContext(SupervisedSession(accountID: "B", contextTokens: 1, updatedAt: Date(),
                                          sessionPin: nil, axes: SessionAxes(), transcript: uuid),
                        pid: neighbour, dir: rival)
    var held = named(blind)
    check("a file another live supervisor is in is refused",
          !adoptRequestedTranscript(uuid, watcher: &held, sessionKey: "9709", dir: rival, requestedAt: asked(blind))
              && held.resumeID == nil)

    // A launch told a real id still waits for exactly that file: no sibling stands in for it.
    let told = ForkFixture("capid-told")
    told.write("sibling.jsonl", [told.plainTurn(own: "sibling", at: 50)], born: 50, wrote: 300)
    var exact = TranscriptWatcher(projectDir: told.dir, since: told.launchedAt, resumeID: uuid)
    exact.locateFile()
    check("a launch told a full uuid whose file is not there yet waits for it, whatever else is written",
          exact.file == nil)

    // MARK: - 5. The order inside one tick

    // The request is read BEFORE the cap scan: a prompt typed in this window vouches for the file in
    // the very tick that would otherwise hold its wall, so a switch landing beside it cannot spend the
    // `since` the wall is filtered by.
    let sameTick = ForkFixture("capid-sametick")
    sameTick.write("\(uuid).jsonl", [sameTick.plainTurn(own: uuid, at: 30), sameTick.capLine(40)], born: -3600, wrote: 100)
    var arriving = named(sameTick)
    var once = Tick()
    once.observe(&arriving, account)
    let epoch = Int(sameTick.launchedAt.addingTimeInterval(30).timeIntervalSince1970 * 1000)
    let request = parseSwitchRequest("\(epoch)\nB\n\(uuid)\n\n")
    adoptPendingRequestTranscripts(watcher: &arriving, sessionKey: "9710",
                                   requests: [(epoch, request?.transcriptID, epoch)], dir: stateDir)
    check("a request already served is not adopted again", arriving.resumeID == nil)
    adoptPendingRequestTranscripts(watcher: &arriving, sessionKey: "9710",
                                   requests: [(epoch, request?.transcriptID, epoch - 1)], dir: stateDir)
    once.observe(&arriving, account)
    check("a pending request vouches for its file, and the same tick's scan reads the wall behind it",
          arriving.resumeID == uuid && once.pending?.cappedAccountID == "A")
    let tickSource = (try? String(contentsOfFile: "TallyCLI/SupervisorTick.swift", encoding: .utf8)) ?? ""
    let adopts = tickSource.range(of: "adoptPendingRequestTranscripts(")
    let scans = tickSource.range(of: "observeCapHit(")
    check("the supervisor tick adopts the pending request before it scans for a cap",
          adopts != nil && scans != nil && adopts!.lowerBound < scans!.lowerBound)
    check("a wall left unread says so once in the handoff log, which is what an end-to-end run waits for",
          capWithheldLine(pid: "9711", account: "A", cwd: "/tmp/x").hasSuffix(" pid=9711 cap=withheld account=A cwd=/tmp/x\n")
              && tickSource.contains("if watcher.capWithheld, !watcher.capWithheldNoted {")
              && tickSource.contains("appendHandoffLine(capWithheldLine(pid: supervisorPID"))
}
