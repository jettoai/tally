import Foundation

/// The one place the app tells Rust a person looked at a window. Only the facts go across (which
/// supervisor, started when); what that moves in the look-at ledger is Rust's (`seen_mark`).
///
/// THE WINDOW IS NAMED WHEN THE CLICK HAPPENS, not when the jump comes back: a jump can take
/// seconds, and a window closed meanwhile may have handed its pid to a new supervisor, which has not
/// been looked at. The mark is written only if that pid still has the start it had at the click.
enum SessionSeenMark {
    struct Window: Equatable, Sendable {
        let pid: Int32
        let start: Int64
    }

    static func capture(_ row: SessionRosterStore.SessionRow,
                        generation: (Int32) -> Int64? = SessionMonitoring.generation) -> Window? {
        guard let pid = Int32(row.id), let start = generation(pid) else { return nil }
        return Window(pid: pid, start: start)
    }

    /// Only a jump that reached the window's own surface clears its unseen turn: one that only
    /// brought a terminal forward looked at nothing (`TerminalJump.Outcome`).
    @discardableResult
    static func mark(after outcome: TerminalJump.Outcome, _ window: Window?, dir: URL = supervisorStateDir,
                     generation: (Int32) -> Int64? = SessionMonitoring.generation,
                     write: (URL, Window) -> Bool = { dir, window in
                         seenMark(stateDir: dir.path, supervisorPid: UInt32(window.pid), supervisorStart: String(window.start))
                     }) -> Bool {
        guard outcome == .focused, let window, generation(window.pid) == window.start else { return false }
        return write(dir, window)
    }
}
