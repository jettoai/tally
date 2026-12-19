import Foundation

// The sentences Claude Code prints about its own `/limit-reset`, and the matcher that reads them.
// Split out of LimitReset.swift (the record and the state machine) so neither file passes its size
// cap. Both targets compile it for the reason stated in that file's header.

// MARK: - What Claude Code says

/// The command itself, spelled once. Typed into a composer by the automatic path and by the
/// panel's button, and matched in a transcript by the observer, so the three cannot drift.
let limitResetCommand = "/limit-reset"

/// The sentences Claude Code prints, as literal fragments.
///
/// TWO GENERATIONS, both kept, because one machine can run both: the 2.1.263 binary's "session
/// limit" wording and the 2.1.332 binary's "5-hour limit" wording plus its granted-resets family
/// (`tengu_cedar_ember`). Taken from each binary's `strings`, not from a live run: on 2026-11-27 six
/// logins here have `tengu_nifty_lemur` on and none has cedar, and no transcript holds a reply yet.
/// 2.1.332 also lets remote config rewrite every one of these sentences, so a fragment that stops
/// matching is an expected event and must fall back to `unknown`.
/// They are fragments rather than whole lines for two reasons: the product joins them with a
/// middle dot and interpolates a date, and a TUI may bold a word inside one, which puts an ANSI
/// escape in the middle of the sentence (`limitResetPlainText` takes those out first).
///
/// A FRAGMENT THAT STOPS MATCHING COSTS SILENCE, NOT A WRONG ANSWER, which is the direction this
/// whole file fails in: an unrecognised sentence leaves the record where it was, so the state ages
/// into `unknown` and the panel stops claiming anything.
enum LimitResetPhrase {
    /// "Session limit reset · next reset available {date} · your weekly limit still applies"
    static let reset = "Session limit reset"
    static let resetNextMarker = "next reset available "
    /// "Weekly reset used · available again {date}" - printed by the command AND at the wall.
    static let alreadyUsed = "Weekly reset used"
    static let usedAgainMarker = "available again "
    /// "A session-limit reset isn't available right now."
    static let unavailable = "session-limit reset isn't available right now"
    /// "Couldn't reset your session limit with this login · run /login, then try again"
    static let loginRequired = "Couldn't reset your session limit with this login"
    /// "Couldn't reset your session limit right now · try again in a moment"
    static let transient = "Couldn't reset your session limit right now"
    /// "Your session limit is already being reset · one moment"
    static let inProgress = "Your session limit is already being reset"
    /// The wall notice: "/limit-reset to reset your session limit now · uses weekly limit · 1/week"
    static let notice = "to reset your session limit now"
    /// What a Claude Code without the feature answers a slash command it does not know.
    static let unknownCommand = "Unknown command"

    // 2.1.332, the weekly 5-hour reset (`tengu_nifty_lemur`), renamed from "session limit".
    /// "5-hour limit reset · next reset available {date} · your weekly limit still applies"
    static let reset5h = "5-hour limit reset"
    /// "A 5-hour limit reset isn't available right now." Contains `reset5h`, so it is asked first.
    static let unavailable5h = "5-hour limit reset isn't available right now"
    static let loginRequired5h = "Couldn't reset your 5-hour limit with this login"
    static let transient5h = "Couldn't reset your 5-hour limit right now"
    static let inProgress5h = "Your 5-hour limit is already being reset"
    /// "/limit-reset to reset your 5-hour limit now · uses weekly limit · 1/week" (status line only
    /// in 2.1.332, kept for older builds and remote rewording).
    static let notice5h = "to reset your 5-hour limit now"

    // 2.1.332, granted resets (`tengu_cedar_ember`): a stock of resets of four kinds.
    static let grantsLogin = "Couldn't reset your limits with this login"
    /// "Couldn't reset your limits · nothing was used · try again in a moment"
    static let grantsTransient = "Couldn't reset your limits"
    /// "Couldn't confirm the reset went through …", "Still couldn't confirm your reset …"
    static let grantsUnconfirmed = ["confirm the reset", "confirm your reset"]
    static let grantsInProgress = "Your limits are already being reset"
    /// "{done} · your weekly reset day stays {week} · {kindResets} left"
    static let grantSuccess = "reset day stays"
    /// "{Kind} used · you're still at your {limit} until {date} · {kindResets} left"
    static let grantStillAt = "you're still at your"
    /// "That reset was already used · nothing changed just now · {kindResets} left"
    static let grantAlreadyUsed = "reset was already used"
    /// "Reset used · {resets} left"
    static let grantSpent = "Reset used · "
    /// "Your earlier reset went through after all · checking your limits now": an earlier try spent one.
    static let grantEarlierWent = "earlier reset went through"
    /// "Resets kept · run /limit-reset when you want one · first expires {deadline}"
    static let grantsKeptChoice = "Resets kept"
    /// "{Kind} kept · run /limit-reset at a limit to use it · use by {deadline}" (and "whenever")
    static let grantKept = " kept · run /limit-reset"
    /// "You have a reset saved for when you reach a usage limit · run /limit-reset when you do"
    static let grantSaved = "You have a reset saved"
    /// "/limit-reset to use your {kind} · {left} left · use by {date}"
    static let grantNotice = "to use your "
    /// "/limit-reset · {held} · first expires {date}"
    static let grantNoticeMany = "/limit-reset · "
    /// "{reason} · {resets} left · use by {date}"
    static let grantLeftUseBy = "left · use by "
    /// "No reset to use · …"
    static let grantNone = "No reset to use"
    /// Sentences that prove a reset is held without counting it.
    static let grantHeld = ["None of your resets", "reset can't be used", "doesn't refill your"]
    static let firstExpiresMarker = "first expires "
    static let useByMarker = "use by "
}

/// What one observed sentence means.
enum LimitResetOutcome: Equatable, Codable {
    /// The reset was performed. The week's credit is now SPENT, and the date is when the next one
    /// arrives, so this folds to `used` rather than to anything cheerful.
    case reset(nextAvailableAt: Date?)
    /// This week's reset is already gone.
    case alreadyUsed(availableAgain: Date?)
    /// The wall notice: this login has the feature and has a reset to spend.
    case noticeAvailable
    /// The command ran and refused. It does not say WHY (not at a wall, not eligible, already
    /// spent), so nothing may be concluded about the credit itself.
    case unavailable
    /// The login could not be used. The command exists, so the feature does.
    case loginRequired
    /// A reset is already under way, or the request failed transiently. Neither settles anything.
    case inProgress
    case transient
    /// This Claude Code does not have the command: the account is not in the rollout.
    case notEnabled
    /// A granted-resets sentence (2.1.332 `tengu_cedar_ember`): what it proves about the stock.
    case grants(GrantEvidence)
}

/// The four kinds a granted reset comes in, as 2.1.332 names them.
enum LimitResetGrantKind: String, Equatable, Codable {
    case fiveHour, weekly, full, fable
}

/// A count of granted resets: across every kind, or of one kind only (one never converts into the other).
enum GrantCount: Equatable, Codable {
    case total(Int)
    case kind(LimitResetGrantKind, Int)

    /// A one-kind count when `kind` is set, else a total.
    init(_ left: Int, kind: LimitResetGrantKind?) {
        self = kind.map { .kind($0, left) } ?? .total(left)
    }

    /// The kind a one-kind count names; nil for a total.
    var namedKind: LimitResetGrantKind? {
        if case .kind(let kind, _) = self { return kind }
        return nil
    }

    var left: Int {
        switch self { case .total(let left), .kind(_, let left): return left }
    }
}

/// What one granted-resets sentence PROVES about the stock, and nothing the fold would have to guess.
/// Four shapes because a sentence of this family says one of four things: how many are left, that at
/// least one is held without a number, that one was just used without saying how many remain, or
/// nothing about the stock at all (it still proves the command exists).
enum GrantEvidence: Equatable, Codable {
    /// `spent` only feeds `lastSignal`: the count is the fact, whether or not one was just used.
    case count(GrantCount, expiry: Date?, spent: Bool)
    case held(expiry: Date?)
    case spentUncounted
    case nothing
}

/// The names a folded outcome is remembered by in the record (`LimitResetRecord.lastSignal`).
/// SPELLED OUT RATHER THAN DERIVED from the case names: these go into a document an older or newer
/// build also reads, so renaming a case must not rename a value two builds agree on.
enum LimitResetSignalName {
    static let reset = "reset"
    static let alreadyUsed = "alreadyUsed"
    static let noticeAvailable = "noticeAvailable"
    static let unavailable = "unavailable"
    static let loginRequired = "loginRequired"
    static let notEnabled = "notEnabled"
    static let grants = "grants"
    static let grantSpent = "grantSpent"
}

extension LimitResetOutcome {
    /// What this observation is called in the record; nil for the two that settle nothing.
    var signalName: String? {
        switch self {
        case .reset: return LimitResetSignalName.reset
        case .alreadyUsed: return LimitResetSignalName.alreadyUsed
        case .noticeAvailable: return LimitResetSignalName.noticeAvailable
        case .unavailable: return LimitResetSignalName.unavailable
        case .loginRequired: return LimitResetSignalName.loginRequired
        case .notEnabled: return LimitResetSignalName.notEnabled
        case .grants(.count(_, _, spent: true)), .grants(.spentUncounted): return LimitResetSignalName.grantSpent
        case .grants: return LimitResetSignalName.grants
        case .inProgress, .transient: return nil
        }
    }
}

/// Strip ANSI escapes so a bolded word inside a sentence cannot break a fragment match.
///
/// Claude Code writes these into `local-command-stdout` (measured in this machine's own history:
/// `Kept model as \u{1B}[1mFable 5\u{1B}[22m`), and the reset sentences interpolate a date, which
/// is exactly the sort of thing a TUI emphasises. CSI sequences only, which is all a terminal
/// colour or weight is.
func limitResetPlainText(_ text: String) -> String {
    var out = ""
    out.reserveCapacity(text.count)
    var iterator = text.makeIterator()
    var pending: Character?
    while let character = pending ?? iterator.next() {
        pending = nil
        guard character == "\u{1B}" else { out.append(character); continue }
        guard let next = iterator.next() else { break }
        guard next == "[" else { pending = next; continue }
        // Consume up to and including the final byte of the CSI sequence (@ through ~).
        while let inner = iterator.next() {
            if inner.asciiValue.map({ $0 >= 0x40 && $0 <= 0x7E }) == true { break }
        }
    }
    return out
}

/// What a piece of text Claude Code printed says about this account's reset, or nil when it says
/// nothing about it at all.
///
/// THE ORDER IS THE PRECEDENCE, and 2.1.332 made it load-bearing: three of its sentences contain an
/// older or shorter one ("A 5-hour limit reset isn't available" holds "5-hour limit reset"; the
/// granted success line holds it too; "Weekly reset used · you're still at your…" holds the old
/// spent line). So the granted family is asked first, then the refusal before the success line,
/// and the wall notice last (a chunk holding both the notice and the spent line has spent it).
func limitResetSignal(inText raw: String) -> LimitResetOutcome? {
    let text = limitResetPlainText(raw)
    if let grants = limitResetGrantSignal(in: text) { return grants }
    if text.contains(LimitResetPhrase.unavailable) || text.contains(LimitResetPhrase.unavailable5h) {
        return .unavailable
    }
    if text.contains(LimitResetPhrase.reset) || text.contains(LimitResetPhrase.reset5h) {
        return .reset(nextAvailableAt: limitResetStamp(after: LimitResetPhrase.resetNextMarker,
                                                       in: text))
    }
    if text.contains(LimitResetPhrase.alreadyUsed) {
        return .alreadyUsed(availableAgain: limitResetStamp(after: LimitResetPhrase.usedAgainMarker,
                                                            in: text))
    }
    if text.contains(LimitResetPhrase.loginRequired) || text.contains(LimitResetPhrase.loginRequired5h) {
        return .loginRequired
    }
    if text.contains(LimitResetPhrase.transient) || text.contains(LimitResetPhrase.transient5h) {
        return .transient
    }
    if text.contains(LimitResetPhrase.inProgress) || text.contains(LimitResetPhrase.inProgress5h) {
        return .inProgress
    }
    // Only when it is about THIS command: Claude Code prints the same refusal for every slash
    // command it does not know, and a session that mistypes one must not mark the account as
    // outside the rollout.
    if text.contains(LimitResetPhrase.unknownCommand), text.contains(limitResetCommand) {
        return .notEnabled
    }
    if text.contains(LimitResetPhrase.notice) || text.contains(LimitResetPhrase.notice5h) {
        return .noticeAvailable
    }
    return nil
}

/// The granted-resets family (2.1.332 `tengu_cedar_ember`), or nil when the text is none of it.
/// Sentences of that family that say nothing about the stock ("Your limits are clear", "This reset
/// isn't available any more · …") deliberately match nothing here.
///
/// WHEN A NUMBER IS PRINTED, read off the 2.1.332 templates: every counted line fills its count, and
/// "Reset used · {resets} left" is printed only once no grant has one left (so it is always 0).
/// Uncounted shapes appear only where remote config rewords a line, and each branch below says what
/// the line still proves without its number.
private func limitResetGrantSignal(in text: String) -> LimitResetOutcome? {
    typealias P = LimitResetPhrase
    // About this family's command, not the weekly reset: it proves the command exists, nothing more.
    if text.contains(P.grantsLogin) { return .grants(.nothing) }
    if text.contains(P.grantsTransient) || P.grantsUnconfirmed.contains(where: text.contains) {
        return .transient
    }
    if text.contains(P.grantsInProgress) { return .inProgress }
    let left = limitResetResetsLeft(in: text)
    func counted(expiry: Date? = nil, spent: Bool = false) -> GrantEvidence? {
        left.map { left in
            .count(GrantCount(left.count, kind: left.kind), expiry: expiry, spent: spent)
        }
    }
    if text.contains(P.grantSuccess) || text.contains(P.grantStillAt) || text.contains(P.grantEarlierWent) {
        return .grants(counted(spent: true) ?? .spentUncounted)
    }
    if text.contains(P.grantAlreadyUsed) { return .grants(counted() ?? .nothing) }
    if text.contains(P.grantSpent) { return .grants(counted() ?? .count(.total(0), expiry: nil, spent: false)) }
    if text.contains(P.grantsKeptChoice) || text.contains(P.grantKept) || text.contains(P.grantSaved) {
        let expiry = limitResetStamp(after: P.firstExpiresMarker, in: text)
            ?? limitResetStamp(after: P.useByMarker, in: text)
        return .grants(counted(expiry: expiry) ?? .held(expiry: expiry))
    }
    if text.contains(P.grantNotice), text.contains(P.grantLeftUseBy),
       let match = limitResetCapture(#"to use your (5-hour|Fable|full|weekly) reset · (\d+) left"#,
                                     in: text),
       let kind = limitResetGrantKind(noun: match[0]), let kindLeft = Int(match[1]) {
        return .grants(.count(.kind(kind, kindLeft), expiry: limitResetStamp(after: P.useByMarker, in: text),
                              spent: false))
    }
    if text.contains(P.grantNoticeMany), text.contains(P.firstExpiresMarker) {
        let counts = limitResetCaptures(#"(\d+) (?:five-hour|weekly|full|Fable)(?=,| resets)"#, in: text)
        let expiry = limitResetStamp(after: P.firstExpiresMarker, in: text)
        if counts.isEmpty { return .grants(.held(expiry: expiry)) }
        return .grants(.count(.total(counts.compactMap { Int($0[0]) }.reduce(0, +)), expiry: expiry, spent: false))
    }
    if text.contains(P.grantLeftUseBy) {
        let expiry = limitResetStamp(after: P.useByMarker, in: text)
        return .grants(counted(expiry: expiry) ?? .held(expiry: expiry))
    }
    if text.contains(P.grantNone) { return .grants(.count(.total(0), expiry: nil, spent: false)) }
    if P.grantHeld.contains(where: text.contains) { return .grants(.held(expiry: nil)) }
    return nil
}

/// "{resets} left" or "{kindResets} left": "no resets", "1 reset", "2 five-hour resets",
/// "1 full reset", "no Fable resets". The kind is nil for the all-kinds count.
func limitResetResetsLeft(in text: String) -> (count: Int, kind: LimitResetGrantKind?)? {
    guard let match = limitResetCapture(#"\b(no|\d+) (?:(five-hour|5-hour|weekly|full|Fable) )?resets? left"#,
                                        in: text) else { return nil }
    let count = match[0] == "no" ? 0 : Int(match[0])
    guard let count else { return nil }
    if match[1].isEmpty { return (count, nil) }
    guard let kind = limitResetGrantKind(noun: match[1]) else { return nil }
    return (count, kind)
}

/// The product's nouns for a kind; nil for one this build does not know.
func limitResetGrantKind(noun: String) -> LimitResetGrantKind? {
    switch noun.lowercased() {
    case "5-hour", "five-hour": return .fiveHour
    case "weekly": return .weekly
    case "full": return .full
    case "fable": return .fable
    default: return nil
    }
}

/// The capture groups of the first match (unmatched groups as ""), or nil.
private func limitResetCapture(_ pattern: String, in text: String) -> [String]? {
    limitResetCaptures(pattern, in: text).first
}

private func limitResetCaptures(_ pattern: String, in text: String) -> [[String]] {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(text.startIndex..., in: text)
    return regex.matches(in: text, range: range).map { match in
        (1 ..< match.numberOfRanges).map { group in
            Range(match.range(at: group), in: text).map { String(text[$0]) } ?? ""
        }
    }
}

/// The date in "…{marker}{date}…", in the two shapes Claude Code demonstrably writes a reset stamp
/// in, or nil.
///
/// THE MOTHER SET IS THIS MACHINE'S OWN TRANSCRIPTS, not a guess: 78 wall messages and every
/// `/usage` block in `~/.claude/projects` write either "Sep 6 at 4:20pm (Asia/Taipei)" or
/// "4:20pm (Asia/Taipei)" (the on-the-hour form drops the minutes: "5am"). `{date}` in the reset
/// sentences is UNOBSERVED - no account here is in the rollout - so a third shape is possible, and
/// this answers nil for it rather than guessing. A nil date costs the record its expiry and
/// nothing else: the state then ages into `unknown` instead of flipping back to `available` on a
/// day nobody can name (`limitResetEffective`).
///
/// NOT `ClaudeUsageTextMapper.parseReset`, which is the app-only sibling pinned by
/// tests/claudereset. That one is anchored to the start of its string and requires the date half,
/// because it reads a `/usage` line whose shape is fixed; this one has to find a stamp inside a
/// sentence and accept the time-only form. Merging them would mean changing the behaviour of a
/// parser that already has an oracle, to serve one that has no live sample yet.
func limitResetStamp(after marker: String, in text: String, now: Date = Date()) -> Date? {
    guard let range = text.range(of: marker) else { return nil }
    let tail = String(text[range.upperBound...])
    let zone = tail.range(of: #"\(([^)]+)\)"#, options: .regularExpression)
        .map { String(tail[$0].dropFirst().dropLast()) }
        .flatMap(TimeZone.init(identifier:)) ?? .current
    // 2.1.332 adds a year before " at " when the stamp is in another year ("Dec 28, 2027 at 9pm"),
    // and a date with no clock at all for `{date}` ("Dec 15", "Jan 4, 2027"), both measured by
    // running its own formatter call under Bun. A date with no clock is read as the END of that
    // day: the later reading, so a spent reset is never drawn as back before it is.
    let dated = #"^[A-Z][a-z]{2} \d{1,2}(, \d{4})? at \d{1,2}(:\d{2})?(am|pm)"#
    let dayOnly = #"^[A-Z][a-z]{2} \d{1,2}(, \d{4})?"#
    let timeOnly = #"^\d{1,2}(:\d{2})?(am|pm)"#
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = zone
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    func read(_ stamp: String, format: String) -> Date? {
        let withYear = stamp.contains(", ")
        formatter.dateFormat = withYear ? format.replacingOccurrences(of: "MMM d", with: "MMM d, yyyy")
                                        : format + " yyyy"
        return withYear ? formatter.date(from: stamp)
                        : closestOccurrence(of: stamp, formatter: formatter, now: now)
    }
    if let stampRange = tail.range(of: dated, options: .regularExpression) {
        return read(normalisedLimitResetStamp(String(tail[stampRange])), format: "MMM d 'at' h:mma")
    }
    if let stampRange = tail.range(of: dayOnly, options: .regularExpression),
       let day = read(String(tail[stampRange]), format: "MMM d") {
        return calendar.date(byAdding: .day, value: 1, to: day)?.addingTimeInterval(-1)
    }
    guard let stampRange = tail.range(of: timeOnly, options: .regularExpression) else { return nil }
    formatter.dateFormat = "MMM d 'at' h:mma yyyy"
    // A time with no date is the NEXT occurrence of that clock time, never the last one: both
    // markers name a future moment, so "available again 5am" read at 06:00 is tomorrow's. Taking
    // the closest occurrence either way put it 55 minutes PAST, and a past date is the one value
    // `limitResetEffective` reads as "the reset is back" - a just-spent credit drawn as available.
    let clock = normalisedLimitResetStamp(String(tail[stampRange]))
    // Built once and reused across the nine candidate days, every one of which would remake it.
    let dayFormatter = DateFormatter()
    dayFormatter.locale = Locale(identifier: "en_US_POSIX")
    dayFormatter.timeZone = zone
    dayFormatter.dateFormat = "MMM d"
    return (0 ... 8).compactMap { offset -> Date? in
        guard let day = calendar.date(byAdding: .day, value: offset, to: now) else { return nil }
        return formatter.date(from: "\(dayFormatter.string(from: day)) at \(clock) "
                              + "\(calendar.component(.year, from: day))")
    }
    .filter { $0 >= now }
    .min()
}

/// "4am" -> "4:00am", so one format string parses both the on-the-hour and the minutes form. The
/// same normalisation `ClaudeUsageTextMapper` performs on the same product's stamps.
func normalisedLimitResetStamp(_ stamp: String) -> String {
    guard !stamp.contains(":"),
          let meridiem = stamp.range(of: #"(am|pm)$"#, options: .regularExpression)
    else { return stamp }
    var copy = stamp
    copy.insert(contentsOf: ":00", at: meridiem.lowerBound)
    return copy
}

/// The year that puts a bare "Sep 6 at 4:20pm" closest to now, past allowed. The rule
/// `ClaudeUsageTextMapper.parseReset` established: a stamp read minutes after its moment passed
/// must stay "just passed" rather than jumping a year ahead.
private func closestOccurrence(of stamp: String, formatter: DateFormatter, now: Date) -> Date? {
    let year = Calendar.current.component(.year, from: now)
    return (year - 1 ... year + 1)
        .compactMap { formatter.date(from: "\(stamp) \($0)") }
        .min { abs($0.timeIntervalSince(now)) < abs($1.timeIntervalSince(now)) }
}
