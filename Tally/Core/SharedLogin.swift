import Foundation

/// Two config homes signed into ONE Claude account (jettoai/tally#6). Accounts are keyed by their
/// config home, so a re-login that lands somebody else's identity in a home used to read as a second
/// subscription: its quota counted twice in the fleet and the advisor, and offered as a "fresh"
/// launch target that hits the same wall. The identity (`oauthAccount.accountUuid`) and the emails
/// are compared here and never leave: callers hand them in and get account ids back.
enum SharedLogin {
    struct Home {
        var id: String
        /// The login's account uuid; nil or empty matches nothing.
        var identity: String?
        /// Who Tally remembered this home as (`AccountIdentityMemory`), before this round.
        var rememberedEmail: String?
        /// Who this round read it as.
        var currentEmail: String?
        /// The directory this home launches from; the id stands in for it when nothing says.
        var path: String?
        /// Who this home was meant for while a sign-in for it is open (LoginClaim).
        var claim: LoginClaim?
    }

    /// duplicate account id → the id of the account kept for that identity. The rule (which home
    /// keeps the account: the one whose identity did not change, else the first by id) is Rust's,
    /// shared with the launch-home publisher (LaunchHomes). A missing or empty identity matches
    /// nothing: a home whose file predates the field behaves exactly as before.
    static func duplicates(_ homes: [Home]) -> [String: String] {
        let byID = Dictionary(homes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return LaunchHomes.resolve(
            homes.map { LaunchHomes.Captured(id: $0.id, providerID: "claude", claude: true, home: $0.path ?? $0.id,
                                             uuid: $0.identity, email: $0.currentEmail) },
            enabled: { _ in true }, claim: { byID[$0]?.claim },
            remembered: { byID[$0]?.rememberedEmail }).duplicates
    }

    /// The ids among `homes` already signed into `identity`, in id order: what the add-account flow
    /// asks about a login that just landed in a NEW home, before it announces a new account
    /// (B-4530). The same equality `duplicates` groups by, without its kept/duplicate verdict,
    /// which is about homes that have been around and has no answer for a home with no history.
    static func homes(sharing identity: String?, among homes: [Home]) -> [String] {
        guard let identity, !identity.isEmpty else { return [] }
        return homes.filter { $0.identity == identity }.map(\.id).sorted()
    }

    /// Every account of one shared login, kept first then the duplicates in id order: the labels
    /// the message names.
    static func group(keptID: String, duplicates: [String: String]) -> [String] {
        [keptID] + duplicates.filter { $0.value == keptID }.map(\.key).sorted()
    }

    /// Whether a row is a seat of its own for the advisor: a duplicate is not.
    static func isSeat(_ sameAccountAs: String?) -> Bool { sameAccountAs == nil }
}
