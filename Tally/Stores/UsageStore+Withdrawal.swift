import Foundation

// The withdrawal half of what the store publishes: which accounts the `tally` CLI must refuse, and
// why, written in the SAME turn as the change that withdrew them (a switch, a removal's hold or
// undo), not at the end of the next round. The rule that turns facts into a reason is Rust's
// (`account_eligibility`); this only gathers the facts and rewrites both files.

extension UsageStore {
    /// Every roster account that is known not to be launchable, with its reason. Unknown (no
    /// evidence either way) is not listed: the CLI reads absence as "nothing said", never as a reason.
    func withdrawnForSnapshot() -> [UsageSnapshot.Withdrawn] {
        let settings = SettingsStore.shared
        let login = LoginStatusStore.shared
        var roster = discoveredAccounts.map { ($0, false) }
        for held in PendingRemovalStore.shared.heldAccounts where !roster.contains(where: { $0.0.id == held.id }) {
            roster.append((held, true))
        }
        let rows = Dictionary((lastPublishedAccounts + accounts).map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        return roster.compactMap { account, held in
            let id = account.id
            let reason = accountEligibility(facts: FfiEligibilityFacts(
                removing: held || isRemovalPending(id),
                disabled: settings.isSwitchedOff(id, providerID: account.providerID),
                signedOut: account.isDormant || login.usageRejectedAccounts.contains(id) || login.isExpired(id),
                noSubscription: rows[id]?.noSubscription == true,
                launchable: lastLaunchHomes.keys.contains(id)))
            guard reason != .eligible, reason != .unknown else { return nil }
            return UsageSnapshot.Withdrawn(
                id: id, provider: account.providerID,
                label: settings.displayLabel(accountID: id, fallback: account.label),
                home: account.launchHome, reason: accountEligibilityName(value: reason))
        }
    }

    /// An account was withdrawn or brought back outside a round (a switch flipped, a removal held or
    /// undone). `ids` are the accounts whose published row and launch home go NOW: their reads are
    /// void even when they never had a row (a generation advance has nothing to do with rows), and
    /// the snapshot and the policy file are rewritten under one new revision.
    func commitWithdrawal(of ids: Set<String>) {
        for id in ids {
            invalidateAccount(id)
            lastLaunchHomes[id] = nil; launchGate.invalidate()  // a capture out before this must not put it back
        }
        lastPublishedAccounts.removeAll { ids.contains($0.id) }
        AccountRevision.bump()
        republishSnapshot()
        LaunchPolicyStore.shared.republish()
    }

    /// The ids a provider switch reaches: every account the roster or the rows carry for it.
    func accountIDs(ofProvider providerID: String) -> Set<String> {
        Set(discoveredAccounts.filter { $0.providerID == providerID }.map(\.id))
            .union((accounts + lastPublishedAccounts).filter { $0.providerID == providerID }.map(\.id))
    }

    /// Accounts that just turned signed out in this adopt: the roster says so only now (the snapshot
    /// written inside the transition ran one line before it), so the CLI hears it here.
    func publishNewSignOuts(_ roster: [ProviderAccount], dormantBefore: Set<String>) {
        let ids = Set(roster.filter { $0.isDormant && !dormantBefore.contains($0.id) }.map(\.id))
        if !ids.isEmpty { commitWithdrawal(of: ids) }
    }
}
