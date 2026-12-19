import Foundation

// A live handoff replaces only the supervisor. Its existing child keeps
// the launch version in its environment, so prefer the newer publication
// only when it belongs to this exact process generation.

extension SessionRosterStore.SessionRow {
    var supervisorVersion: String? {
        if let start = record?.liveUpgradeStart, let pid = Int32(id), pid > 1,
           SessionMonitoring.generation(pid) == start, let version = record?.supervisorVersion {
            return version
        }
        return childSupervisorVersion ?? record?.supervisorVersion
    }

    /// The version to SAY on this card, or nil when there is nothing to say - which is what an
    /// ordinary card answers and what most cards answer even on the day of an update.
    var outdatedSupervisorVersion: String? {
        outdatedSupervisorBuild(supervisorVersion, installed: BuildVariant.version)
    }
}

/// Whether a supervisor's published build is one to say something about, and what to say.
///
/// DIFFERENT RATHER THAN OLDER, which is the same test the status line inside the session already
/// makes (`supervisionStatus`, whose `.outdated` is literally "not equal") and therefore the same
/// answer in both places. Ordering the two versions would need the CLI's own comparison, which the
/// app does not compile, and would buy nothing a person acts on: a supervisor that does not match
/// what is installed is running other code either way.
///
/// BOTH ENDS MUST BE KNOWN. A session can publish no version at all (neither a stamp on its child
/// nor a field on its record), and an app bundle can carry no version either
/// (`BuildVariant.version`); either way there is no comparison to make, and drawing one anyway
/// would light the badge on every card on the machine at once.
func outdatedSupervisorBuild(_ published: String?, installed: String?) -> String? {
    guard let published, let installed, published != installed else { return nil }
    return published
}

extension SessionRosterStore {
    /// How many sessions are being watched by a build other than this one: the board's one
    /// exceptional count, and zero on an ordinary machine. The summary that shows it draws nothing
    /// at all when it is zero, unlike the four state counts beside it which keep their slots
    /// (`sessionsSummary`).
    var updatingCount: Int { rows.filter { $0.outdatedSupervisorVersion != nil }.count }
}
