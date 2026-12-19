import Foundation

// Assertion harness for RedeemPropagation (compiled with Tally/Core/RedeemPropagation.swift
// alone - it is Foundation-only on purpose).

var failures = 0
func expect(_ condition: Bool, _ name: String) {
    if condition { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
}

let redeemedAt = Date(timeIntervalSince1970: 1_800_000_000)
let window = RedeemPropagation.settlingWindow

func settling(after seconds: TimeInterval, remaining: Double?,
              redeemed: Date? = redeemedAt) -> Bool {
    RedeemPropagation.isSettling(redeemedAt: redeemed,
                                 now: redeemedAt.addingTimeInterval(seconds),
                                 bindingRemaining: remaining)
}

// MARK: isSettling - the truth table of "a redeem landed recently AND the data is still capped"

expect(!settling(after: 5, remaining: 0, redeemed: nil),
       "no redeem on record - a capped account is just capped")
expect(settling(after: 5, remaining: 0),
       "fresh redeem over a still-exhausted window - the settling voice")
expect(settling(after: 0, remaining: 0),
       "the instant of the redeem is inside the window")
expect(settling(after: window, remaining: 0),
       "the last instant of the window still counts")
expect(!settling(after: window + 1, remaining: 0),
       "past the window a still-capped account goes back to reporting the limit")
expect(!settling(after: 5, remaining: 100),
       "the numbers moved - nothing left to wait for")
expect(!settling(after: 5, remaining: 0.4),
       "any quota at all means the window is not exhausted")
expect(!settling(after: 5, remaining: nil),
       "an account reporting no windows never reads as empty")
expect(!settling(after: -30, remaining: 0),
       "a timestamp in the future (clock jump) is not a fresh redeem")

// MARK: hasPropagated - what stops the retry ladder

func propagated(_ baseline: Double, _ current: Double) -> Bool {
    RedeemPropagation.hasPropagated(baselineRemaining: baseline, currentRemaining: current)
}

expect(!propagated(0, 0), "drained account, unchanged - keep retrying")
expect(propagated(0, 100), "drained account, quota back - done")
expect(!propagated(0, 0.3), "a rounding wobble is not a reset")
expect(propagated(40, 100), "redeemed with room left, quota back - done")
expect(!propagated(40, 40), "redeemed with room left, unchanged - keep retrying")
expect(!propagated(40, 39),
       "remaining fell (usage burnt while waiting) - still not a reset")

// MARK: the ladder itself

expect(RedeemPropagation.retryDelays.count == 3, "three deferred re-fetches")
expect(zip(RedeemPropagation.retryDelays, RedeemPropagation.retryDelays.dropFirst())
        .allSatisfy { $1 > $0 }, "the ladder backs off")
expect(RedeemPropagation.retryDelays.reduce(0, +) < window,
       "the whole ladder finishes inside the settling window")

// MARK: the wiring - every redeem goes through followThrough, and nothing refreshes beside it

// `RedeemPropagationStore.begin` reads its baseline from the snapshot the caller already had, which
// is the only reading known to predate the reset. A caller that fires its own refresh alongside the
// follow-through hands it a post-reset baseline instead, the retry ladder decides on its first look
// that the numbers have already moved, and the card goes back to saying "Limit reached" over an
// account that just redeemed. None of that shows up in a type check, and the rule itself lives in a
// comment, so the source is where it has to be held.
//
// The assertions dig each function's body out by its own closing brace (four spaces at type scope)
// rather than reading the whole file: `AccountCardView` legitimately refreshes elsewhere, from the
// Retry button on its error row, and a file-wide scan would call that a violation.

/// The body of a function, from its declaration to the closing brace at type-member indentation.
func functionBody(_ source: String, from declaration: String) -> String? {
    guard let start = source.range(of: declaration),
          let end = source.range(of: "\n    }",
                                 range: start.upperBound ..< source.endIndex) else { return nil }
    return String(source[start.upperBound ..< end.lowerBound])
}

func readSource(_ path: String) -> String {
    (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
}

let cardSource = readSource("Tally/Views/AccountCardView.swift")
let actionSource = readSource("Tally/Views/RedeemAction.swift")
let rowSource = readSource("Tally/Views/AccountListRowView.swift")
expect(!cardSource.isEmpty && !actionSource.isEmpty && !rowSource.isEmpty,
       "the redeem call sites are readable from the suite")

for (label, source, declaration) in [
    ("the card's redeem button", cardSource, "private func startRedeem() {"),
    ("the list row's redeem button", rowSource, "private func startRedeem() {"),
    ("the notification's redeem", actionSource, "static func present(accountID: String?) {"),
] {
    if let body = functionBody(source, from: declaration) {
        expect(body.contains("followThrough("),
               "\(label) hands off to the shared follow-through")
        expect(!body.contains("UsageStore.shared.refresh"),
               "\(label) does not refresh beside it, which would spoil the baseline")
    } else {
        expect(false, "\(label)'s body was found")
    }
}

    // The confirmation is a sheet on the window the control lives in (2026-12-17): the
    // spending starts only inside the first-button callback, a second press while a sheet or a
    // spend is up asks nothing, and the sheet path never runs a modal loop of its own.
    let alertSource = readSource("Tally/Views/CentredAlert.swift")
    let sheetPath = alertSource.components(separatedBy: "// MARK: - Sheets attached").last ?? ""
    expect(sheetPath.contains("beginSheetModal(for:") && !sheetPath.contains("runModal()"),
           "the question is a sheet on a window, never a modal loop")
    expect(sheetPath.contains("cancelButton.keyEquivalent = \"\\u{1b}\""),
           "Escape is bound to Cancel outright, so it works in a language the system does not share")
    expect(sheetPath.contains("if destructive { confirmButton.keyEquivalent = \"\" }"),
           "a destructive question is not answered by Return")
    expect(sheetPath.contains("guard let window, canHost(window)") && sheetPath.contains("live[ObjectIdentifier(window)] == nil"),
           "a second request on a window that is already asking is refused before AppKit queues it")
    expect(sheetPath.contains("guard live[key]?.id == request.id else { return }")
               && sheetPath.contains("guard let window, window.isVisible else { return }"),
           "a stale callback or an answer to a window that left the screen is dropped")
    for (label, source, declaration) in [
        ("the card", cardSource, "private func startRedeem() {"),
        ("the list row", rowSource, "private func startRedeem() {"),
    ] {
        guard let body = functionBody(source, from: declaration) else { expect(false, "\(label)'s body was found"); continue }
        expect(body.contains("RedeemAction.confirm(usage: usage, label:") && body.contains("on: hostWindow.window"),
               "\(label) asks on the window it is drawn in")
        expect(body.contains("guard !redeemBusy else { return }"), "\(label) ignores a press while a redeem runs")
        if let ask = body.range(of: "RedeemAction.confirm("), let busy = body.range(of: "redeemBusy = true"),
           let spend = body.range(of: "RedeemAction.redeem(") {
            expect(ask.lowerBound < busy.lowerBound && busy.lowerBound < spend.lowerBound,
                   "\(label) spends only after the answer")
        } else { expect(false, "\(label) asks, then marks busy, then spends") }
    }
    expect(functionBody(actionSource, from: "static func present(accountID: String?) {")?
               .contains("MainWindowController.shared.presentSheet") == true,
           "the notification's question opens the dashboard and sits on it")
    // A failed redeem is told on the dashboard even if it was closed during the wait.
    let presentBody = functionBody(actionSource, from: "static func present(accountID: String?) {") ?? ""
    expect(presentBody.contains("outcomeMessage(outcome ?? .failed(nil)), on: $0)")
               && !presentBody.contains("on: main)\n"),
           "the notification's failure notice reopens the dashboard instead of riding the closed one")

    // One live redeem question per account (2026-12-17): the card, the row and the notification all
    // ask through RedeemAction.confirm, which withdraws the account's earlier question on another
    // window first. The withdrawal is tagged so it cannot take down a different question.
    let confirmBody = functionBody(actionSource, from: "static func confirm(usage: AccountUsage, label: String, on window: NSWindow?,") ?? ""
    if let withdraw = confirmBody.range(of: "CentredAlert.cancel(on: askedOn[usage.id]?.window, tag: tag)"),
       let ask = confirmBody.range(of: "CentredAlert.confirm(") {
        expect(withdraw.lowerBound < ask.lowerBound && confirmBody.contains("if CentredAlert.canHost(window) {"),
               "asking on a new window first withdraws this account's question elsewhere, unless the new window cannot host")
    } else { expect(false, "confirm withdraws the account's earlier question before asking") }
    expect(confirmBody.contains("tag: tag)") && confirmBody.contains("\"redeem:\\(usage.id)\"")
               && confirmBody.contains("if asked { askedOn[usage.id] = WeakWindow(window: window) }"),
           "the question is tagged by account and its window is recorded only when it went up")
    expect(sheetPath.contains("guard let request = live[key], tag == nil || request.tag == tag else { return }")
               && sheetPath.contains("cancel(on: window) }"),
           "a tagged withdrawal spares a different question; closing the window still withdraws any")
    // A question goes stale when a credit is spent after it opened: every spend ends in endRedeem
    // (which counts it), the count is read when the question goes up, and the answer compares it
    // before `go`. A count, never a time, so a clock set back cannot revive a stale question.
    if let before = confirmBody.range(of: "let spentBefore = CodexAutoRedeemStore.shared.spendCount(usage.id)"),
       let ask = confirmBody.range(of: "CentredAlert.confirm("),
       let check = confirmBody.range(of: "if CodexAutoRedeemStore.shared.spendCount(usage.id) != spentBefore {"),
       let spend = confirmBody.range(of: "else { go() }") {
        expect(before.lowerBound < ask.lowerBound && check.lowerBound < spend.lowerBound
                   && confirmBody.contains("outcomeMessage(.alreadyUsed), on: window)"),
               "the spend count is read when the question goes up; an answer to a changed count tells instead of spending, on the same window")
    } else { expect(false, "confirm reads the spend count when it opens and checks it before calling go") }
    expect(!confirmBody.contains("Date()") && !confirmBody.contains("spentSince") && !confirmBody.contains("lastSpent"),
           "a confirmation never consults the clock")
    let storeSource = readSource("Tally/Stores/CodexAutoRedeemStore.swift")
    expect(functionBody(storeSource, from: "func endRedeem(_ outcome: CodexAppServerClient.RedeemOutcome?, usage: AccountUsage) {")?
               .contains("[\"redeemed\", \"alreadyUsed\"].contains(Self.name(outcome)) { spends[usage.id, default: 0] += 1 }") == true,
           "every redeem entry point counts a spend for its account, and only redeemed or alreadyUsed is one (failed, noCredit and no CLI home are not)")
    expect(storeSource.contains("func spendCount(_ accountID: String) -> Int { spends[accountID] ?? 0 }")
               && storeSource.contains("private var spends: [String: Int] = [:]")
               && !storeSource.contains("lastSpent"),
           "an account with no spend reads 0, counts are per account, and no timestamp is kept")
    let noticeBody = functionBody(alertSource, from: "static func notice(title: String, body: String, on window: NSWindow?) {") ?? ""
    expect(noticeBody.contains("if !present(alert, on: window, tag: nil, completion: { _ in }) {")
               && noticeBody.contains("notice(title: title, body: body)"),
           "a notice no window can carry falls back to the standalone one instead of vanishing")

// One entry point into the propagation store, so the rule above has exactly one place to hold.
var beginCallers: [String] = []
let tallyRoot = URL(fileURLWithPath: "Tally")
if let walk = FileManager.default.enumerator(at: tallyRoot, includingPropertiesForKeys: nil) {
    for case let url as URL in walk where url.pathExtension == "swift" {
        if readSource(url.path).contains("RedeemPropagationStore.shared.begin(") {
            beginCallers.append(url.lastPathComponent)
        }
    }
}
let singleEntryPoint = beginCallers == ["RedeemAction.swift"]
expect(singleEntryPoint, "the propagation store is started from RedeemAction alone")
// The list itself belongs on the way OUT, not in the assertion's name: `expect` prints the one
// string it is given whichever way the check went, so interpolating the callers into that string
// makes the passing line contradict itself, naming the very file it just confirmed.
if !singleEntryPoint { print("  begin() is called from: \(beginCallers)") }

// Every account answers one of the four reset states, the one whose first poll failed included:
// the reset line is not a reading of the windows, so it must not sit inside either branch of the
// card's error split, and the row must not gate its marks on that split (codex review of dcbc04f).
/// The text inside the bracket pair that opens at `opener` (which must end in `open`), balanced.
func balancedBlock(_ source: String, after opener: String,
                   open: Character = "{", close: Character = "}") -> String? {
    guard let start = source.range(of: opener) else { return nil }
    var depth = 1
    var index = start.upperBound
    while index < source.endIndex {
        switch source[index] {
        case open: depth += 1
        case close:
            depth -= 1
            if depth == 0 { return String(source[start.upperBound ..< index]) }
        default: break
        }
        index = source.index(after: index)
    }
    return nil
}

if let cardBody = functionBody(cardSource, from: "var body: some View {"),
   let errorBranch = balancedBlock(cardBody, after: "if facts.isHardError {"),
   let readingBranch = balancedBlock(cardBody, after: "} else {") {
    expect(cardBody.contains("resetRows") && !errorBranch.contains("resetRows")
           && !readingBranch.contains("resetRows"),
           "A1 the card draws its reset line outside the error branch")
    expect(!readingBranch.contains("codexResetStatusRow") && !readingBranch.contains("sessionLimitRow("),
           "A2 no reset state is left in the branch a failed first poll skips")
} else {
    expect(false, "A the card body and both halves of its error split were found")
}
// The marks travel inside the row's identity column (so the meters start at one x down a block),
// so the invariant is checked at both layers: the body draws that column outside the error split,
// and the column itself draws the marks.
if let rowBody = functionBody(rowSource, from: "var body: some View {"),
   let identityColumn = functionBody(rowSource, from: "private var identityColumn: some View {") {
    let gatedOnOneLine = rowBody.split(separator: "\n")
        .contains { $0.contains("identityColumn") && $0.contains("isHardError") }
    let gatedInBlock = ["if facts.isHardError {", "if !facts.isHardError {"].contains {
        balancedBlock(rowBody, after: $0)?.contains("identityColumn") ?? false
    }
    expect(rowBody.contains("identityColumn") && !gatedOnOneLine && !gatedInBlock
           && identityColumn.contains("usageMarks"),
           "A3 the list row draws its reset mark on a row that never loaded")
} else {
    expect(false, "A the list row's body and identity column were found")
}

runOfferChecks()
runListParityChecks(rowSource: rowSource, offerSource: readSource("Tally/Core/ResetOffer.swift"))

print(failures == 0 ? "ALL PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
