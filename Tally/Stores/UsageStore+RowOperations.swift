import Foundation

// What one row shows while "Update this account" reads it, and whether it can be asked. The phase
// rules (accepted, waiting for a Claude slot, holding one, ended) and the availability verdict are
// Rust's (rust/crates/core/src/accounts/operations.rs); this file feeds them events and reads the
// answer back. The read itself is `readAccount`'s: the same ledger generation, the same coalescing
// of repeated presses, the same landing path.

extension UsageStore {
    func readPhase(_ accountID: String) -> FfiReadPhase { readPhases[accountID] ?? .idle }

    func isRereading(_ accountID: String) -> Bool { readPhase(accountID) != .idle }

    func noteRead(_ event: FfiReadEvent, for accountID: String) {
        let next = accountReadApply(phase: readPhase(accountID), event: event)
        readPhases[accountID] = next == .idle ? nil : next
    }

    /// The slot gate's report for the read that started under `generation`. A read the account has
    /// since moved on from is not this row's any more.
    private func gateReported(_ event: ClaudeProbeGate.Event, accountID: String, generation: UInt64) {
        guard ledger.accepts(accountId: accountID, observed: generation) else { return }
        noteRead(event == .waiting ? .queuedForClaudeSlot : .slotAcquired, for: accountID)
        onChange?()
    }

    func readAvailability(_ accountID: String) -> FfiActionAvailability {
        let settings = SettingsStore.shared
        let matches = discoveredAccounts.filter { $0.id == accountID }
        return accountReadAvailability(facts: FfiReadFacts(
            signedOut: matches.first?.isDormant ?? false,
            disabled: matches.first.map {
                !settings.enabledProviders.contains($0.providerID) || !settings.isAccountEnabled($0.id)
            } ?? false,
            demo: DemoUsage.isActive,
            matchingAccounts: UInt32(matches.count),
            sharedLoginDuplicate: LoginStatusStore.shared.sharedLoginDuplicates.contains(accountID)))
    }

    /// One probe for a row. Claude's takes a place under the shared cap first and tells the row when
    /// it is queued and when it holds a place; a read voided while it waited hands the place straight
    /// back and starts nothing. Every other provider reads at once.
    func fetchForRead(_ provider: any UsageProvider, _ account: ProviderAccount, generation: UInt64,
                      userInitiated: Bool) async -> AccountUsage? {
        let trace = AccountOperationTrace.current
        guard provider.id == ClaudeAccounts.providerID else {
            trace?.mark(.acquire)  // nothing to wait for: the executor takes it at once
            return await ProbeCadence.timedFetch(provider, account, userInitiated: userInitiated)
        }
        let id = account.id
        await ClaudeProbeGate.shared.acquire { [weak self] event in
            if event == .acquired { trace?.mark(.acquire) }  // inside the gate, at the hand-over itself
            Task { @MainActor in self?.gateReported(event, accountID: id, generation: generation) }
        }
        guard ledger.accepts(accountId: id, observed: generation) else {
            await ClaudeProbeGate.shared.release()
            return nil
        }
        let usage = await ProbeCadence.timedFetch(provider, account, userInitiated: userInitiated)
        await ClaudeProbeGate.shared.release()
        return usage
    }
}
