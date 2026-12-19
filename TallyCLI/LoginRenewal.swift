import Foundation

// WHEN A LOGIN WAS RENEWED, as one fact the supervisor reads (B-4530).
//
// A session's "sign in again" mark (`TranscriptLoginSignals`) used to clear only when the model
// answered a later prompt. Two things renew a login without that: a `/login` typed inside the
// session (Claude Code's `auth_success` notification, written per supervisor pid) and Tally's own
// renewal button (written per account by the app). Both land here, the supervisor reads the later
// of the two every tick, and the board card and the account row then read the same cleared field.
//
// Both targets compile this file: the CLI hook writes the per-pid stamp, the app writes the
// account stamp, the supervisor reads both. Foundation only.

/// The suffix of a supervisor's own stamp, beside its other files in `supervisorStateDir`
/// (listed in `supervisorStateSuffixes` so a dead session's copy is swept).
let loginRenewedSuffix = ".login-renewed"

/// One stamp per account (`~/.tally/login-renewed/<account>`), written by the app when Tally's
/// renewal lands, so a session that never saw `auth_success` clears too.
let loginRenewedAccountDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/login-renewed")

private func writeStamp(_ at: Date, to file: URL) {
    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    try? String(at.timeIntervalSince1970).write(to: file, atomically: true, encoding: .utf8)
}

private func readStamp(_ file: URL) -> Date? {
    guard let text = try? String(contentsOf: file, encoding: .utf8),
          let seconds = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
    return Date(timeIntervalSince1970: seconds)
}

func loginRenewedFile(pid: String, dir: URL = supervisorStateDir) -> URL {
    dir.appendingPathComponent(pid + loginRenewedSuffix)
}

func writeLoginRenewed(pid: String, at: Date, dir: URL = supervisorStateDir) {
    writeStamp(at, to: loginRenewedFile(pid: pid, dir: dir))
}

func readLoginRenewed(pid: String, dir: URL = supervisorStateDir) -> Date? {
    readStamp(loginRenewedFile(pid: pid, dir: dir))
}

/// Percent-encoded, so two account ids can never share a file (`claude:.claude5` has a colon and a
/// dot, and a lossy fold of either would let one account's renewal clear another's sessions).
func accountLoginRenewedFile(_ accountID: String, root: URL = loginRenewedAccountDir) -> URL {
    let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    return root.appendingPathComponent(accountID.addingPercentEncoding(withAllowedCharacters: safe) ?? "_")
}

func writeAccountLoginRenewed(accountID: String, at: Date, root: URL = loginRenewedAccountDir) {
    writeStamp(at, to: accountLoginRenewedFile(accountID, root: root))
}

func readAccountLoginRenewed(accountID: String, root: URL = loginRenewedAccountDir) -> Date? {
    readStamp(accountLoginRenewedFile(accountID, root: root))
}

/// The later of this session's own stamp and its account's, or nil when neither exists.
func loginRenewedAt(pid: String, accountID: String, dir: URL = supervisorStateDir,
                    root: URL = loginRenewedAccountDir) -> Date? {
    [readLoginRenewed(pid: pid, dir: dir), readAccountLoginRenewed(accountID: accountID, root: root)]
        .compactMap { $0 }.max()
}
