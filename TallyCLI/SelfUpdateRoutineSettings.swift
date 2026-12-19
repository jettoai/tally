import Foundation

// The settings file, the log line and the station of the routine self-update (the rule and the readings
// are in SelfUpdateRoutine.swift). Its own file so `tally session self-update` compiles without the supervisor.

let selfUpdateRoutineReason = "self-update-routine"

let selfUpdateSettingsFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/self-update.json")

struct SelfUpdateRoutineSettings: Codable, Equatable {
    var routine = true
    var shadow = true
    var excludePM = true

    /// A version change, including a legacy floor, never grants permission to end a child.
    var allowsRestart: Bool { routine && !shadow }
}

func readSelfUpdateRoutineSettings(file: URL = selfUpdateSettingsFile) -> SelfUpdateRoutineSettings {
    guard FileManager.default.fileExists(atPath: file.path) else { return SelfUpdateRoutineSettings() }
    guard let data = try? Data(contentsOf: file),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        return SelfUpdateRoutineSettings(routine: false, shadow: true, excludePM: true)
    }
    func flag(_ key: String, absent: Bool, wrongType: Bool) -> Bool {
        guard let value = object[key] else { return absent }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return wrongType }
        return number.boolValue
    }
    return SelfUpdateRoutineSettings(routine: flag("routine", absent: true, wrongType: false),
                                     shadow: flag("shadow", absent: true, wrongType: true),
                                     excludePM: flag("excludePM", absent: true, wrongType: true))
}

/// Writes the entire change in a single file replacement, keeping the others. A file that cannot be parsed is replaced (this is the repair).
@discardableResult
func writeSelfUpdateRoutineSettings(_ changes: [(String, Bool)], file: URL = selfUpdateSettingsFile) -> Bool {
    var object = (try? Data(contentsOf: file))
        .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
    for (key, value) in changes { object[key] = value }
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]) else { return false }
    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    return (try? data.write(to: file, options: .atomic)) != nil
}

func selfUpdateRoutineLine(pid: String, event: String, target: String, reason: String,
                           now: Date = Date()) -> String {
    "\(ISO8601DateFormatter().string(from: now)) pid=\(pid) self-update-routine=\(event) "
        + "target=\(target) reason=\(reason)\n"
}

/// One supervisor's routine station: the settings read at most once a minute, a look at most every
/// ten seconds, and the last line written so a wait is one line rather than one per look.
struct SelfUpdateRoutineStation: Codable {
    private var settings = SelfUpdateRoutineSettings()
    private var settingsAt = Date.distantPast
    private var lookAt = Date.distantPast
    private var lastKey: String?
    let settingsFile: URL
    var lookInterval: TimeInterval = 10

    init(settingsFile: URL = selfUpdateSettingsFile) { self.settingsFile = settingsFile }

    mutating func due(now: Date) -> Bool {
        guard now >= lookAt else { return false }
        lookAt = now.addingTimeInterval(lookInterval)
        return true
    }

    mutating func current(now: Date) -> SelfUpdateRoutineSettings {
        if now.timeIntervalSince(settingsAt) >= 60 || now < settingsAt {
            settings = readSelfUpdateRoutineSettings(file: settingsFile)
            settingsAt = now
        }
        return settings
    }

    /// Whether this (event, target, reason) differs from the last one logged.
    mutating func isNew(_ key: String) -> Bool {
        guard key != lastKey else { return false }
        lastKey = key
        return true
    }
}
