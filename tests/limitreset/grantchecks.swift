import Foundation

// Claude Code 2.1.332's reset sentences: the renamed "5-hour" weekly reset and the granted-resets
// family (`tengu_cedar_ember`), over the matcher, the record and the ageing rules.
//
// EVERY SENTENCE HERE IS SYNTHESIZED FROM 2.1.332 STRINGS: the binary's own templates (its `Lb`,
// `QSe` and `/limit-reset` handler constants) filled the way its own fill function does, with dates
// in the shapes its formatter call produces under Bun ("Dec 15", "Dec 11 at 10pm", "Jan 4, 2027",
// no zone suffix). No transcript on this machine holds a real one yet (B-5647). They are written out
// literally rather than built from `LimitResetPhrase`, for the reason limitresetchecks.swift gives.

func runGrantChecks() {
    let t0 = Date(timeIntervalSince1970: 1_795_000_000)   // 2026-11-18, a fixed clock
    let day: TimeInterval = 86_400
    var local = Calendar(identifier: .gregorian)
    local.timeZone = .current

    func outcome(_ text: String) -> LimitResetOutcome? { limitResetSignal(inText: text) }
    func grants(_ text: String) -> GrantEvidence? {
        if case .grants(let evidence)? = outcome(text) { return evidence }
        return nil
    }
    func held(_ text: String) -> (Bool, Date?) {
        if case .held(let expiry)? = grants(text) { return (true, expiry) }
        return (false, nil)
    }
    func counted(_ text: String) -> (GrantCount, Date?)? {
        if case .count(let count, let expiry, _)? = grants(text) { return (count, expiry) }
        return nil
    }
    func ymdh(_ date: Date?) -> [Int]? {
        date.map { d in [.year, .month, .day, .hour].map { local.component($0, from: d) } }
    }

    // MARK: - The renamed weekly reset (nifty), synthesized from 2.1.332 strings

    let niftyReset = "5-hour limit reset · next reset available Dec 11 at 10pm · your weekly limit still applies"
    let niftyUsed = "Weekly reset used · available again Dec 11 at 10pm"
    let niftyUnavailable = "A 5-hour limit reset isn't available right now."
    let niftyLogin = "Couldn't reset your 5-hour limit with this login · run /login, then try again"
    let niftyTransient = "Couldn't reset your 5-hour limit right now · try again in a moment"
    let niftyInProgress = "Your 5-hour limit is already being reset · one moment"
    let niftyNotice = "/limit-reset to reset your 5-hour limit now · uses weekly limit · 1/week"

    if case .reset(let next)? = outcome(niftyReset) {
        expect(ymdh(next).map { $0[1...3] == [12, 11, 22] } == true,
               "2.1.332 success (synthesized from 2.1.332 strings) is a reset with its date")
    } else { expect(false, "2.1.332 success (synthesized from 2.1.332 strings) is a reset with its date") }
    if case .alreadyUsed(let again)? = outcome(niftyUsed) {
        expect(again != nil, "2.1.332 spent line (synthesized from 2.1.332 strings) is already used, dated")
    } else { expect(false, "2.1.332 spent line (synthesized from 2.1.332 strings) is already used, dated") }
    // COLLISION 1: the refusal holds the success fragment "5-hour limit reset".
    expect(outcome(niftyUnavailable) == .unavailable,
           "2.1.332 refusal is unavailable, not a reset (it contains the success fragment)")
    expect(outcome(niftyLogin) == .loginRequired, "2.1.332 login refusal is login required")
    expect(outcome(niftyTransient) == .transient, "2.1.332 try-again line is transient")
    expect(outcome(niftyInProgress) == .inProgress, "2.1.332 one-moment line is in progress")
    expect(outcome(niftyNotice) == .noticeAvailable, "2.1.332 wall notice is a reset to spend")

    // MARK: - Granted resets (cedar), synthesized from 2.1.332 strings

    let cedarSuccess = "5-hour limit reset · your weekly reset day stays Dec 1 at 5pm · 2 five-hour resets left"
    let cedarStillAt = "Weekly reset used · you're still at your weekly limit until Dec 3 · 1 weekly reset left"
    let cedarAlready = "That reset was already used · nothing changed just now · 3 full resets left"
    let cedarSpent = "Reset used · no resets left"
    let cedarKeptChoice = "Resets kept · run /limit-reset when you want one · first expires Dec 15 at 4pm"
    let cedarKept = "Full reset kept · run /limit-reset at a limit to use it · use by Dec 20 at 9am"
    let cedarKeptAnytime = "Fable reset kept · run /limit-reset whenever you want to use it · use by Dec 20 at 9am"
    let cedarSaved = "You have a reset saved for when you reach a usage limit · run /limit-reset when you do"
    let cedarNotice = "/limit-reset to use your 5-hour reset · 2 left · use by Dec 15"
    let cedarNoticeMany = "/limit-reset · 2 five-hour, 1 full resets · first expires Dec 15"
    let cedarUnusable = "Your reset can't be used right now · 3 resets left · use by Jan 4, 2027"
    let cedarNone = "No reset to use · you're not at a usage limit right now"
    let cedarNoneBare = "No reset to use"
    let cedarHeld = ["None of your resets refill your Fable limit",
                     "Your reset can't be used for this limit right now",
                     "Your reset doesn't refill your 5-hour limit, so it can't be used until that resets",
                     "Your full reset can't be used right now · try again later"]
    let cedarLogin = "Couldn't reset your limits with this login · run /login, then try again"
    let cedarTransient = ["Couldn't reset your limits · nothing was used · try again in a moment",
                          "Couldn't confirm the reset went through · if you're still at the limit in a moment, try again",
                          "Still couldn't confirm your reset · nothing more was used · if your limits aren't refilled in a few minutes, contact support"]
    let cedarInProgress = "Your limits are already being reset · one moment"

    // COLLISION 2: the granted success line holds "5-hour limit reset".
    expect(grants(cedarSuccess) == .count(.kind(.fiveHour, 2), expiry: nil, spent: true),
           "granted success is a spent grant with 2 five-hour left, not a weekly reset")
    // COLLISION 3: "Weekly reset used · you're still at your…" holds the old spent line.
    expect(grants(cedarStillAt) == .count(.kind(.weekly, 1), expiry: nil, spent: true),
           "still-at-limit line is a spent grant with 1 weekly left, not 'already used'")
    expect(grants(cedarAlready) == .count(.kind(.full, 3), expiry: nil, spent: false),
           "already-used grant keeps the count: 3 full left")
    expect(grants(cedarSpent) == .count(.total(0), expiry: nil, spent: false),
           "'Reset used · no resets left' counts zero across every kind")
    let keptChoice = held(cedarKeptChoice)
    expect(keptChoice.0 && ymdh(keptChoice.1).map { $0[1...3] == [12, 15, 16] } == true,
           "kept-choice line holds resets, first expiring Dec 15 4pm")
    expect(held(cedarKept).0 && held(cedarKept).1 != nil, "a kept full reset is held with its use-by")
    expect(held(cedarKeptAnytime).0 && held(cedarKeptAnytime).1 != nil,
           "…and the anytime form is held with its use-by too")
    expect(grants(cedarSaved) == .held(expiry: nil), "the saved-reset line proves one is held, no count")
    let notice = counted(cedarNotice)
    expect(notice?.0 == .kind(.fiveHour, 2) && ymdh(notice?.1).map { $0[1...3] == [12, 15, 23] } == true,
           "granted notice: 2 five-hour left, use by the end of Dec 15")
    let many = counted(cedarNoticeMany)
    expect(many?.0 == .total(3) && many?.1 != nil,
           "held list '2 five-hour, 1 full resets' sums to 3 with its first expiry")
    let unusable = counted(cedarUnusable)
    expect(unusable?.0 == .total(3) && ymdh(unusable?.1) == [2027, 1, 4, 23],
           "unusable line: 3 left, use by Jan 4 2027 (year named)")
    expect(grants(cedarNone) == .count(.total(0), expiry: nil, spent: false)
            && grants(cedarNoneBare) == .count(.total(0), expiry: nil, spent: false),
           "'No reset to use' counts zero, with or without its tail")
    for sentence in cedarHeld {
        expect(grants(sentence) == .held(expiry: nil), "held without a count: \(sentence)")
    }
    // B-5647 N1, a design change: this refusal is about the granted family's command, so it proves the
    // command exists and nothing about the stock; it no longer clears the weekly reset as a login refusal.
    expect(outcome(cedarLogin) == .grants(.nothing), "granted login refusal proves the command, nothing more")
    for sentence in cedarTransient {
        expect(outcome(sentence) == .transient, "granted failure settles nothing: \(sentence.prefix(40))")
    }
    expect(outcome(cedarInProgress) == .inProgress, "granted in-progress line is in progress")
    let spentNames = [GrantEvidence.count(.total(1), expiry: nil, spent: true), .spentUncounted]
        .map { LimitResetOutcome.grants($0).signalName }
    let stockNames = [GrantEvidence.count(.total(1), expiry: nil, spent: false), .held(expiry: nil), .nothing]
        .map { LimitResetOutcome.grants($0).signalName }
    expect(spentNames.allSatisfy { $0 == LimitResetSignalName.grantSpent }
            && stockNames.allSatisfy { $0 == LimitResetSignalName.grants },
           "a spent grant and a count are remembered by different names")
    // An earlier try that went through after all spent one, with no count (B-5647, ruled a spend).
    let earlierWent = "Your earlier reset went through after all · checking your limits now"
    expect(grants(earlierWent) == .spentUncounted, "an earlier reset that went through after all is an uncounted spend")

    // AND THE GRANTED SENTENCES THAT SAY NOTHING ABOUT THE STOCK.
    let silent = ["Your 5-hour reset is no longer on offer · nothing was used",
                  "This limit may have lifted already · checking your limits now · run /limit-reset again in a moment to use your reset anyway",
                  "Resets can't be used while you continue at lower priority · run /limit-reset after that ends",
                  "Your reset only works at a usage limit, and you're not at one now · nothing was used",
                  "Couldn't check for a reset right now · try again in a moment",
                  "This reset isn't available any more · nothing was used",
                  "A different reset is on offer now · nothing was used · run /limit-reset again to see it",
                  "Your limit had already reset on its own · nothing was used",
                  "Your limits are clear",
                  "Another reset was just started on your account · this one wasn't used · try again in a minute",
                  "This reset isn't available any more · your earlier try may have gone through · checking your limits now",
                  "No 5-hour reset to use · you can use a full reset",
                  "You've hit your 5-hour limit · resets 9pm"]
    for sentence in silent {
        expect(outcome(sentence) == nil, "says nothing about the stock: \(sentence.prefix(50))")
    }

    // MARK: - The prefilter lets every new sentence reach the matcher

    let all = [niftyReset, niftyUsed, niftyUnavailable, niftyLogin, niftyTransient, niftyInProgress,
               niftyNotice, cedarSuccess, cedarStillAt, cedarAlready, cedarSpent, cedarKeptChoice,
               cedarKept, cedarKeptAnytime, cedarSaved, cedarNotice, cedarNoticeMany, cedarUnusable,
               cedarNone, cedarLogin, cedarInProgress] + cedarHeld + cedarTransient
    for sentence in all {
        expect(limitResetPrefilter.contains { sentence.contains($0) },
               "the prefilter lets through: \(sentence.prefix(50))")
    }

    // MARK: - Which wall (2.1.332 renamed the 5-hour one)

    expect(capScope(ofBody: "You've hit your 5-hour limit · resets 9pm (Asia/Taipei)") == .session,
           "the 2.1.332 5-hour wall (synthesized from 2.1.332 strings) is the session one")
    expect(capScope(ofBody: "You've hit your session limit · resets 9pm (Asia/Taipei)") == .session,
           "…and the older wording still is")
    expect(capScope(ofBody: "You've hit your weekly limit · resets Dec 1 at 5am (Asia/Taipei)") == .weekly,
           "the weekly wall is still weekly")
    expect(capScope(ofBody: "You've hit your Fable limit · resets Dec 1 at 5am") == .model,
           "a model wall is still the model one")

    // MARK: - Dates in 2.1.332's shapes

    func stamp(_ text: String, now: Date = t0) -> Date? { limitResetStamp(after: "by ", in: text, now: now) }
    expect(ymdh(stamp("by Dec 15")) == [2026, 12, 15, 23], "a bare date is the end of that day")
    expect(ymdh(stamp("by Jan 4, 2027")) == [2027, 1, 4, 23], "…and a named year is that year")
    expect(ymdh(stamp("by Dec 28, 2027 at 9pm")) == [2027, 12, 28, 21], "a year before ' at ' is read")
    expect(ymdh(stamp("by Dec 11 at 10:40pm")) == [2026, 12, 11, 22], "the minutes form still reads")
    if let zoned = stamp("by Dec 15 (Asia/Taipei)") {
        var taipei = Calendar(identifier: .gregorian)
        taipei.timeZone = TimeZone(identifier: "Asia/Taipei")!
        expect(taipei.component(.day, from: zoned) == 15 && taipei.component(.hour, from: zoned) == 23,
               "a bare date with a zone ends that day in that zone")
    } else { expect(false, "a bare date with a zone ends that day in that zone") }
    expect(stamp("by tomorrow") == nil, "an unknown shape is still nil")

    // MARK: - The record (additive only)

    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-grants-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try? Data(#"{"state":"used","nextAvailableAt":"2026-12-01T00:00:00Z","enabledSeenAt":"2026-11-18T00:00:00Z","observedAt":"2026-11-18T00:00:00Z","lastSignal":"reset"}"#.utf8)
        .write(to: limitResetFile(accountID: "claude:.old", dir: dir))
    let old = readLimitReset(accountID: "claude:.old", dir: dir)
    expect(old?.state == .used && old?.lastSignal == "reset" && old?.nextAvailableAt != nil,
           "a record from before granted resets keeps every old value")
    expect(old.map { $0.grantsLeft == nil && $0.grantsHeld == nil && $0.grantKind == nil
                     && $0.grantKindLeft == nil && $0.grantsFirstExpiry == nil
                     && $0.grantsObservedAt == nil } == true, "…and reads every new field as nil")
    var full = LimitResetRecord(state: .used, nextAvailableAt: t0, enabledSeenAt: t0, observedAt: t0,
                                lastSignal: "reset")
    full.grantsLeft = 2; full.grantsHeld = true; full.grantKind = "full"; full.grantKindLeft = 1
    full.grantsFirstExpiry = t0.addingTimeInterval(day); full.grantsObservedAt = t0
    writeLimitReset(full, accountID: "claude:.new", dir: dir)
    expect(readLimitReset(accountID: "claude:.new", dir: dir) == full, "a new record round-trips field by field")
    let written = (try? String(contentsOf: limitResetFile(accountID: "claude:.new", dir: dir), encoding: .utf8)) ?? ""
    expect(["\"state\"", "\"nextAvailableAt\"", "\"enabledSeenAt\"", "\"observedAt\"",
            "\"lastSignal\""].allSatisfy(written.contains),
           "the old key names are written unchanged")

    // MARK: - Folding a granted sentence

    func fold(_ record: LimitResetRecord?, _ text: String, at when: Date = t0) -> LimitResetRecord? {
        outcome(text).flatMap { limitResetFold(record, outcome: $0, now: when) }
    }
    let weekly = LimitResetRecord(state: .used, nextAvailableAt: t0.addingTimeInterval(3 * day),
                                  enabledSeenAt: t0, observedAt: t0, lastSignal: "reset")
    let afterNone = fold(weekly, cedarNone, at: t0.addingTimeInterval(day))
    expect(afterNone?.state == .used && afterNone?.nextAvailableAt == weekly.nextAvailableAt
            && afterNone?.observedAt == t0, "a granted sentence leaves the weekly reset and its clock alone")
    expect(afterNone?.grantsLeft == 0 && afterNone?.grantsObservedAt == t0.addingTimeInterval(day)
            && afterNone?.lastSignal == LimitResetSignalName.grants, "…and writes its own count and clock")
    expect(fold(LimitResetRecord(state: .notEnabled, observedAt: t0), cedarSaved)?.state == .unknown,
           "a granted sentence proves the command exists, so not-enabled becomes unknown")
    let total = fold(nil, cedarNoticeMany)
    let byKind = fold(total, cedarAlready)
    expect(byKind?.grantsLeft == nil && byKind?.grantKind == "full" && byKind?.grantKindLeft == 3,
           "a per-kind count clears the total (one never converts into the other)")
    let backToTotal = fold(byKind, cedarSpent)
    expect(backToTotal?.grantsLeft == 0 && backToTotal?.grantKind == nil && backToTotal?.grantKindLeft == nil,
           "…and a total clears the per-kind pair")
    let heldAfter = fold(total, cedarSaved)
    expect(heldAfter?.grantsLeft == 3 && heldAfter?.grantsCountObservedAt == total?.grantsCountObservedAt,
           "a bare 'held' leaves an earlier nonzero count standing, on its own clock")
    let zeroThenHeld = fold(fold(nil, cedarSpent), cedarSaved)
    expect(zeroThenHeld?.grantsLeft == nil && zeroThenHeld?.grantsHeld == true,
           "…but drops an all-kinds zero, which 'one held' contradicts")
    expect(total?.grantsFirstExpiry != nil && fold(total, cedarSuccess)?.grantsFirstExpiry == nil,
           "a spent reset with no date clears the first expiry")
    expect(fold(total, cedarKeptChoice)?.grantsFirstExpiry != total?.grantsFirstExpiry,
           "a sentence with a date replaces the first expiry")
    expect(fold(total, cedarTransient[0]) == total, "a granted failure leaves the record exactly as it was")

    // MARK: - Review replays (B-5647, fix of cd4f34a): the row figure after a sequence of sentences

    func rowCount(_ record: LimitResetRecord?, _ now: Date) -> String? {
        claudeResetCount(claudeResetSummary(state: .unknown, nextAvailableAt: nil,
                                            grants: limitResetGrantsEffective(record, now: now)))
    }
    // #1a: "none left" then "one saved" drew 0.
    let zeroSaved = fold(fold(nil, cedarSpent), cedarSaved, at: t0.addingTimeInterval(60))
    let zeroSavedReading = limitResetGrantsEffective(zeroSaved, now: t0.addingTimeInterval(120))
    print("REPLAY #1a zero then saved -> \(rowCount(zeroSaved, t0.addingTimeInterval(120)) ?? "nil")")
    expect(zeroSavedReading?.left == nil && zeroSavedReading?.held == true
            && rowCount(zeroSaved, t0.addingTimeInterval(120)) != claudeResetNoneMark,
           "#1a: a saved reset after 'no resets left' reads held, not zero")
    // #1b: a held line eight days on revived a count read eight days ago.
    let threeLeft = "Reset used · 3 resets left"
    let eightDays = t0.addingTimeInterval(8 * day)
    let staleThree = fold(fold(nil, threeLeft), cedarSaved, at: eightDays)
    let staleThreeReading = limitResetGrantsEffective(staleThree, now: eightDays)
    print("REPLAY #1b 3 then saved 8d later -> \(rowCount(staleThree, eightDays) ?? "nil")")
    expect(staleThreeReading?.left == nil && staleThreeReading?.held == true
            && rowCount(staleThree, eightDays) != "3",
           "#1b: a held line does not revive a count older than a week")
    // #1c control: a fresh nonzero count survives a held line.
    expect(limitResetGrantsEffective(fold(fold(nil, threeLeft), cedarSaved, at: t0.addingTimeInterval(60)),
                                     now: t0.addingTimeInterval(120))?.left == 3,
           "#1c: a fresh nonzero count survives a held line")
    // #1d: the count has its own clock, and a count without one is not a count.
    expect(fold(nil, threeLeft)?.grantsCountObservedAt == t0, "#1d: a count stamps its own clock")
    try? Data(#"{"state":"unknown","observedAt":"2026-11-18T00:00:00Z","grantsLeft":2,"grantsObservedAt":"2026-11-18T00:00:00Z"}"#.utf8)
        .write(to: limitResetFile(accountID: "claude:.precount", dir: dir))
    let preCount = readLimitReset(accountID: "claude:.precount", dir: dir)
    expect(preCount?.grantsLeft == 2 && preCount?.grantsCountObservedAt == nil
            && limitResetGrantsEffective(preCount, now: preCount!.grantsObservedAt!.addingTimeInterval(day)) == nil,
           "#1d: a count without its own clock is not read (no released build wrote one)")
    // #2: an old use-by date hid every count read after it.
    let expired = fold(nil, cedarUnusable)
    let later = expired!.grantsFirstExpiry!.addingTimeInterval(1)
    let afterExpiry: [(String, String)] = [(cedarNoneBare, claudeResetNoneMark), ("Reset used · 1 reset left", "1"),
                                           (cedarAlready, "3"),
                                           ("That reset was already used · nothing changed just now · 2 full resets left", "2")]
    for (text, figure) in afterExpiry {
        let read = fold(expired, text, at: later)
        print("REPLAY #2 after expiry '\(text.prefix(30))' -> \(rowCount(read, later) ?? "nil")")
        expect(read?.grantsFirstExpiry == nil && rowCount(read, later) == figure,
               "#2: '\(text.prefix(40))' read after the old use-by draws \(figure)")
    }
    expect(limitResetGrantsEffective(fold(expired, cedarNoneBare, at: later), now: later)?.left == 0,
           "#2: 'No reset to use' after the old use-by reads zero")
    // #2 guard: a held line read after the expiry it carries is not judged by that expiry.
    let keptHeld = fold(nil, cedarKeptChoice)
    let keptExpiry = keptHeld!.grantsFirstExpiry!
    let keptAgain = fold(keptHeld, cedarSaved, at: keptExpiry.addingTimeInterval(1))
    // The lapsed stock's date goes with it (GrantStock: an aged fact is never carried into the next).
    expect(keptAgain?.grantsFirstExpiry == nil
            && limitResetGrantsEffective(keptAgain, now: keptExpiry.addingTimeInterval(2))?.held == true,
           "#2 guard: held, re-read after its first expiry, is still held")
    expect(limitResetGrantsEffective(keptHeld, now: keptExpiry.addingTimeInterval(2)) == nil,
           "#2 guard: …while held read only before that expiry has lapsed")

    // MARK: - Ageing

    var aged = LimitResetRecord(observedAt: t0)
    aged.grantsLeft = 2; aged.grantsObservedAt = t0; aged.grantsCountObservedAt = t0
    expect(limitResetGrantsEffective(aged, now: t0.addingTimeInterval(6 * day))?.left == 2,
           "a count holds for a week")
    expect(limitResetGrantsEffective(aged, now: t0.addingTimeInterval(8 * day)) == nil,
           "…and past a week reads as not knowing")
    aged.grantsFirstExpiry = t0.addingTimeInterval(day)
    expect(limitResetGrantsEffective(aged, now: t0.addingTimeInterval(2 * day)) == nil,
           "a count past its first expiry is no longer the count")
    expect(limitResetGrantsEffective(LimitResetRecord(state: .available, observedAt: t0), now: t0) == nil,
           "a record no granted sentence ever wrote has no granted reading")
    var kindOnly = LimitResetRecord(observedAt: t0)
    kindOnly.grantKind = "full"; kindOnly.grantKindLeft = 1; kindOnly.grantsObservedAt = t0
    kindOnly.grantsCountObservedAt = t0
    let kindReading = limitResetGrantsEffective(kindOnly, now: t0)
    expect(kindReading?.left == 1 && kindReading?.leftIsKindOnly == true && kindReading?.kind == .full,
           "a one-kind count says it is one kind only")

    // MARK: - c1 replay: transcript lines (synthesized from 2.1.332 strings) end to end

    func localCommandLine(_ text: String) -> Substring {
        let object: [String: Any] = ["type": "system", "subtype": "local_command",
                                     "content": "<local-command-stdout>\(text)</local-command-stdout>"]
        return Substring(String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!)
    }
    func replay(_ text: String) -> LimitResetRecord? {
        limitResetSignal(inLine: localCommandLine(text)).flatMap { limitResetFold(nil, outcome: $0, now: t0) }
    }
    let replayed = [("redeemed", niftyReset), ("spent", niftyUsed)].map { name, text in
        (name, limitResetEffective(replay(text), now: t0.addingTimeInterval(60)))
    }
    for (name, state) in replayed {
        print("REPLAY c1 \(name) -> \(state)")
        expect(state == .used, "c1 replay (synthesized from 2.1.332 strings): the \(name) line is no longer unknown")
    }
    let noneReading = limitResetGrantsEffective(replay(cedarNone), now: t0.addingTimeInterval(60))
    print("REPLAY c1 none -> \(String(describing: noneReading))")
    expect(noneReading?.left == 0,
           "c1 replay (synthesized from 2.1.332 strings): 'No reset to use' reads zero left, not nil")
    let successReading = limitResetGrantsEffective(replay(cedarSuccess), now: t0.addingTimeInterval(60))
    print("REPLAY c1 grant success -> \(String(describing: successReading))")
    expect(successReading?.left == 2 && successReading?.kind == .fiveHour,
           "c1 replay (synthesized from 2.1.332 strings): a granted success reads its count")

    // MARK: - Every stored shape by every next reading (B-5647)

    // R1: a reading that only says "held" never turns no count into a count (same now, before and
    // after the fold). R2: an effective first expiry is nil or still ahead. Each cell also asserts
    // the count and the date it must read.
    let counts: [(String, total: Int?, kindLeft: Int?)] = [
        ("no count", nil, nil), ("3 in all", 3, nil), ("0 in all", 0, nil), ("1 full", nil, 1),
    ]
    enum Expiry: String, CaseIterable { case none, ahead, lapsedSinceRead, passedBeforeRead }
    let ahead = t0.addingTimeInterval(2 * day)
    let nexts: [(String, GrantEvidence)] = [
        ("total", .count(.total(5), expiry: ahead, spent: false)),
        ("one kind", .count(.kind(.weekly, 2), expiry: nil, spent: false)),
        ("held, dated ahead", .held(expiry: ahead)),
        ("held, undated", .held(expiry: nil)),
        ("spent, counted", .count(.total(4), expiry: nil, spent: true)),
        ("spent, uncounted", .spentUncounted),
    ]
    var cells = 0
    var broken: [String: [String]] = [:]
    func check(_ holds: Bool, _ rule: String, _ cell: String) {
        if !holds { broken[rule, default: []].append(cell) }
    }
    for (countName, total, kindLeft) in counts {
        for hasCountClock in [true, false] {
            for expiryShape in Expiry.allCases {
                for age in [day, 8 * day] {
                    let clock = t0.addingTimeInterval(-age)
                    var start = LimitResetRecord(observedAt: clock)
                    start.grantsLeft = total
                    start.grantKindLeft = kindLeft
                    start.grantKind = kindLeft == nil ? nil : "full"
                    start.grantsHeld = total == nil && kindLeft == nil ? true : nil
                    start.grantsObservedAt = clock
                    start.grantsCountObservedAt = hasCountClock ? clock : nil
                    switch expiryShape {
                    case .none: break
                    case .ahead: start.grantsFirstExpiry = t0.addingTimeInterval(day)
                    case .lapsedSinceRead: start.grantsFirstExpiry = t0.addingTimeInterval(-60)
                    case .passedBeforeRead: start.grantsFirstExpiry = clock.addingTimeInterval(-60)
                    }
                    let before = limitResetGrantsEffective(start, now: t0)
                    for (nextName, evidence) in nexts {
                        cells += 1
                        let cell = "\(countName), clock \(hasCountClock ? "set" : "missing"), expiry "
                            + "\(expiryShape), age \(Int(age / day))d -> \(nextName)"
                        let folded = limitResetFold(start, outcome: .grants(evidence), now: t0)
                        let after = limitResetGrantsEffective(folded, now: t0)
                        for effective in [before, after] {
                            check(effective?.firstExpiry.map { $0 > t0 } ?? true, "R2", cell)
                        }
                        switch evidence {
                        case .held(let newExpiry):
                            check(before?.left != nil || after?.left == nil, "R1", cell)
                            // "None left" and "one held" cannot both be true.
                            check(after?.left == (total == 0 ? nil : before?.left), "count", cell)
                            // A nonzero count stands for itself (asking spends nothing), else held shows.
                            check(after?.held == true || (after?.left ?? 0) > 0, "held or count shows", cell)
                            // The kept date is the one of a held or nonzero stock it still describes.
                            let describes = before != nil && before?.left != 0 && expiryShape == .ahead
                            let kept = describes ? start.grantsFirstExpiry : nil
                            check(after == nil || after?.firstExpiry == newExpiry ?? kept, "date", cell)
                        case .count(let count, let expiry, _):
                            check(after?.left == count.left, "count", cell)
                            check(after == nil || after?.firstExpiry == expiry, "date", cell)
                        case .spentUncounted:
                            // A spend that names no number leaves the stock unknown: nothing is held.
                            check(after == nil && folded?.grantsHeld == nil, "spent drops held", cell)
                        case .nothing:
                            break
                        }
                    }
                }
            }
        }
    }
    expect(cells == 4 * 2 * 4 * 2 * 6, "matrix: every cell ran (\(cells))")
    for rule in ["R1", "R2", "count", "held or count shows", "spent drops held", "date"] {
        let failed = broken[rule] ?? []
        for cell in failed.prefix(3) { print("MATRIX \(rule): \(cell)") }
        expect(failed.isEmpty, "matrix \(rule): \(failed.count) bad check(s) over \(cells) cells")
    }

    // MARK: - The card's line, every cell (four weekly states by five granted readings)

    let back = t0.addingTimeInterval(3 * day)
    let expiry = t0.addingTimeInterval(2 * day)
    let readings: [(String, LimitResetGrants?, ClaudeResetSummaryPart?)] = [
        ("none read", nil, nil),
        ("zero", LimitResetGrants(left: 0, leftIsKindOnly: false, kind: nil, held: false,
                                  firstExpiry: expiry, observedAt: t0),
         .grantsLeft(0, kind: nil, firstExpiry: nil)),
        ("3 in all", LimitResetGrants(left: 3, leftIsKindOnly: false, kind: .full, held: false,
                                      firstExpiry: expiry, observedAt: t0),
         .grantsLeft(3, kind: nil, firstExpiry: expiry)),
        ("1 full", LimitResetGrants(left: 1, leftIsKindOnly: true, kind: .full, held: false,
                                    firstExpiry: expiry, observedAt: t0),
         .grantsLeft(1, kind: .full, firstExpiry: expiry)),
        ("held", LimitResetGrants(left: nil, leftIsKindOnly: false, kind: nil, held: true,
                                  firstExpiry: expiry, observedAt: t0),
         .grantsHeld(firstExpiry: expiry)),
    ]
    let weeklyHalves: [(LimitResetState, ClaudeResetSummaryPart?)] = [
        (.available, .weeklyAvailable), (.used, .weeklyUsed(back: back)), (.notEnabled, nil), (.unknown, nil),
    ]
    for (state, weeklyPart) in weeklyHalves {
        for (name, reading, grantPart) in readings {
            let expected = [weeklyPart, grantPart].compactMap { $0 }
            expect(claudeResetSummary(state: state, nextAvailableAt: back, grants: reading) == expected,
                   "card line: weekly \(state) x granted \(name) -> \(expected.count) part(s)")
        }
    }
    expect(claudeResetSummary(state: .used, nextAvailableAt: nil, grants: nil).isEmpty,
           "a spent weekly reset with no return date draws nothing")

    // The list row's figure (B-5647): a nonzero granted count wins, then the weekly reset, then a
    // filled dot for one held, and only then the hollow "none now" dot (style A, 2026-11-28).
    let rowCounts: [([ClaudeResetSummaryPart], String?)] = [
        ([], nil),
        ([.weeklyAvailable, .grantsLeft(2, kind: .fiveHour, firstExpiry: expiry)], "2"),
        ([.grantsLeft(0, kind: nil, firstExpiry: nil)], claudeResetNoneMark),
        ([.weeklyAvailable], "1"),
        ([.weeklyUsed(back: back)], claudeResetNoneMark),
        ([.weeklyUsed(back: back), .grantsHeld(firstExpiry: expiry)], claudeResetHeldMark),
        ([.grantsHeld(firstExpiry: nil)], claudeResetHeldMark),
    ]
    for (parts, count) in rowCounts {
        expect(claudeResetCount(parts) == count,
               "row figure: \(parts.count) part(s) -> \(count ?? "nothing drawn")")
    }
    expect(claudeResetCount([.weeklyAvailable, .grantsLeft(0, kind: nil, firstExpiry: nil)]) == "1",
           "row figure: the weekly reset available is not hidden by zero granted left")
    expect(claudeResetCount([.weeklyUsed(back: back), .unusedHeld(checkedAt: back)]) == claudeResetHeldMark,
           "row figure: an unused reset held is not hidden by the weekly one spent")
}
