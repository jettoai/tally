import Foundation

/// Which accounts the `tally` CLI may launch from their config home, and which homes are one Claude
/// login seen twice. The rule is Rust's (accounts/launch_homes.rs); this hands it the facts. The one
/// publisher (UsageStore.publishLaunchHomes) and the polling split go through `resolve`, so none of
/// them can answer differently about the same facts.
///
/// Identities (uuid, email) are compared in Rust and never come back: the answer is ids and homes.
enum LaunchHomes {
    /// What one discovered account looks like on disk. Taken off the main thread (it reads each
    /// home's state file) and judged later, so the enablement and the claim used are the ones at
    /// the moment of publishing and not the ones from when a slow read began.
    struct Captured: Sendable {
        var id: String
        var providerID: String = ""
        var claude: Bool
        var home: String?
        var uuid: String?
        var email: String?
    }

    struct Resolved: Equatable {
        var homes: [String: String] = [:]
        /// Duplicate account id → the id of the account kept for that login.
        var duplicates: [String: String] = [:]
    }

    static func resolve(_ captured: [Captured], enabled: (Captured) -> Bool,
                        claim: (String) -> LoginClaim?, remembered: (String) -> String?) -> Resolved {
        let answer = accountLaunchHomes(facts: captured.map { item in
            FfiHomeFacts(
                id: item.id, claude: item.claude, enabled: enabled(item), home: item.home,
                pathKey: item.home.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                uuid: item.uuid, rememberedEmail: remembered(item.id), currentEmail: item.email,
                claimUuid: claim(item.id)?.uuid, claimEmail: claim(item.id)?.email)
        })
        return Resolved(homes: Dictionary(answer.homes.map { ($0.accountId, $0.home) }, uniquingKeysWith: { a, _ in a }),
                        duplicates: Dictionary(answer.duplicates.map { ($0.accountId, $0.keptId) },
                                               uniquingKeysWith: { a, _ in a }))
    }

    /// Orders the captures: a capture is numbered before it reads anything, and only a capture
    /// newer than the one applied last may be applied, so a slow older read can never overwrite
    /// a newer answer (and a removal outdates every capture already out).
    struct Gate {
        private var issued: UInt64 = 0, applied: UInt64 = 0
        mutating func begin() -> UInt64 { issued += 1; return issued }
        mutating func admit(_ ticket: UInt64) -> Bool {
            guard ticket > applied else { return false }
            applied = ticket
            return true
        }
        /// A synchronous edit to the map outdates every capture already out.
        mutating func invalidate() { applied = issued }
    }

    /// The answer for one capture, or nil when a newer capture has already been published.
    static func publish(_ captured: [Captured], ticket: UInt64, gate: inout Gate,
                        enabled: (Captured) -> Bool, claim: (String) -> LoginClaim?,
                        remembered: (String) -> String?) -> Resolved? {
        guard gate.admit(ticket) else { return nil }
        return resolve(captured, enabled: enabled, claim: claim, remembered: remembered)
    }
}
