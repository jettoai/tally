import Foundation

/// Removing an account is accepted at once and carried out ten seconds later (PendingRemovalStore).
/// The state machine is Rust's, driven here through the real UniFFI bridge with hand-written times;
/// the stores and views do not compile into this harness, so what is read as text is that each path
/// that could put the account back before the deadline really asks `isRemovalPending`.
func runPendingRemovalChecks() {
    var failed = 0
    func check(_ name: String, _ condition: Bool) {
        if condition { print("PASS \(name)") } else { failed += 1; print("FAIL \(name)") }
    }
    func source(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
    let id = "claude:.claude2"

    // The bridge: accept, hidden, undo inside the window, deadline, a late undo, failure and success.
    let engine = FfiPendingRemovals()
    let ticket = engine.accept(accountId: id, nowMs: 1_000, windowMs: 10_000)
    check("pressing remove is accepted and the account is hidden at once", ticket != nil && engine.isHidden(accountId: id))
    check("a second press on the same account starts no second clock",
          engine.accept(accountId: id, nowMs: 1_500, windowMs: 10_000) == nil)
    check("Undo inside the window gives the row back and nothing is ever due",
          engine.undo(ticket: ticket!, nowMs: 10_999) && !engine.isHidden(accountId: id)
              && engine.due(nowMs: 99_999).isEmpty)
    let second = engine.accept(accountId: id, nowMs: 0, windowMs: 10_000)!
    check("nothing runs before the deadline", engine.due(nowMs: 9_999).isEmpty && engine.isHidden(accountId: id))
    check("at the deadline the removal wins over a late Undo",
          !engine.undo(ticket: second, nowMs: 10_000) && engine.due(nowMs: 10_000) == [second])
    check("the account stays hidden while the folder moves, and cannot be undone then",
          engine.isHidden(accountId: id) && !engine.undo(ticket: second, nowMs: 10_001))
    check("a Trash that refused or finished releases the hold, and says so once",
          engine.finish(ticket: second) == id && !engine.isHidden(accountId: id)
              && engine.finish(ticket: second) == nil)
    let a = engine.accept(accountId: "claude:.claude3", nowMs: 0, windowMs: 10_000)!
    let b = engine.accept(accountId: "codex:.codex2", nowMs: 4_000, windowMs: 10_000)!
    check("two removals keep their own clocks",
          engine.due(nowMs: 10_000) == [a] && engine.undo(ticket: b, nowMs: 10_001))
    let c = engine.accept(accountId: "claude:.claude4", nowMs: 0, windowMs: 10_000)!
    check("quitting carries out what is still waiting", engine.flush() == [c])

    // The paths that could resurrect it inside the ten seconds.
    let store = source("Tally/Stores/UsageStore.swift")
    let hold = source("Tally/Stores/UsageStore+PendingRemoval.swift")
    let homes = source("Tally/Stores/UsageStore+LaunchHomes.swift")
    let policy = source("Tally/Stores/LaunchPolicyStore.swift")
    let settings = source("Tally/Stores/SettingsStore.swift")
    let appDelegate = source("Tally/App/AppDelegate.swift")
    let action = source("Tally/Views/RemoveAccountAction.swift")
    let pending = source("Tally/Stores/PendingRemovalStore.swift")
    check("every source is readable from this suite",
          ![store, hold, homes, policy, action, pending].contains { $0.isEmpty })
    check("a watcher or round discovery cannot list it again",
          store.contains("let accounts = withoutPendingRemovals(accounts)")
              && store.contains("withoutPendingRemovals(KnownAccountsStore.shared.reconcile(discovered: found).all)"))
    check("a round's commit and a landing probe cannot show it again",
          store.contains("SettingsStore.shared.isAccountEnabled($0.id) && !isRemovalPending($0.id) }")
              && store.contains("!removals.removedIDs(inRound: round).contains(usage.id), !isRemovalPending(usage.id),")
              && store.contains("accepts($0.id, startedUnder: startedUnder) && !isRemovalPending($0.id) }"))
    check("a launch-home capture cannot hand the CLI its home", homes.contains("&& !self.isRemovalPending($0.id)"))
    check("the hold leaves the rows, the lists, the snapshot inputs and the CLI's file, and keeps the caches",
          ["hideAccounts { $0.id == accountID }", "discoveredAccounts.removeAll { $0.id == accountID }",
           "lastPublishedAccounts.removeAll { $0.id == accountID }", "lastLaunchHomes[accountID] = nil",
           "republishSnapshot()"].allSatisfy { hold.contains($0) }
              && !hold.contains("lastGood[") && !hold.contains("removals."))
    check("the pin is out of what the CLI reads while its account is leaving, and the stored pin is untouched",
          policy.contains("&& !accountIsLeaving(accountID)")
              && pending.contains("LaunchPolicyStore.shared.accountIsLeaving = ")
              && policy.contains("StateFile(launch: publishedPolicies(), artifactAccount")
              && !policy.contains("policies = publishedPolicies"))
    check("the pin of a switched-off account is wired into the policy file before the app starts anything",
          !policy.contains("SettingsStore")
              && settings.contains("LaunchPolicyStore.shared.accountIsSwitchedOff = ")
              && appDelegate.contains("_ = SettingsStore.shared")
              && appDelegate.contains("showIfNeeded() { return }")
              && appDelegate.range(of: "_ = SettingsStore.shared")!.lowerBound
                  < appDelegate.range(of: "UsageStore.shared.start()")!.lowerBound)
    check("the removal is written down before the folder moves, a write that failed moves nothing, and a refused Trash takes back only the entry this press added",
          action.range(of: "let recorded = RemovedHomes.record(").flatMap { rec in action.range(of: "guard trashAccountHome(at: home)")
              .map { rec.lowerBound < $0.lowerBound } } == true
              && action.contains("guard recorded != .failed else { return false }")
              && action.contains("if recorded == .new { RemovedHomes.unrecord(providerID: providerID, home: home) }"))
    check("Undo and the hold touch no setting, no pin and no remembered account",
          !pending.contains("SettingsStore") && !pending.contains("KnownAccountsStore")
              && !pending.contains(".forget(") && !pending.contains("forgetAccount"))
    check("pressing remove asks nothing and brings no window forward",
          !action.contains("CentredAlert") && !action.contains("NSApp") && !pending.contains("CentredAlert")
              && !pending.contains("NSApp") && action.contains("PendingRemovalStore.shared.remove("))
    check("only the deadline's act touches the folder, in the order the old confirm used",
          action.contains("trashAccountHome(at: home)") && !pending.contains("trashAccountHome"))
    let bars = source("Tally/Views/RemovalUndoBars.swift")
    let executeBody = pending.components(separatedBy: "private func execute(").last ?? ""
    let undoBody = (pending.components(separatedBy: "func undo(").last ?? "").components(separatedBy: "var heldAccounts").first ?? ""
    check("a folder that really moved turns its own bar into the done line, only on the moved branch",
          executeBody.range(of: "bars[at].moved = true").flatMap { set in
              executeBody.range(of: "if moved {").map { $0.lowerBound < set.lowerBound } } == true
              && !executeBody.components(separatedBy: "} else {").last!.contains(".moved = true"))
    check("the done line clears itself after five seconds and has no Undo",
          pending.contains("static let movedBarSeconds: TimeInterval = 5")
              && executeBody.contains("Task.sleep(for: .seconds(Self.movedBarSeconds))")
              && bars.contains("if !bar.failed && !bar.moved {") && bars.contains("L(\"Config folder moved to the Trash\")"))
    check("Undo and a failed move never produce the done line, and closing it only clears the bar",
          !undoBody.contains(".moved") && pending.contains("bar.failed || bar.moved"))

    // The timing line for a removal: click at acceptance, the rows out of the store, nothing else.
    final class Lines: @unchecked Sendable { var all: [String] = [] }
    let lines = Lines()
    let trace = AccountOperationTrace(provider: .claude, kind: .remove, id: "0a1b2c3d", emit: { lines.all.append($0) })
    trace.mark(.click); trace.mark(.rowLanded)
    check("a removal logs one anonymous click line and one store-landed line",
          lines.all.count == 2 && lines.all[0].hasPrefix("account_operation id=0a1b2c3d provider=claude op=remove stage=click ms=")
              && lines.all[1].contains("op=remove stage=row_landed") && lines.all[1].hasSuffix("basis=store"))

    if failed > 0 { print("\(failed) FAILURES"); exit(1) }
}
