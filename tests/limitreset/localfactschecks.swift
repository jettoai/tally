import Foundation

// What Claude Code saves about a login's resets in its `.claude.json` (B-5647, 2026-11-28), read for
// the list row's mark only: the free-reset and weekly-reset flags, `unusedLimitResetStatusCache` and
// `cachedUsageUtilization.utilization.cedar_ember`. Every fixture is literal JSON written for this
// suite; no real `.claude.json` is read. Shapes follow the 2.1.332 writer (`unusedLimitResetStatusCache:
// {accountUuid, holdsUnusedReset, checkedAt, validUntil}`, `cachedUsageUtilization: {fetchedAtMs,
// accountUuid, utilization}`); the cedar_ember block is SYNTHESIZED (no server has sent one on the
// plain usage call yet).

func runLocalFactsChecks() {
    let now = Date(timeIntervalSince1970: 1_795_000_000)
    let ms = 1_795_000_000_000.0
    let hour = 3_600_000.0
    let account = #""oauthAccount":{"accountUuid":"acct-1","emailAddress":"x@example.com"}"#

    func facts(_ body: String) -> ClaudeLocalResetFacts {
        claudeLocalResetFacts(root: claudeStateRoot(Data("{\(body)}".utf8)), now: now)
    }
    func unused(holds: String = "true", checked: Double = ms - hour, until: Double = ms + 10 * hour,
                uuid: String = "acct-1") -> String {
        #""unusedLimitResetStatusCache":{"accountUuid":"\#(uuid)","holdsUnusedReset":\#(holds),"checkedAt":\#(Int64(checked)),"validUntil":\#(Int64(until))}"#
    }

    // MARK: - The unused-reset check (1c)

    let held = facts("\(account),\(unused())")
    expect(held.holdsUnused == true && held.unusedCheckedAt == now.addingTimeInterval(-3600),
           "1c: a fresh check for this account reads held, with its time")
    expect(facts("\(account),\(unused(holds: "false"))").holdsUnused == false, "1c: a fresh 'none' reads none")
    expect(facts("\(account),\(unused(uuid: "acct-2"))").holdsUnused == nil,
           "1c: a check written for another account is not read")
    expect(facts(unused()).holdsUnused == nil, "1c: no signed-in account, nothing read")
    expect(facts("\(account),\(unused(until: ms - 1))").holdsUnused == nil, "1c: past validUntil is not read")
    expect(facts("\(account),\(unused(checked: ms - 72 * hour))").holdsUnused == nil,
           "1c: a check three days old is not read")
    expect(facts("\(account),\(unused(checked: ms + hour))").holdsUnused == nil,
           "1c: a check stamped in the future is not read")
    expect(facts("\(account),\(unused(holds: "1"))").holdsUnused == nil, "1c: holdsUnusedReset of the wrong type")
    expect(facts(#"\#(account),"unusedLimitResetStatusCache":{"accountUuid":"acct-1","holdsUnusedReset":true,"checkedAt":"x","validUntil":1}"#)
               .holdsUnused == nil, "1c: checkedAt of the wrong type")
    expect(facts(#"\#(account),"unusedLimitResetStatusCache":"held""#).holdsUnused == nil, "1c: block of the wrong type")

    // MARK: - The two flags

    let flags = facts(#""cachedGrowthBookFeatures":{"tengu_cedar_ember":{"enabled":true},"tengu_nifty_lemur":{"enabled":false}}"#)
    expect(flags.cedarOn == true && flags.niftyOn == false, "flags: both read without a signed-in account")
    let oddFlags = facts(#""cachedGrowthBookFeatures":{"tengu_cedar_ember":{"enabled":1}}"#)
    expect(oddFlags.cedarOn == nil && oddFlags.niftyOn == nil, "flags: a numeric or missing flag reads as unknown")
    let empty = facts(account)
    expect(empty == ClaudeLocalResetFacts(readAt: now), "every key missing reads as nothing")
    expect(claudeLocalResetFacts(root: claudeStateRoot(Data("not json".utf8)), now: now)
               == ClaudeLocalResetFacts(readAt: now), "a file that is not JSON reads as nothing")

    // MARK: - The usage cache's cedar_ember block (1b, synthesized)

    func usage(_ cedar: String, fetched: Double = ms - hour, uuid: String = "acct-1") -> String {
        #""cachedUsageUtilization":{"fetchedAtMs":\#(Int64(fetched)),"accountUuid":"\#(uuid)","utilization":{"five_hour":null,"cedar_ember":\#(cedar)}}"#
    }
    let twoGrants = #"{"eligible":true,"grants":[{"id":"g1","resets_left":2,"ends_at":"2026-11-25T08:00:00.000Z","paused":false,"type":"full"},{"id":"g2","resets_left":1,"ends_at":"2026-11-20T08:00:00Z"},{"id":"g3","resets_left":4,"paused":true}]}"#
    let cached = facts("\(account),\(usage(twoGrants))").cachedGrants
    let firstEnd = ISO8601DateFormatter().date(from: "2026-11-20T08:00:00Z")
    expect(cached?.left == 3 && cached?.held == true && cached?.firstExpiry == firstEnd
            && cached?.observedAt == now.addingTimeInterval(-3600),
           "1b synthesized: unpaused resets summed, first future end, fetch time kept")
    expect(facts("\(account),\(usage("null"))").cachedGrants == nil, "1b synthesized: a null block (today's shape) is nothing")
    expect(facts("\(account),\(usage(twoGrants, uuid: "acct-2"))").cachedGrants == nil,
           "1b synthesized: a cache for another account is not read")
    expect(facts("\(account),\(usage(twoGrants, fetched: ms - 80 * hour))").cachedGrants == nil,
           "1b synthesized: a cache over three days old is not read")
    for (name, bad) in [("count as text", #"{"grants":[{"resets_left":2},{"resets_left":"2"}]}"#),
                        ("negative count", #"{"grants":[{"resets_left":-1}]}"#),
                        ("paused as text", #"{"grants":[{"resets_left":1,"paused":"no"}]}"#),
                        ("unreadable end", #"{"grants":[{"resets_left":1,"ends_at":"soon"}]}"#),
                        ("no grants list", #"{"eligible":true}"#)] {
        expect(facts("\(account),\(usage(bad))").cachedGrants == nil, "1b synthesized: \(name) drops the whole block")
    }
    // A grant whose end has passed counts for nothing, whether it ended after the fetch or before it.
    let lapsed = facts("\(account),\(usage(#"{"grants":[{"resets_left":2,"ends_at":"2026-11-18T11:05:40Z"}]}"#))").cachedGrants
    expect(lapsed?.left == 0 && lapsed?.held == false && lapsed?.firstExpiry == nil,
           "1b synthesized: a grant that ended after the fetch is not counted")
    let mixed = facts("\(account),\(usage(#"{"grants":[{"resets_left":3,"ends_at":"2026-11-18T09:00:00Z"},{"resets_left":1,"ends_at":"2026-11-25T08:00:00Z"}]}"#))").cachedGrants
    expect(mixed?.left == 1 && mixed?.firstExpiry == ISO8601DateFormatter().date(from: "2026-11-25T08:00:00Z"),
           "1b synthesized: a grant already ended at the fetch is not counted")

    // MARK: - The row's mark, one per state of the style-A table

    let back = now.addingTimeInterval(3 * 86_400)
    let passed = now.addingTimeInterval(-2 * 86_400)
    let seen = now.addingTimeInterval(-300)
    let sentence = LimitResetGrants(left: 2, leftIsKindOnly: false, kind: nil, held: true,
                                    firstExpiry: back, observedAt: now.addingTimeInterval(-7200))
    var holds = ClaudeLocalResetFacts(readAt: seen)
    (holds.holdsUnused, holds.unusedCheckedAt) = (true, now.addingTimeInterval(-3600))
    var none = holds
    (none.holdsUnused, none.cedarOn) = (false, true)
    var noneCedarOff = none
    noneCedarOff.cedarOn = nil
    var noneCedarFalse = none
    noneCedarFalse.cedarOn = false
    let cedarOn = ClaudeLocalResetFacts(readAt: seen, cedarOn: true)
    let niftyOn = ClaudeLocalResetFacts(readAt: seen, niftyOn: true)
    let blank = ClaudeLocalResetFacts()

    let table: [(String, LimitResetState, Date?, LimitResetGrants?, ClaudeLocalResetFacts, [ClaudeResetSummaryPart], String?)] = [
        ("1 count read", .unknown, nil, sentence, blank, [.grantsLeft(2, kind: nil, firstExpiry: back)], "2"),
        ("2 unused held", .unknown, nil, nil, holds, [.unusedHeld(checkedAt: holds.unusedCheckedAt!)], claudeResetHeldMark),
        ("3 none unused, cedar on", .unknown, nil, nil, none, [.noUnused(checkedAt: none.unusedCheckedAt!)], claudeResetNoneMark),
        ("3 none unused, cedar not on: nothing", .unknown, nil, nil, noneCedarOff, [], nil),
        ("4 free resets on", .unknown, nil, nil, cedarOn, [.grantsOn(seenAt: seen)], ""),
        ("5 weekly on", .unknown, nil, nil, niftyOn, [.weeklyOn(seenAt: seen)], ""),
        ("6 weekly used", .used, back, nil, blank, [.weeklyUsed(back: back)], claudeResetNoneMark),
        ("7 back date passed (folded to available)", .available, passed, nil, blank, [.weeklyBackPerCLI(passed)], ""),
        ("7 back date passed (raw used)", .used, passed, nil, niftyOn, [.weeklyBackPerCLI(passed)], ""),
        ("8 nothing", .unknown, nil, nil, blank, [], nil),
        ("a newer 'held' check keeps an older nonzero count", .unknown, nil,
         LimitResetGrants(left: 2, leftIsKindOnly: false, kind: nil, held: true, firstExpiry: nil,
                          observedAt: now.addingTimeInterval(-9000)), holds,
         [.grantsLeft(2, kind: nil, firstExpiry: nil)], "2"),
        ("a sentence newer than the check wins", .unknown, nil,
         LimitResetGrants(left: 1, leftIsKindOnly: false, kind: nil, held: true, firstExpiry: nil,
                          observedAt: now.addingTimeInterval(-60)), holds,
         [.grantsLeft(1, kind: nil, firstExpiry: nil)], "1"),
        ("1b synthesized: a cached count newer than the sentence wins", .unknown, nil, sentence,
         ClaudeLocalResetFacts(readAt: seen, cachedGrants: cached), [.grantsLeft(3, kind: nil, firstExpiry: firstEnd)], "3"),
        ("a newer 'none' with cedar not on drops the older count", .unknown, nil, sentence, noneCedarOff, [], nil),
        ("a newer 'none' with cedar off drops the older count", .unknown, nil, sentence, noneCedarFalse, [], nil),
    ]
    for (name, state, next, grants, local, parts, mark) in table {
        let got = claudeResetSummary(state: state, nextAvailableAt: next, grants: grants, local: local, now: now)
        expect(got == parts && claudeResetCount(got) == mark, "row: \(name) -> \(mark ?? "nothing drawn")")
        expect(!["0", "?", "\u{2013}"].contains(claudeResetCount(got) ?? ""), "row: \(name) uses no Codex mark")
    }
    expect(claudeResetSummary(state: .available, nextAvailableAt: passed, grants: nil, now: now) == [.weeklyAvailable],
           "the card (no local facts) reads exactly as before")
    expect(claudeResetSummary(state: .unknown, nextAvailableAt: nil, grants: nil, now: now).isEmpty,
           "the card draws no line from nothing, as before")

    // MARK: - Display only: no decision reads the new facts (source lock)

    func source(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
    func body(_ text: String, _ opener: String) -> String? {
        guard let start = text.range(of: opener), let brace = text[start.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        for index in text[brace...].indices {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" { depth -= 1; if depth == 0 { return String(text[brace...index]) } }
        }
        return nil
    }
    let newNames = ["localFacts", "ClaudeLocalResetFacts", "holdsUnused", "cachedGrants",
                    "unusedLimitResetStatusCache", "cachedUsageUtilization", "\"cedar_ember\""]
    let flagsSource = source("Tally/Core/ClaudeResetFlags.swift")
    let storeSource = source("Tally/Stores/LimitResetStore.swift")
    let locked: [(String, String?)] = [
        ("capLimitResetAllowed", body(source("TallyCLI/CapLimitReset.swift"), "func capLimitResetAllowed(")),
        ("claudeLimitResetPath", body(flagsSource, "func claudeLimitResetPath(")),
        ("claudeLimitResetFlagsOff", body(flagsSource, "func claudeLimitResetFlagsOff(")),
        ("LimitResetStore.state", body(storeSource, "func state(accountID:")),
        ("LimitResetStore.grants", body(storeSource, "func grants(accountID:")),
        ("LimitReset.swift (the record)", source("Tally/Core/LimitReset.swift")),
        ("CapLimitReset.swift (the supervisor)", source("TallyCLI/CapLimitReset.swift")),
    ]
    for (name, text) in locked {
        let hits = newNames.filter { text?.contains($0) == true }
        expect(text?.isEmpty == false && hits.isEmpty, "display only: \(name) reads none of the saved-settings facts")
        if !hits.isEmpty { print("  \(name) names: \(hits)") }
    }

    // Kept last: before the bound these trapped and took the whole suite down with them.
    expect(facts("\(account),\(usage(#"{"grants":[{"resets_left":1e20}]}"#))").cachedGrants == nil,
           "1b synthesized: a count past Int drops the whole block")
    expect(facts("\(account),\(usage(#"{"grants":[{"resets_left":5e18},{"resets_left":5e18}]}"#))").cachedGrants == nil,
           "1b synthesized: counts whose sum overflows drop the whole block")
}
