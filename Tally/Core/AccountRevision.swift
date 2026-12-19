import Foundation

/// Which write of the app's published account state a file belongs to. The snapshot and the policy
/// file are two files written by two paths, so a reader can hold one from before a change and one
/// from after; both carry this number, and the reader compares them (Rust `revisions_agree`).
///
/// A change that withdraws an account (a switch, a removal's hold or undo) bumps it once and then
/// rewrites both files; every other rewrite carries the current number unchanged. What each writer
/// reports back is what a screen may call "synced": a failed write never advances it.
enum AccountRevision {
    enum File { case snapshot, state }

    private static let lock = NSLock()
    // Continues from the number the two files already carry (Rust `account_revision_seed`), so a
    // restart that changes no setting leaves them equal; the clock only when neither file has one.
    nonisolated(unsafe) private static var value = initialValue(in: UsageSnapshot.directory)
    nonisolated(unsafe) private static var written: [File: UInt64] = [:]

    static var current: UInt64 { lock.withLock { value } }

    /// Where a launch of the app starts counting, from the two files in `directory`.
    static func initialValue(in directory: URL, clockMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)) -> UInt64 {
        struct Header: Decodable { var revision: UInt64? }
        func revision(_ name: String) -> UInt64? {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
            return (try? JSONDecoder().decode(Header.self, from: data))?.revision
        }
        return accountRevisionSeed(snapshot: revision(UsageSnapshot.fileURL.lastPathComponent),
                                   state: revision("state.json"), clockMs: clockMs)
    }

    /// Whether the policy file the app just read is behind the number it holds and must be written once.
    static func stateNeedsCatchUp(_ state: UInt64?) -> Bool {
        accountStateNeedsCatchUp(state: state, seed: current)
    }

    @discardableResult
    static func bump() -> UInt64 { lock.withLock { value += 1; return value } }

    /// A writer finished (or failed) a file stamped `revision`.
    static func noteWritten(_ file: File, revision: UInt64, ok: Bool) {
        guard ok else { return }
        lock.withLock { written[file] = max(written[file] ?? 0, revision) }
    }

    /// Whether BOTH files have landed a write at or past `revision`.
    static func isSynced(_ revision: UInt64) -> Bool {
        lock.withLock { (written[.snapshot] ?? 0) >= revision && (written[.state] ?? 0) >= revision }
    }
}
