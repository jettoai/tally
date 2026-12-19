import Foundation
import os

/// The remove-account behind the card's and the Settings row's "Remove account…" entry: the account's
/// config home goes to the Trash, and every trace Tally kept of that account is forgotten with it.
///
/// Why it exists: discovery is directory-shaped, so an account only leaves Tally when its config
/// home does. Until now the only way to drop one was to go and delete `~/.claudeN` by hand, in a
/// Finder that hides dotfolders - which left signed-out accounts sitting in the list forever, and a
/// pin, a nickname and an order entry behind them when the folder finally went.
///
/// Tally removes the DIRECTORY, never the account at the provider. Nothing here talks to a vendor,
/// and nothing here deletes: `trashAccountHome` moves the folder to the Trash, so the whole thing is
/// undoable from the user's own Finder - and for ten seconds from the bar the press leaves behind
/// (PendingRemovalStore), which is why there is no confirmation to ask.
@MainActor
enum RemoveAccountAction {
    private static let log = Logger(subsystem: "ai.jetto.tally", category: "remove-account")

    /// The press: the account leaves every screen at once and the clock starts. Nothing is asked
    /// (no alert, no window brought forward) and nothing on disk or in the settings moves yet.
    static func present(accountID: String, providerID: String, label: String, home: String) {
        PendingRemovalStore.shared.remove(accountID: accountID, providerID: providerID,
                                          label: label, home: home)
    }

    /// The deadline's act, in the one order that is safe: written down first, then moved, and only
    /// a home that actually left is followed by forgetting the account - a card whose settings were
    /// cleared while its directory stayed would come straight back as a stranger. False when the
    /// ledger could not be written (the folder stays where it is) or the Trash refused (the entry
    /// is taken back), with nothing forgotten either way.
    static func execute(accountID: String, providerID: String, home: String, defaultLabel: String) -> Bool {
        guard accountHomeIsRemovable(providerID: providerID, home: home, fresh: true) else { return false }
        // The persistent fact that the USER removed this home comes BEFORE the move: the folder
        // goes to the Trash while its Keychain login stays, so anything that recreates the folder
        // would bring the account back (discovery is disk-shaped), and a crash between the two
        // steps must not leave a moved folder with no record. A build nobody installed writes no
        // shared ledger and so moves no real account either.
        let recorded = RemovedHomes.record(providerID: providerID, home: home, unshipped: BuildVariant.isUnshipped)
        guard recorded != .failed else { return false }
        guard trashAccountHome(at: home) else {
            // Only an entry THIS press added goes back out: an earlier removal of the same home stands.
            if recorded == .new { RemovedHomes.unrecord(providerID: providerID, home: home) }
            return false
        }
        // The isolated read home Tally kept for this account is Tally's own data: it goes along.
        if providerID == ClaudeAccounts.providerID {
            let probeHome = ClaudeUsageCLI.probeHomeRoot
                .appendingPathComponent(ClaudeUsageCLI.probeHomeName(configDir: home), isDirectory: true)
            if trashProbeHome(at: probeHome.path) == .failed {
                // Reported on its own: the removal itself stands, and a leftover probe home is Tally's own
                // data that the next removal or a manual cleanup can take.
                RemoveAccountAction.log.error("probe home cleanup failed account=\(accountID, privacy: .public)")
            }
        }
        // The three places an account id survives its directory: the launch policy the `tally` CLI
        // reads, the memory that keeps signed-out accounts listed, and the user's own per-account
        // settings. All of them are keyed by an id derived from the folder name, so a later
        // `~/.claude3` would inherit whatever is left here.
        // The home goes with the id because one of those settings is keyed by the DIRECTORY: the
        // personal-account marking and its reserve (`AccountRoles.removingHome`).
        LaunchPolicyStore.shared.forget(accountID: accountID, home: home)
        KnownAccountsStore.shared.forget(accountID: accountID)
        // The nickname is parked under provider + home, not dropped: the same folder found again
        // (restored from the Trash, signed in anew) is the same account and keeps its name.
        SettingsStore.shared.forgetAccount(accountID, providerID: providerID, home: home,
                                           defaultLabel: defaultLabel)
        // The fourth place, and the only one that is not on disk: the store's own per-account
        // caches. It forgets the last-good numbers (a recreated `~/.claude3` is `claude:.claude3`
        // again, and its first failed fetch would otherwise be filled in with THIS account's quota),
        // and tombstones the id so a refresh that started before the removal cannot publish it back.
        UsageStore.shared.forgetAccount(accountID)
        return true
    }
}
