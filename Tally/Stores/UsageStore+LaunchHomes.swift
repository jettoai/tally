import Foundation

// The launch homes the `tally` CLI picks from (the snapshot's `launchHome`), worked out in ONE place
// whichever caller asks: a full round and the targeted read of one renewed account.
// The rule is Rust's (LaunchHomes); this is the part that needs the stores.

extension UsageStore {
    /// Reads each discovered home's identity facts. Off the main thread: it opens a file per home.
    nonisolated static func captureLaunchFacts(_ found: [ProviderAccount]) -> [LaunchHomes.Captured] {
        found.map { account in
            let claude = account.providerID == ClaudeAccounts.providerID
            let home = account.launchableHome
            let profile = claude ? home.map { ClaudeAccounts.profile(configDir: $0) } : nil
            return LaunchHomes.Captured(id: account.id, providerID: account.providerID, claude: claude, home: home,
                                        uuid: profile?.accountUUID, email: profile?.email)
        }
    }

    /// THE writer of `lastLaunchHomes`: one whole map per capture, the newest capture wins, and it is
    /// written at once. The enablement and the claims are those of RIGHT NOW, with nothing awaited
    /// between them and the write, so a capture that began before a setting changed cannot publish
    /// what the change took back.
    func publishLaunchHomes(_ captured: [LaunchHomes.Captured], ticket: UInt64) {
        let settings = SettingsStore.shared
        let enabledProviders = settings.enabledProviders
        let login = LoginStatusStore.shared
        guard let answer = LaunchHomes.publish(
            captured, ticket: ticket, gate: &launchGate,
            enabled: { enabledProviders.contains($0.providerID) && settings.isAccountEnabled($0.id)
                && !self.isRemovalPending($0.id) },
            claim: { login.identities.claim($0) },
            remembered: { login.rememberedEmail($0) }) else { return }
        lastLaunchHomes = answer.homes
        // A duplicate's email is the kept account's, so it is never written into its memory.
        login.sharedLoginDuplicates = Set(answer.duplicates.keys)
        republishSnapshot()
    }

    /// Outside a round: discover every provider now and publish what that says.
    func publishLaunchHomesNow() async {
        let (ticket, providers) = (launchGate.begin(), self.providers)
        let captured = await Task.detached(priority: .utility) {
            Self.captureLaunchFacts(KnownAccountsStore.discoverClearingMarkers(providers))
        }.value
        publishLaunchHomes(captured, ticket: ticket)
    }
}
