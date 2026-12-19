import Foundation

/// The last good reading of every account, kept across launches so the first frame after a
/// restart ("Update and relaunch") is the account list the user just had, not an empty pool that
/// fills one account at a time as the probes land (B-2027).
///
/// A whitelist, not a dump: only what the card already shows (percentages, reset instants, the
/// account's id, label and plan) plus the config home path used to drop a removed account at
/// seed time. Never the email, never an error string, never any token or grant.
struct LastGoodCache: Codable, Equatable {
    static let currentVersion = 1
    /// A row older than this is not shown as if it were current.
    static let maxAge: TimeInterval = 86_400

    var version: Int
    var savedAt: Date
    var rows: [Row]

    struct Row: Codable, Equatable {
        var id: String
        var providerID: String
        var accountLabel: String
        var planName: String?
        /// The raw plan code the capacity weight is keyed by (`AccountUsage.planKey`); absent in
        /// rows an older build wrote.
        var planKey: String? = nil
        /// Config home, only to notice at seed time that the account was removed.
        var home: String
        var refreshedAt: Date
        var metrics: [UsageMetric]
    }

    /// Writes go through this serial queue, off the main thread: `UserDefaults.set` is a synchronous
    /// XPC round trip to cfprefsd that stalled the main thread for 2s+ (Sentry TALLY-9W).
    static let writeQueue = DispatchQueue(label: "ai.jetto.tally.lastGoodWrite", qos: .utility)

    static func write(_ data: Data, key: String, to defaults: UserDefaults = .standard) {
        writeQueue.async { defaults.set(data, forKey: key) }
    }

    /// Blocks until every write queued so far has landed. Called from the quit path only: a write
    /// still queued when the process exits is lost, and the next launch would open on stale numbers.
    static func flushWrites() { writeQueue.sync {} }

    /// Only accounts with a known home are kept, sorted by id so identical state encodes to
    /// identical rows. Dates use the default (Double) strategy: `.iso8601` would drop sub-seconds.
    static func rows(_ lastGood: [String: AccountUsage], homes: [String: String]) -> [Row] {
        lastGood.values.compactMap { usage in
            homes[usage.id].map {
                Row(id: usage.id, providerID: usage.providerID, accountLabel: usage.accountLabel,
                    planName: usage.planName, planKey: usage.planKey, home: $0, refreshedAt: usage.refreshedAt,
                    metrics: usage.metrics)
            }
        }
        .sorted { $0.id < $1.id }
    }

    static func encode(rows: [Row], savedAt: Date) -> Data? {
        try? JSONEncoder().encode(LastGoodCache(version: currentVersion, savedAt: savedAt, rows: rows))
    }

    /// nil for no data, damaged data, or a schema this build does not know.
    static func decode(_ data: Data?) -> LastGoodCache? {
        guard let data, let cache = try? JSONDecoder().decode(LastGoodCache.self, from: data),
              cache.version == currentVersion else { return nil }
        return cache
    }

    struct Seed {
        /// Rows to show on the first frame, in the order a refresh commit sorts them.
        var rows: [AccountUsage] = []
        /// Every surviving reading, shown or not, so re-enabling an account has numbers at once.
        var lastGood: [String: AccountUsage] = [:]
        var homes: [String: String] = [:]
    }

    /// What survives a restart: rows younger than `maxAge`, whose home still exists, restored to
    /// the shape the in-memory last-good has (no error, not stale).
    /// `removed` answers "did the user remove this provider's home in Tally": such a row is not an
    /// account any more, so a cold start does not show it for the moment before discovery drops it.
    static func seed(_ cache: LastGoodCache?, now: Date, homeExists: (String) -> Bool,
                     removed: (_ providerID: String, _ home: String) -> Bool = { _, _ in false },
                     isShown: (_ providerID: String, _ id: String) -> Bool) -> Seed {
        var seed = Seed()
        for row in cache?.rows ?? []
        where now.timeIntervalSince(row.refreshedAt) <= maxAge && homeExists(row.home)
            && !removed(row.providerID, row.home) {
            let usage = AccountUsage(id: row.id, providerID: row.providerID,
                                     accountLabel: row.accountLabel, planName: row.planName,
                                     planKey: row.planKey, accountEmail: nil, metrics: row.metrics,
                                     refreshedAt: row.refreshedAt, error: nil)
            seed.lastGood[row.id] = usage
            seed.homes[row.id] = row.home
            if isShown(row.providerID, row.id) { seed.rows.append(usage) }
        }
        seed.rows.sort { ($0.providerID, $0.accountLabel) < ($1.providerID, $1.accountLabel) }
        return seed
    }
}
