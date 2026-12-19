import CryptoKit
import Foundation

// IDLE-SLEEP SETTINGS AND THE SHADOW LOG (idle-sleep pack B).
//
// `~/.tally/idle-sleep.json` is written by the app (pack C) and read here by every supervisor on its
// own once a minute: `{"enabled": false, "lineHours": 12, "mainHours": 24, "excludePM": true}`. A
// missing file, a file nobody can parse and a key of the wrong type all read as the DEFAULT of that
// key, and the default of `enabled` is false: a window that cannot read its policy only records what
// it would have done (the shadow log below), it never signals. Hours are clamped to 1...168.
//
// `~/.tally/idle-sleep-shadow.log` takes one JSON line per decision change of a window, enabled or
// not, so a day of shadow runs can be checked against what the people at those windows actually did.
// It carries a SHA-256 prefix of the session id and no cwd, no id, no conversation text.

let idleSleepSettingsFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/idle-sleep.json")
let idleSleepShadowFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/idle-sleep-shadow.log")

let idleSleepDefaultPolicy = IdleSleepPolicy(enabled: false, lineHours: 12, mainHours: 24, excludePM: true)

func readIdleSleepPolicy(file: URL = idleSleepSettingsFile) -> IdleSleepPolicy {
    guard let data = try? Data(contentsOf: file),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        return idleSleepDefaultPolicy
    }
    func hours(_ key: String, _ fallback: Double) -> Double {
        guard let number = object[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return fallback }
        let value = number.doubleValue
        return value.isFinite ? min(168, max(1, value)) : fallback
    }
    func flag(_ key: String, _ fallback: Bool) -> Bool {
        guard let number = object[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return fallback }
        return number.boolValue
    }
    return IdleSleepPolicy(enabled: flag("enabled", idleSleepDefaultPolicy.enabled),
                           lineHours: hours("lineHours", idleSleepDefaultPolicy.lineHours),
                           mainHours: hours("mainHours", idleSleepDefaultPolicy.mainHours),
                           excludePM: flag("excludePM", idleSleepDefaultPolicy.excludePM))
}

/// The anonymous window name in the shadow log: 12 hex characters of the session id's SHA-256.
func idleSleepWindowName(_ sessionID: String?) -> String {
    guard let sessionID else { return "unbound" }
    return SHA256.hash(data: Data(sessionID.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
}

/// One shadow line (no trailing newline). `age` is the idle age in hours, nil when no conversation
/// instant could be proven.
func idleSleepShadowLine(at: Date, window: String, windowClass: FfiWindowClass, ageHours: Double?,
                         decision: IdleSleepDecision, enabled: Bool) -> String {
    let kind: String
    switch decision {
    case .eligible: kind = "eligible"
    case .refused: kind = "refused"
    case .deferred: kind = "deferred"
    }
    let cls: String
    switch windowClass {
    case .line: cls = "line"
    case .main: cls = "main"
    case .unresolved: cls = "unresolved"
    }
    var object: [String: Any] = ["at": Int(at.timeIntervalSince1970), "window": window, "class": cls,
                                 "decision": kind, "reason": decision.reason, "enabled": enabled]
    object["ageHours"] = ageHours.map { ($0 * 10).rounded() / 10 } ?? NSNull()
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

func appendIdleSleepShadowLine(_ line: String, to file: URL = idleSleepShadowFile) {
    appendHandoffLine(line + "\n", to: file)
}
