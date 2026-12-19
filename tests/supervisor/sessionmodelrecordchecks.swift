import Foundation

// B-5943, whose result a pick reads: the transcript's records past the mark (SessionModelRecord.swift),
// then the whole walk with them. The record fixtures keep only the fields the reader looks at, shaped
// as two real 2.1.333 transcripts wrote them (2026-12-01 12:11:19Z, a pick; 12:25:45Z, one a hook
// blocked). The hook's continuation line is English here and the ids are made up.

func runSessionModelRecordChecks() {
    runModelPickRecordChecks()
    runModelPickWalkRecordChecks()
    runModelPickStateChecks()
}

private func recordLine(_ object: [String: Any]) -> String { fakeRecordLine(object) + "\n" }

/// A `/model` command record: `type=user` with `message.content` (a pick), or `type=system` with a
/// top-level `content` (a pick a hook blocked).
private func commandRecord(_ id: String, system: Bool = false, sidechain: Bool = false) -> String {
    let text = "<command-name>/model</command-name>\n            <command-message>model</command-message>\n"
        + "            <command-args></command-args>"
    return recordLine(system
        ? ["type": "system", "subtype": "local_command", "uuid": id, "parentUuid": "prompt-0",
           "isSidechain": sidechain, "timestamp": "2026-12-01T12:25:45.959Z", "content": text]
        : ["type": "user", "uuid": id, "parentUuid": "prompt-0", "isSidechain": sidechain,
           "timestamp": "2026-12-01T12:11:19.291Z", "message": ["content": text]])
}

private func outputRecord(_ id: String, parent: String, _ text: String, system: Bool = false,
                          sidechain: Bool = false) -> String {
    let content = "<local-command-stdout>\(text)</local-command-stdout>"
    return recordLine(system
        ? ["type": "system", "subtype": "local_command", "uuid": id, "parentUuid": parent,
           "isSidechain": sidechain, "timestamp": "2026-12-01T12:25:45.959Z", "content": content]
        : ["type": "user", "uuid": id, "parentUuid": parent, "isSidechain": sidechain,
           "timestamp": "2026-12-01T12:11:19.291Z", "message": ["content": content]])
}

private let hookLine = "Model changed: claude-sonnet-5-5 -> claude-opus-5-5"
private let opusReceipt = "Set model to `Opus 5.5` for this session only with `high` effort"

func runModelPickRecordChecks() {
    // R1 a pick
    let picked = commandRecord("c1") + outputRecord("o1", parent: "c1", opusReceipt + "\n" + hookLine)
    check("R1: a pick's output record is the result, first line only, and it is a confirmation",
          modelPickRecord(added: picked) == .result(opusReceipt)
              && modelPickReceipt(opusReceipt) == opusReceipt)
    // R2 a pick a hook blocked
    let refusal = "Model switch to Sonnet 5.5 was blocked by a PreModelSwitch hook: Blocked by hook"
    let blocked = commandRecord("c2", system: true)
        + outputRecord("o2", parent: "c2", refusal + "\n" + hookLine, system: true)
    check("R2: a refusal written as a system record with a top-level content is the result, not a confirmation",
          modelPickRecord(added: blocked) == .result(refusal) && modelPickReceipt(refusal) == nil)
    // R3 a refusal that quotes a confirmation
    let quoting = "Model switch to Sonnet 5.5 was blocked by a PreModelSwitch hook: "
        + "Set model to Sonnet 5.5 for this session only"
    check("R3: a refusal that quotes a confirmation is not one",
          modelPickRecord(added: commandRecord("c3", system: true)
              + outputRecord("o3", parent: "c3", quoting, system: true)) == .result(quoting)
              && modelPickReceipt(quoting) == nil)
    // R4 saved as the default
    let saved = "Set model to `Sonnet 5.5` and saved as your default for new sessions"
    check("R4: a pick saved as the default reads as a confirmation that says so",
          modelPickRecord(added: commandRecord("c4") + outputRecord("o4", parent: "c4", saved)) == .result(saved)
              && modelPickReceipt(saved)?.contains("saved as your default") == true)
    // R5 nothing that is a /model record
    let prompt = recordLine(["type": "user", "uuid": "p1", "message": ["content": "hello"]])
    let blob = recordLine(["type": "api-request-blob", "message": ["content": [
        ["type": "text", "text": "<command-name>/model</command-name> <local-command-stdout>" + opusReceipt]]]])
    let toolText = recordLine(["type": "user", "uuid": "t1", "isSidechain": false, "message": ["content": [
        ["type": "text", "text": "grep found: <command-name>/model</command-name>"]]]])
    let toolOutput = recordLine(["type": "user", "uuid": "t2", "parentUuid": "t1", "message": ["content": [
        ["type": "text", "text": "a log quoting <local-command-stdout>" + opusReceipt]]]])
    check("R5: an empty gain, an unrelated record, a request blob with no uuid and a tool's text holding the tags are none",
          modelPickRecord(added: "") == .none && modelPickRecord(added: prompt) == .none
              && modelPickRecord(added: blob) == .none && modelPickRecord(added: toolText + toolOutput) == .none)
    // R6 a command with no output of its own
    check("R6: a command record alone is pending",
          modelPickRecord(added: commandRecord("c6")) == .pending)
    check("R6: …and so is one whose only output belongs to another record",
          modelPickRecord(added: commandRecord("c6") + outputRecord("o6", parent: "elsewhere", opusReceipt))
              == .pending)
    // R7 two picks past the mark
    check("R7: two /model command records past the mark cannot be told apart",
          modelPickRecord(added: picked + commandRecord("c7") + outputRecord("o7", parent: "c7", opusReceipt))
              == .several)
    // R8 a line still being written
    let half = commandRecord("c8") + outputRecord("o8", parent: "c8", opusReceipt)
    check("R8: the last line without its newline is not read yet",
          modelPickRecord(added: String(half.dropLast())) == .pending
              && modelPickRecord(added: String(half.dropLast(20))) == .pending
              && modelPickRecord(added: half) == .result(opusReceipt))
    // R9 a sidechain's records
    check("R9: a sidechain's /model records are not this window's",
          modelPickRecord(added: commandRecord("c9", sidechain: true)
              + outputRecord("o9", parent: "c9", opusReceipt, sidechain: true)) == .none)

    // R10 the mark: thirteen identical picks before it, one after (the screen's blind spot, as records)
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-sessionmodelrecord-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("transcript.jsonl")
    let earlier = (0 ..< 13).map { commandRecord("e\($0)") + outputRecord("eo\($0)", parent: "e\($0)", opusReceipt) }
        .joined()
    try? Data(earlier.utf8).write(to: file)
    let reader = modelPickRecordReader(transcript: file)
    let before = reader?()
    func append(_ text: String) {
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8))
        try? handle.close()
    }
    append(commandRecord("n1") + outputRecord("no1", parent: "n1", opusReceipt))
    let whole = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    check("R10: past the mark only this pick's pair is read, though 13 identical pairs sit before it",
          before == ModelPickRecord.none && reader?() == .result(opusReceipt)
              && modelPickRecord(added: whole) == .several)
    append(String(repeating: "x", count: modelPickRecordReadLimit))
    check("R10: more than the read limit past the mark is somebody else's work, none",
          reader?() == ModelPickRecord.none)
    check("R10: no transcript, no reader (the screen decides)",
          modelPickRecordReader(transcript: nil) == nil
              && modelPickRecordReader(transcript: dir.appendingPathComponent("missing.jsonl")) == nil)
    try? FileManager.default.removeItem(at: dir)
}

private func runModelPickWalkRecordChecks() {
    let opus = "Set model to Opus 5.5 for this session only"

    // W1 the screen's blind spot: a pane of one model's echoes and confirmations, the same model again
    func sameAgain() -> FakeModelMenu {
        let menu = FakeModelMenu()
        menu.staleReceipts = Array(repeating: opus, count: 4)
        menu.paneHeight = 5
        return menu
    }
    let blind = runPick("opus", menu: sameAgain())
    let seen = runPick("opus", menu: sameAgain(), record: true)
    check("W1: the screen alone reports the same model picked again on a pane full of it as refused",
          blind.outcome.outcome == .refusedModelScreen)
    check("W1: …and the transcript record sets it",
          seen.outcome.outcome == .modelSet && seen.outcome.receiptRead?.hasPrefix("record:") == true)

    // W2 the review's two red screens, whole walk: the new echo on the old echo's row
    func fullOfOpus(saved: Bool = false) -> FakeModelMenu {
        let menu = FakeModelMenu()
        menu.staleReceipts = Array(repeating: opus, count: 14)
        menu.paneHeight = 27
        menu.savedDefault = saved
        return menu
    }
    let sonnet = runPick("sonnet", menu: fullOfOpus(), record: true)
    check("W2: a new model on a pane full of the old one is set, read off the record",
          sonnet.outcome.outcome == .modelSet && sonnet.outcome.detail?.hasPrefix("Sonnet 5.5") == true
              && sonnet.outcome.receiptRead?.hasPrefix("record:") == true)
    let savedRun = runPick("sonnet", menu: fullOfOpus(saved: true), record: true)
    check("W2: …and one saved as the default is reported as that",
          savedRun.outcome.outcome == .modelSavedDefault)

    // W3 the echo first, the result and the record later: waited for, `s` pressed once
    let lagged = FakeModelMenu()
    lagged.staleReceipts = ["Set model to Fable 5.2 for this session only"]
    lagged.resultLag = 1
    lagged.recordLag = 3
    let laggedRun = runPick("fable", menu: lagged, record: true)
    check("W3: a record that lands after the screen is waited for, and `s` is pressed once",
          laggedRun.outcome.outcome == .modelSet && lagged.sPresses == 1
              && laggedRun.outcome.receiptRead?.hasPrefix("record:") == true
              && laggedRun.outcome.receiptRead != "record:0.0s")

    // W4 a hook blocks the pick while an older confirmation for the same model is on screen
    let blocked = FakeModelMenu()
    blocked.staleReceipts = ["Set model to Fable 5.2 for this session only"]
    blocked.blockedReason = "Blocked by hook"
    let blockedRun = runPick("fable", menu: blocked, record: true)
    check("W4: the refusal is read off the record at once and its reason is in the detail",
          blockedRun.outcome.outcome == .refusedModelScreen
              && blockedRun.outcome.detail?.contains("Blocked by hook") == true
              && blockedRun.outcome.receiptRead?.hasPrefix("record:") == true && blocked.sPresses == 1)

    // W5 a transcript that never gets the records: the screen decides at the time limit
    let quiet = FakeModelMenu()
    quiet.recordsNothing = true
    let quietRun = runPick("fable", menu: quiet, record: true)
    check("W5: with no record by the time limit a confirmation on the screen still sets it, marked as read off the screen",
          quietRun.outcome.outcome == .modelSet && quietRun.outcome.receiptRead == "screen:no-record")
    let quietSilent = FakeModelMenu()
    quietSilent.recordsNothing = true
    quietSilent.silentClose = true
    let quietSilentRun = runPick("fable", menu: quietSilent, record: true)
    check("W5: …and with nothing on the screen either it is refused, marked as a timeout with no record",
          quietSilentRun.outcome.outcome == .refusedModelScreen
              && quietSilentRun.outcome.receiptRead == "timeout:none")
    let noOutput = FakeModelMenu()
    noOutput.silentClose = true
    let noOutputRun = runPick("fable", menu: noOutput, record: true)
    check("W5: a command record with no output by the time limit is refused, not handed to the screen",
          noOutputRun.outcome.outcome == .refusedModelScreen && noOutputRun.outcome.receiptRead == "timeout:pending"
              && noOutputRun.outcome.detail?.contains("not its result") == true)

    // W6 no transcript: the screen read as before (every other check in this suite runs this way)
    let plain = runPick("fable")
    check("W6: with no transcript a pick is read off the screen as before, and says so",
          plain.outcome.outcome == .modelSet && plain.outcome.receiptRead == "screen:no-transcript")
    let plainSilent = FakeModelMenu()
    plainSilent.silentClose = true
    let plainSilentRun = runPick("fable", menu: plainSilent)
    check("W6: …and a refusal at the time limit says it had no transcript",
          plainSilentRun.outcome.outcome == .refusedModelScreen
              && plainSilentRun.outcome.receiptRead == "timeout:no-transcript")
    check("W6: the detail line carries where the result was read, and leaves the field out when there is none",
          sessionModelDetailLine(pid: "1", outcome: "model-set", detail: "Opus 5.5", receiptRead: "record:1.2s")
              .contains("outcome=model-set receipt-read=record:1.2s detail=Opus 5.5")
              && sessionModelDetailLine(pid: "1", outcome: "model-set", detail: "Opus 5.5")
                  .contains("outcome=model-set detail=Opus 5.5"))
}

/// B-5943 (12-02 review): every pairing of what the screen shows after `s` with what the transcript
/// says past the mark. The transcript has the say unless it says nothing; then the first screen that
/// confirmed the pick does, whatever the screen did afterwards.
private func runModelPickStateChecks() {
    /// A line printed under the confirmation, and the whole confirmation scrolled off.
    let noticeUnder: (String) -> String = {
        var rows = $0.components(separatedBy: "\n")
        rows.insert("  ⎿  Interrupted by a hook", at: rows.count - 1)
        return rows.joined(separator: "\n")
    }
    let scrolledAway: (String) -> String = {
        $0.components(separatedBy: "\n").filter { !$0.contains("/model") && !$0.contains("⎿") }
            .joined(separator: "\n")
    }
    func run(_ configure: (FakeModelMenu) -> Void) -> SessionModelPickOutcome {
        let menu = FakeModelMenu()
        configure(menu)
        return runPick("fable", menu: menu, record: true).outcome
    }
    // R1 to R4: the screen cannot be read after `s`
    let r1 = run { $0.unreadableAfterS = true }
    check("state R1: a screen that cannot be read after s, a success in the transcript: set, read off the record",
          r1.outcome == .modelSet && r1.receiptRead?.hasPrefix("record:") == true
              && r1.detail?.contains("may still be open") == false)
    let r2 = run { $0.unreadableAfterS = true; $0.blockedReason = "Blocked by hook" }
    check("state R2: …and a refusal in the transcript is a refusal, read off the record",
          r2.outcome == .refusedModelScreen && r2.receiptRead?.hasPrefix("record:") == true
              && r2.detail?.contains("Blocked by hook") == true)
    let r3 = run { $0.unreadableAfterS = true; $0.recordsNothing = true }
    check("state R3: …and nothing in the transcript is refused at the time limit",
          r3.outcome == .refusedModelScreen && r3.receiptRead == "timeout:none")
    let r4a = run { $0.unreadableAfterS = true; $0.silentClose = true }
    let r4b = run { $0.unreadableAfterS = true; $0.recordsTwice = true }
    check("state R4: …a command with no output yet, or two commands, is refused with its own words",
          r4a.outcome == .refusedModelScreen && r4a.receiptRead == "timeout:pending"
              && r4a.detail?.contains("not its result") == true
              && r4b.outcome == .refusedModelScreen && r4b.receiptRead == "timeout:several"
              && r4b.detail?.contains("more than one /model") == true)
    // R5 to R8: the screen confirmed once, then changed, the transcript never says
    let r5 = run { $0.recordsNothing = true; $0.laterScreen = noticeUnder }
    check("state R5: a confirmation seen once, a line under it later, no record: set off the first screen",
          r5.outcome == .modelSet && r5.receiptRead == "screen:no-record")
    let r6 = run { $0.recordsNothing = true; $0.laterScreen = scrolledAway }
    check("state R6: …and one scrolled away later is set the same way",
          r6.outcome == .modelSet && r6.receiptRead == "screen:no-record")
    let r7a = run { $0.recordsCommandOnly = true; $0.laterScreen = scrolledAway }
    let r7b = run { $0.recordsTwice = true; $0.laterScreen = scrolledAway }
    check("state R7: …but a transcript that says pending or several is not overruled by the first screen",
          r7a.outcome == .refusedModelScreen && r7a.receiptRead == "timeout:pending"
              && r7b.outcome == .refusedModelScreen && r7b.receiptRead == "timeout:several")
    let r8 = run { $0.recordsNothing = true; $0.silentClose = true; $0.laterScreen = scrolledAway }
    check("state R8: a screen that never confirmed, and no record, is refused at the time limit",
          r8.outcome == .refusedModelScreen && r8.receiptRead == "timeout:none")
    // R9 the ordinary run
    let r9 = run { _ in }
    check("state R9: a readable screen with the confirmation and a success in the transcript is read off the record",
          r9.outcome == .modelSet && r9.receiptRead?.hasPrefix("record:") == true)
}
