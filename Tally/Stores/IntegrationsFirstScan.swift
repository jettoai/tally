import Foundation

extension IntegrationsStore {
    /// True while the first off-main account scan has not landed: `action` reruns once it has. The
    /// install and remove presses read the account list, and before the scan that read would probe the
    /// Keychain on main (TALLY-C1).
    func deferUntilFirstScan(_ action: @escaping @MainActor () -> Void) -> Bool {
        guard ClaudeAccounts.firstScanPending else { return false }
        Task { await ClaudeAccounts.rescan(); action() }
        return true
    }
}
