import Foundation
import os

/// The host side of the removed-homes ledger (rust/crates/core/src/accounts/removed_homes.rs): the
/// file's place and the shared-state gate. Every rule (how a home is keyed, what a bad file means,
/// which folder a removal was written for, what a removed home does to the account list) is Rust's.
enum RemovedHomes {
    /// Overridable so a test never touches the real `~/.tally`.
    nonisolated(unsafe) static var file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".tally/removed-homes.json").path

    private static let log = Logger(subsystem: "ai.jetto.tally", category: "removed-homes")
    private static let countLock = NSLock()
    nonisolated(unsafe) private static var recordedSoFar: UInt64 = 0

    /// How many removals this launch has written down and not taken back. An account removed
    /// before the launch's first round never shows up as a dropped one (its folder is gone, so
    /// discovery never sees it), yet the snapshot file the CLI reads may still name it.
    static var recordedThisLaunch: UInt64 {
        countLock.lock(); defer { countLock.unlock() }
        return recordedSoFar
    }

    static func isRemoved(providerID: String, home: String) -> Bool {
        removedHomesContains(file: file, providerId: providerID, home: home)
    }

    /// Written like the other shared state: a build nobody installed does not touch `~/.tally`
    /// (`unshipped` is the caller's `BuildVariant.isUnshipped`; the CLI target has no such flag).
    /// `.failed` when nothing was written: the caller must not go on to move the folder. `.new`
    /// is the only answer `unrecord` may later undo.
    static func record(providerID: String, home: String, unshipped: Bool) -> FfiRecorded {
        guard !unshipped else { return .failed }
        let recorded = removedHomesRecord(file: file, providerId: providerID, home: home,
                                          nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
        if recorded != .failed { countLock.lock(); recordedSoFar += 1; countLock.unlock() }
        return recorded
    }

    /// The Trash refused after `record`: the folder is still there, so the entry goes back out.
    /// False when the ledger could not be written: the entry stays, and the folder stays visible
    /// anyway (the ledger only hides a folder that left), so the caller logs it and goes on.
    @discardableResult
    static func unrecord(providerID: String, home: String) -> Bool {
        let taken = removedHomesUnrecord(file: file, providerId: providerID, home: home)
        if !taken { log.error("ledger rollback failed provider=\(providerID, privacy: .public)") }
        if taken { countLock.lock(); recordedSoFar = recordedSoFar > 0 ? recordedSoFar - 1 : 0; countLock.unlock() }
        return taken
    }

    typealias SnapshotItem = (id: String, provider: String, home: String?)

    /// Which rows of a published snapshot name a home the user removed, and which withdrawn entries sit at one (the
    /// rule, including a signed-out row taking its home from its withdrawal, is Rust's).
    static func removedInSnapshot(rows: [SnapshotItem], withdrawn: [SnapshotItem]) -> (rows: Set<Int>, withdrawn: Set<Int>) {
        func entry(_ i: SnapshotItem) -> FfiAccountEntry { FfiAccountEntry(id: i.id, providerId: i.provider, home: i.home) }
        let removed = snapshotRemoved(ledgerFile: file, rows: rows.map(entry), withdrawn: withdrawn.map(entry))
        return (Set(removed.rows.map { Int($0) }), Set(removed.withdrawn.map { Int($0) }))
    }

    /// The slot walk's question for one provider ("did the user remove this home?"): both add
    /// entrances (the app's flow and `tally add`) and the preview they show hand it to the walk.
    static func retiredSlot(providerID: String) -> (URL) -> Bool {
        { isRemoved(providerID: providerID, home: $0.path) }
    }
}
