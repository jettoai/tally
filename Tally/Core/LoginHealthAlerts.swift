import Foundation

/// Session incidents remain independent of a CLI's local sign-in verdict.
struct LoginHealthSession: Equatable, Identifiable {
    let id: String
    let accountID: String
    let childPid: Int?
    let directory: String?
    let failedAt: Date
    /// The newest failure of the same episode; `failedAt` stays its first, which keys the alert.
    var lastFailedAt: Date? = nil

    var episode: String { id + ":" + String(failedAt.timeIntervalSince1970) }
}

struct LoginHealthAlert: Equatable {
    let accountID: String
    let key: String
    let sessionID: String
}

/// Reserved means accepted for posting, not read by the user. Failed submissions release the key.
struct LoginHealthAlerts: Codable, Equatable {
    var sessions: Set<String> = []
    /// Per account, when a renewal landed: every session whose latest failure is at or before it is
    /// retired (B-4530).
    /// Persisted with the rest, so a relaunch does not bring the same red mark back.
    var retiredAt: [String: Date] = [:]

    func isRetired(_ session: LoginHealthSession) -> Bool {
        retiredAt[session.accountID].map { (session.lastFailedAt ?? session.failedAt) <= $0 } ?? false
    }

    /// `live` are the sessions the caller holds: each one this renewal retires drops its episode key
    /// now, so a new failure of the same episode alerts on the next `advance` and does not wait for an
    /// empty refresh to forget the key.
    mutating func retire(_ accountID: String, at: Date, live: [LoginHealthSession] = []) {
        retiredAt[accountID] = at
        for session in live where isRetired(session) { sessions.remove(session.episode) }
    }

    mutating func advance(sessions active: [LoginHealthSession]) -> [LoginHealthAlert] {
        var result: [LoginHealthAlert] = []
        sessions.formIntersection(Set(active.map(\.episode)))
        for session in active where !sessions.contains(session.episode) {
            sessions.insert(session.episode)
            result.append(LoginHealthAlert(accountID: session.accountID, key: session.episode,
                                           sessionID: session.id))
        }
        return result
    }

    mutating func rearm(_ alert: LoginHealthAlert) {
        sessions.remove(alert.key)
    }
}

extension LoginHealthAlerts {
    /// State saved before `retiredAt` existed has no such key; it must still load. Date fields an
    /// older build saved (`deadlines`, `expiryKeys`) are not read and drop on the next save.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sessions = try values.decodeIfPresent(Set<String>.self, forKey: .sessions) ?? []
        retiredAt = try values.decodeIfPresent([String: Date].self, forKey: .retiredAt) ?? [:]
    }
}
