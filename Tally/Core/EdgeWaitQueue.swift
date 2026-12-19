import Foundation

enum WaitReminderPreferences {
    static let systemKey = "sessionWaitNotifications"
    static let previewKey = "sessionWaitEdgePreview"

    static func enabled(_ key: String, in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    /// Carry forward a legacy opt-out just once. Persist both possible starting values
    /// so turning off system notifications later cannot disable the preview on restart.
    static func migrate(in defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: previewKey) == nil else { return }
        defaults.set(enabled(systemKey, in: defaults), forKey: previewKey)
    }
}

/// Rust owns wait detection. Join its requests to current roster seats before showing
/// a shortcut. A project can have several agents, so never route by directory alone.
struct EdgeWaitQueue {
    struct Seat: Equatable {
        let id: String
        let pid: Int
        let directory: String?
        let provider: String?
        let title: String
    }

    struct Banner: Equatable {
        let seats: [Seat]
        let requests: Set<String>
        let permission: Bool
    }

    private struct Request {
        let pid: Int
        let directory: String?
        let permission: Bool
        var pendingUntil: TimeInterval?
    }

    private var requests: [String: Request] = [:]
    private(set) var banner: Banner?

    mutating func accept(_ actions: [FfiNotifyAction], now: TimeInterval) {
        for action in actions {
            switch action {
            case let .post(id, kind, _, directory, pid):
                guard let pid, pid > 0, !id.isEmpty, requests[id] == nil,
                      kind == "permission" || kind == "question" else { continue }
                // The roster scan can finish after the spool poll.
                requests[id] = Request(pid: Int(pid), directory: directory, permission: kind == "permission",
                                       pendingUntil: now + 12)
            case let .withdraw(id):
                requests.removeValue(forKey: id)
            }
        }
    }

    mutating func dismiss() { banner = nil }

    /// Return true only when a new request deserves a fresh display interval.
    mutating func reconcile(waiting: [Seat], now: TimeInterval, available: Bool) -> Bool {
        var ids = Set<String>()
        var permission = false
        var fresh = false
        let seats = waiting.filter { seat in
            var matched = false
            for (id, request) in requests where request.pid == seat.pid &&
                (request.directory == nil || request.directory == seat.directory) {
                matched = true
                ids.insert(id)
                permission = permission || request.permission
                if let deadline = request.pendingUntil, now <= deadline { fresh = true }
            }
            return matched
        }
        for id in ids { requests[id]?.pendingUntil = nil }
        guard available, !seats.isEmpty, fresh || banner?.requests.isDisjoint(with: ids) == false else {
            dismiss()
            return false
        }
        banner = Banner(seats: seats, requests: ids, permission: permission)
        return fresh
    }
}
