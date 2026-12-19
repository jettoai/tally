import Foundation

extension AddAccountStore {
    /// Why a login that just landed in a NEW Claude home is not a new account: its identity is one
    /// an existing home already holds (B-4530). The browser answers the OAuth round trip with
    /// whoever it is signed in as, so adding an account while already signed into one Tally has
    /// used to be announced as "Account added" and read as a duplicate row a poll later. nil when
    /// it is genuinely new, or when the home has not said who is in it (`oauthAccount` lands after
    /// the credential, so it is waited for first, RenewalIdentity.landedIdentity).
    static func duplicateLoginReason(providerID: String, dir: URL) async -> String? {
        guard providerID == ClaudeAccounts.providerID else { return nil }
        let landed = await RenewalIdentity.landedIdentity(expected: nil, before: nil) {
            let who = ClaudeAccounts.profile(configDir: dir.path)
            return (RenewalIdentity.Who(email: who.email, uuid: who.accountUUID), nil)
        }
        let others = UsageStore.shared.discoveredAccounts.filter {
            $0.providerID == providerID && $0.launchHome != dir.path
        }
        let homes = others.compactMap { account in
            account.launchHome.map {
                SharedLogin.Home(id: account.id,
                                 identity: ClaudeAccounts.profile(configDir: $0).accountUUID)
            }
        }
        guard let clash = SharedLogin.homes(sharing: landed?.uuid, among: homes).first,
              let account = others.first(where: { $0.id == clash }) else { return nil }
        let name = SettingsStore.shared.displayLabel(accountID: account.id, fallback: account.label)
        return String(format: L("This sign-in is the same account as %@, which Tally already has. Sign in with an account that is not in Tally yet."), name)
    }

    /// What the sheet says while the login has returned but the home is not on the roster.
    static var notFoundReason: String {
        L("Tally has not found a signed-in account in this folder yet. Finish the sign-in, then check again.")
    }

    /// Whether the home a login finished in is an account the store holds now (Rust adoption.rs).
    /// The store's own list is the witness, never the login command's exit.
    static func adoption(providerID: String, dir: URL, duplicate: Bool) -> FfiLanding {
        accountLanding(
            providerId: providerID, targetPathKey: AddAccountHold.key(dir.path),
            roster: UsageStore.shared.discoveredAccounts.map {
                FfiAdoptedAccount(id: $0.id, providerId: $0.providerID,
                                  pathKey: $0.launchHome.map(AddAccountHold.key), signedOut: $0.isDormant)
            },
            duplicate: duplicate)
    }

    static func reason(_ error: Error) -> String {
        switch error as? AddAccountFailure {
        case .noFreeSlot:
            return L("Every numbered account folder for this provider already has a login.")
        case .couldNotCreateHome(let path):
            return L("Tally could not create the account folder") + " (\(path))."
        case nil:
            return L("Tally could not prepare an account folder for the new account.")
        }
    }
}
