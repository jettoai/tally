import Foundation

extension SessionRosterStore.SessionRow {
    /// What the window state judge found about background work (ClaudeWindowState.swift): the
    /// count when the roster can stand behind a number, 0 never (absence is drawn as nothing), and
    /// nil when there is none or the supervisor cannot say. `backgroundPresent` is true for
    /// background work whose number is not known.
    var backgroundPresent: Bool { record?.background == "present" }
    var backgroundCount: Int? { backgroundPresent ? record?.backgroundCount : nil }
}
