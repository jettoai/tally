import Foundation

// THE APP'S HALF OF `~/.tally/idle-sleep.json`: the four settings the Launch page writes and the
// supervisors read (TallyCLI/IdleSleepSettings.swift is the reader, and this file's key names are
// the contract between the two). A missing file, a file that is not a JSON object and a missing or
// mistyped key all read as the default for that key; hours are clamped, never refused, so a hand
// edit of 9999 cannot turn the feature into "never".

struct IdleSleepConfig: Equatable {
    /// Off is shadow mode: the supervisors judge and log what they would do, and end nothing.
    var enabled = false
    var lineHours = 12
    var mainHours = 24
    var excludePM = true

    static let hoursRange = 1...168
    static let fileName = "idle-sleep.json"
    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".tally", isDirectory: true).appendingPathComponent(fileName)
    }

    static func clamped(_ hours: Int) -> Int {
        min(max(hours, hoursRange.lowerBound), hoursRange.upperBound)
    }

    /// The settings these bytes say, key by key. A bool is only a JSON bool and an hour count only
    /// a JSON number (the supervisors' reader takes fractions too; this page shows the nearest
    /// hour), so `"enabled": 1` or `"lineHours": "12"` is a missing key, not a guess. Empty bytes
    /// (a missing file) and anything Foundation does not read as an object are the defaults: the
    /// supervisors read with the same engine, so "the page sees a broken file" and "they use the
    /// defaults" are the same statement.
    static func parse(_ data: Data) -> IdleSleepConfig {
        var config = IdleSleepConfig()
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return config
        }
        func bool(_ key: String) -> Bool? {
            guard let number = object[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID()
            else { return nil }
            return number.boolValue
        }
        func hours(_ key: String) -> Int? {
            guard let number = object[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else { return nil }
            return clamped(Int(max(-1e9, min(1e9, number.doubleValue)).rounded()))
        }
        config.enabled = bool("enabled") ?? config.enabled
        config.lineHours = hours("lineHours") ?? config.lineHours
        config.mainHours = hours("mainHours") ?? config.mainHours
        config.excludePM = bool("excludePM") ?? config.excludePM
        return config
    }

    /// A plain, unlocked read for the first paint; every later read goes through `IdleSleepFile`.
    static func read(from url: URL = fileURL) -> IdleSleepConfig {
        parse((try? Data(contentsOf: url)) ?? Data())
    }

    mutating func apply(_ edit: IdleSleepEdit) {
        switch edit {
        case .enabled(let value): enabled = value
        case .lineHours(let hours): lineHours = Self.clamped(hours)
        case .mainHours(let hours): mainHours = Self.clamped(hours)
        case .excludePM(let value): excludePM = value
        }
    }

    /// `base` with exactly one key replaced. Every other key keeps the value it has in the file,
    /// 5.4 hours and keys a newer build added included; only the edited hour count is clamped. A
    /// file that is not an object is the empty object, so the edit makes it a valid file.
    static func patching(_ base: Data, with edit: IdleSleepEdit) -> Data? {
        var object = (try? JSONSerialization.jsonObject(with: base)) as? [String: Any] ?? [:]
        switch edit {
        case .enabled(let value): object["enabled"] = value
        case .lineHours(let hours): object["lineHours"] = clamped(hours)
        case .mainHours(let hours): object["mainHours"] = clamped(hours)
        case .excludePM(let value): object["excludePM"] = value
        }
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted])
    }
}

/// One change from the page: which key and its new value. The page never writes the other three.
enum IdleSleepEdit: Sendable, Equatable {
    case enabled(Bool), lineHours(Int), mainHours(Int), excludePM(Bool)

    /// Turning it on is the one edit a lost race drops instead of replaying.
    var arms: Bool { self == .enabled(true) }
}
