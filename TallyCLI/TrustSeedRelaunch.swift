import Foundation

// The audit half of the folder trust Tally seeds for a relaunch, or for a first launch a sibling
// account already answered for (Tally/Core/TrustSeed.swift holds the act itself, and the incident
// that asked for it).
//
// A file of its own rather than a fifteenth line formatter in SupervisorRuntime.swift, which sits
// at the 500-line cap this repo keeps. The seam is honest as well as arithmetic: everything there
// records where a session MOVED, while this records something Tally wrote into another program's
// state file on the session's behalf, which is the one act on this path a reader may want to audit
// long after the relaunch it belongs to has been forgotten.

/// The line a SEEDED FOLDER TRUST leaves (grep `trust-seeded`): this relaunch would have put the
/// child in front of a trust dialog nobody was there to answer, and Tally wrote the answer the
/// running session had already given by being there.
///
/// Written only when the state file actually CHANGED, so the log records an act rather than an
/// attempt and a relaunch into an already-trusted folder stays silent. Pure, for the reason every
/// other line on this track is: the point of the fields is that somebody reads them back weeks
/// later, and a format nothing asserts is a format that drifts.
///
/// `vouchedBy` is set when the seed was a FIRST launch carrying a sibling account's own answer
/// (`firstLaunchTrustVoucher`), and adds `from=<that home's name>` before `cwd`; a relaunch leaves
/// it out, so every line written before this field existed reads the same as one written after.
///
/// `home` is the config home's PATH and is reduced here to its own name (`.claude`, `.claude2`),
/// which is the naming every caller wants and none of them should have to spell: the account label
/// would be friendlier and can contain a space, and `handoffLogLine`'s rule is that `cwd` is the
/// only field allowed one, because everything before it is read at a fixed offset by eye and by
/// `grep`. That is also why `cwd` goes last here.
func trustSeedLine(sessionID: String?, pid: String, vouchedBy: String? = nil, home: String,
                   cwd: String, now: Date = Date()) -> String {
    let sid = sessionID.map { String($0.prefix(8)) } ?? "unknown"
    let name = URL(fileURLWithPath: home).lastPathComponent
    let from = vouchedBy.map { " from=\(URL(fileURLWithPath: $0).lastPathComponent)" } ?? ""
    return "\(ISO8601DateFormatter().string(from: now)) session=\(sid) pid=\(pid) "
        + "trust-seeded home=\(name)\(from) cwd=\(cwd)\n"
}

/// The sibling config home (its path) that already accepted this directory, when a FIRST launch on
/// `home` would otherwise stop on the trust dialog, and nil for every other launch. Claude homes
/// only, and the siblings are the snapshot's fleet (`claudeSeedingHomes`, MCPAuthSync.swift), never
/// a directory scan, for the reason that function gives.
func firstLaunchTrustVoucher(provider: Provider, cwd: String, home: String) -> String? {
    guard provider.id == "claude" else { return nil }
    let siblings = claudeSeedingHomes(excluding: home).map { URL(fileURLWithPath: $0) }
    guard !siblings.isEmpty else { return nil }
    return folderTrustVoucher(forDirectory: cwd, target: URL(fileURLWithPath: home),
                              siblings: siblings)?.path
}

/// The same act for a launch that EXECS the provider instead of supervising it (`launchProvider`,
/// MCPAuthSync.swift). There is no relaunch on that path, so a sibling's answer is the only case it
/// seeds, and the exec keeps this pid, so the audit line names the `claude` that is about to run.
func seedSiblingVouchedTrust(provider: Provider, args: [String], home: String) {
    let cwd = FileManager.default.currentDirectoryPath
    guard let voucher = firstLaunchTrustVoucher(provider: provider, cwd: cwd, home: home),
          seedFolderTrust(forDirectory: cwd, inConfigDir: URL(fileURLWithPath: home))
    else { return }
    appendHandoffLine(
        trustSeedLine(sessionID: typedResumeValue(args),
                      pid: String(getpid()), vouchedBy: voucher, home: home, cwd: cwd),
        to: handoffLog)
}
