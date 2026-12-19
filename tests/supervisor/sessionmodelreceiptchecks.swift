import Foundation

// B-5943, the two things a model pick has to get right about time and screen that
// sessionmodelchecks.swift has no room for: a confirmation only counts when it is the result line
// under this pick's own `❯ /model` echo (checked on a real screen and on the fake menu, scrolled), and
// a queued pick waits for the turn to close, not just end.

func runSessionModelReceiptChecks() {
    // MARK: - Which confirmation is this pick's

    // A real window (2026-12-01 12:25:43Z): an earlier pick's `Set model to Sonnet 5.5` line, then
    // this pick, which a PreModelSwitch hook blocked (file lines 25 and 26). Captured with the blank
    // lines dropped; the status rows under the composer are cut off, and so is the line a private
    // PreModelSwitch hook printed under each `⎿` line (the case is rebuilt in English below).
    let sample = ((try? String(contentsOfFile: "tests/supervisor/fixtures/model-pick-blocked-2026-12-01.txt",
                               encoding: .utf8)) ?? "").components(separatedBy: "\n")
    check("the blocked-pick sample was really read",
          sample.count >= 29 && sample[25].contains("was blocked by a PreModelSwitch hook"))
    if sample.count >= 29 {
        // A pane is a fixed height, so the two lines this pick printed scroll the top two off.
        func pane(_ lines: [String], rows: Int = 27) -> String { lines.suffix(rows).joined(separator: "\n") }
        let composer = Array(sample[26 ..< 29])
        let before = pane(Array(sample[0 ..< 24]) + composer)
        let blocked = pane(Array(sample[0 ..< 26]) + composer)
        check("the refusal leaves the older confirmation the last one on screen",
              modelMenuReceipts(blocked).last == modelMenuReceipts(before).last)
        check("a pick a hook blocked is not confirmed by the older line above its refusal",
              !modelMenuNewReceipt(blocked, before: before))
        // The same model picked twice: the newest output line is a confirmation with the same words
        // as the one above it, which is the case the moved-stretch test exists for.
        var again = Array(sample[0 ..< 26])
        again[25] = sample[20]
        check("…while the same model picked twice is still confirmed",
              modelMenuNewReceipt(pane(again + composer), before: before))
        // A confirmation with a continuation line under it, no `⎿` on it: simulated output a hook
        // adds to the pick (the real sample's own such lines are not kept in this repo).
        check("…and so is one with a hook's continuation line under it",
              modelMenuNewReceipt(pane(again + ["     Model changed: claude-opus-5-5 -> claude-sonnet-5-5"]
                                       + composer), before: before))
        check("…and a screen that did not change confirms nothing",
              !modelMenuNewReceipt(before, before: before))

        // The menu has closed and printed this pick's echo, not yet its result: one line, which on a
        // full pane scrolls the whole window (geo, 12:35:57Z and 12:36:31Z on 2026-12-01).
        let echoOnly = pane(Array(sample[0 ..< 25]) + composer)
        check("an echo with no result under it is not confirmed by the older line above it",
              modelMenuReceipts(echoOnly) == modelMenuReceipts(before)
                  && !modelMenuNewReceipt(echoOnly, before: before))
        // The same model picked twice with the count flat: one row less, and the oldest scrolls off.
        let shortBefore = pane(Array(sample[0 ..< 24]) + composer, rows: 26)
        let shortAgain = pane(again + composer, rows: 26)
        check("…while its result, worded as the older one, is confirmed with the count flat",
              modelMenuReceipts(shortBefore).count == 2 && modelMenuReceipts(shortAgain).count == 2
                  && modelMenuNewReceipt(shortAgain, before: shortBefore))
        // This pick's echo not drawn yet, but a line of other output has scrolled the window: the
        // newest echo is the older pick's, with its confirmation under it.
        check("an older pick's echo and confirmation, scrolled, are not this pick's",
              !modelMenuNewReceipt(pane(Array(sample[0 ..< 24]) + ["✻ Churned for 2s"] + composer),
                                   before: before))
        // A refusal is worded by the hook, and this one quotes the confirmation it refused.
        var quoted = Array(sample[0 ..< 26])
        quoted[25] = sample[25].replacingOccurrences(
            of: "Blocked by hook", with: "Set model to Sonnet 5.5 for this session only with high effort")
        check("a refusal that quotes a confirmation is neither counted nor confirmed",
              quoted[25] != sample[25]
                  && modelMenuReceipts(pane(quoted + composer)).count == modelMenuReceipts(before).count
                  && !modelMenuNewReceipt(pane(quoted + composer), before: before))

        // The whole walk on a transcript that says nothing, the screen after `s` being `frames` (the last
        // one repeated): the screen fallback takes the FIRST confirming frame, unless the LAST frame
        // shows this pick refused (R13, R15). A notice or a scroll after it is not a refusal (R5, R6,
        // sessionmodelrecordchecks.swift).
        func walk(_ frames: [String]) -> SessionModelPickOutcome {
            let menu = FakeModelMenu()
            menu.recordsNothing = true
            menu.blockedReason = "Blocked by hook"
            var frame = 0, clock = 0.0
            return runSessionModelPick(
                SessionInputRequest(epoch: 1, text: "/model", waitSeconds: 6, intent: sessionModelRequestIntent,
                                    composerOnly: true, model: "sonnet", effort: "high"),
                capture: {
                    if menu.injects == 0 { return before }
                    if menu.sPresses == 0 { return menu.capture() }
                    frame += 1
                    return frames[min(frame, frames.count) - 1]
                },
                push: { menu.push($0) }, inject: { menu.inject() }, record: { menu.record() },
                sleep: { clock += $0; menu.slept($0) }, now: { Date(timeIntervalSince1970: 1_800_000_000 + clock) })
        }
        var shifted = Array(sample[0 ..< 24])
        shifted[18] += "     +50 files edited before this session (show)"
        let olderMistaken = pane(shifted + composer)
        check("the screen fixtures: the first frame is an older confirmation taken for this one (blind spot (a)), the last a refusal",
              modelMenuNewReceipt(olderMistaken, before: before) && !modelMenuRefused(olderMistaken)
                  && modelMenuRefused(blocked) && !modelMenuRefused(before))
        let r13 = walk([olderMistaken, blocked])
        check("R13: a first frame taken for a confirmation, then the pick refused, with no record: refused",
              r13.outcome == .refusedModelScreen && r13.receiptRead == "timeout:none")
        let r15 = walk([pane(again + composer), blocked])
        check("R15: a real confirmation first, then a refusal under the newest echo, with no record: refused the same way",
              modelMenuNewReceipt(pane(again + composer), before: before)
                  && r15.outcome == .refusedModelScreen && r15.receiptRead == "timeout:none")
        check("R13: a notice line under the confirmation is not a refusal",
              !modelMenuRefused(pane(again + ["  ⎿  Background command finished"] + composer)))
    }

    // The same two cases through the whole walk, on a fake menu whose closed screen is a full pane.
    func fullPane(_ stale: [String]) -> FakeModelMenu {
        let menu = FakeModelMenu()
        menu.staleReceipts = stale
        menu.paneHeight = 5
        return menu
    }
    let lagged = fullPane(["Set model to Fable 5.2 for this session only",
                           "Set model to Opus 5.5 for this session only"])
    lagged.resultLag = 1
    let laggedRun = runPick("fable", menu: lagged)
    check("a read with the echo but not the result yet is waited past, and the new result is the one taken",
          laggedRun.outcome.outcome == .modelSet && laggedRun.outcome.detail?.hasPrefix("Fable 5.2") == true
              && lagged.resultLagLeft == 0 && lagged.sPresses == 1)
    let quotedRefusal = fullPane(["Set model to Opus 5.5 for this session only",
                                  "Set model to Haiku 5.5 for this session only"])
    quotedRefusal.blockedReason = "Set model to Fable 5.2 for this session only"
    let quotedRefusalRun = runPick("fable", menu: quotedRefusal)
    check("a refusal that quotes the confirmation is refused through the whole walk, s pressed once",
          quotedRefusalRun.outcome.outcome == .refusedModelScreen && quotedRefusal.sPresses == 1
              && quotedRefusal.unsafeEnters == 0)

    // A wide pane prints its right-hand column on the confirmation's own row (geo, 10:22:14 on
    // 2026-12-01): the receipt ends at the first run of three spaces, which no real line contains.
    check("a receipt stops before the right-hand column of a wide pane",
          modelMenuReceipts("  ⎿  Set model to `Opus 5.5` for this session only with `high` effort"
              + String(repeating: " ", count: 46) + "+50 files edited before this session (show)")
              == ["Set model to `Opus 5.5` for this session only with `high` effort"])

    // A 27-row pane already full of one model's echo and confirmation (the b1af642 review): each pick
    // prints two lines, so a new pick scrolls the window by exactly one pick. The new echo lands on the
    // old echo's row with the same lines above it, and only the result under it tells them apart.
    let periodic = Array(repeating: ["❯ /model", "  ⎿  Set model to Opus 5.5 for this session only"],
                         count: 12).flatMap { $0 }
    let footer = [String(repeating: "─", count: 40), "❯ ", String(repeating: "─", count: 40)]
    func fullScreen(_ picks: [String]) -> String {
        (periodic + picks.flatMap { ["❯ /model", "  ⎿  " + $0] }).suffix(24).joined(separator: "\n")
            + "\n" + footer.joined(separator: "\n")
    }
    func echoRow(_ screen: String) -> Int? {
        screen.components(separatedBy: "\n").lastIndex { $0.trimmingCharacters(in: .whitespaces) == "❯ /model" }
    }
    let fullBefore = fullScreen([])
    let sessionOnly = fullScreen(["Set model to Sonnet 5.5 for this session only"])
    let savedDefault = fullScreen(["Set model to Sonnet 5.5 and saved as your default for new sessions"])
    check("the full-pane fixture puts the new echo on the old echo's row, the same lines above it",
          [sessionOnly, savedDefault].allSatisfy { after in
              let a = after.components(separatedBy: "\n"), b = fullBefore.components(separatedBy: "\n")
              guard a.count == 27, b.count == 27, let ea = echoRow(after), ea == echoRow(fullBefore)
              else { return false }
              return a[..<ea].elementsEqual(b[..<ea]) && a[ea + 1] != b[ea + 1]
          })
    check("a new model's confirmation on a pane full of the old one's is this pick's (S1)",
          modelMenuNewReceipt(sessionOnly, before: fullBefore))
    check("…and so is one saved as the default (S2)",
          modelMenuNewReceipt(savedDefault, before: fullBefore))
    // An older pick's echo, not moved, whose confirmation row only gained right-hand column text (a
    // wide pane, geo 10:22:14 on 2026-12-01): the same result once that column is cut off.
    var widened = fullBefore.components(separatedBy: "\n")
    widened[23] += String(repeating: " ", count: 30) + "+50 files edited before this session (show)"
    check("an older confirmation that only gained right-hand column text is not this pick's (S3)",
          !modelMenuNewReceipt(widened.joined(separator: "\n"), before: fullBefore))
    // The same model picked again on a pane that is nothing but that model's echo and confirmation:
    // before and after are the same text, so this is pinned as a fact about the screen read alone.
    let samePick = fullScreen(["Set model to Opus 5.5 for this session only"])
    check("screen alone cannot tell the same model picked again on a pane full of it (S4)",
          samePick == fullBefore && !modelMenuNewReceipt(samePick, before: fullBefore))
    // The older confirmation reflowed by a narrower pane, nothing of this pick drawn yet (the 12-02
    // review): the result under the older echo is two rows now, its first row still a whole
    // confirmation, and the window is one (or two) rows up. `extra` is a line a busy window prints under it.
    let longResult = "Set model to Opus 5.5 for this session only with high effort"
    let longBefore = (periodic.dropLast(2) + ["❯ /model", "  ⎿  " + longResult]).suffix(24)
        .joined(separator: "\n") + "\n" + footer.joined(separator: "\n")
    func reflowed(extra: [String] = []) -> String {
        var rows = longBefore.components(separatedBy: "\n")
        rows[23] = "  ⎿  Set model to Opus 5.5 for this session only"
        rows.insert(contentsOf: ["     with high effort"] + extra, at: 24)
        return rows.suffix(27).joined(separator: "\n")
    }
    let wrapped = reflowed(), wrappedBusy = reflowed(extra: ["✻ Running… (3s)"])
    check("the reflowed fixtures put the old echo up by the rows added, the same lines above it",
          [(wrapped, 1), (wrappedBusy, 2)].allSatisfy { after, up in
              let a = after.components(separatedBy: "\n"), b = longBefore.components(separatedBy: "\n")
              guard b.count == 27, a.count == 27, let ea = echoRow(after), let eb = echoRow(longBefore),
                    ea == eb - up else { return false }
              return a[..<ea].elementsEqual(b[up ..< up + ea])
          })
    check("an older confirmation only reflowed by a narrower pane is not this pick's (S5)",
          !modelMenuNewReceipt(wrapped, before: longBefore))
    check("…nor is it with a line of a busy window under it that was not there before (S5)",
          !modelMenuNewReceipt(wrappedBusy, before: longBefore))
    check("…while the same model picked again with an effort level, its result longer, is this pick's (S6)",
          modelMenuNewReceipt(fullScreen(["Set model to Opus 5.5 for this session only with high effort"]),
                              before: fullBefore))

    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-sessionmodelreceipt-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let log = dir.appendingPathComponent("input.log")
    let t0 = Date(timeIntervalSince1970: 1_786_571_200)

    // MARK: - A pick waits for the turn to close, not just end (B-5943)

    /// One line against a session whose turn-end record is in. `settled` nil leaves the parameter
    /// out, which is what a caller that forgot it gets.
    func gated(_ key: String, pick: Bool, session: SupervisedState = .working,
               settled: Bool?) -> (picked: Int, typed: [String], answered: Bool) {
        try? writeSessionInputRequest(
            pick ? SessionInputRequest(epoch: 1_786_571_200_100, text: "/model", waitSeconds: 6,
                                       intent: sessionModelRequestIntent, composerOnly: true,
                                       model: "sonnet", effort: "high")
                 : SessionInputRequest(epoch: 1_786_571_200_100, text: "hello", waitSeconds: 6),
            sessionKey: key, dir: dir)
        var input = SessionInputState(sessionKey: key, servedEpoch: 0)
        var picked = 0
        var typed: [String] = []
        let pickModel: (SessionInputRequest, SessionInputDraftGuard) -> SessionModelPickOutcome = { _, _ in
            picked += 1
            return SessionModelPickOutcome(outcome: .modelSet, detail: "Sonnet 5.5 with high effort",
                                           typed: true)
        }
        let inject: (String, SessionInputDraftGuard) -> SessionInputInjection = { text, _ in
            typed.append(text)
            return .done
        }
        if let settled {
            applySessionInput(&input, session: session, quiet: .quiet, turnEnded: { true },
                              turnSettled: { settled }, keyboardIdle: true, relaunchPlanned: false,
                              draftSuspected: false, waitingOnPerson: false, composerOnlyDialog: false,
                              dir: dir, log: log, now: t0.addingTimeInterval(1), pickModel: pickModel,
                              inject: inject)
        } else {
            applySessionInput(&input, session: session, quiet: .quiet, turnEnded: { true },
                              keyboardIdle: true, relaunchPlanned: false, draftSuspected: false,
                              waitingOnPerson: false, composerOnlyDialog: false, dir: dir, log: log,
                              now: t0.addingTimeInterval(1), pickModel: pickModel, inject: inject)
        }
        let answered = readSessionInputResult(sessionKey: key, dir: dir) != nil
        clearSessionInputResult(sessionKey: key, dir: dir)
        return (picked, typed, answered)
    }
    let held = gated("9710", pick: true, settled: false)
    check("a pick waits while the turn has ended but the Stop hooks have not returned",
          held.picked == 0 && held.typed.isEmpty && !held.answered)
    let released = gated("9711", pick: true, settled: true)
    check("…and is driven once the turn has closed",
          released.picked == 1 && released.typed.isEmpty && released.answered)
    let plainLine = gated("9712", pick: false, settled: false)
    check("a plain line still goes on the turn's end alone",
          plainLine.picked == 0 && plainLine.typed == ["hello"] && plainLine.answered)
    let forgot = gated("9713", pick: true, settled: nil)
    check("a caller that does not say whether the turn closed holds the pick",
          forgot.picked == 0 && !forgot.answered)
    let idle = gated("9714", pick: true, session: .idle, settled: false)
    check("…until the board reads the session idle, the 30s fallback",
          idle.picked == 1 && idle.answered)
    try? FileManager.default.removeItem(at: dir)
}
