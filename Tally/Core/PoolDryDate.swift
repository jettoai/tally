import Foundation

extension FleetForecast {
    /// When a pool runs dry at its measured pace (`.some(nil)`: it outlasts the horizon; nil: no pace
    /// yet, or a pool that is not a weekly budget). The pool gauge and the edge strip ask this one
    /// question, so they cannot answer differently.
    static func poolDryDate(_ summary: FleetSummary, _ pool: FleetPool, rates: [String: FleetRate],
                            now: Date) -> Date?? {
        guard pool.kind != .session, !pool.weightUnknown else { return nil }
        guard let rate = rates[rateKey(provider: summary.providerID, window: pool.kind.rawValue,
                                       model: pool.modelName, plan: summary.planTier?.key)] else { return nil }
        return .some(depletion(remaining: pool.totalRemaining,
                               refills: pool.refills.map { ($0.at, $0.gain) },
                               perHour: rate.perHour,
                               steadyRefillPerHour: pool.steadyRefillPerHour(windowHours: 168),
                               now: now))
    }
}
