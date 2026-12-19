import Foundation

// Sections 4c and 8 of the advisory knock suite (main.swift), split out when that file went past
// the 500-line limit. They share main.swift's globals (`expect`, `now`, `account`, `line`, `healthy`);
// main.swift calls this at the point the sections used to sit, so the output order is unchanged.
func runLabelAndReserveChecks() {
// MARK: - 4c. A label is free text on a keystroke channel

// The rename popover trims the ends and accepts everything else, so a label can carry a newline -
// and every byte of this sentence is pushed into a terminal as though it had been typed, where a
// newline is a Return: half the sentence submitted, the rest typed into whatever comes up next.
let awkward = Snapshot.Account(id: "claude:.claude2", provider: "claude",
                               label: "Claude\n2 \u{1B}[31m", launchHome: "/Users/a/.claude2",
                               sessionRemaining: 9, weeklyRemaining: 90, modelRemaining: 90,
                               sessionResetsAt: now.addingTimeInterval(3600), weeklyResetsAt: nil,
                               modelResetsAt: nil, modelWindowName: nil, resetCreditsAvailable: nil,
                               isStale: false, error: nil)
expect(quotaKnockName(awkward) == ".claude2",
       "a label that cannot be typed is refused and the config-dir name answers instead, "
           + "which is what `completionAccountNames` does with the same label")
let typedLine = line(awkward, alternative: awkward, sessions: 1)
expect(!typedLine.contains("\n") && !typedLine.contains("\u{1B}"),
       "so nothing that a terminal reads as a keystroke reaches the sentence")
expect(typedLine.contains("account .claude2 is running low"),
       "…and the name in it is one `tally account` can resolve, which a repaired label is not")

// Only when there is no usable name at all is the label repaired, because something has to be
// printed by then.
let homeless = Snapshot.Account(id: "claude:.claude9", provider: "claude", label: "Cla\nude",
                                launchHome: nil, sessionRemaining: 9, weeklyRemaining: 90,
                                modelRemaining: 90, sessionResetsAt: now.addingTimeInterval(3600),
                                weeklyResetsAt: nil, modelResetsAt: nil, modelWindowName: nil,
                                resetCreditsAvailable: nil, isStale: false, error: nil)
expect(quotaKnockName(homeless) == "Claude",
       "an account with no other name has its label stripped rather than dropped")
let unnamed = Snapshot.Account(id: "claude:.claude7", provider: "claude", label: "\n",
                               launchHome: nil, sessionRemaining: 9, weeklyRemaining: 90,
                               modelRemaining: 90, sessionResetsAt: now.addingTimeInterval(3600),
                               weeklyResetsAt: nil, modelResetsAt: nil, modelWindowName: nil,
                               resetCreditsAvailable: nil, isStale: false, error: nil)
expect(quotaKnockName(unnamed) == "claude:.claude7",
       "and one whose every name is unusable is called by its id rather than by nothing")

expect(quotaKnockMessage(account: Snapshot.Account(
        id: "E", provider: "claude", label: "E", launchHome: "/tmp/E", sessionRemaining: nil,
        weeklyRemaining: nil, modelRemaining: nil, sessionResetsAt: nil, weeklyResetsAt: nil,
        modelResetsAt: nil, modelWindowName: nil, resetCreditsAvailable: nil, isStale: false,
        error: nil), alternative: healthy, sessions: 1, primaryModel: nil, limit: 200,
        now: now) == nil,
       "an account that reports no windows has no news, and says nothing")

// A window the provider published no reset for still makes a sentence: the percentage is the news,
// and inventing a reset time is what `RatedWindow` keeps `resetsAt` and `anchor` apart to prevent.
let unreported = Snapshot.Account(id: "D", provider: "claude", label: "D", launchHome: "/tmp/D",
                                  sessionRemaining: 6, weeklyRemaining: nil, modelRemaining: nil,
                                  sessionResetsAt: nil, weeklyResetsAt: nil, modelResetsAt: nil,
                                  modelWindowName: nil, resetCreditsAvailable: nil, isStale: false,
                                  error: nil)
let quiet = line(unreported, alternative: nil, sessions: 1)
expect(quiet.contains("session 6%") && !quiet.contains("resets"),
       "a window with no published reset says how much is left and nothing about when it returns")

// MARK: - 8. The reserve, at the threshold this station reads

// CONSUMER 8 OF THE PERSONAL ACCOUNT'S RESERVE (AccountReserve.swift). The knock warns a session
// that the account under it is running out, and what "running out" means here has to be the same
// thing it means to the movers: the part of the account TALLY MAY SPEND. Without that, a personal
// account with 30 points held back is announced 30 points late - which is to say, after every mover
// has already refused to place work on it.
//
// The threshold itself is `quotaKnockPercent`; what the reserve changes is the reading handed to it,
// and that reading is taken through the same `bindingWindow` + `effectiveRemaining` pair the gates
// use, so a drift between the sentence and the refusals is impossible by construction.
let reserved = AccountReserves(settings: [
    "/tmp/R": AccountRoleSetting(role: AccountRoles.personal, reserve: 30),
])
// THE WINDOWS A BROWSER SHARES ARE WHAT A RESERVE IS ABOUT, so the account this section is about is
// thin in one of them: the reserve is held back from the weekly all-models window, the 5h session
// one and the flagship model's, and from no other (Albert's ruling, 2026-09-05; AccountReserve.swift
// states it), and a reading taken through the same pair the gates use inherits that without this
// station knowing anything about it.
let browsing = account("R", session: 90, weekly: 40)
func knockReading(_ acct: Snapshot.Account, reserves: AccountReserves) -> Double {
    let binding = bindingWindow(acct, primaryModel: nil, reserves: reserves, now: now)
    return binding.map { effectiveRemaining(comfortWindow($0), now: now) } ?? .nan
}
expect(knockReading(browsing, reserves: reserved) <= quotaKnockPercent,
       "a reserved account with 40% of its week left is already inside the knock's threshold")
expect(knockReading(browsing, reserves: .none) > quotaKnockPercent,
       "and the same account is nowhere near it when nobody reserved anything")
// AND THE 5H WINDOW COMES WITH IT, which is what the 2026-09-02 ruling changed here. The browser
// and Tally draw on ONE 5h window, so an account whose share of it is gone is an account the movers
// have already stopped placing work on - and a knock that waited for the WEEK would announce that 30
// points late, which is to say after every mover had refused it.
let sessionThin = account("R", session: 40, weekly: 90)
expect(knockReading(sessionThin, reserves: reserved)
           < knockReading(sessionThin, reserves: .none),
       "a reserve moves the reading on the 5h window exactly as it does on the week")
expect(knockReading(sessionThin, reserves: reserved) <= quotaKnockPercent,
       "…so a session at 40% is already inside the threshold on a reserved account")
expect(knockReading(sessionThin, reserves: .none) > quotaKnockPercent,
       "…and nowhere near it when nobody reserved anything (guard the premise)")
// AND THE FLAGSHIP WINDOW CAME WITH IT (Albert's ruling, 2026-09-05), which is the half the earlier
// scope got wrong in the expensive direction: under a PARTIAL reserve, holding part of the week back
// says nothing about how the rest of it is spent, so the pool the owner actually browses on could be
// emptied while the week read healthy - and the knock, waiting for the week, would have said nothing
// about it. Thin enough to BE the binding window, so this is a reading of that window and not of a
// healthier neighbour.
let flagshipThin = account("R", session: 90, weekly: 90, model: 40)
expect(knockReading(flagshipThin, reserves: reserved) == 10
           && knockReading(flagshipThin, reserves: .none) == 40,
       "a reserve moves the reading on the flagship window exactly as it does on the other two")
expect(knockReading(flagshipThin, reserves: reserved) <= quotaKnockPercent,
       "…so a flagship pool at 40% is already inside the threshold on a reserved account")
expect(knockReading(flagshipThin, reserves: .none) > quotaKnockPercent,
       "…and nowhere near it when nobody reserved anything (guard the premise)")
// AND THE SENTENCE STILL QUOTES THE PROVIDER'S OWN PERCENTAGE. What the reader is owed is the
// number their provider published - it has to mean the same thing here, in the panel and on
// claude.ai - so the reserve moves the threshold and never the news.
let reservedLine = quotaKnockMessage(
    account: browsing,
    alternative: bindingWindow(browsing, primaryModel: nil, reserves: reserved, now: now)
        .map { _ in healthy },
    sessions: 1, primaryModel: nil, limit: 200, now: now) ?? ""
expect(reservedLine.contains("weekly 40%"),
       "the knock quotes the reading the provider published, not the reserved one")

expect(quotaKnockStep(11, threshold: 10) == nil, "configured threshold excludes higher readings")
expect(quotaKnockStep(10, threshold: 10) == 10 && quotaKnockStep(5, threshold: 10) == 5, "configured threshold preserves lower ladder")
expect(quotaKnockStep(1, threshold: 0) == nil && quotaKnockStep(0, threshold: 0) == 0, "zero threshold warns at zero only")
let statusOnly = quotaKnockMessage(account: browsing, alternative: healthy, sessions: 1, primaryModel: nil, limit: 200, step: 0, statusOnly: true, now: now) ?? ""
expect(!statusOnly.contains("switch") && !statusOnly.contains("handoff") && !statusOnly.contains("pause"), "status only contains no action advice")
var eventState = QuotaKnockState(forced: false, typedForced: false)
expect(eventState.shouldReportEvent(account: "a", cycle: nil, remaining: 10, threshold: 10), "event triggers at configured threshold")
expect(!eventState.shouldReportEvent(account: "a", cycle: nil, remaining: 5, threshold: 10), "event fires only once per drought")
expect(!eventState.shouldReportEvent(account: "a", cycle: nil, remaining: 31, threshold: 10) && eventState.shouldReportEvent(account: "a", cycle: nil, remaining: 10, threshold: 10), "event re-arms after recovery")
}
