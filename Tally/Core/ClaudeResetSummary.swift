import Foundation

// What the account card's Claude reset line says, as data. Pure and Foundation-only so the whole
// matrix (four weekly states by five granted-reset readings) is assertable in tests/limitreset; the
// words are AccountFacts' and the drawing is AccountCardView's.
//
// DISPLAY ONLY, the scope Albert set on 2026-11-27 (B-5647) when he reversed 2ca8fd25's "draw no
// Claude reset at all": no button, no claude.ai pointer, and an account Tally has read nothing
// about draws no line, which keeps the reason that commit gave (no count it cannot read).

/// One half of the line.
enum ClaudeResetSummaryPart: Equatable {
    /// The weekly 5-hour reset has been seen to be there.
    case weeklyAvailable
    /// The weekly 5-hour reset is spent and comes back at this date.
    case weeklyUsed(back: Date)
    /// The weekly 5-hour reset is spent and no return date was read (the list row only).
    case weeklyUsedUndated
    /// Granted resets left: across every kind when `kind` is nil, else of that kind only.
    case grantsLeft(Int, kind: LimitResetGrantKind?, firstExpiry: Date?)
    /// A sentence proved at least one granted reset is held without counting it.
    case grantsHeld(firstExpiry: Date?)
    // The list row's extra readings (B-5647, 2026-11-28), from what Claude Code saved locally
    // (`ClaudeLocalResetFacts`); only produced when those facts are handed in, so the card is as it was.
    /// Claude Code's own check found an unused free reset, count not given.
    case unusedHeld(checkedAt: Date)
    /// Claude Code's own check found none (drawn only where free resets are switched on).
    case noUnused(checkedAt: Date)
    /// Free resets are switched on for this login and nothing about them has been read.
    case grantsOn(seenAt: Date)
    /// The weekly 5-hour reset is switched on and no use of it has been read.
    case weeklyOn(seenAt: Date)
    /// Claude Code said the weekly reset comes back at this date, which has passed with nothing
    /// newer read: quoted, never drawn as available.
    case weeklyBackPerCLI(Date)
}

/// The parts to draw, weekly half first; empty means the line is not drawn at all. On the card a
/// `used` with no date, `notEnabled` and `unknown` draw no weekly half: none of them is something to
/// act on.
///
/// `local` (the list row only) adds what Claude Code saved: the sentence stock, the cached grants and
/// the unused-reset check are folded by `claudeRowGrantStock`, a passed return date is quoted rather
/// than folded to available, and a spent weekly reset with no date still draws as spent. The row
/// hands in the record's `stock`; without one the stock is rebuilt from `grants`.
func claudeResetSummary(state: LimitResetState, nextAvailableAt: Date?,
                        grants: LimitResetGrants?, local: ClaudeLocalResetFacts? = nil,
                        stock: GrantStock? = nil, now: Date = Date()) -> [ClaudeResetSummaryPart] {
    var parts: [ClaudeResetSummaryPart] = []
    switch state {
    case .available, .used:
        if local != nil, let back = nextAvailableAt, back <= now {
            parts.append(.weeklyBackPerCLI(back))
        } else if state == .available {
            parts.append(.weeklyAvailable)
        } else if let back = nextAvailableAt {
            parts.append(.weeklyUsed(back: back))
        } else if local != nil {
            parts.append(.weeklyUsedUndated)
        }
    case .unknown:
        if let local, local.niftyOn == true { parts.append(.weeklyOn(seenAt: local.readAt)) }
    case .notEnabled: break
    }
    guard let local else {
        if let grants, let left = grants.left {
            parts.append(.grantsLeft(left, kind: grants.leftIsKindOnly ? grants.kind : nil,
                                     firstExpiry: left > 0 ? grants.firstExpiry : nil))
        } else if let grants, grants.held {
            parts.append(.grantsHeld(firstExpiry: grants.firstExpiry))
        }
        return parts
    }
    let row = claudeRowGrantStock(sentence: stock ?? claudeGrantStock(grants), local: local, now: now)
    let ahead: (Date?) -> Date? = { $0.flatMap { $0 > now ? $0 : nil } }
    switch row.stock {
    case .counted(.kind(_, 0), _, _, _), .unknown:
        // A zero of one kind says nothing about the others: as good as unknown.
        if local.cedarOn == true { parts.append(.grantsOn(seenAt: local.readAt)) }
    case .counted(.total(0), _, let at, _) where row.source == .check:
        parts.append(.noUnused(checkedAt: at))
    case .counted(let count, let expiry, _, _):
        parts.append(.grantsLeft(count.left, kind: count.namedKind, firstExpiry: count.left > 0 ? ahead(expiry) : nil))
    case .held(_, let at) where row.source == .check:
        parts.append(.unusedHeld(checkedAt: at))
    case .held(let expiry, _):
        parts.append(.grantsHeld(firstExpiry: ahead(expiry)))
    }
    return parts
}

/// Which source the row's granted half came from.
enum ClaudeGrantSource: Equatable { case sentence, cache, check }

/// The row's granted half: the sentence stock, Claude Code's cached grants and its unused-reset check,
/// replayed oldest clock first through THE SAME transition table the record folds with
/// (`grantStockStep`), each on its own clock, so "the newer one wins" and "a held line keeps a count"
/// are one rule wherever they apply. On a tie the check goes first and the sentence last, so the
/// sentence wins. The source moves only when a step changes the stock: a held check over a nonzero
/// count leaves the count, and where it came from, standing.
///
/// A check that found none counts zero where free resets are switched on; elsewhere it only says the
/// older reading no longer stands (unknown from then), so it overrules without being drawn.
func claudeRowGrantStock(sentence: GrantStock, local: ClaudeLocalResetFacts, now: Date)
    -> (stock: GrantStock, source: ClaudeGrantSource) {
    var inputs: [(source: ClaudeGrantSource, stock: GrantStock)] = []
    if let holds = local.holdsUnused, let checked = local.unusedCheckedAt {
        let found: GrantStock = holds ? .held(expiry: nil, at: checked)
            : local.cedarOn == true ? .counted(.total(0), expiry: nil, at: checked) : .unknown(since: checked)
        inputs.append((.check, found))
    }
    if let cached = local.cachedGrants, let left = cached.left {
        inputs.append((.cache, .counted(.total(left), expiry: cached.firstExpiry, at: cached.observedAt)))
    }
    inputs.append((.sentence, grantStockEffective(sentence, now: now)))
    // Each fact on its own clock: a count that a later "held" landed on is two events.
    var events: [(clock: Date, source: ClaudeGrantSource, evidence: GrantEvidence)] = []
    for input in inputs {
        switch input.stock {
        case .counted(let count, let expiry, let at, let heldAt):
            events.append((at, input.source, .count(count, expiry: expiry, spent: false)))
            if let heldAt { events.append((heldAt, input.source, .held(expiry: expiry))) }
        case .held(let expiry, let at): events.append((at, input.source, .held(expiry: expiry)))
        case .unknown(since: let since?): events.append((since, input.source, .spentUncounted))
        case .unknown(since: nil): break
        }
    }
    let tieOrder: [ClaudeGrantSource] = [.check, .cache, .sentence]
    func key(_ event: (clock: Date, source: ClaudeGrantSource, evidence: GrantEvidence)) -> (Date, Int) {
        (event.clock, tieOrder.firstIndex(of: event.source) ?? 0)
    }
    var row: (stock: GrantStock, source: ClaudeGrantSource) = (.unknown(since: nil), .sentence)
    for event in events.sorted(by: { key($0) < key($1) }) {
        let next = grantStockStep(row.stock, event.evidence, now: event.clock)
        if next != row.stock { row = (next, event.source) }
    }
    return (grantStockEffective(row.stock, now: now), row.source)
}

/// A drawn reading back as the stock it came from (callers that hand in `grants:` only).
private func claudeGrantStock(_ grants: LimitResetGrants?) -> GrantStock {
    guard let grants else { return .unknown(since: nil) }
    if let left = grants.left {
        return .counted(GrantCount(left, kind: grants.leftIsKindOnly ? grants.kind : nil), expiry: grants.firstExpiry,
                        at: grants.observedAt)
    }
    return grants.held ? .held(expiry: grants.firstExpiry, at: grants.observedAt) : .unknown(since: nil)
}

/// The list row's mark for `parts` (B-5647, style A Albert picked 2026-11-28): granted resets left
/// when a nonzero count was read, else the weekly reset seen available ("1"), else a filled dot for
/// "one held, count not given", else a hollow dot for "none now" (zero left across every kind, weekly
/// spent, none unused; never drawn while a reset is still held), else "" for "switched on, nothing
/// read" (the arrow alone, drawn fainter). nil draws nothing. Never "0", "?" or a dash: those are the
/// Codex marks.
func claudeResetCount(_ parts: [ClaudeResetSummaryPart]) -> String? {
    guard !parts.isEmpty else { return nil }
    for case .grantsLeft(let left, _, _) in parts where left > 0 { return String(left) }
    if parts.contains(.weeklyAvailable) { return "1" }
    if parts.contains(where: {
        switch $0 { case .grantsHeld, .unusedHeld: return true; default: return false }
    }) { return claudeResetHeldMark }
    if parts.contains(where: {
        switch $0 {
        case .grantsLeft(_, kind: nil, _), .weeklyUsed, .weeklyUsedUndated, .noUnused: return true
        default: return false
        }
    }) { return claudeResetNoneMark }
    return ""
}

/// The two dots the row draws as SF Symbols (`circle.fill`, `circle`).
let claudeResetHeldMark = "\u{25CF}"
let claudeResetNoneMark = "\u{25CB}"
