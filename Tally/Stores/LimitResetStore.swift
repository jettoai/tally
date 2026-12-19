import Foundation
import Observation

/// The app's half of Claude's once-a-week session-limit reset: what each account's record says, and
/// the one place the panel's button spends one.
///
/// A READER AND A SENDER, never a decider. The record is written by whichever SUPERVISOR saw Claude
/// Code print a sentence about the reset (TallyCLI/CapLimitReset.swift), because a transcript is
/// the only place that answer exists; this store reads those files, and when the user presses the
/// button it asks a supervised session to type the command. It never types anything itself and
/// never talks to Anthropic - there is no API for this, and NORTH_STAR rules out inventing one.
///
/// SO THE OUTCOME ARRIVES BY THE SAME ROUTE AS EVERY OTHER OBSERVATION. The button does not read
/// the CLI's stdout for the answer: `tally session send` reports that the LINE was queued or typed,
/// which says nothing about what the command then did. What settles it is the account's record
/// changing, written by the supervisor watching that conversation, and this store waits for exactly
/// that. One reading of "what happened", whoever asked for it.
@MainActor
@Observable
final class LimitResetStore {
    static let shared = LimitResetStore()

    /// What each account's record says, refreshed on the usage cycle rather than read per redraw:
    /// a card asks this several times per frame, and these are files on disk.
    private(set) var records: [String: LimitResetRecord] = [:]
    /// Accounts with a request in flight, which is what greys the button and spins it.
    private(set) var pending: Set<String> = []
    /// What the last press came to, per account, for the few seconds a card shows it.
    private(set) var lastOutcome: [String: LimitResetSpend] = [:]
    /// The one preference, shared with the supervisor through `~/.tally/limit-reset/settings.json`.
    private(set) var settings: LimitResetSettings
    /// Per Claude account, whether its CLI flag cache says `/limit-reset` is off there
    /// (`claudeLimitResetFlagsOff`); absent means the cache could not tell.
    private(set) var flagsOff: [String: Bool] = [:]
    /// Per Claude account, whether its flag cache opens the press path
    /// (`claudeLimitResetPressPathOpen`); absent reads as closed.
    private(set) var pathOpen: [String: Bool] = [:]
    /// Per Claude account, what Claude Code saved about its resets (`claudeLocalResetFacts`), for
    /// the list row's mark only: no decision here or in the supervisor reads it.
    private(set) var localFacts: [String: ClaudeLocalResetFacts] = [:]

    private init() {
        settings = readLimitResetSettings()
        refresh()
    }

    /// What one press came to, in the app's own vocabulary rather than the vendor's.
    ///
    /// `noSession` and `noAnswer` are this store's own, and neither is a failure of the command:
    /// the first is a press on an account with nothing running to type into (the button is
    /// normally disabled for it, and this is the race where the last session ended between the
    /// draw and the click), and the second is a line that WAS typed while nothing came back inside
    /// the wait. Reported as itself rather than as a failure, because a slow answer still lands in
    /// the record a moment later and the card will show it.
    enum LimitResetSpend: Equatable {
        case reset
        case alreadyUsed
        case notAvailable
        case notEnabled
        case noSession
        case noAnswer
        case failed(String)
    }

    // MARK: Reading

    /// Re-read every account's record. Called at launch, on the usage refresh and after a press.
    ///
    /// BY ACCOUNT ID RATHER THAN BY LISTING THE DIRECTORY, because the filename is a
    /// filesystem-safe derivative of an id (`limitResetFile`) and cannot be turned back into one.
    /// A fleet is a handful of accounts, so this is a handful of small reads on the refresh cycle.
    func refresh() {
        // OFF THE MAIN THREAD, all of it: each `.claude.json` is 100-250 KB and froze the menu bar
        // on a loaded machine (Sentry TALLY-1T), and even the small record and settings reads did
        // the same once the disk was busy enough (Sentry TALLY-40). The newest request wins, so a
        // slow read that lands after a newer one is dropped rather than overwriting it.
        let demo = DemoUsage.isActive
        let ids = demo ? [] : UsageStore.shared.accounts.map(\.id)
        let homes: [(String, String)] = demo ? [] : UsageStore.shared.discoveredAccounts.compactMap {
            account in
            account.providerID == "claude" ? account.launchHome.map { (account.id, $0) } : nil
        }
        flagsGeneration += 1
        let generation = flagsGeneration
        Task { [weak self] in
            let read = await Task.detached {
                var found: [String: LimitResetRecord] = [:]
                for id in ids {
                    if let record = readLimitReset(accountID: id) { found[id] = record }
                }
                return (settings: readLimitResetSettings(), records: found,
                        flags: Self.readFlags(homes: homes))
            }.value
            guard let self, self.flagsGeneration == generation else { return }
            if self.settings != read.settings { self.settings = read.settings }
            guard !demo else { return }
            if self.records != read.records { self.records = read.records }
            if self.flagsOff != read.flags.off { self.flagsOff = read.flags.off }
            if self.pathOpen != read.flags.pathOpen { self.pathOpen = read.flags.pathOpen }
            if self.localFacts != read.flags.facts { self.localFacts = read.flags.facts }
        }
    }

    @ObservationIgnored private var flagsGeneration = 0

    /// Each Claude account's two reset flags, from the `.claude.json` Claude Code keeps beside its
    /// config (`claudeStateFile`), plus the display-only reset facts beside them
    /// (`claudeLocalResetFacts`). Local and zero-credential; the file also holds personal fields,
    /// which are parsed past and never kept. One parse per file.
    nonisolated private static func readFlags(homes: [(String, String)])
        -> (off: [String: Bool], pathOpen: [String: Bool], facts: [String: ClaudeLocalResetFacts]) {
        var off: [String: Bool] = [:]
        var open: [String: Bool] = [:]
        var facts: [String: ClaudeLocalResetFacts] = [:]
        for (id, home) in homes {
            guard let raw = try? Data(contentsOf: claudeStateFile(forConfigDir:
                                                        URL(fileURLWithPath: home))) else { continue }
            let root = claudeStateRoot(raw)
            let features = claudeCachedFeatures(root: root)
            open[id] = claudeLimitResetPressPathOpen(features: features)
            if let flagsOff = claudeLimitResetFlagsOff(features: features) { off[id] = flagsOff }
            facts[id] = claudeLocalResetFacts(root: root, now: Date())
        }
        return (off, open, facts)
    }

    /// What Claude Code saved about this account's resets, for the list row only. Empty facts when
    /// nothing was read, which still lets the row quote a passed return date.
    func localFacts(accountID: String, now: Date = Date()) -> ClaudeLocalResetFacts {
        if DemoUsage.isActive { return DemoUsage.claudeLocalResetFacts(accountID: accountID, now: now) }
        return localFacts[accountID] ?? ClaudeLocalResetFacts()
    }

    /// Whether this account's CLI takes a typed `/limit-reset`. Demo fixtures answer from the
    /// fixture table, so a capture can show the offered control without a file on this machine.
    func pressPathOpen(accountID: String) -> Bool {
        if DemoUsage.isActive { return DemoUsage.limitResetPressPathOpen(accountID: accountID) }
        return pathOpen[accountID] ?? false
    }

    /// What this account's reset state MEANS right now (`limitResetEffective` owns the ageing
    /// rules). Demo fixtures answer from the fixture table, so a marketing capture shows both
    /// states without a file on this machine.
    func state(accountID: String, now: Date = Date()) -> LimitResetState {
        if DemoUsage.isActive { return DemoUsage.limitReset(accountID: accountID)?.state ?? .unknown }
        return claudeResetState(observed: limitResetEffective(records[accountID], now: now),
                                flagsOff: flagsOff[accountID])
    }

    /// What this account's granted resets read right now (`limitResetGrantsEffective` owns the
    /// ageing), or nil when nothing worth showing has been read. Demo fixtures answer from the table.
    func grants(accountID: String, now: Date = Date()) -> LimitResetGrants? {
        let record = DemoUsage.isActive ? DemoUsage.limitReset(accountID: accountID, now: now)
                                        : records[accountID]
        return limitResetGrantsEffective(record, now: now)
    }

    /// This account's granted-resets stock as it stands now (`limitResetGrantStock`), which the list
    /// row folds with what Claude Code saved. Demo fixtures answer from the table.
    func grantStock(accountID: String, now: Date = Date()) -> GrantStock {
        let record = DemoUsage.isActive ? DemoUsage.limitReset(accountID: accountID, now: now)
                                        : records[accountID]
        return limitResetGrantStock(record, now: now)
    }

    /// When this account's reset comes back, where a sentence named a date.
    func nextAvailableAt(accountID: String) -> Date? {
        if DemoUsage.isActive { return DemoUsage.limitReset(accountID: accountID)?.nextAvailableAt }
        return records[accountID]?.nextAvailableAt
    }

    /// The supervised session this account's reset would be typed into, or nil when there is none.
    ///
    /// THE BUTTON'S ENABLED STATE IS THIS QUESTION, which is why it is here rather than inside the
    /// press: a `/limit-reset` is interactive-only, so an account with no session running has
    /// nowhere for the command to go, and a button that opened a confirmation and then reported
    /// "nothing to send to" would be asking a question it already knew the answer to.
    func target(accountID: String) -> LimitResetTarget? {
        limitResetTarget(SessionRosterStore.shared.rows.compactMap { row in
            guard let id = row.accountID else { return nil }
            return LimitResetTarget(sessionKey: row.id, accountID: id,
                                    isReporting: row.isReporting,
                                    waitingOnPerson: Self.waitingOnPerson(row),
                                    updatedAt: row.record?.updatedAt)
        }, accountID: accountID)
    }

    /// Whether this row is sitting on a question only a person can answer, from the two halves its
    /// supervisor publishes.
    ///
    /// NEVER `state == .blocked` ON ITS OWN, which is the distinction memory
    /// `tally-blocked-vs-dialog` records: a soft `idle_prompt` is folded into `blocked` too, and a
    /// session that is merely idle is exactly the one this feature wants to type into. Rust reads
    /// the notice TYPE first and the state word only when no type was published
    /// (claude-state/src/notice.rs `blocks_limit_reset`), failing open to "yes" for a blocked
    /// session with no type: excluding one costs a sibling the line, the opposite costs a slash
    /// command answering somebody's permission dialog.
    private static func waitingOnPerson(_ row: SessionRosterStore.SessionRow) -> Bool {
        guard let record = row.record else { return false }
        return noticeBlocksLimitReset(state: record.supervised.rawValue, kind: record.noticeType)
    }

    // MARK: The preference

    func setAutoReset(_ on: Bool) {
        guard on != settings.autoReset else { return }
        // A screenshot run may show this row; it may not write into the document the real app and
        // every supervisor on this machine read (the rule `EarlyStartStore.acknowledgeNotice`
        // keeps for its own defaults).
        guard !DemoUsage.isActive else { return }
        var next = settings
        next.autoReset = on
        writeLimitResetSettings(next)
        settings = next
        // A refresh already in flight read the old file; this one supersedes it (newest wins).
        refresh()
    }

    // MARK: Spending

    /// Ask a supervised session on this account to type `/limit-reset`, then wait for the record to
    /// say what it did.
    ///
    /// THE CONFIRMATION IS NOT HERE. It belongs to `RedeemAction`, which is the one place any write
    /// Tally performs is confirmed, so the notification and the card cannot come to word the cost
    /// differently (RedeemAction.swift states that rule for the Codex credit and now for this).
    func spend(accountID: String) async -> LimitResetSpend {
        guard !DemoUsage.isActive else { return .noAnswer }
        guard let target = target(accountID: accountID) else {
            record(.noSession, for: accountID)
            return .noSession
        }
        pending.insert(accountID)
        defer { pending.remove(accountID) }
        let before = records[accountID]?.observedAt ?? .distantPast
        guard let cli = Self.cliPath() else {
            let outcome = LimitResetSpend.failed(L("This build does not bundle the CLI"))
            record(outcome, for: accountID)
            return outcome
        }
        let sent = await CLIRunner.run(cli,
                                       arguments: ["session", "send", limitResetCommand,
                                                   "--session", target.sessionKey],
                                       timeout: limitResetSendTimeout)
        guard let sent, sent.exitCode == 0 else {
            // The CLI's own sentence is the useful half here: it names WHY nothing was queued (a
            // session that has gone, one this machine does not supervise, one already holding a
            // send). It reaches a tooltip rather than a row, on the rule `AccountUsage.errorDetail`
            // states: a vendor's or a tool's own wording must not set a card's width.
            let detail = (sent?.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let outcome = LimitResetSpend.failed(detail.isEmpty ? L("Could not reach that session")
                                                               : detail)
            record(outcome, for: accountID)
            return outcome
        }
        let outcome = await waitForAnswer(accountID: accountID, newerThan: before)
        record(outcome, for: accountID)
        return outcome
    }

    /// The `tally` this press speaks through: the CLI inside this bundle, then the one on the PATH.
    ///
    /// BUNDLED FIRST, which is the rule the hook registrations already keep (`bundledCLIURL`): a
    /// release build carries its own and must use it whether or not `/usr/local/bin/tally` was ever
    /// installed. THE FALLBACK IS FOR A DEV BUILD, and it is not a dev build "owning a shared
    /// surface" - what this writes is a request the user just asked for, addressed to one session,
    /// through a channel that already handles two builds disagreeing about its shape
    /// (`liveRequestHonourability` refuses a supervisor too old to read it). Without it, the one
    /// build Albert can be handed for a look at this feature is the one build whose button cannot
    /// be pressed.
    private static func cliPath() -> String? {
        let bundled = IntegrationsStore.bundledCLIURL.path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return CLIRunner.resolve("tally")
    }

    /// Poll this account's record until it moves, or until the wait runs out.
    ///
    /// POLLING RATHER THAN WATCHING, and the interval is what makes that cheap: the file is written
    /// by another process on a 2s poll of its own, so anything faster than that is asking a
    /// question whose answer cannot have changed. The whole wait is a handful of reads of one small
    /// file.
    private func waitForAnswer(accountID: String, newerThan: Date) async -> LimitResetSpend {
        let deadline = Date().addingTimeInterval(limitResetAnswerWait)
        while Date() < deadline {
            try? await Task.sleep(for: .seconds(limitResetPollInterval))
            let record = await Task.detached { readLimitReset(accountID: accountID) }.value
            guard let record, record.observedAt > newerThan else { continue }
            records[accountID] = record
            // WHICH SENTENCE THE SUPERVISOR SAW, not which state it folded to. The success line and
            // the "already used" one BOTH fold to `used` and BOTH carry a date ("Session limit
            // reset · next reset available {date}" and "Weekly reset used · available again
            // {date}"), so the state and the date cannot tell a press that worked from one that
            // found the week's credit already gone - this reported the second as a green "Session
            // limit reset" until the record started remembering the sentence itself.
            switch record.lastSignal {
            case LimitResetSignalName.reset: return .reset
            case LimitResetSignalName.alreadyUsed: return .alreadyUsed
            case LimitResetSignalName.notEnabled: return .notEnabled
            case LimitResetSignalName.unavailable, LimitResetSignalName.loginRequired:
                return .notAvailable
            case LimitResetSignalName.noticeAvailable:
                // The wall notice, folded by the watcher while this press was in flight. It says
                // the account HAS a reset to spend, which is not an answer to the command that was
                // just sent, so the wait goes on rather than reporting a refusal that nobody made.
                continue
            default:
                // A record written by a supervisor too old to name the sentence. The date rule is
                // all such a record has: wrong for the "already used" line, and the only reading
                // available for it.
                return legacySpend(record)
            }
        }
        return .noAnswer
    }

    /// The reading for a record whose writer did not name the sentence (`lastSignal` nil): a build
    /// old enough to predate the field, running as this account's supervisor while a newer app
    /// presses the button. Deliberately the OLD rule, ambiguity and all, because it is the only
    /// information such a record carries.
    private func legacySpend(_ record: LimitResetRecord) -> LimitResetSpend {
        switch record.state {
        case .used: return record.nextAvailableAt != nil ? .reset : .alreadyUsed
        case .notEnabled: return .notEnabled
        case .unknown, .available: return .notAvailable
        }
    }

    /// Hold one outcome for the few seconds a card shows it, then take it down.
    private func record(_ outcome: LimitResetSpend, for accountID: String) {
        lastOutcome[accountID] = outcome
        refresh()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(limitResetOutcomeLinger))
            guard let self, self.lastOutcome[accountID] == outcome else { return }
            self.lastOutcome[accountID] = nil
        }
    }
}

/// How long the app waits for `tally session send` to queue or type the line. The CLI has its own
/// grace and returns having queued (SessionSendWait.swift), so this only has to be longer than
/// that, not longer than a turn.
let limitResetSendTimeout: TimeInterval = 30

/// How long the record is given to say what the command did, from the moment the line was queued.
///
/// A LITTLE LONGER THAN THE SUPERVISOR'S OWN WAIT (`capLimitResetAnswerWait`, 20s), because this
/// wait starts EARLIER: the line may still be queued behind a turn when this begins. Running out is
/// not a failure and is not reported as one - the answer lands in the record a moment later either
/// way, and the card shows it on the next refresh.
let limitResetAnswerWait: TimeInterval = 30

/// How often that record is re-read while waiting. The supervisor that writes it polls every 2s, so
/// anything faster asks a question whose answer cannot have changed.
let limitResetPollInterval: TimeInterval = 2

/// How long a card keeps showing what the press came to, matching the banked-reset outcome line
/// beside it (`AccountCardView.startRedeem`).
let limitResetOutcomeLinger: TimeInterval = 8

extension DemoUsage {
    /// The list row's saved-settings states (B-5647), on the fleet `-TallyDemoAccounts 14` pads out
    /// (Claude 6 to 10), so one capture holds every mark beside the README nine, which stay as they
    /// are. Here rather than in DemoUsage.swift for that file's size cap.
    static func claudeLocalResetFacts(accountID: String, now: Date) -> ClaudeLocalResetFacts {
        var facts = ClaudeLocalResetFacts(readAt: now.addingTimeInterval(-5 * 60))
        switch accountID {
        case "claude:demo-Claude 6":   // checked: an unused free reset, no count
            (facts.holdsUnused, facts.unusedCheckedAt) = (true, now.addingTimeInterval(-50 * 60))
        case "claude:demo-Claude 7":   // checked: none unused, free resets on
            facts.cedarOn = true
            (facts.holdsUnused, facts.unusedCheckedAt) = (false, now.addingTimeInterval(-3 * 3600))
        case "claude:demo-Claude 8": facts.cedarOn = true   // free resets on, nothing read
        case "claude:demo-Claude 9": facts.niftyOn = true   // weekly reset on, nothing read
        default: break
        }
        return facts
    }
}
