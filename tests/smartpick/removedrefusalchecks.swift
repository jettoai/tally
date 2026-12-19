import Foundation

// The launch's last look (revocationRefusalBeforeExec) against a snapshot the app published BEFORE a
// removal finished, with the real ledger (Rust) and the real reader wired: a removal the app has
// announced (`removing`) and then carried out must still stop the launch, and the removed account
// must not be listed. Expected answers come from the removal's definition, not from the reader.

func runRemovedRefusalChecks() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("removedrefusal-\(UUID().uuidString)")
    let fm = FileManager.default
    try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    let realLedger = RemovedHomes.file, realHook = snapshotRemovedEntries
    defer { RemovedHomes.file = realLedger; snapshotRemovedEntries = realHook; try? fm.removeItem(at: root) }
    wireRemovedHomesCheck()
    let weekly = UsageMetric(id: "weekly", kind: .weeklyAll, label: "Weekly", modelName: nil,
                             usedPercent: 10, severity: .normal, resetsAt: inHours(100), isActive: true)
    let id = "claude:.claude6"
    let usage = AccountUsage(id: id, providerID: "claude", accountLabel: "Six", metrics: [weekly], refreshedAt: now)
    let claude = providers[0]

    /// A fresh home folder, its scratch ledger and the snapshot the app wrote (a row or not, withdrawal `reason`).
    func scene(_ name: String, row: Bool, reason: String?) -> (home: String, snapshot: URL) {
        let home = root.appendingPathComponent("\(name)/.claude6").path
        try! fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        RemovedHomes.file = root.appendingPathComponent("\(name)/removed-homes.json").path
        let withdrawn = reason.map { [UsageSnapshot.Withdrawn(id: id, provider: "claude", label: "Six", home: home, reason: $0)] } ?? []
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let url = root.appendingPathComponent("\(name)/snapshot.json")
        try! encoder.encode(UsageSnapshot.make(accounts: row ? [usage] : [], launchHomes: row ? [id: home] : [:],
                                               withdrawn: withdrawn, revision: 7, now: now)).write(to: url)
        return (home, url)
    }
    func chosen(_ home: String) -> Snapshot.Account {
        Snapshot.Account(id: id, provider: "claude", label: "Six", launchHome: home, isStale: false)
    }
    func lastLook(_ home: String, _ url: URL) -> String? {
        revocationRefusalBeforeExec(claude, account: chosen(home), read: { readSnapshot(url: url) },
                                    stateRevision: { 7 }, policy: { _ in LaunchPolicy() }, pause: {})
    }
    /// The removal as it happens: written down while the folder stands, then the folder leaves.
    func remove(_ home: String, moveAway: Bool) {
        _ = removedHomesRecord(file: RemovedHomes.file, providerId: "claude", home: home, nowMs: 1)
        if moveAway { try! fm.moveItem(atPath: home, toPath: home + "-trashed") }
    }

    // R1: chosen, then the app announced `removing` and moved the folder: the last look refuses.
    let r1 = scene("r1", row: true, reason: "removing")
    check("R1 premise: announced but not yet recorded, the launch is refused", lastLook(r1.home, r1.snapshot)?.contains("being removed") == true)
    remove(r1.home, moveAway: true)
    check("R1 the folder moved and the ledger has it: the last look still refuses",
          lastLook(r1.home, r1.snapshot)?.contains("being removed") == true)
    guard case .loaded(let r1Read, _) = readSnapshot(url: r1.snapshot) else { fatalError("r1 unreadable") }
    check("R1 and the removed account is not listed", r1Read.accounts.isEmpty)

    // R2: the Trash refused, the original folder stands: the withdrawal works as it always did, the row stays.
    let r2 = scene("r2", row: true, reason: "removing")
    remove(r2.home, moveAway: false)
    guard case .loaded(let r2Read, _) = readSnapshot(url: r2.snapshot) else { fatalError("r2 unreadable") }
    check("R2 folder still there: refused by the withdrawal, row kept (unlaunchable), reason unchanged",
          lastLook(r2.home, r2.snapshot)?.contains("being removed") == true && r2Read.accounts.count == 1)

    // R3: after the app rewrote the snapshot (no row, no withdrawal): nothing to pick, nothing to name.
    let r3 = scene("r3", row: false, reason: nil)
    remove(r3.home, moveAway: true)
    guard case .loaded(let r3Read, _) = readSnapshot(url: r3.snapshot) else { fatalError("r3 unreadable") }
    check("R3 a rewritten snapshot lists nothing and nothing can be picked or named",
          r3Read.accounts.isEmpty && launchPick(providerID: "claude", in: r3Read, primaryModel: nil, quarantined: [], now: now) == nil
              && accountMatching("claude6", provider: "claude", in: r3Read) == .none)

    // R4: a typed name against the old snapshot: refused as being removed, not launched, not "no such account".
    let r4 = scene("r4", row: true, reason: "removing")
    remove(r4.home, moveAway: true)
    guard case .loaded(let r4Read, _) = readSnapshot(url: r4.snapshot) else { fatalError("r4 unreadable") }
    if case .refused(_, let reason) = accountResolving("Six", provider: "claude", in: r4Read) {
        check("R4 --account of a removed account is refused as being removed", reason == .removing)
    } else { check("R4 --account of a removed account is refused as being removed", false) }

    // R5: the signed-out row (no launch home, its home only on the withdrawal) is not listed, and the
    // withdrawal, now a removal, refuses a launch on that home.
    let r5 = scene("r5", row: false, reason: "signedOut")
    remove(r5.home, moveAway: true)
    guard case .loaded(let r5Read, _) = readSnapshot(url: r5.snapshot) else { fatalError("r5 unreadable") }
    check("R5 the dormant account is not listed, and its home is refused as removed",
          r5Read.accounts.isEmpty && withdrawnHomeRefusal(r5.home, in: r5Read)?.contains("being removed") == true)

    // R6: no ledger file: nothing is filtered, nothing is rewritten.
    let r6 = scene("r6", row: true, reason: "signedOut")
    guard case .loaded(let r6Read, _) = readSnapshot(url: r6.snapshot) else { fatalError("r6 unreadable") }
    check("R6 a missing ledger removes nobody and rewrites no reason",
          r6Read.accounts.count == 1 && r6Read.withdrawn?.first?.reason == "signedOut")
}
