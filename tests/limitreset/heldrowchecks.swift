import Foundation

// The list row's Claude reset mark (B-5647), cell by cell: every starting state Tally can be in,
// built by folding a real sentence a day earlier, then one new sentence, cached grant or unused-reset
// check, read at a fixed clock. The cell ids (A sentences, B cached grants, C the unused-reset check,
// E time passing, X sources combined) are the transition table's in the B-5647 plan, and each
// expectation is what the mark should SAY, not what the code did when the table was drawn. A
// "known residue" cell pins behaviour that is known to be wrong and deliberately left for later, so a
// change to it is seen.
//
// Marks: a number is resets left, the filled dot one held with no count, the hollow dot none now,
// "" the faint arrow (switched on, nothing read), nil nothing drawn.

func runHeldRowChecks() {
    let t0 = Date(timeIntervalSince1970: 1_795_000_000)   // 2026-11-18, the clock grantchecks uses
    let day: TimeInterval = 86_400, hour: TimeInterval = 3_600
    let filled = claudeResetHeldMark, hollow = claudeResetNoneMark, faint = ""

    // The row, as AccountFacts.claudeResetRow computes it.
    func mark(_ record: LimitResetRecord?, _ local: ClaudeLocalResetFacts, _ now: Date) -> String? {
        claudeResetCount(claudeResetSummary(state: limitResetEffective(record, now: now),
                                            nextAvailableAt: record?.nextAvailableAt,
                                            grants: nil, local: local,
                                            stock: limitResetGrantStock(record, now: now), now: now))
    }
    func cell(_ id: String, _ what: String, _ record: LimitResetRecord?, _ local: ClaudeLocalResetFacts,
              now: Date = t0, want: String?) {
        let got = mark(record, local, now)
        let shown: (String?) -> String = { $0.map { $0.isEmpty ? "faint" : $0 } ?? "nothing" }
        if got != want { print("  \(id) drew \(shown(got)), want \(shown(want))") }
        expect(got == want, "row \(id): \(what) -> \(shown(want))")
    }
    func fold(_ record: LimitResetRecord?, _ text: String, at: Date) -> LimitResetRecord? {
        guard let outcome = limitResetSignal(inText: text) else { return record }
        return limitResetFold(record, outcome: outcome, now: at)
    }

    // What Claude Code saved, in the shapes the row is handed (LimitResetStore.localFacts never nil).
    let unread = ClaudeLocalResetFacts(readAt: t0)
    let cedar = ClaudeLocalResetFacts(readAt: t0, cedarOn: true)
    let nifty = ClaudeLocalResetFacts(readAt: t0, niftyOn: true)   // the 11-27 norm: cedar key missing
    func check(_ base: ClaudeLocalResetFacts, holds: Bool, at: Date) -> ClaudeLocalResetFacts {
        var facts = base
        (facts.holdsUnused, facts.unusedCheckedAt) = (holds, at)
        return facts
    }
    func cache(_ base: ClaudeLocalResetFacts, _ grants: [[String: Any]], fetched: Date) -> ClaudeLocalResetFacts {
        var facts = base
        facts.cachedGrants = claudeCachedGrants(["grants": grants], fetchedAt: fetched, now: t0)
        return facts
    }
    func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

    // 2.1.332 sentences, plus the uncounted shapes a remote rewording can produce.
    let notice = "/limit-reset to reset your 5-hour limit now · uses weekly limit · 1/week"
    let reset = "5-hour limit reset · next reset available Dec 11 at 10pm · your weekly limit still applies"
    let resetNoDate = "5-hour limit reset · your weekly limit still applies"
    let weeklyUsed = "Weekly reset used · available again Dec 11 at 10pm"
    let weeklyUsedNoDate = "Weekly reset used"
    let unavailable = "A 5-hour limit reset isn't available right now."
    let login = "Couldn't reset your 5-hour limit with this login · run /login, then try again"
    let transient = "Couldn't reset your 5-hour limit right now · try again in a moment"
    let grantsLogin = "Couldn't reset your limits with this login · run /login, then try again"
    let grantsTransient = "Couldn't reset your limits · nothing was used · try again in a moment"
    let threeLeft = "Reset used · 3 resets left"
    let spent2 = "Reset used · 2 resets left"
    let spent0 = "Reset used · no resets left"
    let spentOdd = "Reset used · 2 resets remaining"
    let successCounted = "5-hour limit reset · your weekly reset day stays Dec 1 at 5pm · 2 five-hour resets left"
    let successUncounted = "5-hour limit reset · your weekly reset day stays Dec 1 at 5pm"
    let stillAtUncounted = "Weekly reset used · you're still at your weekly limit until Dec 3"
    let alreadyUncounted = "That reset was already used · nothing changed just now"
    let alreadyKindZero = "That reset was already used · nothing changed just now · no full resets left"
    let keptChoice = "Resets kept · run /limit-reset when you want one · first expires Dec 15 at 4pm"
    let saved = "You have a reset saved for when you reach a usage limit · run /limit-reset when you do"
    let none = "No reset to use · you're at your weekly limit"
    let unknownCommand = "Unknown command: /limit-reset"

    // Starting states, each folded from a real sentence a day before the read.
    let ago = t0 - day
    let count3 = fold(nil, threeLeft, at: ago)
    let heldOne = fold(nil, saved, at: ago)
    let zero = fold(nil, none, at: ago)
    let weeklySpent = fold(nil, weeklyUsed, at: ago)
    let weeklyThere = fold(nil, notice, at: ago)
    let now1 = t0 - hour   // the new sentence lands an hour before the read

    // MARK: - A: one sentence read

    cell("A1", "wall notice", fold(nil, notice, at: now1), cedar, want: "1")
    cell("A2", "weekly reset redeemed, dated", fold(nil, reset, at: now1), cedar, want: hollow)
    cell("A3", "weekly reset redeemed, no date", fold(nil, resetNoDate, at: now1), cedar, want: hollow)
    cell("A4", "known residue D6: weekly spent, then 'isn't available' forgets the spend",
         fold(weeklySpent, unavailable, at: now1), cedar, want: faint)
    cell("A5", "known residue D6: weekly spent, then the weekly login refusal forgets the spend",
         fold(weeklySpent, login, at: now1), cedar, want: faint)
    cell("A6", "weekly spent, then a transient failure", fold(weeklySpent, transient, at: now1), cedar, want: hollow)
    cell("A7", "weekly spent, then the free-reset login refusal", fold(weeklySpent, grantsLogin, at: now1), cedar,
         want: hollow)
    cell("A8", "3 left, then a free-reset transient failure", fold(count3, grantsTransient, at: now1), cedar, want: "3")
    cell("A9", "3 left, then one used with 2 left", fold(count3, spent2, at: now1), cedar, want: "2")
    cell("A10", "3 left, then one used with none left", fold(count3, spent0, at: now1), cedar, want: hollow)
    cell("A11", "held, then a success counting 2 of one kind", fold(heldOne, successCounted, at: now1), cedar,
         want: "2")
    cell("A12", "held, then an uncounted success", fold(heldOne, successUncounted, at: now1), cedar, want: faint)
    cell("A13", "held, then an uncounted still-at line", fold(heldOne, stillAtUncounted, at: now1), cedar,
         want: faint)
    cell("A14", "held, then 'Reset used' with an unreadable count (none left)", fold(heldOne, spentOdd, at: now1),
         cedar, want: hollow)
    cell("A15", "3 left, then 'Reset used' with an unreadable count (none left)", fold(count3, spentOdd, at: now1),
         cedar, want: hollow)
    cell("A16", "3 left, then an uncounted success", fold(count3, successUncounted, at: now1), cedar, want: faint)
    cell("A17", "held, then an uncounted already-used line", fold(heldOne, alreadyUncounted, at: now1), cedar,
         want: filled)
    cell("A18", "3 left, then 'no full resets left' (other kinds unknown)", fold(count3, alreadyKindZero, at: now1),
         cedar, want: faint)
    cell("A19", "nothing read (the menu path types nothing)", nil, cedar, want: faint)
    cell("A20", "nothing, then the menu's 'Resets kept'", fold(nil, keptChoice, at: now1), cedar, want: filled)
    cell("A21", "none left, then a held line", fold(zero, saved, at: now1), cedar, want: filled)
    cell("A22", "3 left, then a held line keeps the 3", fold(count3, saved, at: now1), cedar, want: "3")
    cell("A23", "weekly reset spent, dated", fold(nil, weeklyUsed, at: now1), cedar, want: hollow)
    cell("A24", "weekly reset spent, no date", fold(nil, weeklyUsedNoDate, at: now1), cedar, want: hollow)
    cell("A25", "weekly reset spent, no date, cedar key missing", fold(nil, weeklyUsedNoDate, at: now1), nifty,
         want: hollow)
    cell("A26", "known residue D7: 3 left, then 'Unknown command' keeps the count",
         fold(count3, unknownCommand, at: now1), unread, want: "3")
    cell("A27", "weekly reset there, then 'No reset to use'", fold(weeklyThere, none, at: now1), cedar, want: "1")

    // MARK: - B: Claude Code's cached grants alone

    let fetched = t0 - hour
    cell("B1", "cached 2, ending later", nil, cache(cedar, [["resets_left": 2, "ends_at": iso(t0 + 3 * day)]],
                                                    fetched: fetched), want: "2")
    cell("B2", "cached grant ended after the fetch", nil,
         cache(cedar, [["resets_left": 2, "ends_at": iso(t0 - 1800)]], fetched: fetched), want: hollow)
    cell("B3", "cached grant already ended at the fetch", nil,
         cache(cedar, [["resets_left": 2, "ends_at": iso(t0 - 2 * hour)]], fetched: fetched), want: hollow)
    cell("B4", "cached count of the wrong shape", nil, cache(cedar, [["resets_left": "2"]], fetched: fetched),
         want: faint)
    cell("B5", "only a paused grant cached", nil, cache(cedar, [["resets_left": 2, "paused": true]], fetched: fetched),
         want: hollow)
    cell("B6", "one ended grant and one with 1 left", nil,
         cache(cedar, [["resets_left": 2, "ends_at": iso(t0 - 1800)], ["resets_left": 1, "ends_at": iso(t0 + day)]],
               fetched: fetched), want: "1")
    cell("B7", "cached 2, cedar key missing", nil, cache(unread, [["resets_left": 2]], fetched: fetched), want: "2")

    // MARK: - C: Claude Code's unused-reset check alone

    cell("C1", "check found one, cedar on", nil, check(cedar, holds: true, at: fetched), want: filled)
    cell("C2", "check found one, cedar key missing", nil, check(unread, holds: true, at: fetched), want: filled)
    cell("C3", "check found none, cedar on", nil, check(cedar, holds: false, at: fetched), want: hollow)
    cell("C4", "check found none, cedar key missing", nil, check(unread, holds: false, at: fetched), want: nil)
    var cedarOff = cedar
    cedarOff.cedarOn = false
    cell("C5", "check found none, cedar off", nil, check(cedarOff, holds: false, at: fetched), want: nil)

    // MARK: - E: time passing

    var countLapsed = count3!
    countLapsed.grantsFirstExpiry = t0 - hour
    cell("E1", "3 left, first expiry passed since the read", countLapsed, cedar, want: faint)
    let heldOld = fold(nil, saved, at: t0 - 6.5 * day)
    cell("E2", "held 6.5 days ago, read a day later", heldOld, cedar, now: t0 + day, want: faint)
    cell("E3", "held 6.5 days ago, an uncounted already-used line does not renew it",
         fold(heldOld, alreadyUncounted, at: t0), cedar, now: t0 + day, want: faint)
    cell("E4", "held 6.5 days ago, then 'Reset used' unreadable (none left), a day later",
         fold(heldOld, spentOdd, at: t0), cedar, now: t0 + day, want: hollow)
    let oldCheck: [String: Any] = [
        "oauthAccount": ["accountUuid": "a"],
        "cachedGrowthBookFeatures": ["tengu_cedar_ember": ["enabled": true]],
        "unusedLimitResetStatusCache": ["accountUuid": "a", "holdsUnusedReset": true,
                                        "checkedAt": (t0.timeIntervalSince1970 - 4 * day) * 1000,
                                        "validUntil": (t0.timeIntervalSince1970 + day) * 1000],
    ]
    cell("E5", "a check four days old", nil, claudeLocalResetFacts(root: oldCheck, now: t0), want: faint)
    var backPassed = weeklySpent!
    backPassed.nextAvailableAt = t0 - hour
    cell("E6", "weekly spent, its return date passed", backPassed, nifty, want: faint)
    cell("E7", "known residue D1: weekly reset seen there 21 days ago never ages",
         fold(nil, notice, at: t0 - 21 * day), nifty, want: "1")

    // MARK: - X: sources combined (each source on its own clock)

    let cached2 = cache(cedar, [["resets_left": 2]], fetched: t0 - 2 * hour)
    cell("X1", "newer uncounted spend beats an older cached count", fold(heldOne, successUncounted, at: now1),
         cached2, want: faint)
    cell("X2", "newer uncounted spend beats an older 'held' check", fold(heldOne, successUncounted, at: now1),
         check(cedar, holds: true, at: t0 - 2 * hour), want: faint)
    cell("X3", "a newer 'held' check keeps an older count of 3 (asking spends nothing)", count3,
         check(cedar, holds: true, at: now1), want: "3")
    cell("X4", "a newer 'none' check, cedar on, beats an older 3", count3, check(cedar, holds: false, at: now1),
         want: hollow)
    cell("X5", "known residue D3: a newer 'none' check, cedar key missing, drops an older 3 and draws nothing",
         count3, check(unread, holds: false, at: now1), want: nil)
    cell("X6", "a newer cached 0 beats an older 3", count3, cache(cedar, [["resets_left": 0]], fetched: now1),
         want: hollow)
    cell("X7", "a newer 0 beats an older cached 2", fold(nil, spent0, at: now1), cached2, want: hollow)
    let same = t0 - hour
    cell("X8", "same clock: the sentence's 3 beats a cached 1", fold(nil, threeLeft, at: same),
         cache(cedar, [["resets_left": 1]], fetched: same), want: "3")
    cell("X9", "same clock: the sentence's 3 beats a 'held' check", fold(nil, threeLeft, at: same),
         check(cedar, holds: true, at: same), want: "3")
    cell("X10", "same clock: the sentence's 3 beats a 'none' check", fold(nil, threeLeft, at: same),
         check(cedar, holds: false, at: same), want: "3")
    cell("X11", "2 left five days ago, held an hour ago, cached 0 two days ago: the held line is newest",
         fold(fold(nil, spent2, at: t0 - 5 * day), saved, at: now1),
         cache(cedar, [["resets_left": 0]], fetched: t0 - 2 * day), want: filled)
    cell("X12", "weekly reset there and a cached 0", weeklyThere, cache(cedar, [["resets_left": 0]], fetched: now1),
         want: "1")
    cell("X13", "weekly spent and a 'held' check", weeklySpent, check(cedar, holds: true, at: now1), want: filled)
    cell("X14", "held a day ago, a newer cached 0", heldOne, cache(cedar, [["resets_left": 0]], fetched: now1),
         want: hollow)
    cell("X15", "newer 'Reset used' unreadable (none left) beats an older cached 2", fold(nil, spentOdd, at: now1),
         cached2, want: hollow)
    cell("X16", "newer 0 beats an older 'held' check", fold(nil, spent0, at: now1),
         check(cedar, holds: true, at: t0 - 2 * hour), want: hollow)
    cell("X17", "weekly spent, then an uncounted free-reset spend", fold(weeklySpent, successUncounted, at: now1),
         cedar, want: hollow)

    // Two sources, the older one a count, read while both are current and again once only the older
    // has aged (B-5647, line review of bc0259c): a held fact outlives the count it did not eat.
    let oneLeft = "Reset used · 1 reset left"
    for (older, olderName) in [(t0 - 2 * day, "both current"), (t0 - 7.5 * day, "older aged")] {
        let newer = t0 - day
        let agedHeld = older < t0 - 7 * day ? filled : "2"
        cell("P1", "sentence 2 then a 'held' check, \(olderName)", fold(nil, spent2, at: older),
             check(cedar, holds: true, at: newer), want: agedHeld)
        cell("P2", "cached 2 then a 'held' check, \(olderName)", nil,
             check(cache(cedar, [["resets_left": 2]], fetched: older), holds: true, at: newer), want: agedHeld)
        cell("P3", "cached 2 then a held sentence, \(olderName)", fold(nil, saved, at: newer),
             cache(cedar, [["resets_left": 2]], fetched: older), want: agedHeld)
        cell("P4", "sentence 2 then cached 1, \(olderName)", fold(nil, spent2, at: older),
             cache(cedar, [["resets_left": 1]], fetched: newer), want: "1")
        cell("P5", "a 'held' check then cached 1, \(olderName)", nil,
             cache(check(cedar, holds: true, at: older), [["resets_left": 1]], fetched: newer), want: "1")
        cell("P6", "a 'held' check then sentence 1, \(olderName)", fold(nil, oneLeft, at: newer),
             check(cedar, holds: true, at: older), want: "1")
    }

    // The mark alone: a zero of one kind is not "none now" (the row draws it as unknown before this).
    expect(claudeResetCount([.grantsLeft(0, kind: .full, firstExpiry: nil)]) == faint,
           "row A18 mark: a zero of one kind alone is the faint arrow, not the hollow dot")
}
