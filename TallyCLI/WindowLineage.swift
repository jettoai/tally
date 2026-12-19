import Foundation

// WHICH WINDOW THIS WINDOW WAS STARTED FROM. A supervisor started inside another supervised window
// inherits that window's `TALLY_SUPERVISOR_PID` and `TALLY_SUPERVISOR_STARTED_AT` in its OWN environment
// (the child's copy is rewritten, `supervisedChildEnvironment`). Rust decides whether they name a live
// parent window and freezes the first answer (rust/crates/session-send/src/lineage.rs); this only
// hands over the two values and the parent's start time as the kernel reports it now.

/// Called once the window's own send address is published (SessionStateSync.swift); a call after the
/// first answer is frozen reads it back and changes nothing. Returns the parent window's address.
@discardableResult
func claimWindowParent(supervisor: pid_t, dir: URL = supervisorStateDir,
                       environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    guard let start = sendAddressStart(supervisor) else { return nil }
    // The two names are `supervisorPIDEnvKey` and `supervisorStartedAtEnvKey` (HandoffKill.swift), spelled out
    // here so the small test builds that compile this file do not need that one.
    let envPid = environment["TALLY_SUPERVISOR_PID"].flatMap { UInt32($0) }
    return lineageClaimParent(
        stateDir: dir.path, supervisorPid: UInt32(supervisor), owner: start, envPid: envPid,
        envStart: environment["TALLY_SUPERVISOR_STARTED_AT"],
        envPidLiveStart: envPid.flatMap { pid_t(exactly: $0) }.flatMap { sendAddressStart($0) })
}
