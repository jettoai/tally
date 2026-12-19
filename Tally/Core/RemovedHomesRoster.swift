import Foundation
import os

extension RemovedHomes {
    private static let droppedSoFar = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// How many accounts this launch's discovery has dropped at removed homes, plus the removals this
    /// launch carried out itself (`recordedThisLaunch`: that folder is already gone, so discovery
    /// never sees it to drop). The snapshot file the CLI reads may still name them, so the publish
    /// rule treats it as "an empty list is an answer" (`accountPublishMemory`, rust accounts/rows.rs).
    static var droppedThisLaunch: UInt64 {
        droppedSoFar.withLock { $0 } + recordedThisLaunch
    }

    /// The roster verdict (Rust, accounts/roster.rs) on one discovery pass: accounts whose home the
    /// user removed in Tally are dropped, whatever the disk and the Keychain still say. Applied
    /// where each provider lists its accounts (`ClaudeAccounts.discover`, `CodexAccounts.discover`),
    /// so every caller of discovery, direct ones included, gets the same list.
    static func withoutRemoved(_ accounts: [ProviderAccount]) -> [ProviderAccount] {
        let roster = accountRoster(
            ledgerFile: file,
            live: accounts.map { FfiAccountEntry(id: $0.id, providerId: $0.providerID, home: $0.launchHome) },
            remembered: [])
        droppedSoFar.withLock { $0 += UInt64(roster.dropped) }
        return roster.live.map { accounts[Int($0)] }
    }
}
