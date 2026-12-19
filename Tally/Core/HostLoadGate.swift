import Foundation

// SUSTAINED LOAD, for the user's own alert command (HostAlertCommand.swift, B-5850): the one-minute
// load held above a multiple of the core count for minutes on end.
//
// It tells and does nothing else. The host-health alarm stopped deciding on load in B-4094 because
// virtual machines queueing threads inflate it on a half-idle CPU, and that stays true here: nothing
// in Tally acts on a raise. The multiple and the cooldown are the user's to turn.

/// What one raise says.
struct HostLoadRaise: Equatable, Sendable {
    var load1: Double
    var cores: Int
    /// The load the machine has been above.
    var line: Double
    var overSeconds: Int
    var test = false

    var title: String { (test ? "[test] " : "") + "Tally: sustained high load on this Mac" }
    var body: String {
        String(format: "1-minute load %.1f on %d cores, above %.0f for %d minutes.",
               load1, cores, line, overSeconds / 60)
            + (test ? " Test alert, no action needed." : "")
    }
}

/// Fed one sample at a time. A raise needs every sample over the line for `minOver`, counted in time
/// rather than in samples; the load has to come back to the line before there can be another, and two
/// raises stand at least `cooldown` apart, across app restarts too (`raisedAtKey`).
struct HostLoadGate: Sendable {
    static let multiplierKey = "HostLoadGateMultiplier"
    static let cooldownKey = "HostLoadGateCooldownMinutes"
    /// When the last raise was. The app restarts on every update, so a cooldown kept only in memory
    /// would be no cooldown; the monitor of a shipped build writes this on each raise.
    static let raisedAtKey = "HostLoadGateLastRaisedAt"

    var multiplier: Double = 4
    var minOver: TimeInterval = 240
    /// A longer silence between two samples (a restart, a sleep) says nothing about what filled it,
    /// so the run starts again.
    var maxGap: TimeInterval = 150
    var cooldown: TimeInterval = 60 * 60

    private var overSince: Date?
    private var sampledAt: Date?
    private var armed = true
    private var raisedAt: Date?

    /// The two settings and the last raise, read before each sample so a change needs no restart. An
    /// unset key, or a multiple that is not positive, leaves the default; with no raise stored, the
    /// gate keeps the one it knows.
    mutating func read(_ defaults: UserDefaults) {
        let standard = HostLoadGate()
        let multiple = defaults.double(forKey: Self.multiplierKey)
        multiplier = multiple > 0 ? multiple : standard.multiplier
        cooldown = defaults.object(forKey: Self.cooldownKey) == nil
            ? standard.cooldown : max(0, defaults.double(forKey: Self.cooldownKey)) * 60
        if let stored = defaults.object(forKey: Self.raisedAtKey) as? Date {
            raisedAt = max(stored, raisedAt ?? stored)
        }
    }

    mutating func advance(load1: Double, cores: Int, at now: Date) -> HostLoadRaise? {
        if let sampledAt, now.timeIntervalSince(sampledAt) > maxGap { overSince = nil }
        sampledAt = now
        let line = multiplier * Double(cores)
        guard load1 > line else {
            overSince = nil
            armed = true
            return nil
        }
        let since = overSince ?? now
        overSince = since
        let over = now.timeIntervalSince(since)
        guard armed, over >= minOver,
              raisedAt.map({ now.timeIntervalSince($0) >= cooldown }) ?? true else { return nil }
        armed = false
        raisedAt = now
        return HostLoadRaise(load1: load1, cores: cores, line: line, overSeconds: Int(over))
    }
}
