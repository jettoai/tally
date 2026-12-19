import Foundation

// Claude Code's own once-a-week session-limit reset (`/limit-reset`), as Tally observes it and as
// Tally spends it.
//
// WHAT THE FEATURE IS, in Anthropic's words rather than ours. A Claude account that has hit its
// 5-hour session wall may clear that wall on the spot, once a week, at the cost of the weekly
// limit it already has. Claude Code exposes it as an interactive slash command; there is no API
// for it, and Tally does not look for one (NORTH_STAR: nothing here impersonates a first-party
// client). Everything below therefore rests on two things a supervised session can see without a
// credential: what the command PRINTS, and what the wall notice says.
//
// SO THIS FILE IS A STATE MACHINE OVER OBSERVATIONS, never over an authority. Nothing here asks
// Anthropic anything. A state is written only when a session actually saw one of the sentences
// listed below, and an account nobody has seen one for reads `unknown` rather than `available` -
// which is the whole discipline this feature is under, because the alternative is a dashboard
// inventing a credit that is not there.
//
// THE ONE BLIND SPOT, named rather than papered over: a reset spent somewhere Tally is not
// watching (claude.ai in a browser, another machine, a bare `claude` outside a supervisor) is
// invisible here until that account next prints a sentence about it. Tally then shows `available`
// while the week's reset is gone, and the automatic path below spends one 20-second attempt
// discovering that before handing the session on exactly as it would have. The cost of the blind
// spot is that attempt; it is not a wrong number anybody acts on twice.
//
// WHY BOTH TARGETS COMPILE THIS, the rule every shared file in this repo is under: the SUPERVISOR
// observes (it is the only process tailing a transcript) and the APP draws and spends, so the two
// speak through `~/.tally/limit-reset/`. A second spelling of these sentences, or of the record,
// would be an app that draws nothing while every session observes correctly. Foundation only, so
// the CLI harness compiles it standalone.

// The sentences and their matcher live in LimitResetPhrases.swift.

// MARK: - The record

/// What Tally believes about one account's weekly session-limit reset.
enum LimitResetState: String, Codable, Equatable {
    /// A reset has been seen to be there and has not been seen spent since.
    case available
    /// This week's reset is gone.
    case used
    /// This login answers `/limit-reset` with "Unknown command": it is not in the rollout.
    case notEnabled
    /// Nothing has been observed, or what was observed has aged out of being worth showing. THE
    /// DEFAULT, and the answer the panel draws as no number at all.
    case unknown
}

/// One account's record, written by whichever supervisor saw the sentence.
///
/// EVERY FIELD DECODES KEY BY KEY for the reason `EarlyStartState` gives about its own: the
/// synthesized `Decodable` throws on a missing key, and a reader that treats a decode failure as
/// "no record" would forget an account's spent reset every time a field is added.
struct LimitResetRecord: Codable, Equatable {
    var state: LimitResetState = .unknown
    /// When the next reset arrives, where the sentence named a date. nil is ordinary rather than a
    /// failure: the wall notice names none, and an unparsed `{date}` shape names none either.
    var nextAvailableAt: Date?
    /// When this account was last seen to HAVE the feature at all, which is a different fact from
    /// having a reset to spend: it is what stops a `notEnabled` badge from standing over an account
    /// whose rollout arrived last week.
    var enabledSeenAt: Date?
    /// When this record was written. The clock every ageing rule below is measured against.
    var observedAt: Date = .distantPast
    /// Which sentence last wrote this record (`LimitResetSignalName`), or nil for a record written
    /// before this field existed.
    ///
    /// THE STATE IS NOT THE ANSWER: a reset that LANDED and one ALREADY SPENT both fold to `used`
    /// and both name a date, so a reader waiting on a command it sent cannot tell them apart from
    /// the state (`waitForAnswer` reported the second as the first until this existed).
    var lastSignal: String?

    // GRANTED RESETS (2.1.332 `tengu_cedar_ember`), additive: an older build ignores them and an
    // older record decodes them as nil. Their own clock, so a granted-resets sentence never keeps
    // the weekly reset's ageing alive (and the reverse).
    /// Resets left across every kind; nil when no sentence counted all of them.
    var grantsLeft: Int?
    /// true when a sentence proved at least one is held without counting it.
    var grantsHeld: Bool?
    /// `LimitResetGrantKind.rawValue` when the last count named one kind only.
    var grantKind: String?
    var grantKindLeft: Int?
    var grantsFirstExpiry: Date?
    /// When any granted sentence was last read: what vouches for `grantsHeld`.
    var grantsObservedAt: Date?
    /// When the count fields were last written, which a bare "held" does not do: a held line must
    /// not keep an old count alive. A count without it is not read; no released build wrote one.
    var grantsCountObservedAt: Date?
}

extension LimitResetRecord {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = try container.decodeIfPresent(LimitResetState.self, forKey: .state) ?? .unknown
        nextAvailableAt = try container.decodeIfPresent(Date.self, forKey: .nextAvailableAt)
        enabledSeenAt = try container.decodeIfPresent(Date.self, forKey: .enabledSeenAt)
        observedAt = try container.decodeIfPresent(Date.self, forKey: .observedAt) ?? .distantPast
        lastSignal = try container.decodeIfPresent(String.self, forKey: .lastSignal)
        grantsLeft = try container.decodeIfPresent(Int.self, forKey: .grantsLeft)
        grantsHeld = try container.decodeIfPresent(Bool.self, forKey: .grantsHeld)
        grantKind = try container.decodeIfPresent(String.self, forKey: .grantKind)
        grantKindLeft = try container.decodeIfPresent(Int.self, forKey: .grantKindLeft)
        grantsFirstExpiry = try container.decodeIfPresent(Date.self, forKey: .grantsFirstExpiry)
        grantsObservedAt = try container.decodeIfPresent(Date.self, forKey: .grantsObservedAt)
        grantsCountObservedAt = try container.decodeIfPresent(Date.self, forKey: .grantsCountObservedAt)
    }
}

/// How long a settled answer keeps speaking for itself.
///
/// A WEEK, because that is the cycle the feature runs on ("1/week"), and the two states it applies
/// to are the two that would otherwise be wrong for ever. A `used` with no date has nothing to
/// expire against; a `notEnabled` describes a rollout that will one day include this account and
/// says so from a sentence nobody will print again. Both age into `unknown` rather than into
/// `available`: not knowing is what Tally actually has, and `unknown` is the one state that costs
/// a single attempt to resolve rather than a wrong badge.
let limitResetStaleAfter: TimeInterval = 7 * 24 * 60 * 60

/// What the record MEANS right now, which is not always what it says.
///
/// Three rules, and every one of them moves toward saying less rather than more:
///
///  - a spent reset whose return date has arrived is available again (the one rule that can raise
///    a state, and it only fires on a date Claude Code itself named);
///  - a spent reset with no date, past a week, is `unknown`: the week has certainly turned over,
///    but nothing has said so, and "probably available" is not a state this app has;
///  - a `notEnabled` past a week is `unknown` for the same reason in the other direction - the
///    rollout moves, and a badge that never re-asks would be permanent.
func limitResetEffective(_ record: LimitResetRecord?, now: Date = Date()) -> LimitResetState {
    guard let record else { return .unknown }
    switch record.state {
    case .used:
        if let next = record.nextAvailableAt { return now >= next ? .available : .used }
        return now.timeIntervalSince(record.observedAt) > limitResetStaleAfter ? .unknown : .used
    case .notEnabled:
        return now.timeIntervalSince(record.observedAt) > limitResetStaleAfter ? .unknown : .notEnabled
    case .available, .unknown:
        return record.state
    }
}

/// Fold one observation into the record, or leave it exactly as it was.
///
/// `inProgress` and `transient` return the record untouched, INCLUDING its `observedAt`: neither
/// sentence settles anything, and moving the stamp would keep an ageing state alive on evidence
/// that said nothing. `unavailable` is the interesting one: the command clearly exists (it ran and
/// answered), but it does not say why it refused - not at a wall, not eligible, already spent are
/// all the same sentence - so the credit goes to `unknown` while `enabledSeenAt` records the one
/// thing that WAS established.
func limitResetFold(_ record: LimitResetRecord?, outcome: LimitResetOutcome,
                    now: Date = Date()) -> LimitResetRecord? {
    var next = record ?? LimitResetRecord()
    switch outcome {
    case .reset(let nextAvailableAt):
        next.state = .used
        next.nextAvailableAt = nextAvailableAt
        next.enabledSeenAt = now
    case .alreadyUsed(let availableAgain):
        next.state = .used
        next.nextAvailableAt = availableAgain
        next.enabledSeenAt = now
    case .noticeAvailable:
        next.state = .available
        next.nextAvailableAt = nil
        next.enabledSeenAt = now
    case .unavailable, .loginRequired:
        next.state = .unknown
        next.nextAvailableAt = nil
        next.enabledSeenAt = now
    case .notEnabled:
        next.state = .notEnabled
        next.nextAvailableAt = nil
        next.enabledSeenAt = nil
    case .inProgress, .transient:
        return record
    case .grants(let evidence):
        // Its own fields and its own clock only: `state`, `nextAvailableAt` and `observedAt` are the
        // weekly reset's, and a sentence about granted resets says nothing about that one. What it
        // does establish is that the command exists here.
        next.enabledSeenAt = now
        if next.state == .notEnabled { next.state = .unknown }
        project(grantStockStep(grantStock(lifting: next, now: now), evidence, now: now), into: &next)
        next.lastSignal = outcome.signalName
        return next
    }
    // WHICH SENTENCE THIS WAS: the two `used` outcomes are the pair a reader waiting on a command
    // it sent has to tell apart, and the state they both fold to cannot.
    next.lastSignal = outcome.signalName
    next.observedAt = now
    return next
}

// MARK: - Granted resets: one fact, one clock

/// What Tally holds about one account's granted resets: exactly one fact, with the clock of the
/// sentence that proved it. The record's seven grant fields are only this enum's serialised form
/// (`project`, `grantStock(lifting:)`), so no reader or writer ever reasons about a field alone.
enum GrantStock: Equatable {
    /// Nothing is known. `since` is when a sentence made it unknown (one used, the rest not stated),
    /// so a newer "unknown" can still overrule an older count from another source; nil when it was
    /// never known or has aged out.
    case unknown(since: Date?)
    case held(expiry: Date?, at: Date)
    /// "None left" is `counted(.total(0))`. `heldAt` is when a later "held" line landed on a nonzero
    /// count and left it standing: a second fact on its own clock, which outlives the count's.
    case counted(GrantCount, expiry: Date?, at: Date, heldAt: Date? = nil)

    /// The clock of the newest sentence behind this fact.
    var clock: Date? {
        switch self {
        case .unknown(let since): return since
        case .held(_, let at): return at
        case .counted(_, _, let at, let heldAt): return max(at, heldAt ?? at)
        }
    }
}

/// THE ONLY AGEING RULE. A fact goes once its clock is older than `limitResetStaleAfter`, or once the
/// first expiry has passed SINCE it was read (a reset has lapsed, so it is no longer what the sentence
/// said); a fact read after that expiry is not judged by it.
func grantStockEffective(_ stock: GrantStock, now: Date) -> GrantStock {
    switch stock {
    case .unknown(let since):
        guard let since, now.timeIntervalSince(since) <= limitResetStaleAfter else { return .unknown(since: nil) }
        return stock
    case .held(let expiry, let at):
        return lapsed(at, expiry, now) ? .unknown(since: nil) : stock
    case .counted(let count, let expiry, let at, let heldAt):
        // Each clock takes only its own fact: an aged count leaves the "held" read after it.
        let held = heldAt.map { grantStockEffective(.held(expiry: expiry, at: $0), now: now) } ?? .unknown(since: nil)
        if lapsed(at, expiry, now) { return held }
        return .counted(count, expiry: expiry, at: at, heldAt: held == .unknown(since: nil) ? nil : heldAt)
    }
}

private func lapsed(_ at: Date, _ expiry: Date?, _ now: Date) -> Bool {
    if now.timeIntervalSince(at) > limitResetStaleAfter { return true }
    guard let expiry else { return false }
    return at < expiry && now >= expiry
}

/// THE TRANSITION TABLE, applied to the prior as it stands now (`grantStockEffective` first, so an
/// aged fact can never be revived by a later sentence). A count replaces whatever was there. A bare
/// "held" keeps a nonzero count and its clock (it may still be right, and asking spends nothing), notes
/// its own clock beside it and only replaces the expiry with a date it names; over a zero or nothing it
/// is held. A spend that
/// names no number leaves the stock unknown from now. A sentence that proves nothing moves no clock.
func grantStockStep(_ prior: GrantStock, _ evidence: GrantEvidence, now: Date) -> GrantStock {
    let stock = grantStockEffective(prior, now: now)
    switch evidence {
    case .nothing: return stock
    case .spentUncounted: return .unknown(since: now)
    case .count(let count, let expiry, _): return .counted(count, expiry: expiry, at: now)
    case .held(let newExpiry):
        switch stock {
        case .counted(let count, let expiry, let at, _) where count.left > 0:
            return .counted(count, expiry: newExpiry ?? expiry, at: at, heldAt: now)
        case .held(let expiry, _): return .held(expiry: newExpiry ?? expiry, at: now)
        default: return .held(expiry: newExpiry, at: now)
        }
    }
}

/// The stock a record's fields describe, written by this build or any older one: a count whose own
/// clock is still current wins (with `grantsObservedAt` as its "held" clock when `grantsHeld` is set),
/// else a "held" whose clock is, else an "unknown since" (the clock alone,
/// every other field empty), else unknown. A count without its own clock is not a count (no released
/// build wrote one), and a one-kind count whose kind is unreadable counts as all kinds, as the row
/// always drew it.
func grantStock(lifting record: LimitResetRecord, now: Date) -> GrantStock {
    guard let observed = record.grantsObservedAt else { return .unknown(since: nil) }
    let expiry = record.grantsFirstExpiry
    if let countClock = record.grantsCountObservedAt, let left = record.grantsLeft ?? record.grantKindLeft {
        let kind = record.grantsLeft == nil ? record.grantKind.flatMap(LimitResetGrantKind.init(rawValue:)) : nil
        let count = grantStockEffective(.counted(GrantCount(left, kind: kind), expiry: expiry,
                                                 at: countClock, heldAt: record.grantsHeld == true ? observed : nil),
                                        now: now)
        if count != .unknown(since: nil) { return count }
    }
    if record.grantsHeld == true { return grantStockEffective(.held(expiry: expiry, at: observed), now: now) }
    if record.grantsLeft == nil, record.grantKind == nil, record.grantKindLeft == nil, expiry == nil,
       record.grantsCountObservedAt == nil {
        return grantStockEffective(.unknown(since: observed), now: now)
    }
    return .unknown(since: nil)
}

/// Write `stock` as the record's grant fields, in the one normal form an older build also reads right:
/// "held" sets `grantsHeld`; a count sets its own fields and both clocks (a count with a "held" clock
/// also sets `grantsHeld`, with that clock as `grantsObservedAt`); "unknown since" sets the clock alone;
/// unknown clears all seven.
func project(_ stock: GrantStock, into record: inout LimitResetRecord) {
    (record.grantsLeft, record.grantsHeld, record.grantKind, record.grantKindLeft) = (nil, nil, nil, nil)
    (record.grantsFirstExpiry, record.grantsObservedAt, record.grantsCountObservedAt) = (nil, nil, nil)
    switch stock {
    case .unknown(let since):
        record.grantsObservedAt = since
    case .held(let expiry, let at):
        (record.grantsHeld, record.grantsFirstExpiry, record.grantsObservedAt) = (true, expiry, at)
    case .counted(let count, let expiry, let at, let heldAt):
        switch count {
        case .total(let left): record.grantsLeft = left
        case .kind(let kind, let left): (record.grantKind, record.grantKindLeft) = (kind.rawValue, left)
        }
        (record.grantsFirstExpiry, record.grantsObservedAt, record.grantsCountObservedAt) = (expiry, heldAt ?? at, at)
        if heldAt != nil { record.grantsHeld = true }
    }
}

/// The record's granted resets as they stand now (`.unknown(since: nil)` for no record).
func limitResetGrantStock(_ record: LimitResetRecord?, now: Date = Date()) -> GrantStock {
    record.map { grantStock(lifting: $0, now: now) } ?? .unknown(since: nil)
}

/// What the record says about granted resets right now, ready to draw.
struct LimitResetGrants: Equatable {
    /// How many are left: the all-kinds count, else the one-kind count. nil when only "held".
    var left: Int?
    /// `left` counts `kind` only, not every kind.
    var leftIsKindOnly: Bool
    var kind: LimitResetGrantKind?
    var held: Bool
    var firstExpiry: Date?
    var observedAt: Date
}

/// The granted-resets reading, or nil when there is nothing worth showing (`grantStockEffective` owns
/// the ageing). The expiry handed out is still ahead, or nil.
func limitResetGrantsEffective(_ record: LimitResetRecord?, now: Date = Date()) -> LimitResetGrants? {
    switch limitResetGrantStock(record, now: now) {
    case .unknown: return nil
    case .held(let expiry, let at):
        return LimitResetGrants(left: nil, leftIsKindOnly: false, kind: nil, held: true,
                                firstExpiry: expiry.flatMap { $0 > now ? $0 : nil }, observedAt: at)
    case .counted(let count, let expiry, let at, _):
        return LimitResetGrants(left: count.left, leftIsKindOnly: count.namedKind != nil, kind: count.namedKind, held: false,
                                firstExpiry: expiry.flatMap { $0 > now ? $0 : nil }, observedAt: at)
    }
}

// MARK: - Where it lives

/// Per-account reset records (`~/.tally/limit-reset/<account>`), one file per account for the
/// reason `quarantineDir` states about its own: concurrent supervisors write these, and a shared
/// document is one they can corrupt between them. Each write is atomic (temp + rename).
let limitResetDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/limit-reset")

/// The settings document beside them: whether Tally may answer a 5-hour wall with a reset.
///
/// ITS OWN FILE RATHER THAN A FIELD OF `~/.tally/state.json`, which is the launch-intent contract
/// (which account, which model, which effort). This is not a launch axis, and adding it there
/// would put a feature switch in the document every account pick decodes on every tick.
let limitResetSettingsURL = limitResetDir.appendingPathComponent("settings.json")

/// The one preference this feature has. ON by default, on the same reasoning `EarlyStartStore`
/// gives for its own: the automatic path spends a credit only on a wall the session has ALREADY
/// hit, and clearing that wall is strictly better than moving the conversation to another account
/// - it keeps the account, the context and the model. A switch nobody finds is a switch nobody
/// benefits from; what keeps it from being a surprise is the one-time notice.
struct LimitResetSettings: Codable, Equatable {
    var autoReset: Bool = true
    /// Whether the one-time notice has been shown. The automatic path does not wait on it (the
    /// wall has already happened and the alternative is a restart on another account); what the
    /// flag decides is whether to say so once, the first time it fires.
    var noticeShown: Bool = false
}

extension LimitResetSettings {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        autoReset = try container.decodeIfPresent(Bool.self, forKey: .autoReset) ?? true
        noticeShown = try container.decodeIfPresent(Bool.self, forKey: .noticeShown) ?? false
    }
}

/// The filename an account id maps to. The id carries a colon and may carry a slash (`claude:.claude`
/// today, a path-derived id tomorrow), and only the slash is a problem, which is the same
/// substitution `quarantineAccount` makes for the same reason.
func limitResetFile(accountID: String, dir: URL = limitResetDir) -> URL {
    dir.appendingPathComponent(accountID.replacingOccurrences(of: "/", with: "_"))
}

func readLimitReset(accountID: String, dir: URL = limitResetDir) -> LimitResetRecord? {
    guard let data = try? Data(contentsOf: limitResetFile(accountID: accountID, dir: dir))
    else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(LimitResetRecord.self, from: data)
}

/// Write one account's record. Best-effort throughout, the rule every sidecar on this track keeps:
/// a record that cannot be written costs a badge, never a session.
func writeLimitReset(_ record: LimitResetRecord, accountID: String, dir: URL = limitResetDir) {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(record) else { return }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? data.write(to: limitResetFile(accountID: accountID, dir: dir), options: .atomic)
}

func readLimitResetSettings(url: URL = limitResetSettingsURL) -> LimitResetSettings {
    guard let data = try? Data(contentsOf: url),
          let settings = try? JSONDecoder().decode(LimitResetSettings.self, from: data)
    else { return LimitResetSettings() }
    return settings
}

func writeLimitResetSettings(_ settings: LimitResetSettings, url: URL = limitResetSettingsURL) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(settings) else { return }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    try? data.write(to: url, options: .atomic)
}

// MARK: - Which session may be asked

/// One supervised session, as the chooser behind the panel's button sees it.
struct LimitResetTarget: Equatable {
    var sessionKey: String
    var accountID: String
    /// Whether that session's supervisor publishes a state at all. One too old to do so is one
    /// whose build may also be too old to read the request (`liveRequestHonourability` refuses it
    /// on the CLI side), so it is the last candidate rather than the first.
    var isReporting: Bool
    /// Whether the session is sitting on a question only a person can answer. A dialog reads
    /// KEYSTROKES and drops a paste on the floor (memory `tally-paste-vs-dialog`), so a slash
    /// command typed at one answers the dialog with rubbish. Never a candidate.
    var waitingOnPerson: Bool
    /// When it last published anything, as the freshness tie-break.
    var updatedAt: Date?
}

/// Whether the panel's session-limit control is offered as a press at all: the login's CLI takes a
/// typed `/limit-reset` (`claudeLimitResetPressPathOpen`), its 5-hour window is full, and the reset
/// is not already used. Everything else keeps the claude.ai pointer, which names no count.
///
/// PURE AND HERE rather than spelled inside a view body, because two surfaces (the card and the
/// compact row) draw it, and spelled twice they would come to grey different things.
func limitResetOffered(state: LimitResetState, pathOpen: Bool, windowFull: Bool) -> Bool {
    pathOpen && windowFull && state != .used
}

/// Whether an offered control may be pressed now: a session to type into, no press in flight, and
/// not a demo fixture (it stands for an account that does not exist on this machine).
func limitResetPressable(offered: Bool, hasSession: Bool, busy: Bool, demo: Bool) -> Bool {
    offered && hasSession && !busy && !demo
}

/// The session to type `/limit-reset` into for `accountID`, or nil when there is none.
///
/// WHAT THIS ORDERS BY, AND WHAT IT DELIBERATELY DOES NOT. The brief for this feature asked for
/// "the session at the wall first", and being at the wall is an ACCOUNT-level fact: every session
/// on a capped account is at that wall, so it separates none of them. What does separate them is
/// whether the line can be typed at all, so that is the order: a session behind a dialog is
/// excluded outright, one whose supervisor reports nothing comes last, and the freshest publisher
/// wins between equals. The supervisor's own gates decide the rest a tick later.
func limitResetTarget(_ candidates: [LimitResetTarget], accountID: String) -> LimitResetTarget? {
    candidates
        .filter { $0.accountID == accountID && !$0.waitingOnPerson }
        .max { left, right in
            if left.isReporting != right.isReporting { return !left.isReporting }
            return (left.updatedAt ?? .distantPast) < (right.updatedAt ?? .distantPast)
        }
}
