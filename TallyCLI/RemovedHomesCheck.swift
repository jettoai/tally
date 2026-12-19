import Foundation

/// Wires the removed-homes ledger into `readSnapshot` (Snapshot.swift): the rule (provider + home,
/// a signed-out row's home read off its withdrawal, a missing or corrupt ledger removes nobody,
/// a folder that still stands where its removal was written down is not removed) is Rust's
/// (accounts/removed_homes.rs, roster.rs). Kept out of Snapshot.swift so the suites that compile
/// that file alone do not link the Rust core.
func wireRemovedHomesCheck() {
    snapshotRemovedEntries = { rows, withdrawn in RemovedHomes.removedInSnapshot(rows: rows, withdrawn: withdrawn) }
}
