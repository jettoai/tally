import Foundation

/// Wires the real login-claim check into `readSnapshot` (Snapshot.swift): the rule and the two
/// fields it reads from the home's state file are Rust's (accounts/login_claim.rs). Kept out of
/// Snapshot.swift so the suites that compile that file alone do not link the Rust core.
func wireLoginClaimCheck() {
    snapshotLoginClaimDisplaced = { home, claim in
        accountLoginClaimDisplaced(
            stateFile: claudeStateFile(forConfigDir: URL(fileURLWithPath: home, isDirectory: true)).path,
            claimUuid: claim.uuid, claimEmail: claim.email)
    }
}
