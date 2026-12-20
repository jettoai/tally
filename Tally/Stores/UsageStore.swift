import Foundation
import Observation

/// Owns the live usage snapshots and the periodic refresh loop. Shared singleton.
///
/// Refresh model: Claude accounts are probed one at a time on a per-account cadence
/// (ProbeCadence.swift), other providers concurrently, on a user-configurable interval. `onChange`
/// lets the AppKit status item update its title without SwiftUI observation. Claude's usage
/// endpoint rate-limits aggressively, so the default interval is conservative and manual refresh
/// is available on demand.
@MainActor
@Observable
final class UsageStore {
    static let shared = UsageStore()

    var accounts: [AccountUsage] = []
    /// Every account that EXISTS on this machine (all providers, including disabled ones) - the
    /// Settings list renders from this, so a switched-off account stays visible and can be
    /// switched back on. Refreshed on every poll; discovery is local and cheap.
    var discoveredAccounts: [ProviderAccount] = []  // written outside this file only by a pending removal's hold
    /// Whether a discovery pass has finished at least once this launch - a different question from
    /// whether it found anything, and the one a surface has to ask before it renders "no accounts"
    /// (AccountListState.swift). The pass lands at the END of a refresh round, behind every provider
    /// CLI that round polls, so on the cold start every self-update performs, an empty
    /// `discoveredAccounts` means "not asked yet" for as long as that takes.
    private(set) var hasDiscovered = false
    var arrivedThisLaunch: Set<String> = []  // B-1702, UsageStore+NewArrivals.swift
    private(set) var isRefreshing = false
    private(set) var lastRefreshedAt: Date?
    /// Set only when a refresh produced at least one non-error account - drives the "updated …" header
    /// so it never reads fresh while everything actually failed.
    private(set) var lastSuccessfulRefreshAt: Date?

    /// Called on the main actor after every refresh.
    var onChange: (() -> Void)?

    /// Burn rate per pooled weekly-cycle window (keyed by `FleetForecast.rateKey`), recomputed from the usage history after each
    /// refresh - what the fleet strip's "lasts about …" forecast runs on.
    private(set) var fleetRates: [String: FleetRate] = [:]

    /// The usage advisor's per-provider "do I need another account?" verdict, recomputed from the
    /// 28-day burn history after each refresh - what the advisor strip renders. Empty until the
    /// first history read completes; demo mode fills it from fixtures instead, since a demo launch
    /// has no history to read.
    private(set) var advisorReadings: [UsageAdvisor.Reading] = []

    /// Where the recompute next door lands (UsageStoreAdvisor.swift). A method rather than a wider
    /// setter so the property stays read-only to everything else, and so the demo guard is written
    /// once: demo mode never reaches the read at all (its refresh returns before it), and this keeps
    /// the fixture readings the only ones a demo panel can show even if that early return moves.
    func publishAdvisorReadings(_ readings: [UsageAdvisor.Reading]) {
        guard !DemoUsage.isActive else { return }
        advisorReadings = readings
    }

    let providers = ProviderCatalog.all
    /// One generation per account, so an answer asked for before the account changed is dropped
    /// (UsageStore+AccountRows.swift); `readPhases` is what each row in the middle of one account's
    /// read shows (UsageStore+RowOperations.swift), absent when idle.
    let ledger = FfiAccountLedger()
    var readPhases: [String: FfiReadPhase] = [:]
    var readTraces: [String: AccountOperationTrace] = [:]  // see UsageStore+AccountRows.swift
    private var timer: DispatchSourceTimer?
    /// Held for the app's lifetime: the watcher tears its stream down when it is released.
    private var accountWatcher: AccountDirWatcher?
    var discoveryEpoch = 0  // bumped per adopt, so a background discovery landing late drops

    /// When the next automatic poll fires (main timer or an earlier failure retry) - drives the
    /// header's "updates in Xs" countdown.
    var nextRefreshAt: Date? {
        [mainTimerNextFire, retryFireAt].compactMap { $0 }.min()
    }
    private var mainTimerNextFire: Date?

    private init() { (accounts, lastGood) = Self.cachedLastGood() }

    func start() {
        // First launch counts as user-initiated: the app was just opened, so the one-time credential
        // prompt is expected here rather than on a later silent background tick.
        Task { await refresh(userInitiated: true) }
        scheduleTimer()
        startAccountWatcher()
    }

    /// Watches the provider config dirs so an account that finishes logging in shows up now rather
    /// than on the next tick (AccountDirWatcher.swift). Only a change in the SET of discoverable
    /// accounts reaches `refresh`; the discovery pass in between is local and cheap, which is what
    /// keeps a busy `.claude.json` from turning into usage-API traffic.
    private func startAccountWatcher() {
        // FSEvents over the config dirs only; the home itself gets a non-recursive watch so a new
        // account dir is still seen, without a stream over the home's protected folders.
        let watcher = AccountDirWatcher(
            roots: accountWatchRoots(),
            shallowRoots: [FileManager.default.homeDirectoryForCurrentUser],
            reroot: { accountWatchRoots() },
            discoverChanged: { [weak self] in await self?.adoptFreshDiscovery() ?? false },
            onChange: { [weak self] in Task { await self?.refresh(userInitiated: false, trigger: .watcher) } })
        watcher.start()
        accountWatcher = watcher
    }

    /// Discover now and adopt the set if it changed (returned), without waiting for a refresh round:
    /// the watcher's path, and the add-account flow's once its login lands (AddAccountStore.land).
    @discardableResult
    func adoptFreshDiscovery() async -> Bool {
        // THE LISTING AND THE KEYCHAIN PROBES RUN OFF THE MAIN THREAD (2026-09-26, App Hanging).
        let (providers, epoch) = (self.providers, discoveryEpoch)
        let found = await Task.detached(priority: .utility) {
            KnownAccountsStore.discoverClearingMarkers(providers)
        }.value
        guard epoch == discoveryEpoch else { return false }  // a newer adopt wins
        // A signed-out account is not discoverable, so the dormant ones are merged back in BEFORE
        // anything compares sets; otherwise every event would read as "an account disappeared".
        let all = withoutPendingRemovals(KnownAccountsStore.shared.reconcile(discovered: found).all)
        guard accountSetChanged(from: discoveredAccounts, to: all) else { return false }
        // Adopted here so Settings is right while a refresh is queued, and news is reported once.
        adoptDiscovered(all)
        onChange?()
        return true
    }

    /// Adopt a freshly discovered account set as what this store knows, from either of the two
    /// passes that produce one (the watcher above and the refresh below).
    ///
    /// An account that was dormant and is discoverable again has a credential on disk once more,
    /// and discovery is credential-shaped: that is stronger evidence than the verdict the card's
    /// "Login expired" chip is read off, which was written by a probe that ran BEFORE the login
    /// landed. Saying so here is what takes the chip down the moment the credential appears, rather
    /// than at the probe's own five-minute interval - the tail of the Terminal-handoff path, where
    /// Tally cannot see the login finish at all (codex review, 2026-08-03).
    func adoptDiscovered(_ accounts: [ProviderAccount]) {
        let accounts = withoutPendingRemovals(accounts)  // a removal's grace period: it stays out of every list
        discoveryEpoch += 1
        let dormantBefore = Set(discoveredAccounts.filter(\.isDormant).map(\.id))
        noteArrivals(accounts)
        SettingsStore.shared.restoreArchivedLabels(for: accounts)
        // The first pass of a launch compares against an empty set, so every signed-out account would read as newly signed out.
        if hasDiscovered { applyTransitions(from: discoveredAccounts, to: accounts) }
        discoveredAccounts = accounts
        if hasDiscovered { publishNewSignOuts(accounts, dormantBefore: dormantBefore) }
        // Every route that produces a set passes here: the one place to say "asked", even for "none".
        hasDiscovered = true
        guard !dormantBefore.isEmpty else { return }
        LoginStatusStore.shared.loginLanded(
            dormantBefore.intersection(accounts.lazy.filter { !$0.isDormant }.map(\.id)))
    }

    /// Every account on this machine, discovered on the spot while the first refresh has not
    /// filled the list yet. For the launch flags, which fire from `applicationDidFinishLaunching`
    /// with that refresh only just queued: reading the empty list there is how the expiry flag's
    /// sample alert ended up naming no account at all. Probes run off main (Sentry TALLY-C1).
    func discoveredAccountsNow() async -> [ProviderAccount] {
        guard discoveredAccounts.isEmpty else { return discoveredAccounts }
        let providers = self.providers
        let found = await Task.detached { KnownAccountsStore.discoverClearingMarkers(providers) }.value
        return KnownAccountsStore.shared.reconcile(discovered: found).all
    }

    /// …and the same pass ADOPTED, for a surface that opens before the first refresh has produced
    /// one: the Settings account list, which draws from nothing else. Without it that list waits
    /// out every provider CLI the first round polls (10-20s on the relaunch an update performs)
    /// before it can show a single account.
    ///
    /// Once per launch (the flag it sets is what stops the second caller), and never on a demo
    /// instance: a screenshot run does not discover at all - its refresh returns before the pass -
    /// and must not start reading this machine's real config homes because a pane opened.
    func ensureDiscovered() {
        guard !hasDiscovered, !DemoUsage.isActive else { return }
        Task { let found = await discoveredAccountsNow(); if !hasDiscovered { adoptDiscovered(found) } }
    }

    /// Rebuild the background timer from the current interval setting.
    func rescheduleRefresh() {
        scheduleTimer()
    }

    private func scheduleTimer() {
        timer?.cancel()
        let interval = TimeInterval(max(1, SettingsStore.shared.refreshIntervalMinutes) * 60)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.mainTimerNextFire = Date().addingTimeInterval(interval)
                await self?.refresh(userInitiated: false, trigger: .timer)
            }
        }
        timer.resume()
        self.timer = timer
        mainTimerNextFire = Date().addingTimeInterval(interval)
    }

    // MARK: Fast retry after a failed poll (UsageStore+FailureRetry.swift)

    var retryTimer: DispatchSourceTimer?
    var retryDelay: TimeInterval = 60
    var retryFireAt: Date?

    /// A refresh requested while one is in flight runs right after it (coalesced to one). Without
    /// this, rapidly re-enabling a provider lost its follow-up fetch: the in-flight refresh (started
    /// while the provider was still off) finished, wiped the provider's rows, and nothing re-fetched
    /// until the next timer tick.
    private var refreshQueued = false
    /// …and the coalesced refresh inherits the strongest reason any of the merged ones had. A
    /// renewal that lands while a poll is running asks for a USER-INITIATED refresh, which is what
    /// makes the login probe skip its five-minute throttle; dropping the flag here left a
    /// just-renewed account wearing its red "Login expired" chip for the rest of that interval.
    private var queuedUserInitiated = false

    func refresh(userInitiated: Bool = false, trigger: RefreshTrigger? = nil) async {
        guard !isRefreshing else {
            refreshQueued = true
            queuedUserInitiated = queuedUserInitiated || userInitiated
            return
        }
        // Screenshot fixtures replace the whole poll: no CLI runs, no snapshot write (so a demo
        // instance can't steer the `tally` CLI), no retry ladder.
        if DemoUsage.isActive {
            accounts = demoSharedLogin(DemoUsage.accounts())
            fleetRates = DemoUsage.fleetRates
            advisorReadings = DemoUsage.advisorReadings
            // This branch REPLACES the discovery pass, so a demo run's answer about which accounts
            // exist is as final as it will ever get. Saying so keeps the Settings list from sitting
            // on a "still looking" placeholder that nothing is ever going to resolve - and the
            // fixtures answer it, rather than an empty list, because the Settings account list draws
            // from existence rather than from usage and would otherwise be the one pane a capture
            // cannot photograph. Assigned rather than adopted: `adoptDiscovered` is the real pass's
            // bookkeeping (dormancy notices, removal rounds), and none of it is about fixtures.
            discoveredAccounts = DemoUsage.discoveredAccounts()
            hasDiscovered = true
            lastRefreshedAt = Date()
            lastSuccessfulRefreshAt = lastRefreshedAt
            onChange?()
            return
        }
        isRefreshing = true
        let startedAt = Date()
        landedRows = [:]
        // Everything below is captured BEFORE the awaits, so a removal landing mid-round has to be
        // filtered back out at the commit (AccountRemovals.swift).
        let round = removals.beginRound()
        let epochAtStart = discoveryEpoch
        // What each account's generation was when this round began: a read that comes home after the
        // account signed out, signed in, was removed or switched off is void (UsageStore+AccountRows).
        let startedUnder = ledger.snapshot()
        let stamp = RenewLoginStore.shared.readStamp() // when this round began, for the renewal results it can clear
        onChange?()

        let enabled = SettingsStore.shared.enabledProviders
        var results: [AccountUsage] = []
        var allDiscovered: [ProviderAccount] = []
        var launchFacts: [LaunchHomes.Captured] = []   // identity facts of every home, published once discovery is done
        let launchTicket = launchGate.begin()          // numbered before any home is read: an older capture never overwrites a newer one
        var shared = SharedLoginRound()           // homes on another home's login (#6)
        var rounds: [ProbeCadence.ProviderRound] = []
        for provider in providers {
            // Off the main thread: the home listing and Keychain probes hung the app (TALLY-2C).
            let found = await Task.detached(priority: .utility) {
                KnownAccountsStore.discoverClearingMarkers([provider])
            }.value
            allDiscovered.append(contentsOf: found)
            guard enabled.contains(provider.id) else { continue }
            // Disabled accounts are discovered (Settings shows them) but never polled - and never
            // reach the snapshot, so the `tally` CLI skips them too.
            var active = found.filter { SettingsStore.shared.isAccountEnabled($0.id) }
            // Two homes on one Claude login are one account (#6, UsageStore+UnpolledRows.swift).
            if provider.id == ClaudeAccounts.providerID { (active, shared) = await splitSharedLogins(active) }
            // What the `tally` CLI picks and execs from is worked out once discovery is done
            // (`publishLaunchHomes` below), from these facts.
            launchFacts += await Task.detached(priority: .utility) { Self.captureLaunchFacts(found) }.value
            // Claude one probe at a time on its own cadence (a second beside a slow one), other
            // providers concurrently.
            rounds.append(.init(provider: provider, active: active,
                                serial: provider.id == ClaudeAccounts.providerID))
        }
        publishLaunchHomes(launchFacts, ticket: launchTicket)
        // Every provider at once, each row on screen the moment its probe returns (B-1745): Codex no
        // longer waits out the Claude accounts, and a slow Claude account holds only its own row:
        // the next one starts beside it once it is slow (`ProbeCadence.lanes`).
        results = await ProbeCadence.fetchRounds(rounds, previous: accounts, userInitiated: userInitiated,
                                                 onResult: { [weak self] in
                                                     await self?.landRow($0, round: round, startedUnder: startedUnder, stamp: stamp) })
        // Answers that began under a generation the account has since left.
        results.removeAll { !accepts($0.id, startedUnder: startedUnder) || isRereading($0.id) }
        // An account the user removed while this round was out fetching: its home went to the Trash
        // after the discovery above read it, so everything this round holds about it is an echo.
        let removed = removals.removedIDs(inRound: round)
        if !removed.isEmpty {
            allDiscovered.removeAll { removed.contains($0.id) }
            results.removeAll { removed.contains($0.id) }
            shared.homes.removeAll { removed.contains($0.account.id) }
        }
        // An account that signed OUT stops being discoverable at all - Claude's logout deletes the
        // Keychain item, Codex's deletes auth.json - so discovery alone drops it from the app at
        // the exact moment the expiry alert is about it. The remembered accounts whose home is
        // still on disk come back here as dormant ones: listed, probed, renewable. A home that is
        // GONE is a removal instead, and is forgotten (KnownAccounts.swift).
        let (known, roundDormant) = KnownAccountsStore.shared.reconcile(discovered: allDiscovered)
        let dormant = roundDormant.filter { accepts($0.id, startedUnder: startedUnder) && !isRemovalPending($0.id) } // an older pass must not undo a re-read sign-in
        // A discovery adopted MID-ROUND (a login just seen) is newer than this round's pass, which
        // listed Claude before polling it; adopting ours would drop that account again (B-1033).
        if discoveryEpoch == epochAtStart { adoptDiscovered(known) }
        // A pin on an account that has signed out must stop steering launches: the launch home is
        // denormalized into the policy file the `tally` CLI reads, and nothing there asks whether
        // the login is still good. Every dormant account, not just the enabled ones - a switched-off
        // account is not a launchable one either.
        let dormantIDs = Set(dormant.map(\.id))
        LaunchPolicyStore.shared.releasePinnedHome(dormant: dormantIDs)
        // Discovery is the witness a settling renewal is waiting for: an account that is no longer
        // dormant is signed in again, so the "renewing" it is still showing everywhere ends here
        // rather than running out its deadline (RenewLoginStore.discoveryReported).
        RenewLoginStore.shared.discoveryReported(dormant: dormantIDs)

        // The enablement set may have changed while the CLIs ran: keep rows of providers enabled
        // NOW that this round didn't fetch (the queued follow-up replaces them with live data),
        // and drop rows of providers disabled mid-flight.
        let enabledNow = SettingsStore.shared.enabledProviders
        // Dormant and shared-login homes get rows rather than fetches (UsageStore+UnpolledRows.swift).
        // A signed-out account is a known state, not a failed read: no fold (it would show "retrying"
        // or the old numbers for two rounds) and nothing held over from before the sign-out.
        for id in Set(shared.kept.keys).union(dormantIDs) { lastGood[id] = nil; failureStreak[id] = nil }
        let merged = results.map { landedRows[$0.id] ?? applyLastGood($0) }
            + dormantRows(dormant, enabledProviders: enabledNow)
            + sharedLoginRows(shared, enabledProviders: enabledNow)
        let carried = carriedAccountRows(previous: accounts, fetched: Set(merged.map(\.id)),
                                         known: Set(known.map(\.id)), enabledProviders: enabledNow)
        accounts = (merged + carried)
            .filter { enabledNow.contains($0.providerID) && SettingsStore.shared.isAccountEnabled($0.id) && !isRemovalPending($0.id) }
            .map { ProbeCadence.overlay($0, fact: readLiveRateFact(accountID: $0.id), now: Date()) }
            .sorted { ($0.providerID, $0.accountLabel) < ($1.providerID, $1.accountLabel) }
        persistLastGood(lastGood, known: known)
        rememberIdentities(merged, round: shared)
        isRefreshing = false
        logRound(trigger ?? (userInitiated ? .user : .other), since: startedAt, results: results)
        lastRefreshedAt = Date()
        if results.contains(where: { $0.error == nil }) {
            lastSuccessfulRefreshAt = Date()
        }
        onChange?()
        // Publish the non-secret snapshot the `tally` CLI reads to pick a launch account.
        // Publish DISPLAY labels (the user's nicknames, default names as fallback) so the CLI
        // side - status line, pick messages, tally status - speaks the same names as the panel.
        let labeled = displayLabeledAccounts
        // A build nobody installed never publishes: one poller owns the shared ~/.tally files, and
        // it is the installed release app. The dev variant is the obvious case; a locally built
        // Release is the one that hurt, because it wears the release bundle id and so wrote a second,
        // older set of numbers into the same snapshot the CLI picks accounts from (`isUnshipped`).
        if !BuildVariant.isUnshipped {
            notePublished(labeled)
            republishSnapshot()
            // Sample fresh results into the burn-rate history (change-only, off-main-queue).
            UsageHistory.shared.record(results)
            // Alert when the claude flagship fleet pool crosses the low/dry tripwire. Installed
            // app only: a build nobody installed never owns the shared surfaces, so it never alerts.
            notifyFlagshipDryness(accounts: labeled)
            // And when a banked reset is worth spending: the user has to REMEMBER to look at a credit
            // otherwise. Same rule as every other surface here - it names the account, it never redeems.
            ResetHintNotifier.shared.evaluate(accounts: labeled)
            ChromeSettingNotifier.shared.evaluate(accounts: labeled)
            ClearanceIdleNotifier.shared.evaluate(accounts: labeled)
        }
        // And the morning schedule, which reads this round's windows to decide whether any account
        // still needs its 5-hour window opened (EarlyStartStore says why the decision rides the
        // refresh rather than a timer). OUTSIDE the installed-app gate above because it keeps its
        // own, one clause wider: a dev build pointed at a stand-in CLI spends nothing and is how
        // the whole path gets reviewed (`EarlyStartStore.mayRun`).
        EarlyStartStore.shared.evaluate(accounts: labeled, launchHomes: lastLaunchHomes) { id in
            LoginStatusStore.shared.identities.claim(id).flatMap { accountLoginClaimDigest(uuid: $0.uuid, email: $0.email) }
        }
        // And each account's weekly session-limit reset, re-read on the same cycle rather than per
        // redraw: supervisors write those records and this app only reads them (LimitResetStore).
        LimitResetStore.shared.refresh()
        // And the token scan behind ~/.tally/project-cost.json, throttled (TokenScanCadence).
        TokenStatsStore.shared.refreshIfStale()
        let now = Date()
        let planKeys = FleetMath.planTiers(accounts: labeled).mapValues(\.key) // split gauges' plans
        let poolWeights = FleetMath.weightLookup(accounts: labeled) // mixed-plan pools pace in weighted units
        UsageHistory.shared.samples(
            since: now.addingTimeInterval(-FleetForecast.lookbackHours * 3_600)) { samples in
            let rates = FleetForecast.weeklyRates(samples: samples, now: now, planOf: { planKeys[$0] },
                                                  poolWeights: poolWeights)
            Task { @MainActor in
                UsageStore.shared.fleetRates = rates
                UsageStore.shared.republishSnapshot() // the snapshot's fleet forecast reads these rates
            }
        }
        // And the usage advisor, which needs a wider window than the pace forecast above (weekly
        // demand needs weeks, not hours) and so reads the history for itself (UsageStoreAdvisor.swift).
        recomputeAdvisor(known: known, now: now)
        // Ask the provider CLIs whether each account is still signed in. Detached rather than
        // awaited: it throttles itself to its own (much longer) interval, and a refresh must not
        // hold the snapshot behind a question about credentials. Only the accounts actually being
        // polled are asked - a switched-off account is not one the user wants processes spawned for.
        // `known` (every account that EXISTS, dormant ones included) goes along separately because
        // the dedup state is pruned against it and must not shrink when an account is switched off
        // - see `LoginStatusStore.announce`.
        let polled = known.filter {
            enabledNow.contains($0.providerID) && SettingsStore.shared.isAccountEnabled($0.id)
        }
        Task { await LoginStatusStore.shared.evaluate(accounts: polled,
                                                      known: Set(known.map(\.id)),
                                                      userInitiated: userInitiated) }
        // Any failed account → probe again soon (backoff) instead of waiting the full interval.
        scheduleRetryIfNeeded(anyFailure: results.contains { $0.error != nil },
                              soon: retriesSoon(results, streaks: failureStreak))
        // This round has now published a world without the removed accounts, so the tombstones that
        // predate it are spent - and a config home recreated under the same name is a new account
        // again rather than one this store refuses to show.
        removals.endRound(round)

        if refreshQueued {
            refreshQueued = false
            let inherited = queuedUserInitiated
            queuedUserInitiated = false
            Task { await refresh(userInitiated: inherited, trigger: .queued) }
        }
    }

    /// Inputs of the last published snapshot, so a settings flip (display mode, status line
    /// options) can rewrite ~/.tally/snapshot.json immediately WITHOUT refetching usage. Read and
    /// written by the publishing half of the store (`notePublished`, UsageStorePublishing.swift).
    var lastPublishedAccounts: [AccountUsage] = []
    /// Whether this launch ever published a non-empty list: from then on an empty one is an answer
    /// (the last account was removed) rather than "not looked yet" (`republishSnapshot`).
    var publishedAccountsThisLaunch = false
    var lastLaunchHomes: [String: String] = [:]  // written only by `publishLaunchHomes`, newest capture wins
    var launchGate = LaunchHomes.Gate()

    /// Accounts the user removed, and the rounds that must not resurrect them (AccountRemovals).
    private var removals = AccountRemovals()

    /// Forget everything this store remembers about one account, because the user removed it
    /// (RemoveAccountAction). Every cache below is keyed by an id that a recreated `~/.claude3`
    /// takes again, so a first fetch failing in the NEW account's home would otherwise show the
    /// previous account's numbers, publish them, and let smart pick route on them.
    func forgetAccount(_ accountID: String) {
        invalidateAccount(accountID)
        lastGood[accountID] = nil
        persistLastGood(lastGood, known: nil)
        failureStreak[accountID] = nil
        arrivedThisLaunch.remove(accountID)
        lastPublishedAccounts.removeAll { $0.id == accountID }
        lastLaunchHomes[accountID] = nil; launchGate.invalidate() // a capture out before the removal must not put it back
        removals.remove(accountID)
        LoginStatusStore.shared.forgetIdentity(accountID: accountID)
        hideAccounts { $0.id == accountID }
        // The snapshot the CLI launches from still names this account until the refresh behind the
        // removal lands - which is 10-20 seconds of `tally` being able to exec into the Trash.
        republishSnapshot()
    }

    /// Last successful snapshot per account, so a failed refresh can keep showing the numbers.
    var lastGood: [String: AccountUsage] = [:]
    /// Consecutive failed polls per account, so a single transient failure doesn't flip the badge.
    var failureStreak: [String: Int] = [:]
    /// Rows this round already folded as their probes landed (`landRow`), which the commit reuses:
    /// folding one again would count a single failure twice.
    private var landedRows: [String: AccountUsage] = [:]

    /// One probe's row on screen the moment it returns (B-1745), every other row as it was. The
    /// snapshot the CLI reads still moves once a round, at the commit.
    private func landRow(_ usage: AccountUsage, round: Int, startedUnder: [String: UInt64], stamp: UInt64) {
        let settings = SettingsStore.shared
        guard !removals.removedIDs(inRound: round).contains(usage.id), !isRemovalPending(usage.id),
              accepts(usage.id, startedUnder: startedUnder), !isRereading(usage.id),
              settings.enabledProviders.contains(usage.providerID), settings.isAccountEnabled(usage.id)
        else { return }
        noteReadProof(usage, stamp: stamp)
        let row = applyLastGood(usage)
        landedRows[usage.id] = row
        accounts = ProbeCadence.landing(row, into: accounts, fact: readLiveRateFact(accountID: row.id),
                                        now: Date())
        onChange?()
    }

    /// On success, record the snapshot. On a failure hand the round to `foldLastGood`
    /// (Core/LastGoodFold.swift), which decides what the card shows and what the CLI is told: the
    /// last-good numbers either way, flagged as held over from the first failure, and badged
    /// "Outdated" only once the failures are sustained (≥ staleAfterFailures in a row). An account
    /// that never succeeded reads "retrying" until bareErrorAfterFailures, then its bare error.
    ///
    /// The streak counters stay here because they are this store's state across rounds; the fold
    /// itself is a function of one round, which is what lets a suite assert it (tests/lastgood).
    func applyLastGood(_ usage: AccountUsage) -> AccountUsage {
        if usage.noSubscription { lastGood[usage.id] = nil; failureStreak[usage.id] = nil; return usage }
        if usage.error == nil {
            failureStreak[usage.id] = 0
            let fresh = foldLastGood(usage, previous: nil, failureStreak: 0,
                                     staleAfterFailures: LastGoodThresholds.staleAfterFailures,
                                     bareErrorAfterFailures: LastGoodThresholds.bareErrorAfterFailures)
            lastGood[usage.id] = fresh
            return fresh
        }
        let streak = (failureStreak[usage.id] ?? 0) + 1
        failureStreak[usage.id] = streak
        return foldLastGood(usage, previous: lastGood[usage.id], failureStreak: streak,
                            staleAfterFailures: LastGoodThresholds.staleAfterFailures,
                            bareErrorAfterFailures: LastGoodThresholds.bareErrorAfterFailures)
    }
}
