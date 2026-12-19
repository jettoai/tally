import Foundation

// THE ONE FACT THE CLI HANDS THE APP ABOUT THE CHROME SETTING: whether the account the user set as
// Claude in Chrome's can reach Chrome. Written by two routes: `tally chrome run`, from what its own
// `list_connected_browsers` call returned (TallyCLI/ChromeRun.swift), and the hook, when a session
// on that very account reported "not connected" (TallyCLI/ChromeReach.swift). The app posts one
// notification per stretch of not connected (Tally/Core/ChromeSettingNotifier.swift). THE FILE IS
// THE TRUTH; the distributed notification below is only a knock, and the refresh loop covers a
// lost one.

/// What a run or a hook event proved about reaching Chrome on this Mac.
enum ChromeRunReach: Equatable { case unknown, reachable, noBrowser, remoteOnly }

/// `at` is the latest "not connected"; `okAt` the latest success written while a stretch was open.
/// A stretch is open while `at > okAt`. Both are stored to the whole second, so a recovery and a new
/// gap within one second read back as `at == okAt`: recovered. Writers can land out of order (a run
/// reports what it saw when the browser answered), so both only move forward. A CLI and a hook
/// writing at once can lose one `okAt`, which costs at most one notification (the quiet side); the
/// next success after a gap writes it again.
struct ChromeSettingGapSignal: Codable, Equatable {
    var account: String
    var at: Date
    var okAt: Date? = nil
}

let chromeSettingGapSignalFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/chrome-setting-gap.json")

func writeChromeSettingGapSignal(_ signal: ChromeSettingGapSignal,
                                 file: URL = chromeSettingGapSignalFile) {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    if let data = try? encoder.encode(signal) { try? data.write(to: file, options: .atomic) }
}

func readChromeSettingGapSignal(file: URL = chromeSettingGapSignalFile) -> ChromeSettingGapSignal? {
    guard let data = try? Data(contentsOf: file) else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(ChromeSettingGapSignal.self, from: data)
}

/// The signal after one reading, or nil when nothing is to be written: an unknown reading says
/// nothing, and a success is written only when it ends an open stretch on that account. Pure.
func chromeSettingSignalUpdate(current: ChromeSettingGapSignal?, account: String,
                               reach: ChromeRunReach, now: Date) -> ChromeSettingGapSignal? {
    switch reach {
    case .unknown:
        return nil
    case .noBrowser, .remoteOnly:
        if let current, now <= current.at { return nil }
        return ChromeSettingGapSignal(account: account, at: now,
                                      okAt: current?.account == account ? current?.okAt : nil)
    case .reachable:
        guard var signal = current, signal.account == account,
              signal.at > (signal.okAt ?? .distantPast),
              now > (signal.okAt ?? .distantPast) else { return nil }
        signal.okAt = now
        return signal
    }
}

/// Read, update, write, and knock only when something was written.
func recordChromeSettingReach(_ reach: ChromeRunReach, account: String, now: Date,
                              file: URL = chromeSettingGapSignalFile, knock: () -> Void) {
    guard let next = chromeSettingSignalUpdate(current: readChromeSettingGapSignal(file: file),
                                               account: account, reach: reach, now: now)
    else { return }
    writeChromeSettingGapSignal(next, file: file)
    knock()
}

let chromeSettingGapChangedNotification = "ai.jetto.tally.chromeSettingGapChanged"

/// Tell a running app to read the signal now rather than on its next refresh.
func postChromeSettingGapChanged() {
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name(chromeSettingGapChangedNotification), object: nil,
        userInfo: nil, deliverImmediately: true)
}

/// Whether the app should notify now. Only an open stretch on the account currently set, later than
/// the user's choice of it (`setAt`: an older signal is about an earlier choice). Once a stretch has
/// been reported (`notifiedGapAt`), the next report needs a recovery after it.
func chromeSettingGapShouldNotify(setting: String?, setAt: Date?,
                                  signal: ChromeSettingGapSignal?, notifiedGapAt: Date?) -> Bool {
    guard let setting, !setting.isEmpty, let signal, signal.account == setting,
          signal.at > (setAt ?? .distantPast), signal.at > (signal.okAt ?? .distantPast)
    else { return false }
    guard let notifiedGapAt else { return true }
    return (signal.okAt ?? .distantPast) > notifiedGapAt
}

/// What the app remembers about what it has reported, kept in `defaults`.
struct ChromeSettingNotifyMemory {
    let defaults: UserDefaults
    /// `seen2`: a new name, so an install that had spent the old once-per-setting flag starts armed
    /// and ignores signals older than this version's first pass.
    private let seenKey = "ai.jetto.tally.chromeAccount.seen2"
    private let setAtKey = "ai.jetto.tally.chromeAccount.setAt"
    private let notifiedGapAtKey = "ai.jetto.tally.chromeAccount.notifiedGapAt"

    /// Call on every pass: a new choice re-arms and ignores any signal written before it.
    func choose(_ setting: String?, now: Date) {
        guard defaults.string(forKey: seenKey) != setting else { return }
        defaults.set(setting, forKey: seenKey)
        defaults.set(now, forKey: setAtKey)
        defaults.removeObject(forKey: notifiedGapAtKey)
    }

    /// True when this signal is to be reported now, and marks its stretch as reported.
    func claim(setting: String, signal: ChromeSettingGapSignal?) -> Bool {
        guard let signal, chromeSettingGapShouldNotify(
            setting: setting, setAt: defaults.object(forKey: setAtKey) as? Date, signal: signal,
            notifiedGapAt: defaults.object(forKey: notifiedGapAtKey) as? Date) else { return false }
        defaults.set(signal.at, forKey: notifiedGapAtKey)
        return true
    }
}

/// The notification's words. One copy for both routes, so it says only what was observed.
func chromeSettingGapAlert(name: String, localize: (String) -> String) -> (title: String, body: String) {
    (localize("Claude in Chrome is not connected"),
     String(format: localize("A Chrome step on %@, the account set for Claude in Chrome, found no Chrome on this Mac to work in. Open Chrome and check that the Claude extension is signed in to that account."), name))
}
