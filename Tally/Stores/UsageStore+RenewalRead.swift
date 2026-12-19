import Foundation

// What happens to the ONE account whose login was just renewed (RenewLoginStore). Never a round: a
// round waits on every other account's CLI, and the person who just finished a sign-in is waiting
// on this row only. The rules for what the row then keeps or clears are Rust's
// (accounts/renewal.rs); this adopts the account and starts its read. Which homes the CLI may
// launch from afterwards is Rust's too (LaunchHomes), published by the one writer a full round
// uses (`publishLaunchHomes`).

extension UsageStore {
    /// Adopt the renewed account if discovery now sees it signed in, which starts its read (the
    /// sign-in transition in `applyTransitions`); an account that was never signed out is read
    /// directly. A credential still not visible leaves the row as it is: settling (RenewLoginStore)
    /// and the config-dir watcher take it from there, and the row says "unconfirmed" if neither does.
    ///
    /// Every way out publishes the launch homes from what discovery answers now: the CLI snapshot is
    /// otherwise only rebuilt by a full round, and this adoption makes the watcher's own diff empty
    /// so no round follows. An account whose home now names somebody else than it was meant for, or
    /// that is the same Claude login as another enabled home, gets no launch home, live or not.
    func readRenewedAccount(_ accountID: String, trace: AccountOperationTrace? = nil) async {
        // Whichever way the read starts (directly, or through the adopt below), it takes this trace;
        // one that never started a read must not wait here for an unrelated one.
        readTraces[accountID] = trace
        defer { readTraces[accountID] = nil }
        guard let known = discoveredAccounts.first(where: { $0.id == accountID }),
              let provider = providers.first(where: { $0.id == known.providerID }) else { return }
        let epoch = discoveryEpoch
        let found = await Task.detached(priority: .utility) {
            KnownAccountsStore.discoverClearingMarkers([provider])
        }.value
        // A newer adopt (the watcher got there first) already moved this account on, so ours is not
        // adopted over it; the launch homes are published either way, because that adoption makes
        // the watcher's own diff empty and no round follows to publish them.
        if epoch == discoveryEpoch, known.isDormant, let live = found.first(where: { $0.id == accountID && !$0.isDormant }) {
            adoptDiscovered(discoveredAccounts.map { $0.id == accountID ? live : $0 })
        }
        await publishLaunchHomesNow()
        if !known.isDormant { retryAccount(accountID) }
        onChange?()
    }
}
