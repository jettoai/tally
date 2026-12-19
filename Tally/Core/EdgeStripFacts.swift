import Foundation

/// The facts one ring is judged on, read off a provider's accounts. The weighting is
/// `FleetMath.memberWeights` over the same members `FleetMath.weighted` counts (a reading that is not
/// held over and has a weekly window), so the strip's total and the panel's cannot differ. A login
/// that expired but still has a fresh reading counts, as it does in the panel.
enum EdgeStripFacts {
    static func weekly(_ account: AccountUsage) -> Double? {
        account.metrics.first { $0.kind == .weeklyAll }?.remainingPercent
    }

    static func members(_ accounts: [AccountUsage], isExpired: (String) -> Bool)
        -> (members: [FfiEdgeMember], weightsUnknown: Bool) {
        let counted = accounts.filter { !$0.isStale && weekly($0) != nil }
        let (weights, unknown) = FleetMath.memberWeights(counted)
        let weightByID = Dictionary(uniqueKeysWithValues: zip(counted.map(\.id), weights))
        let members = accounts.map {
            FfiEdgeMember(weight: weightByID[$0.id] ?? 1, weeklyLeft: weekly($0),
                          loginExpired: isExpired($0.id), stale: $0.isStale)
        }
        return (members, unknown)
    }

    static func ring(_ accounts: [AccountUsage], isExpired: (String) -> Bool, runsDry: Bool, showUsed: Bool) -> FfiEdgeRing {
        let facts = members(accounts, isExpired: isExpired)
        return edgeRing(members: facts.members, runsDry: runsDry, weightsUnknown: facts.weightsUnknown, showUsed: showUsed)
    }
}
