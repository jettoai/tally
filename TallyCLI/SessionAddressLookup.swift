import Foundation

// WHICH SESSION AN ADDRESS NAMES, for every verb that takes one.
//
// A file of its own rather than more of SessionAddressing.swift, and the seam is a dependency
// rather than a taste: that file is compiled by suites that know nothing about `SessionSendIntent`
// or the roster behind `namedSession`, and this lookup needs both.

/// What every verb that addresses a window says when that window is asleep (idle sleep reaped its
/// Claude Code): there is no composer, socket or process to reach, and a request file written to it
/// would sit until a resume nobody scheduled. The Rust crate's sentence (`SLEEPING_REFUSAL`).
let sleepingWindowRefusal = sendSleepingRefusal()

/// The refusal for a supervisor whose published state is `sleeping`, nil for every other reading,
/// including a record that cannot be read: only a positive `sleeping` is refused here.
func sleepingSessionRefusal(pid: String, dir: URL = supervisorStateDir) -> String? {
    readSessionState(pid: pid, dir: dir)?.supervised == .sleeping ? sleepingWindowRefusal : nil
}

/// The session an address names, or why it names none.
///
/// THE ONE ADDRESSING EVERY VERB TAKES. `tally type` types into the session this finds and `tally
/// message` writes a native message to it (MessageVerb.swift); the day the two resolved an address
/// differently would be the day two commands written the same way reached two conversations. The
/// refusals are worded here once, for that same reason.
enum SessionAddressed: Equatable {
    /// The supervisor pid this address names.
    case session(String)
    /// A live monitored Codex supervisor that cannot prove a direct terminal target. Named apart
    /// from a refusal because what a caller is told about it depends on what it was asking that
    /// session to do.
    case monitoringOnly(String)
    /// The window is asleep, in the wording the caller prints: its own kind (`asleep`) in the `--json` document.
    case asleep(String)
    /// Nothing was addressed, in the wording the caller prints.
    case refused(String)
}

/// Which session `--session <pid>`, or this command's own descent, names.
///
/// `--project` IS NOT ASKED HERE: a directory or an address has already become a window (`intent.window`)
/// by the Rust resolver before this is reached, and `--session` and the descent are turned into one the
/// same way right after this answers (`resolveSessionWindow`).
func addressedSessionKey(_ intent: SessionSendIntent,
                         marker: SessionMarkerTrust,
                         stateDir: URL = supervisorStateDir) -> SessionAddressed {
    func awake(_ key: String) -> SessionAddressed {
        guard let asleep = sleepingSessionRefusal(pid: key, dir: stateDir) else { return .session(key) }
        return .asleep(asleep)
    }
    // A WINDOW THE RESOLVER CHOSE IS ALREADY THE SUPERVISOR: no pid is looked up again to find its owner.
    if let window = intent.window { return awake(String(window.handle.supervisorPid())) }
    if let named = intent.session {
        switch namedSession(named, dir: stateDir) {
        case .session(let key):
            return awake(key)
        case .monitoringOnly(let key):
            return .monitoringOnly(key)
        case .notRunning:
            return .refused(sendSessionSelectorRefusal(selector: .notRunning, pid: named, pids: []))
        case .notSupervised:
            return .refused(sendSessionSelectorRefusal(selector: .notSupervised, pid: named, pids: []))
        }
    }
    switch marker.resolve(here: supervisorsInDirectory(FileManager.default.currentDirectoryPath)) {
    case .session(let key):
        return awake(key)
    case .none:
        return .refused(sendSessionSelectorRefusal(selector: .notMarked, pid: "", pids: []))
    case .ambiguous(let pids):
        return .refused(sendSessionSelectorRefusal(selector: .several, pid: "", pids: pids))
    }
}
