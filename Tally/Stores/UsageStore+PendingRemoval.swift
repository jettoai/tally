import Foundation

// The hiding half of a pending removal (PendingRemovalStore). An account being removed is out of
// every list and out of the snapshot the `tally` CLI reads from the moment remove is pressed, while
// its settings, nickname, pin, role and remembered state stay exactly as they were: Undo restores
// the rows and nothing else. Every path that could put the account back before the deadline (a
// round's commit, a landing probe, a discovery adopt, a launch-home capture) asks
// `isRemovalPending`.

extension UsageStore {
    /// What a hold took out of the store, so Undo (or a Trash that refused) can put it back.
    struct HeldAccount {
        let rows: [AccountUsage]
        let discovered: ProviderAccount?
    }

    func isRemovalPending(_ accountID: String) -> Bool { PendingRemovalStore.shared.isHidden(accountID) }

    func withoutPendingRemovals(_ list: [ProviderAccount]) -> [ProviderAccount] {
        list.filter { !isRemovalPending($0.id) }
    }

    func holdForRemoval(_ accountID: String) -> HeldAccount {
        let held = HeldAccount(rows: accounts.filter { $0.id == accountID },
                               discovered: discoveredAccounts.first { $0.id == accountID })
        invalidateAccount(accountID)  // a read already out for it is void
        discoveredAccounts.removeAll { $0.id == accountID }
        hideAccounts { $0.id == accountID }
        lastPublishedAccounts.removeAll { $0.id == accountID }
        lastLaunchHomes[accountID] = nil; launchGate.invalidate()  // a capture out before this must not put it back
        onChange?()
        republishSnapshot()  // the CLI stops being offered this home now, not at the deadline
        return held
    }

    func releaseHold(_ held: HeldAccount) {
        if let found = held.discovered, !discoveredAccounts.contains(where: { $0.id == found.id }) {
            discoveredAccounts.append(found)
        }
        let present = Set(accounts.map(\.id))
        accounts = (accounts + held.rows.filter { !present.contains($0.id) })
            .sorted { ($0.providerID, $0.accountLabel) < ($1.providerID, $1.accountLabel) }
        onChange?()
        if !BuildVariant.isUnshipped, publishedAccountsThisLaunch {
            notePublished(displayLabeledAccounts)
            republishSnapshot()
        }
        Task { await publishLaunchHomesNow() }  // the home the capture was holding back
    }
}
