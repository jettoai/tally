import Foundation

/// A throwaway Claude Code config home holding the session registry record for `child`, which is
/// what the state judge reads to know whether a window is idle, busy, running a background shell or
/// holding a dialog. Pass it as `configHome:` to `syncSessionState` together with `childPid: child`.
/// Without a registry the judge says `unknown`, which is the honest reading of a window nothing can
/// be said about.
func testRegistryHome(_ status: String, waitingFor: String? = nil, child: Int = 70001,
                      version: String = "2.1.337", changedAgo: TimeInterval = 5) -> URL {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-registry-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: home.appendingPathComponent("sessions"),
                                             withIntermediateDirectories: true)
    var record: [String: Any] = ["pid": child, "status": status, "version": version,
                                 "statusUpdatedAt": Int((Date().timeIntervalSince1970 - changedAgo) * 1000)]
    if let waitingFor { record["waitingFor"] = waitingFor }
    try? JSONSerialization.data(withJSONObject: record)
        .write(to: home.appendingPathComponent("sessions/\(child).json"))
    return home
}
