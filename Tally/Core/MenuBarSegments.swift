import Foundation

/// One readout in the menu-bar strip: a provider's brand mark, the windows stacked under it, and
/// the corner digit that tells identical marks apart. WHAT a segment stands for is the user's
/// layout choice (`MenuBarLayout`) - one account, or one provider's whole pool.
struct MenuBarSegment: Sendable, Equatable {
    var providerID: String
    /// The stacked window percents, session (5h) on top and the focused weekly below; `["!"]` for
    /// an error and `["—"]` when there is nothing to read.
    var lines: [String]
    /// Stale: last-good numbers still shown after a failed refresh.
    var dimmed: Bool
    /// The corner digit, nil when there is nothing to tell apart. Per-account it is the account's
    /// 1-based number among its siblings; pooled it is how many accounts the segment sums. ONE
    /// slot, because the strip has room for one - which reading it carries follows from the layout
    /// the user picked, and the tooltip spells it out either way.
    var badge: Int?
    /// The plan's short name when a provider's accounts sit on two or more plans and the pooled
    /// layout draws one segment per plan ("P", "T"). Drawn in the badge's corner slot instead of
    /// the count: two identical marks side by side must say WHICH budget each is before how big.
    var tag: String? = nil
    /// The weekly (last drawn) window's REMAINING share as a whole percent, whatever the Used/Left
    /// toggle says: the ring is always drawn as what is left (`PoolRing`). nil when there is no
    /// figure to draw (the error, no-data and held-over placeholders).
    var remaining: Int? = nil
    /// How that same window reads on the panel's bar, so the ring wears the bar's colour: the
    /// metric's own severity per account, the pool average's under the pooled layout. `.unknown`
    /// when there is no figure.
    var severity: MetricSeverity = .unknown
    /// The 5-hour window's remaining share and colour, for the optional inner ring. Same rules as
    /// `remaining` / `severity`; nil / `.unknown` when the provider has no session window or it
    /// cannot be read (a held-over figure its reset has overtaken counts as unreadable).
    var sessionRemaining: Int? = nil
    var sessionSeverity: MetricSeverity = .unknown
}

/// One pooled segment's inputs: a provider's accounts (or one plan's slice of them) and the pool
/// `FleetMath` built over them. Shared by the strip and its hover, so both walk one list.
struct MenuBarPoolGroup {
    var providerID: String
    var members: [AccountUsage]
    /// nil when the group's accounts have no metrics to pool.
    var summary: FleetSummary?
    /// The plan this group covers when the provider splits by plan; nil when it does not.
    var planTier: FleetSummary.Tier?
    /// Shortest name that tells this plan apart from the provider's other plans.
    var tag: String?
}

/// How the strip's segments are built, in both layouts. Pure over the fetched usages and the fleet
/// pools, so the menu bar and the panel's fleet gauge run ONE calculation over one member set
/// (`FleetMath`) rather than two that can drift, and so the rules can be tested without a status
/// item on screen.
enum MenuBarSegments {

    // MARK: Which windows a segment stacks

    /// The windows one ACCOUNT's segment shows: its account-wide windows - session (5h) on top,
    /// the focused weekly below - not a single exhausted model tier (a used-up flagship at 0% would
    /// read as "the whole account is dead" while session and weekly still have room). The weekly
    /// one is the model window the gauge focus resolves to, or the account-wide weekly when no
    /// model focus applies, so the number in the menu bar is the number on the gauge. Falls back to
    /// every metric when neither window exists.
    static func metrics(_ account: AccountUsage,
                        focusedModel: (String, [String]) -> String?) -> [UsageMetric] {
        let session = account.metrics.filter { $0.kind == .session }
        let modelNames = account.metrics
            .filter { $0.kind == .weeklyModel }.map { $0.modelName ?? $0.label }
        let focused = focusedModel(account.providerID, modelNames)
        let weekly = focused.flatMap { name in
            account.metrics.first { $0.kind == .weeklyModel && ($0.modelName ?? $0.label) == name }
        } ?? account.metrics.first { $0.kind == .weeklyAll }
        let picked = session + [weekly].compactMap { $0 }
        return picked.isEmpty ? account.metrics : picked
    }

    /// The same choice one level up: the POOLS one provider's pooled segment stacks. Deliberately
    /// the same shape as `metrics` above - session pool on top, focus-resolved weekly pool below,
    /// everything the provider has when neither exists - so switching layouts changes what each
    /// number sums, never which windows are on screen.
    static func pools(_ summary: FleetSummary,
                      focusedModel: (String, [String]) -> String?) -> [FleetPool] {
        let session = summary.pools.filter { $0.kind == .session }
        let focused = focusedModel(summary.providerID, summary.modelPoolNames)
        let weekly = focused.flatMap { name in
            summary.pools.first { $0.kind == .weeklyModel && ($0.modelName ?? $0.label) == name }
        } ?? summary.pools.first { $0.kind == .weeklyAll }
        let picked = session + [weekly].compactMap { $0 }
        return picked.isEmpty ? summary.pools : picked
    }

    // MARK: The two layouts

    /// One segment per account, in the accounts' display order. The caller passes the accounts the
    /// strip may show (the per-account menu-bar switches are its filter).
    static func perAccount(_ accounts: [AccountUsage], mode: DisplayMode,
                           focusedModel: (String, [String]) -> String?,
                           now: Date = Date()) -> [MenuBarSegment] {
        // Same-provider accounts are visually identical marks, so number them (1, 2, …) - the one
        // piece of identity the strip needs. A lone account gets no badge.
        let providerCounts = Dictionary(grouping: accounts, by: \.providerID).mapValues(\.count)
        var runningIndex: [String: Int] = [:]
        return accounts.map { account in
            let badge: Int? = (providerCounts[account.providerID] ?? 0) > 1
                ? { runningIndex[account.providerID, default: 0] += 1
                    return runningIndex[account.providerID] }()
                : nil
            if account.error != nil && !account.isStale {
                return MenuBarSegment(providerID: account.providerID, lines: ["!"],
                                      dimmed: false, badge: badge)
            }
            let drawn = metrics(account, focusedModel: focusedModel)
            let lines = drawn.map {
                // A held-over figure its reset has overtaken reads as unknown, never as the old
                // percentage (`AccountUsage.resetPassed`).
                account.resetPassed($0, now: now)
                    ? "?" : percent(used: $0.usedPercent, remaining: $0.remainingPercent, mode: mode)
            }
            let weekly = drawn.last.flatMap { account.resetPassed($0, now: now) ? nil : $0 }
            let session = drawn.first { $0.kind == .session }
                .flatMap { account.resetPassed($0, now: now) ? nil : $0 }
            return MenuBarSegment(providerID: account.providerID,
                                  lines: lines.isEmpty ? ["—"] : lines,
                                  dimmed: account.isStale, badge: badge,
                                  remaining: weekly.map { wholePercent($0.remainingPercent) },
                                  severity: weekly?.severity ?? .unknown,
                                  sessionRemaining: session.map { wholePercent($0.remainingPercent) },
                                  sessionSeverity: session?.severity ?? .unknown)
        }
    }

    /// One segment per provider, each summing that provider's accounts - the strip read as budgets
    /// rather than as accounts, for a fleet whose per-account strip has outgrown the bar.
    ///
    /// `summaries` are the pools, built by `FleetMath` over the accounts the PANEL's gauge reads
    /// (with `minMembers: 1`, so a single-account provider still gets its own pool of one). Passing
    /// them in rather than deriving them here is what makes "the strip and the gauge agree" a fact
    /// about one calculation instead of a promise: every pool of two or more is the very pool the
    /// gauge draws, member for member.
    ///
    /// A provider with no pool at all is one whose accounts have no metrics to pool - a first fetch
    /// that failed, or a provider that reported nothing - and reads the same way a lone account's
    /// segment does in that state.
    ///
    /// Summaries built `byPlan: true` split a provider whose accounts sit on two or more named
    /// plans: each plan is its own segment, because an equal-weight average of a Pro and a Team
    /// account is a number neither budget has (`poolGroups`).
    static func pooled(_ accounts: [AccountUsage], summaries: [FleetSummary], mode: DisplayMode,
                       focusedModel: (String, [String]) -> String?,
                       now: Date = Date()) -> [MenuBarSegment] {
        poolGroups(accounts, summaries: summaries).map { group in
            let providerID = group.providerID, members = group.members, tag = group.tag
            let missing = missingFromPool(members)
            // How many accounts this segment STANDS FOR - every account the provider has, not how
            // many made it into the pool. Counting only the contributors is what let a hole read as
            // a whole fleet: two accounts with one dead came back as `1`, which is no badge at all,
            // so the strip showed a healthy single account (codex review, 2026-08-12).
            let badge = members.count > 1 ? members.count : nil
            guard let summary = group.summary else {
                // No pool at all, so the segment is a mark - and WHICH mark the ERRORS decide,
                // not the pool membership above: a provider whose accounts merely reported nothing
                // has failed at nothing, and "!" is the error mark. (One question while
                // `missingFromPool` asked about errors; two now that it asks what `FleetMath` does.)
                let allFailed = !members.isEmpty
                    && members.allSatisfy { $0.error != nil && !$0.isStale }
                return MenuBarSegment(providerID: providerID, lines: [allFailed ? "!" : "—"],
                                      dimmed: false, badge: badge, tag: tag)
            }
            // The pools this segment actually DRAWS, held rather than mapped straight to strings:
            // whether each of them covers everybody is the other half of "is this figure the whole
            // truth", and only these pools can answer it (the summary may carry others).
            let drawn = pools(summary, focusedModel: focusedModel)
            // A pool with any member whose held-over reading of that window its reset has overtaken
            // is unknown as a whole, the answer the per-account strip gives for that member alone:
            // an average over a figure that is no longer true is not the pool's figure either.
            let unknown = drawn.map { pool in
                members.contains { account in
                    account.metrics.contains { $0.kind == pool.kind
                        && ($0.kind != .weeklyModel || ($0.modelName ?? $0.label) == (pool.modelName ?? pool.label))
                        && account.resetPassed($0, now: now) }
                }
            }
            let lines = zip(drawn, unknown).map { pool, isUnknown in
                if isUnknown { return "?" }
                // The pool's average, read the way the gauge's value column reads it: remaining by
                // default, its complement in Used mode. Both surfaces clamp where a per-account
                // meter does not - an account the provider reports at 103% used prints 103% on its
                // own segment and 100% in a pool, because `remainingPercent` floors at zero before
                // anything is averaged.
                // A pool of plans with an unpublished multiple has no combined figure (B-4685).
                guard let average = pool.combinedAverage else { return "—" }
                return percent(used: 100 - average, remaining: average, mode: mode)
            }
            let readable = zip(drawn, unknown).filter { !$0.1 && $0.0.combinedAverage != nil }.map(\.0)
            let weekly = drawn.last.flatMap { last in readable.last == last ? last : nil }
            let session = readable.first { $0.kind == .session }
            return MenuBarSegment(
                providerID: providerID, lines: lines.isEmpty ? ["—"] : lines,
                // Every way a pooled figure stops being the whole truth dims the segment. A STALE
                // member's last-good numbers are inside the average; a member missing from the pool
                // has no numbers in it at all while the badge still counts it; and a member that
                // reported SOME windows is in one line and not the other, which the badge cannot
                // show at all. A bright segment would claim all three away - so the strip says "not
                // the whole truth" and the tooltip says which.
                dimmed: !missing.isEmpty || !windowGaps(members, pools: drawn).isEmpty
                    || members.contains(where: \.isStale),
                badge: badge, tag: tag,
                remaining: weekly.map { wholePercent($0.averageRemaining) },
                // The fleet gauge's bar colours a pool by its average (FleetStripView).
                severity: weekly.map { .fromUsedPercent(100 - $0.averageRemaining) } ?? .unknown,
                sessionRemaining: session.map { wholePercent($0.averageRemaining) },
                sessionSeverity: session.map { .fromUsedPercent(100 - $0.averageRemaining) } ?? .unknown)
        }
    }

    /// The pooled layout's segments before they are drawn: one group per provider, or one per plan
    /// when the provider's summaries are split by plan. In a split every member lands in its own
    /// plan's group, including one with no metrics (so a plan whose accounts all failed still shows
    /// its mark instead of vanishing), split by `FleetMath.planGroups`, the same split and order
    /// `FleetMath.summaries(byPlan:)` uses.
    static func poolGroups(_ accounts: [AccountUsage],
                           summaries: [FleetSummary]) -> [MenuBarPoolGroup] {
        // An account with no plan is neither capacity nor a failure: it is in no pool's tally.
        providerGroups(accounts.filter { !$0.noSubscription }).flatMap { providerID, members -> [MenuBarPoolGroup] in
            let mine = summaries.filter { $0.providerID == providerID }
            guard mine.contains(where: { $0.planTier != nil }) else {
                return [MenuBarPoolGroup(providerID: providerID, members: members,
                                         summary: mine.first, planTier: nil, tag: nil)]
            }
            let groups = FleetMath.planGroups(members)
            let tags = planTags(groups.compactMap(\.tier.name))
            return groups.map { tier, group in
                MenuBarPoolGroup(providerID: providerID, members: group,
                                 summary: mine.first { $0.planTier == tier }, planTier: tier,
                                 tag: tier.name.map { tags[$0] ?? $0 } ?? "?")
            }
        }
    }

    /// Each plan name's shortest case-insensitive prefix that no other name shares ("Pro" and
    /// "Team" read "P" and "T"; "Plus" and "Pro" read "Pl" and "Pr"). A name that is a prefix of
    /// another keeps its full spelling.
    static func planTags(_ names: [String]) -> [String: String] {
        var tags: [String: String] = [:]
        for name in names {
            let others = names.filter { $0 != name }.map { $0.lowercased() }
            let lower = name.lowercased()
            let length = (1...max(1, name.count)).first { k in
                !others.contains { $0.hasPrefix(String(lower.prefix(k))) }
            } ?? name.count
            tags[name] = String(name.prefix(length))
        }
        return tags
    }

    /// The members whose numbers are missing from the pool ENTIRELY, each with its own name and its
    /// own reason. Typically a fetch that failed before the account ever had a good snapshot to fall
    /// back on (`AccountUsage.failure` carries no metrics), so `FleetMath` never saw it and the
    /// average is over the survivors.
    ///
    /// THE QUESTION IS THE POOL'S OWN: an account is missing exactly when it carries no metrics,
    /// the membership test `FleetMath.summaries` runs (`where !account.metrics.isEmpty`). The proxy
    /// this replaces - "has an error and is not stale" - is equivalent only while every provider
    /// reports `.failure` when it has nothing; one that reported nothing WITHOUT failing was out of
    /// the pool and unmentioned, the mirror of the hole this note exists to close (review of
    /// 266c427). It also excludes a STALE member by construction rather than by a second rule: its
    /// last-good numbers are in the average, which is the reading the panel calls "Outdated".
    ///
    /// EACH ONE BY NAME, because one count with one reason attached says something untrue as soon
    /// as two accounts are out for two reasons: "2 failed: Login expired" reads as one diagnosis
    /// for both and identifies neither. `reason` is nil for a member that never said why; the
    /// wording for that stays with the view that owns localization, the way `FleetTooltip` splits
    /// the same job.
    static func missingFromPool(
        _ members: [AccountUsage],
        label: (AccountUsage) -> String = { $0.accountLabel }
    ) -> [(label: String, reason: String?)] {
        members.filter(\.metrics.isEmpty).map { (label($0), $0.error) }
    }

    /// Those members as the hover names them: "Work (Login expired), Side (No usage data)". The
    /// count and the sentence around it are the view's (they are localized); this is the part that
    /// has to agree with `missingFromPool` about who is out and in what order, so it lives beside
    /// it and can be asserted without a status item on screen.
    ///
    /// `noData` is the caller's localized wording for a member that gave no reason of its own.
    static func missingDetail(_ missing: [(label: String, reason: String?)],
                              noData: String) -> String {
        missing.map { "\($0.label) (\($0.reason ?? noData))" }.joined(separator: ", ")
    }

    /// WHICH DRAWN LINE IS SHORT, AND WHO IS NOT IN IT: one entry per (pool, account) pair where a
    /// member that DID report usage is absent from that particular pool.
    ///
    /// A SECOND KIND OF HOLE FROM `missingFromPool` ABOVE, and the strip cannot show either one.
    /// That one is an account with nothing at all; this is an account with SOME windows. A provider
    /// mapper builds metrics per line of the response, so an account can carry a session window and
    /// no weekly one (Claude parses line by line; Codex skips a window whose percent is nil), and
    /// `FleetMath` then pools each kind over whoever reported it. The weekly pool is legitimately
    /// one member while the segment's badge says two, and nothing on screen said so: the second row
    /// drew one account's number under a mark claiming to stand for both (codex review of 6cd0bde).
    ///
    /// ASKED OF THE POOL ITSELF, never re-derived: the members are what `FleetMath.summaries` put
    /// in, so this states no membership rule of its own - the mistake a proxy for it made once
    /// already (`missingFromPool` documents that one).
    ///
    /// WHETHER there is a gap is decided by COUNT, and only then is anyone NAMED. The two questions
    /// are not equally safe to answer: a `FleetPool.Member` carries a label rather than an id, so
    /// naming needs the caller to pass the same labeller the pools were built with, and a caller
    /// that passes a different one would find nobody seated and report every account as missing
    /// from every row. That answer drives the segment's dimming, so it must not be reachable: the
    /// count guard below makes a full pool return nothing whatever labeller arrives, and the
    /// multiset matching underneath it only ever runs on a pool that really is short. (Multiset
    /// because two accounts may share a label; the counts stay right either way, and which of a
    /// duplicated pair gets named is arbitrary in the one case where names cannot tell them apart.)
    ///
    /// Accounts that reported nothing at all are excluded: they are `missingFromPool`'s to report,
    /// and naming them here as well would say the same absence twice in one hover.
    static func windowGaps(
        _ members: [AccountUsage],
        pools: [FleetPool],
        label: (AccountUsage) -> String = { $0.accountLabel }
    ) -> [(window: String, label: String)] {
        let present = members.filter { !$0.metrics.isEmpty }
        return pools.flatMap { pool -> [(window: String, label: String)] in
            guard pool.members.count < present.count else { return [] }
            var seats: [String: Int] = [:]
            for member in pool.members { seats[member.accountLabel, default: 0] += 1 }
            return present.compactMap { account in
                let name = label(account)
                guard let free = seats[name], free > 0 else { return (pool.label, name) }
                seats[name] = free - 1
                return nil
            }
        }
    }

    /// Those gaps as the hover names them: "Weekly (Side), Fable (Other, Third)" - the WINDOW first,
    /// because it names the row the reader is looking at, then everyone missing from it.
    ///
    /// Grouped per window rather than one line per pair, which is the same fact said once instead of
    /// three times. `windowName` localizes a pool's label (`L(pool.label)` at the call site), the
    /// same split `missingDetail` makes: the rule decides, the view words it.
    static func windowGapDetail(_ gaps: [(window: String, label: String)],
                                windowName: (String) -> String) -> String {
        var order: [String] = []
        var byWindow: [String: [String]] = [:]
        for gap in gaps {
            if byWindow[gap.window] == nil { order.append(gap.window) }
            byWindow[gap.window, default: []].append(gap.label)
        }
        return order
            .map { "\(windowName($0)) (\(byWindow[$0]!.joined(separator: ", ")))" }
            .joined(separator: ", ")
    }

    /// The providers present in these accounts, each with its own accounts, in the accounts'
    /// display order. Shared with the tooltip, so the strip and its hover walk one list.
    static func providerGroups(
        _ accounts: [AccountUsage]
    ) -> [(providerID: String, accounts: [AccountUsage])] {
        var order: [String] = []
        var grouped: [String: [AccountUsage]] = [:]
        for account in accounts {
            if grouped[account.providerID] == nil { order.append(account.providerID) }
            grouped[account.providerID, default: []].append(account)
        }
        return order.map { ($0, grouped[$0] ?? []) }
    }

    /// A remaining share as the whole percent the hover prints (both sources already floor at 0).
    private static func wholePercent(_ remaining: Double) -> Int { Int(remaining.rounded()) }

    /// The strip's one numeric form, following the Used/Left toggle.
    private static func percent(used: Double, remaining: Double, mode: DisplayMode) -> String {
        "\(Int((mode == .used ? used : remaining).rounded()))%"
    }
}

/// Everything the status item button shows, compared against the last one applied so an unchanged
/// face never touches the button (Sentry TALLY-6: every assignment redraws the item's replicants on
/// each display, and the roster fires on row changes the button does not read). An empty `segments`
/// is the fallback glyph.
struct StatusItemFace: Equatable {
    var segments: [MenuBarSegment]
    var blocked: Int
    var tooltip: String?
    var note: String? = nil
    /// The note mark's SF Symbol: a changed mark must repaint even when the note text is the same.
    var noteSymbol: String? = nil
    /// The inner 5-hour ring switch: flipping it must repaint even when no segment changed.
    var showSession: Bool = false
}
