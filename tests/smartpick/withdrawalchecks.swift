import Foundation

// What the CLI does with the app's published withdrawals (Snapshot.withdrawn, TallyCLI/AccountRevocation.swift).
// The writer side is the app's real `UsageSnapshot.make` and encoder, written to a file of its own;
// the reader is the CLI's own `readSnapshot`. The expected answers come from the spec (a disabled pin
// reports disabled, a plan-less pin reports noSubscription, a nickname equal to another folder is two
// candidates), never from the code under test.

func runWithdrawalChecks() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("withdrawal-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let weekly = UsageMetric(id: "weekly", kind: .weeklyAll, label: "Weekly", modelName: nil,
                             usedPercent: 10, severity: .normal, resetsAt: inHours(100), isActive: true)
    func usage(_ id: String, noSubscription: Bool = false) -> AccountUsage {
        var u = AccountUsage(id: id, providerID: "claude", accountLabel: id, metrics: noSubscription ? [] : [weekly],
                             refreshedAt: now)
        u.noSubscription = noSubscription
        return u
    }
    func gone(_ id: String, _ reason: String, label: String? = nil) -> UsageSnapshot.Withdrawn {
        UsageSnapshot.Withdrawn(id: id, provider: "claude", label: label ?? id,
                                home: "/h/\(id.split(separator: ":").last!)", reason: reason)
    }
    /// What the app writes (same encoder as `UsageSnapshot.write`), read back by the CLI's reader.
    func onDisk(_ rows: [AccountUsage], homes: [String: String], withdrawn: [UsageSnapshot.Withdrawn],
                revision: UInt64? = 7, as name: String) -> Snapshot {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try! encoder.encode(UsageSnapshot.make(accounts: rows, launchHomes: homes,
                                                          withdrawn: withdrawn, revision: revision, now: now))
        let url = root.appendingPathComponent("\(name).json")
        try! data.write(to: url)
        guard case .loaded(let snapshot, _) = readSnapshot(url: url) else { fatalError("snapshot unreadable") }
        return snapshot
    }
    func pin(_ id: String, home: String) -> LaunchPolicy {
        LaunchPolicy(mode: "manual", pinnedAccountID: id, pinnedHome: home)
    }
    func reason(_ r: AccountResolved) -> FfiEligibility? {
        if case .refused(_, let why) = r { return why }
        return nil
    }

    // W1 DISABLED PIN, THE ROW ABSENT: the snapshot has no row for the disabled account (the app took it
    // out), the policy file still carries the old pinnedHome. The old reader fell back to that home.
    let w1 = onDisk([usage("claude:.claude")], homes: ["claude:.claude": "/h/.claude"],
                    withdrawn: [gone("claude:.claude2", "disabled")], as: "w1")
    let w1Pin = pin("claude:.claude2", home: "/h/.claude2")
    check("W1 premise: no row for the disabled account is in the snapshot",
          !w1.accounts.contains { $0.id == "claude:.claude2" })
    check("W1 a pin on a disabled account with no row has no launch home (the policy's own home is not a way in)",
          pinnedLaunchHome(w1, policy: w1Pin) == nil)
    check("W1 …and the reason is disabled, not 'not found'", pinnedIneligibility(w1, policy: w1Pin) == .disabled)
    check("W1 …`--account` on it says disabled", reason(accountResolving(".claude2", provider: "claude", in: w1)) == .disabled)
    // The same pin, one condition apart: the account is no longer withdrawn (switched back on).
    let w1On = onDisk([usage("claude:.claude")], homes: ["claude:.claude": "/h/.claude"], withdrawn: [], as: "w1-on")
    check("W1 counter: switched back on, the same pin and the same absent row launch the policy's home again",
          pinnedLaunchHome(w1On, policy: w1Pin) == "/h/.claude2" && pinnedIneligibility(w1On, policy: w1Pin) == nil)

    // W2 NO SUBSCRIPTION, MANUAL PIN: the row is listed with no launch home because there is no plan.
    let w2 = onDisk([usage("claude:.claude3", noSubscription: true)], homes: ["claude:.claude3": "/h/.claude3"],
                    withdrawn: [gone("claude:.claude3", "noSubscription")], as: "w2")
    let w2Pin = pin("claude:.claude3", home: "/h/.claude3")
    check("W2 a pin on a plan-less account reports noSubscription, not signed out",
          pinnedIneligibility(w2, policy: w2Pin) == .noSubscription)
    check("W2 …and the pinned home is not executable", pinnedLaunchHome(w2, policy: w2Pin) == nil)
    check("W2 …the notice says the plan, not the login",
          pinnedIneligibleNotice(.noSubscription).contains("no subscription")
              && !pinnedIneligibleNotice(.noSubscription).contains("signed out"))
    // Without the published withdrawal an older app's row (launchHome nil, noSubscription true) still reads as no plan.
    let w2Old = onDisk([usage("claude:.claude3", noSubscription: true)], homes: [:], withdrawn: [], revision: nil, as: "w2-old")
    check("W2 an older app's plan-less row still resolves to noSubscription",
          pinnedIneligibility(w2Old, policy: w2Pin) == .noSubscription)

    // W3 REMOVING THE LAST ROW: nothing is listed, the removal is named, the pin has a home on disk.
    let w3 = onDisk([], homes: [:], withdrawn: [gone("claude:.claude", "removing")], as: "w3")
    check("W3 the last account is being removed: the pin and `--account` both refuse it as removing",
          pinnedIneligibility(w3, policy: pin("claude:.claude", home: "/h/.claude")) == .removing
              && reason(accountResolving("Claude", provider: "claude", in: w3)) == nil
              && reason(accountResolving(".claude", provider: "claude", in: w3)) == .removing)
    check("W3 …no launch home survives", pinnedLaunchHome(w3, policy: pin("claude:.claude", home: "/h/.claude")) == nil)
    check("W3 Undo (the withdrawal is gone, the row is back) launches it again",
          pinnedLaunchHome(onDisk([usage("claude:.claude")], homes: ["claude:.claude": "/h/.claude"], withdrawn: [], as: "w3-undo"),
                           policy: pin("claude:.claude", home: "/h/.claude")) == "/h/.claude")

    // W4 A NICKNAME EQUAL TO ANOTHER ACCOUNT'S FOLDER: A (disabled) is nicknamed ".claude3", B lives in ".claude3".
    let w4 = onDisk([usage("claude:.claude3")], homes: ["claude:.claude3": "/h/.claude3"],
                    withdrawn: [gone("claude:.claude2", "disabled", label: ".claude3")], as: "w4")
    if case .several(let both) = accountResolving(".claude3", provider: "claude", in: w4) {
        check("W4 an exact hit on both a disabled nickname and another folder lists both and refuses",
              both.map(\.id).sorted() == ["claude:.claude2", "claude:.claude3"])
    } else {
        check("W4 an exact hit on both a disabled nickname and another folder lists both and refuses", false)
    }
    check("W4 …the matcher the other commands use does not pick B", accountMatching(".claude3", provider: "claude", in: w4) != .one(w4.accounts[0]))
    check("W4 counter: a unique exact hit that cannot launch answers with ITS reason",
          reason(accountResolving(".claude2", provider: "claude", in: w4)) == .disabled
              && accountResolving("claude3", provider: "claude", in: w4).isOne)

    // W5 SIGNED OUT THEN SWITCHED OFF: the app publishes one reason, and it is disabled.
    let w5 = onDisk([usage("claude:.claude4")], homes: [:], withdrawn: [gone("claude:.claude4", "disabled")], as: "w5")
    check("W5 signed out and switched off reads disabled", pinnedIneligibility(w5, policy: pin("claude:.claude4", home: "/h/.claude4")) == .disabled)

    // W6 A STALE ROW BESIDE ITS WITHDRAWAL never launches: the reader drops the home of a withdrawn row.
    let w6 = onDisk([usage("claude:.claude5")], homes: ["claude:.claude5": "/h/.claude5"],
                    withdrawn: [gone("claude:.claude5", "disabled")], as: "w6")
    check("W6 a row the app also lists as withdrawn has no launch home and is not picked",
          w6.accounts[0].launchHome == nil
              && launchPick(providerID: "claude", in: w6, primaryModel: nil, quarantined: [], now: now) == nil)
    check("W6 an explicit path or default home on a withdrawn account is refused by home",
          withdrawnHomeRefusal("/h/.claude5/", in: w6)?.contains("switched off") == true
              && withdrawnHomeRefusal("/h/.claude9", in: w6) == nil)

    // W7 THE LAST LOOK BEFORE THE EXEC. The account chosen is `claude:.claude6`.
    let chosen = Snapshot.Account(id: "claude:.claude6", provider: "claude", label: "Six",
                                  launchHome: "/h/.claude6", isStale: false)
    let claude = providers[0]
    let fine = onDisk([usage("claude:.claude6")], homes: ["claude:.claude6": "/h/.claude6"], withdrawn: [], as: "w7-fine")
    let revoked = onDisk([], homes: [:], withdrawn: [gone("claude:.claude6", "disabled")], as: "w7-revoked")
    func last(_ snapshots: [Snapshot], state: [UInt64?], pinned: Bool = false) -> String? {
        var n = 0
        return revocationRefusalBeforeExec(
            claude, account: chosen,
            read: { defer { n += 1 }; return .loaded(snapshots[min(n, snapshots.count - 1)], stale: nil) },
            stateRevision: { state[min(n - 1, state.count - 1)] },
            policy: { _ in pinned ? pin("claude:.claude6", home: "/h/.claude6") : LaunchPolicy() },
            pause: {})
    }
    check("W7 premise: nothing withdrawn, revisions agree: the launch goes on", last([fine], state: [7]) == nil)
    check("W7 the app withdrew it after the decision: refused, and the reason is named",
          last([revoked], state: [7])?.contains("switched off") == true)
    check("W7 the first read caught the files between the app's two writes (7 vs 8), the second agrees and the withdrawal shows",
          last([fine, revoked], state: [8, 7])?.contains("switched off") == true)
    check("W7 revisions still apart after every re-read and the policy pins this account: refused as unconfirmed",
          last([fine], state: [8], pinned: true)?.contains("cannot be confirmed") == true)
    check("W7 …but another account is not held up by the disagreement", last([fine], state: [8], pinned: false) == nil)
    check("W7 a file from an app without revisions agrees with anything", last([fine], state: [nil]) == nil)

    // W8 THE WRITER'S REPORT: a failed write never counts as synced; only both files at the revision do.
    let before = AccountRevision.current
    let next = AccountRevision.bump()
    check("W8 a new revision is not synced before anything is written", next > before && !AccountRevision.isSynced(next))
    AccountRevision.noteWritten(.snapshot, revision: next, ok: true)
    AccountRevision.noteWritten(.state, revision: next, ok: false)
    check("W8 the snapshot landed, the policy write failed: not synced", !AccountRevision.isSynced(next))
    AccountRevision.noteWritten(.state, revision: next, ok: true)
    check("W8 both files landed at that revision: synced", AccountRevision.isSynced(next))

    // W9 A PATH IS ONLY CLOSED BY A REMOVAL OR A SWITCH-OFF: the default home of a signed-out account is
    // where the person signs in again, and so is an exported config dir.
    func asking(_ reason: String) -> Snapshot {
        onDisk([], homes: [:], withdrawn: [gone("claude:.claude8", reason)], as: "w9-\(reason)")
    }
    for (reason, closes) in [("removing", true), ("disabled", true), ("signedOut", false), ("noSubscription", false)] {
        check("W9 a launch on the home of an account that is \(reason) \(closes ? "is refused" : "goes on to sign in")",
              (withdrawnHomeRefusal("/h/.claude8", in: asking(reason)) != nil) == closes)
    }
    func beforeExec(_ reason: String, path: Bool) -> String? {
        let s = asking(reason)
        let account = Snapshot.Account(id: "claude:.claude8", provider: "claude", label: "Eight",
                                       launchHome: "/h/.claude8", isStale: false)
        return revocationRefusalBeforeExec(claude, account: account, read: { .loaded(s, stale: nil) },
                                           stateRevision: { 7 }, policy: { _ in LaunchPolicy() },
                                           pause: {}, pathRoute: path)
    }
    check("W9 the last look lets a path launch on a signed-out or plan-less home through",
          beforeExec("signedOut", path: true) == nil && beforeExec("noSubscription", path: true) == nil)
    check("W9 …but a pin or a name (not a path) on the same home is still stopped there",
          beforeExec("signedOut", path: false) != nil && beforeExec("noSubscription", path: false) != nil)
    check("W9 …and a path launch on a removed or switched-off home is stopped there too",
          beforeExec("removing", path: true) != nil && beforeExec("disabled", path: true) != nil)

    // W10 A RESTART THAT CHANGES NO SETTING. Process 1 left both files at the same number with a pin
    // in the policy; process 2 starts later (its clock is past that number), refreshes once and the CLI
    // must still launch the pin. Numbers are literals from a real run (snapshot 1797302490204, a later
    // clock 1797302490262); the old start-from-the-clock gave the refreshed snapshot the clock and
    // the policy file kept 1797302490204, so the pinned account was refused as unconfirmed.
    let launched: UInt64 = 1_797_302_490_204
    let laterClock: UInt64 = 1_797_302_490_262
    let restart = root.appendingPathComponent("restart")
    try? FileManager.default.createDirectory(at: restart, withIntermediateDirectories: true)
    func writeFiles(snapshot: UInt64, state: UInt64) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try! encoder.encode(UsageSnapshot.make(accounts: [usage("claude:.claude6")], launchHomes: ["claude:.claude6": "/h/.claude6"],
                                               withdrawn: [], revision: snapshot, now: now))
            .write(to: restart.appendingPathComponent("snapshot.json"))
        try! Data("{\"revision\": \(state)}".utf8).write(to: restart.appendingPathComponent("state.json"))
    }
    func relaunchAndRefresh() -> (seed: UInt64, refusal: String?) {
        let seed = AccountRevision.initialValue(in: restart, clockMs: laterClock)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let refreshed = try! encoder.encode(UsageSnapshot.make(accounts: [usage("claude:.claude6")],
            launchHomes: ["claude:.claude6": "/h/.claude6"], withdrawn: [], revision: seed, now: now))
        let url = restart.appendingPathComponent("refreshed.json")
        try! refreshed.write(to: url)
        let account = Snapshot.Account(id: "claude:.claude6", provider: "claude", label: "Six",
                                       launchHome: "/h/.claude6", isStale: false)
        let refusal = revocationRefusalBeforeExec(
            providers[0], account: account, read: { readSnapshot(url: url) },
            stateRevision: { launchStateRevision(url: restart.appendingPathComponent("state.json")) },
            policy: { _ in pin("claude:.claude6", home: "/h/.claude6") }, pause: {})
        return (seed, refusal)
    }
    writeFiles(snapshot: launched, state: launched)
    let same = relaunchAndRefresh()
    check("W10 a restart continues from the number on disk, not the clock", same.seed == launched)
    check("W10 …so the pinned healthy account is still launched after the refresh", same.refusal == nil)
    // The last run died between its writes: the policy file is a number behind the snapshot.
    writeFiles(snapshot: launched, state: launched - 5)
    let behind = relaunchAndRefresh()
    check("W10 a policy file a number behind: the start is the larger number", behind.seed == launched)
    check("W10 …and the app writes the policy file once to catch it up",
          accountStateNeedsCatchUp(state: launched - 5, seed: behind.seed))
    writeFiles(snapshot: launched, state: behind.seed)
    check("W10 …after which the same refresh launches the pin", relaunchAndRefresh().refusal == nil)
    check("W10 …and a file that is not behind is not rewritten, nor one from an older writer",
          !accountStateNeedsCatchUp(state: launched, seed: launched) && !accountStateNeedsCatchUp(state: nil, seed: launched))
    try? FileManager.default.removeItem(at: restart.appendingPathComponent("snapshot.json"))
    try? FileManager.default.removeItem(at: restart.appendingPathComponent("state.json"))
    check("W10 neither file has a number: the clock", AccountRevision.initialValue(in: restart, clockMs: laterClock) == laterClock)

    // W11 TWO ACCOUNTS ON ONE FOLDER (`~/.claude` is a link to `~/.claude2`, both signed in).
    func shared(_ rows: [AccountUsage], withdrawn: [UsageSnapshot.Withdrawn], as name: String) -> Snapshot {
        onDisk(rows, homes: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, "/h/.claude2") }), withdrawn: withdrawn, as: name)
    }
    func away(_ id: String, _ reason: String, label: String) -> UsageSnapshot.Withdrawn {
        UsageSnapshot.Withdrawn(id: id, provider: "claude", label: label, home: "/h/.claude2", reason: reason)
    }
    let healthy = shared([usage("claude:.claude")], withdrawn: [away("claude:.claude2", "disabled", label: "Claude 2")], as: "w11-healthy")
    check("W11 the open account keeps its launch home when the duplicate on its folder is switched off",
          healthy.accounts.first { $0.id == "claude:.claude" }?.launchHome == "/h/.claude2")
    check("W11 …a path on that folder goes through", withdrawnHomeRefusal("/h/.claude2", in: healthy) == nil)
    let openAccount = Snapshot.Account(id: "claude:.claude", provider: "claude", label: "Claude",
                                       launchHome: "/h/.claude2", isStale: false)
    func lastLook(_ s: Snapshot, _ account: Snapshot.Account, path: Bool) -> String? {
        revocationRefusalBeforeExec(providers[0], account: account, read: { .loaded(s, stale: nil) },
                                    stateRevision: { 7 }, policy: { _ in LaunchPolicy() }, pause: {}, pathRoute: path)
    }
    check("W11 …and so does the last look before the exec, by name or by path",
          lastLook(healthy, openAccount, path: false) == nil && lastLook(healthy, openAccount, path: true) == nil)
    check("W11 …while the switched-off one is still named by its id",
          reason(accountResolving("Claude 2", provider: "claude", in: healthy)) == .disabled)
    let noSubFirst = shared([], withdrawn: [away("claude:.claude", "noSubscription", label: "Claude"),
                                           away("claude:.claude2", "disabled", label: "Claude 2")], as: "w11-nosub")
    check("W11 nothing open there: a path is refused for the strongest reason, named by the account that has it",
          withdrawnHomeRefusal("/h/.claude2", in: noSubFirst) == "Claude 2 is switched off in Tally - turn it back on in Settings")
    let byId = Snapshot.Account(id: "claude:.claude2", provider: "claude", label: "Claude 2",
                                launchHome: "/h/.claude2", isStale: false)
    check("W11 …and the account asked for by id gets its own reason, not the plan-less sibling listed first",
          lastLook(noSubFirst, byId, path: false)?.contains("switched off") == true)

    let noSubAccount = Snapshot.Account(id: "claude:.claude", provider: "claude", label: "Claude",
                                        launchHome: "/h/.claude2", isStale: false)
    check("W11 …and the plan-less account asked for by id keeps its own reason even though its sibling is switched off",
          lastLook(noSubFirst, noSubAccount, path: false)?.contains("no subscription") == true)
    let beingRemoved = shared([usage("claude:.claude")], withdrawn: [away("claude:.claude2", "removing", label: "Claude 2")],
                              as: "w11-removing")
    check("W11 a folder whose other account is being removed is refused at the last look, naming that account, even by name or by path",
          lastLook(beingRemoved, openAccount, path: false) == "Claude 2 is being removed in Tally"
              && lastLook(beingRemoved, openAccount, path: true) == "Claude 2 is being removed in Tally")

    // W12 THE SAME NAME IN TWO UNICODE SPELLINGS. macOS hands a folder name back decomposed while the
    // person types it composed, and the other way round. Expected answers are the spec: it is one name.
    let composed = "claude:Caf\u{e9}", decomposed = "claude:Cafe\u{301}"
    let spelled = onDisk([usage(composed), usage("\(decomposed) \u{e9}quipe")],
                         homes: [composed: "/h/a", "\(decomposed) \u{e9}quipe": "/h/b"], withdrawn: [], as: "w12")
    func pickedID(_ r: AccountResolved) -> String? { if case .one(let a) = r { return a.id }; return nil }
    check("W12 a composed name typed decomposed selects its own account, not the longer sibling",
          pickedID(accountResolving(decomposed, provider: "claude", in: spelled)) == composed)
    check("W12 …and a decomposed name typed composed selects its own",
          pickedID(accountResolving("claude:Cafe\u{301} \u{e9}quipe".replacingOccurrences(of: "\u{e9}", with: "e\u{301}"),
                                    provider: "claude", in: spelled)) == "\(decomposed) \u{e9}quipe")
    let folder = onDisk([usage("claude:.a"), usage("claude:.b")],
                        homes: ["claude:.a": "/h/.claude-\u{1112}\u{1161}\u{11ab}", "claude:.b": "/h/.claude-x"], withdrawn: [], as: "w12-dir")
    check("W12 a folder macOS returns decomposed, typed composed (whole name and fragment)",
          pickedID(accountResolving(".claude-\u{d55c}", provider: "claude", in: folder)) == "claude:.a"
              && pickedID(accountResolving("\u{d55c}", provider: "claude", in: folder)) == "claude:.a")

    try? FileManager.default.removeItem(at: root)
}

private extension AccountResolved {
    var isOne: Bool { if case .one = self { return true } else { return false } }
}
