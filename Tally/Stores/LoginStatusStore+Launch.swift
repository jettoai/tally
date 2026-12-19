import Foundation

// Who each account's home was meant for while a sign-in for it is open (a login claim), kept across
// launches beside the remembered addresses (AccountIdentityMemory). Only a person's action opens or
// closes one; whether the home still says that person is read when the home is about to be used
// (`tally` CLI) and when launch homes are published (LaunchHomes), never kept as a verdict.

extension LoginStatusStore {
    /// Who a login for this account is held to: what the open claim recorded when the sign-in started,
    /// and failing that nothing (the caller falls back to the remembered address and the home's file).
    func loginClaim(_ accountID: String) -> RenewalIdentity.Who? {
        identities.claim(accountID).map { RenewalIdentity.Who(email: $0.email, uuid: $0.uuid) }
    }

    /// A sign-in was started: `expected` is who the home is meant for. Kept as first written, so a
    /// retry never replaces it.
    func openLoginClaim(_ accountID: String, expected: RenewalIdentity.Who?) {
        guard identities.openClaim(accountID, email: expected?.email, uuid: expected?.uuid) else { return }
        persistLoginClaims()
    }

    /// The claims as the snapshot carries them: digests only.
    func publishedLoginClaims() -> [String: UsageSnapshot.Account.LoginClaim] {
        var published: [String: UsageSnapshot.Account.LoginClaim] = [:]
        for (id, claim) in identities.openClaims {
            guard let digest = accountLoginClaimDigest(uuid: claim.uuid, email: claim.email) else { continue }
            published[id] = UsageSnapshot.Account.LoginClaim(uuid: digest.uuid, email: digest.email)
        }
        return published
    }
}
