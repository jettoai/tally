import Foundation

// What an account row does when the account changes under it (sign-out, sign-in, Retry), split out
// of UsageStore.swift (line limit). The rules (row phase, transitions, per-account generations) live
// in rust/crates/core/src/accounts and come through UniFFI; this file only applies them to the
// store's rows. Existence checks are the host's: a dormant account is one whose home is on disk and
// whose credential is confirmed absent (Keychain item for Claude, `auth.json` for Codex), and
// nothing here reads a credential's content.

extension UsageStore {
    /// The account changed under any read still out for it (signed out, signed in, removed, switched
    /// off): those answers are void, and so is the "reading" mark they held.
    func invalidateAccount(_ accountID: String) {
        _ = ledger.invalidate(accountId: accountID)
        noteRead(.ended, for: accountID)
    }

    /// Whether an answer that began under `started` (the generations a round remembered at its
    /// start) may still be written.
    func accepts(_ accountID: String, startedUnder started: [String: UInt64]) -> Bool {
        ledger.accepts(accountId: accountID, observed: started[accountID] ?? 0)
    }

    /// Apply what changed between two discovery passes to the rows that are already on screen, in
    /// the same update that adopts the new set: a sign-out shows as signed out NOW, not after the
    /// failure ladder has taken its rounds, and a sign-in moves the old error out and reads that one
    /// account.
    func applyTransitions(from before: [ProviderAccount], to after: [ProviderAccount]) {
        let listed = { (accounts: [ProviderAccount]) in
            accounts.map { FfiListedAccount(id: $0.id, signedOut: $0.isDormant) }
        }
        let changes = accountTransitions(before: listed(before), after: listed(after))
        for id in changes.gone { invalidateAccount(id) }
        var changedRows = false
        for account in after where changes.signedOut.contains(account.id) {
            changedRows = signOutRow(account) || changedRows
        }
        if changedRows { publishRowChange() }
        for account in after where changes.signedIn.contains(account.id) {
            readAccount(account, userInitiated: false)
        }
        // A first sighting is no sign-in transition (nothing was dormant before it), so it asks the
        // same single-row read itself instead of waiting for a whole round (coalesced if one is
        // out). Not for a row the round that is adopting this set has already landed.
        let firstSeen = Set(accountFirstReads(before: listed(before), after: listed(after)))
            .filter { id in !accounts.contains { $0.id == id } }
        for account in after where firstSeen.contains(account.id) {
            readAccount(account, userInitiated: false)
        }
    }

    /// The row of an account whose credential is confirmed gone: no numbers, no retry, never run
    /// through the last-good fold, and nothing held over from before the sign-out. True when a row
    /// was written.
    private func signOutRow(_ account: ProviderAccount) -> Bool {
        invalidateAccount(account.id)
        lastGood[account.id] = nil
        failureStreak[account.id] = nil
        let settings = SettingsStore.shared
        let phase = accountRowPhase(facts: FfiRowFacts(
            removed: false,
            disabled: !settings.enabledProviders.contains(account.providerID)
                || !settings.isAccountEnabled(account.id),
            home: .present, credential: .absent, reading: false))
        guard phase == .signedOut,
              let row = dormantRows([account], enabledProviders: settings.enabledProviders).first
        else { return false }
        accounts = ProbeCadence.landing(row, into: accounts, fact: nil, now: Date())
        return true
    }

    /// Retry on one row: the row reads at once and only this account is asked. Presses while a read
    /// is out fold into it; every other row keeps running.
    /// The click of "Update this account" and of a row's Retry starts an operation trace here
    /// (AccountOperationTiming.swift); a renewal's own read hands its trace over in `readTraces`.
    func retryAccount(_ accountID: String, operation: OperationKind = .retry) {
        guard let account = discoveredAccounts.first(where: { $0.id == accountID }) else { return }
        let trace = readTraces.removeValue(forKey: accountID)
            ?? .begin(providerID: account.providerID, kind: operation)
        readAccount(account, userInitiated: true, trace: trace)
    }

    private func readAccount(_ account: ProviderAccount, userInitiated: Bool, trace: AccountOperationTrace? = nil) {
        let trace = trace ?? readTraces.removeValue(forKey: account.id)
        let settings = SettingsStore.shared
        // A second home on one login is not read: its answer is the kept home's, and landing it
        // would wash `sameAccountAs` off the row and count the same quota twice (#6).
        guard !account.isDormant, !DemoUsage.isActive,
              !LoginStatusStore.shared.sharedLoginDuplicates.contains(account.id),
              settings.enabledProviders.contains(account.providerID),
              settings.isAccountEnabled(account.id),
              let provider = providers.first(where: { $0.id == account.providerID }),
              case .started(let generation) = ledger.retry(accountId: account.id)
        else {
            trace?.missing(.rowLanded, .notLanded)
            return
        }
        let stamp = RenewLoginStore.shared.readStamp()
        noteRead(.accepted, for: account.id)
        onChange?()
        trace?.mark(.enqueue)
        Task { [weak self] in
            let usage = await AccountOperationTrace.$current.withValue(trace) {
                await self?.fetchForRead(provider, account, generation: generation,
                                         userInitiated: userInitiated)
            }
            guard let usage else {
                trace?.missing(.rowLanded, .notLanded)
                return
            }
            self?.landReread(usage, generation: generation, stamp: stamp, trace: trace)
        }
    }

    /// The answer to `readAccount`, if the account is still the one it was asked about.
    private func landReread(_ usage: AccountUsage, generation: UInt64, stamp: UInt64,
                            trace: AccountOperationTrace? = nil) {
        var landed = false
        // `row_landed` is the store write plus `onChange`, not a repaint.
        defer { if landed { trace?.mark(.rowLanded) } else { trace?.missing(.rowLanded, .notLanded) } }
        guard ledger.finish(accountId: usage.id, observed: generation) else { return }
        noteRead(.ended, for: usage.id)
        noteReadProof(usage, stamp: stamp)
        let settings = SettingsStore.shared
        guard settings.enabledProviders.contains(usage.providerID), settings.isAccountEnabled(usage.id) else { return }
        let row = applyLastGood(usage)
        accounts = ProbeCadence.landing(row, into: accounts, fact: readLiveRateFact(accountID: row.id),
                                        now: Date())
        persistLastGood(lastGood, known: nil)
        publishRowChange()
        landed = true
    }

    /// A read that came home for a row still showing how its last login attempt ended: real numbers,
    /// or the CLI's confirmed "no plan", are proof the account works again. The RAW answer, not the
    /// row after the last-good fold, so a held-over old reading can never stand in for a new one.
    func noteReadProof(_ usage: AccountUsage, stamp: UInt64) {
        guard usage.error == nil || usage.noSubscription else { return }
        RenewLoginStore.shared.noteReadSucceeded(usage.id, stamp: stamp)
    }

    /// One row moved outside a round: tell the AppKit surfaces and rewrite the snapshot the CLI reads.
    private func publishRowChange() {
        onChange?()
        // Before the launch's first round commits, this store holds only cached rows and no launch homes.
        guard !BuildVariant.isUnshipped, publishedAccountsThisLaunch else { return }
        notePublished(displayLabeledAccounts)
        republishSnapshot()
    }

    /// Optimistically drop rows the user just switched off (an account or a whole provider) so
    /// every surface reacts instantly; the refresh right behind converges the snapshot too.
    func hideAccounts(where predicate: (AccountUsage) -> Bool) {
        let filtered = accounts.filter { !predicate($0) }
        guard filtered.count != accounts.count else { return }
        for hidden in accounts where predicate(hidden) { invalidateAccount(hidden.id) }
        accounts = filtered
        onChange?()
    }

    /// Instantly restore the last-good rows of a just re-enabled provider, so Settings doesn't sit
    /// on a blank group while the CLIs re-fetch (10-20s). The refresh right behind this call
    /// overwrites them with live data.
    func showCachedAccounts(providerID: String) {
        let cached = lastGood.values.filter { usage in
            usage.providerID == providerID
                && SettingsStore.shared.isAccountEnabled(usage.id)
                && !accounts.contains { $0.id == usage.id }
        }
        guard !cached.isEmpty else { return }
        accounts = (accounts + cached).sorted {
            ($0.providerID, $0.accountLabel) < ($1.providerID, $1.accountLabel)
        }
        onChange?()
    }
}
