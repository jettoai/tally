import Foundation

/// A new account is a success only once the home is on the roster, and its first read is its own.
/// The rules are Rust's (rust/crates/core/src/accounts/adoption.rs, called here through UniFFI); the
/// stores do not compile into this harness, so the second half reads their sources for the wiring.
func runAdoptionChecks() {
    var failed = 0
    func check(_ name: String, _ condition: Bool) {
        if condition { print("PASS \(name)") } else { failed += 1; print("FAIL \(name)") }
    }
    func source(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
    func adopted(_ id: String, _ key: String, signedOut: Bool = false, provider: String = "claude") -> FfiAdoptedAccount {
        FfiAdoptedAccount(id: id, providerId: provider, pathKey: key, signedOut: signedOut)
    }
    func isChecking(_ l: FfiLanding) -> Bool { if case .checking = l { return true } else { return false } }
    func isDuplicate(_ l: FfiLanding) -> Bool { if case .duplicate = l { return true } else { return false } }

    // The CLI returned success but the home is not on the roster: nothing is announced.
    let others = [adopted("claude:.claude", "/h/.claude")]
    check("a login that returned but is not on the roster stays on checking",
          isChecking(accountLanding(providerId: "claude", targetPathKey: "/h/.claude4", roster: others, duplicate: false)))
    // Watcher first or flow first: the same roster answers the same.
    let roster = others + [adopted("claude:.claude4", "/h/.claude4")]
    if case .adopted(let id) = accountLanding(providerId: "claude", targetPathKey: "/h/.claude4",
                                              roster: roster, duplicate: false) {
        check("the target home on the roster is adopted as that account", id == "claude:.claude4")
    } else { check("the target home on the roster is adopted as that account", false) }
    check("a signed-out row for the home, or the same folder under another provider, is not an adoption",
          isChecking(accountLanding(providerId: "claude", targetPathKey: "/h/.claude4",
                                    roster: [adopted("claude:.claude4", "/h/.claude4", signedOut: true)], duplicate: false))
          && isChecking(accountLanding(providerId: "codex", targetPathKey: "/h/.claude4", roster: roster, duplicate: false)))
    check("a duplicate sign-in is a duplicate even when a watcher listed the home first",
          isDuplicate(accountLanding(providerId: "claude", targetPathKey: "/h/.claude4", roster: roster, duplicate: true)))

    let before = [FfiListedAccount(id: "a", signedOut: false), FfiListedAccount(id: "b", signedOut: true)]
    let after = before + [FfiListedAccount(id: "c", signedOut: false), FfiListedAccount(id: "d", signedOut: true)]
    check("only a signed-in account the last pass did not list is a first read",
          accountFirstReads(before: before, after: after) == ["c"])

    // Wiring.
    let add = source("Tally/Stores/AddAccountStore.swift")
    let dup = source("Tally/Stores/AddAccountStore+Duplicate.swift")
    let rows = source("Tally/Stores/UsageStore+AccountRows.swift")
    let known = source("Tally/Stores/KnownAccountsStore.swift")
    check("every source is readable from this suite", ![add, dup, rows, known].contains { $0.isEmpty })
    let land = add.components(separatedBy: "private func land(").dropFirst().first ?? ""
    check("`added` is set in one place, the adopted verdict, never after the login merely returned",
          add.components(separatedBy: "phase = .added(").count == 2
              && land.contains("case .adopted:\n            phase = .added(prepared)")
              && land.contains("case .checking:\n            phase = .pending(")
              && land.contains("Self.adoption(providerID: providerID, dir: prepared.dir, duplicate: reason != nil)"))
    check("the home is released to discovery only for a login that is not a duplicate, before it is adopted",
          land.range(of: "if reason == nil {")
              .flatMap { gate in land.range(of: "AddAccountHold.release(prepared.dir.path)")
                  .flatMap { rel in land.range(of: "await UsageStore.shared.adoptFreshDiscovery()")
                      .map { gate.lowerBound < rel.lowerBound && rel.lowerBound < $0.lowerBound } } } == true)
    check("the roster verdict reads the store's own list with the home resolved on disk",
          dup.contains("accountLanding(") && dup.contains("UsageStore.shared.discoveredAccounts")
              && dup.contains("AddAccountHold.key(dir.path)"))
    check("a home is held from the moment it is prepared, let go when the run fails or the flow resets",
          add.contains("AddAccountHold.hold(prepared.dir.path)")
              && add.contains("AddAccountHold.release(prepared.dir.path)\n                // The home STAYS.")
              && add.contains("if let run { AddAccountHold.release(run.prepared.dir.path) }"))
    check("discovery leaves a held home out before anything lists, reads or clears it",
          known.contains(".filter { !($0.launchHome.map(AddAccountHold.holds) ?? false) }")
              && known.range(of: "AddAccountHold.holds").flatMap { held in known.range(of: "clearPendingMarkers(found)")
                  .map { held.lowerBound < $0.lowerBound } } == true)
    check("a first sighting asks the single-row read, unless the adopting round already landed the row",
          rows.contains("accountFirstReads(before: listed(before), after: listed(after))")
              && rows.contains(".filter { id in !accounts.contains { $0.id == id } }")
              && rows.contains("for account in after where firstSeen.contains(account.id) {"))
    // One row identity for the add in flight and the account it becomes (Rust adoption.rs slots).
    let pid = accountIdForHome(providerId: "claude", homeName: ".claude4")
    let during = accountSettingsSlots(accounts: ["claude:.claude"], pendingId: pid)
    let landed = accountSettingsSlots(accounts: ["claude:.claude", "claude:.claude4"], pendingId: pid)
    check("the add in flight stands last in the list under the id its account will have",
          pid == "claude:.claude4" && during.map(\.id) == ["claude:.claude", pid]
              && during.map(\.pending) == [false, true])
    check("once adopted the account is that same row: same id, no second row, no longer pending",
          landed.map(\.id) == ["claude:.claude", pid] && landed.allSatisfy { !$0.pending })
    check("with no add in flight the list is the accounts alone",
          accountSettingsSlots(accounts: ["claude:.claude"], pendingId: nil).map(\.id) == ["claude:.claude"])
    let pane = source("Tally/Views/SettingsAccountsView.swift")
    check("Settings draws one ForEach over the slots and keeps no second pending block",
          pane.contains("ForEach(accountSlots(id, items), id: \\.id) { slot in")
              && pane.contains("accountSettingsSlots(")
              && pane.components(separatedBy: "SettingsPendingAccountRow(flow: flow)").count == 2
              && !pane.contains("isListed(among:"))
    let welcome = source("Tally/Stores/WelcomeStore.swift")
    check("the welcome window reaches its success page only from the adopted phase the store sets",
          welcome.components(separatedBy: "return .success").count == 2
              && welcome.contains("case .added: return .success")
              && welcome.contains("UsageStore.shared.discoveredAccounts.filter { $0.launchHome == prepared.dir.path }"))
    if failed > 0 { print("\(failed) adoption checks failed"); exit(1) }
}
