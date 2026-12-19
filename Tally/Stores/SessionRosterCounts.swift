import Foundation

extension SessionRosterStore {
    /// Windows idle sleep has put to sleep, counted apart from `idleCount`: a sleeping window is
    /// not idle (no Claude Code is running under it), and a board that folded the two together
    /// would hide exactly the saving the feature is for.
    ///
    /// Counted by window (the supervisor pid), so a window a scan lists twice is one sleeper.
    var sleepingCount: Int {
        Set(rows.filter { $0.isReporting && $0.state == .sleeping }.map(\.id)).count
    }
}
