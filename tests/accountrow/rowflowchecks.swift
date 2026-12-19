import Foundation

/// The account-row flow (sign-out shows at once, Retry reads one row, a nickname survives a removal,
/// the last removal empties the snapshot). The rules themselves are asserted in Rust
/// (rust/crates/core/src/accounts, tests/accounts_replay.rs); the store, the views and the settings
/// do not compile into this harness, so what is checked here is that each of them really asks them.
func runRowFlowChecks() {
    var failed = 0
    func check(_ name: String, _ condition: Bool) {
        if condition { print("PASS \(name)") } else { failed += 1; print("FAIL \(name)") }
    }
    func source(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
    let store = source("Tally/Stores/UsageStore.swift")
    let rows = source("Tally/Stores/UsageStore+AccountRows.swift")
    let publishing = source("Tally/Stores/UsageStorePublishing.swift")
    let settings = source("Tally/Stores/SettingsStore.swift")
    let removal = source("Tally/Views/RemoveAccountAction.swift")
    let tails = source("Tally/Views/AccountListRowView+Tails.swift")
    let card = source("Tally/Views/AccountCardView.swift")
    check("every source is readable from this suite",
          ![store, rows, publishing, settings, removal, tails, card].contains { $0.isEmpty })

    // Row 1: a sign-out is applied to the rows in the update that adopts the discovery.
    let adopt = store.components(separatedBy: "func adoptDiscovered(").dropFirst().first ?? ""
    check("adopting a discovery applies its transitions before the new set replaces the old one",
          adopt.range(of: "applyTransitions(from: discoveredAccounts, to: accounts)")
              .flatMap { applied in adopt.range(of: "discoveredAccounts = accounts")
                  .map { applied.lowerBound < $0.lowerBound } } == true)
    check("the first discovery of a launch applies no transitions, so nothing rewrites the snapshot from cached rows",
          adopt.contains("if hasDiscovered { applyTransitions(from: discoveredAccounts, to: accounts) }"))
    let publishRow = rows.components(separatedBy: "private func publishRowChange()").dropFirst().first ?? ""
    check("a row change before the first round commits only notifies, it does not rewrite the snapshot",
          publishRow.contains("guard !BuildVariant.isUnshipped, publishedAccountsThisLaunch else { return }")
              && !store.contains("launchHomes = launchHomes.filter { accepts($0.key, startedUnder: startedUnder) }"))
    check("a signed-out row skips the last-good fold and drops what was held over",
          store.contains("+ dormantRows(dormant, enabledProviders: enabledNow)\n")
              && !store.contains("dormantRows(dormant, enabledProviders: enabledNow).map(applyLastGood)")
              && store.contains("for id in Set(shared.kept.keys).union(dormantIDs) { lastGood[id] = nil; failureStreak[id] = nil }")
              && rows.contains("lastGood[account.id] = nil") && rows.contains("failureStreak[account.id] = nil"))
    check("the row phase comes from the Rust rule and only a confirmed-absent credential signs out",
          rows.contains("accountRowPhase(facts:") && rows.contains("credential: .absent")
              && rows.contains("guard phase == .signedOut"))
    check("a signed-out account reads Signed out with a way back in, and no Retry",
          tails.contains("if facts.isRereading {")
              && tails.contains("} else if facts.isDormant {")
              && tails.contains("Button(L(\"Sign in again\"))")
              && source("Tally/Views/AccountFacts.swift").contains("var errorLine: String { isDormant ? L(\"Signed out\")"))
    let facts = source("Tally/Views/AccountFacts.swift")
    // Changed with the single-account update: a no-plan row used to hide its read (isRereading was
    // false for it); the shared status now shows on it like on every row, and it still has no Retry.
    check("a no-plan row takes the compact line, says so, shows the shared read status while a read is out, and has no Retry",
          facts.contains("var isHardError: Bool { (usage.error != nil && !usage.isStale) || usage.noSubscription }")
              && facts.contains("usage.noSubscription ? L(\"No subscription\")")
              && facts.contains("var isRereading: Bool { AccountOperationStatusView.isShowing(usage.id) }")
              && !facts.contains("!usage.noSubscription && AccountOperationStatusView.isShowing")
              && tails.contains("AccountOperationStatusView(accountID: facts.usage.id, font: font)")
              && tails.contains("} else if facts.usage.noSubscription {\n            // A known state with nothing to do: Retry would ask again and get the same answer.\n            EmptyView()"))

    // A renewal result clears only on a read that STARTED after it was filed: a round takes its stamp
    // before it asks anyone, a single read before it is spawned, and the answer carries that stamp
    // home (the ledger generation cannot say it, a round never moves it).
    check("a round and a single read each take a read-order stamp at their start and hand it to the renewal result's clearing rule",
          store.contains("let stamp = RenewLoginStore.shared.readStamp()")
              && store.contains("landRow($0, round: round, startedUnder: startedUnder, stamp: stamp)")
              && store.contains("noteReadProof(usage, stamp: stamp)")
              && rows.contains("let stamp = RenewLoginStore.shared.readStamp()\n        noteRead(.accepted, for: account.id)")
              && rows.contains("landReread(usage, generation: generation, stamp: stamp, trace: trace)")
              && rows.contains("noteReadProof(usage, stamp: stamp)")
              && !rows.contains("noteReadSucceeded(usage.id, generation:"))

    // Row 6: Retry asks one account, folds repeated presses, and old answers are dropped.
    check("Retry on the row and on the card ask this one account, not a full refresh",
          tails.contains("UsageStore.shared.retryAccount(facts.usage.id)")
              && !tails.contains("refresh(userInitiated: true)") && !card.contains("Button(L(\"Retry\"))"))
    check("a read starts only from a fresh generation and folds presses while one is out",
          rows.contains("case .started(let generation) = ledger.retry(accountId: account.id)")
              && rows.contains("guard ledger.finish(accountId: usage.id, observed: generation) else { return }"))
    check("a round remembers the generations it began under and drops what comes home from an older one",
          store.contains("let startedUnder = ledger.snapshot()")
              && store.contains("results.removeAll { !accepts($0.id, startedUnder: startedUnder)")
              && store.contains("accepts(usage.id, startedUnder: startedUnder)"))
    check("an older round never puts a re-read sign-in back on Login expired: it drops the stale dormant list, the account being re-read, and a disabled account's answer",
          store.contains("let dormant = roundDormant.filter { accepts($0.id, startedUnder: startedUnder) && !isRemovalPending($0.id) }")
              && store.contains("results.removeAll { !accepts($0.id, startedUnder: startedUnder) || isRereading($0.id) }")
              && store.contains("accepts(usage.id, startedUnder: startedUnder), !isRereading(usage.id),")
              && rows.contains("guard settings.enabledProviders.contains(usage.providerID), settings.isAccountEnabled(usage.id) else { return }"))
    check("sign-out, sign-in, removal and switching off each void the account's reads",
          rows.contains("for id in changes.gone { invalidateAccount(id) }")
              && rows.contains("invalidateAccount(account.id)")
              && rows.contains("for hidden in accounts where predicate(hidden) { invalidateAccount(hidden.id) }")
              && store.contains("invalidateAccount(accountID)"))
    check("a login that lands moves the old error out and reads that one account",
          rows.contains("for account in after where changes.signedIn.contains(account.id) {")
              && rows.contains("readAccount(account, userInitiated: false)"))

    // The one writer of the launch-home map, and what the CLI entry point wires. Wiring only: the
    // behaviour is in tests/smartpick (the chain from the app's snapshot to `--account`).
    let renewedRead = source("Tally/Stores/UsageStore+RenewalRead.swift")
    let launchStore = source("Tally/Stores/UsageStore+LaunchHomes.swift")
    let storeFiles = ((try? FileManager.default.contentsOfDirectory(atPath: "Tally/Stores")) ?? []).filter { $0.hasSuffix(".swift") }
    let storeText = storeFiles.map { source("Tally/Stores/" + $0) }
    func occurrences(_ needle: String) -> Int { storeText.reduce(0) { $0 + $1.components(separatedBy: needle).count - 1 } }
    check("S1 the whole map is assigned in one place and a key leaves it in three, each with the gate invalidated (a removal, its grace period, a withdrawal the CLI is told about)",
          occurrences("lastLaunchHomes = ") == 1 && occurrences("lastLaunchHomes[") == 3
              && launchStore.contains("lastLaunchHomes = answer.homes")
              && store.contains("lastLaunchHomes[accountID] = nil; launchGate.invalidate()")
              && source("Tally/Stores/UsageStore+PendingRemoval.swift")
                  .contains("lastLaunchHomes[accountID] = nil; launchGate.invalidate()")
              && source("Tally/Stores/UsageStore+Withdrawal.swift")
                  .contains("lastLaunchHomes[id] = nil; launchGate.invalidate()"))
    check("S2 the map is written to the snapshot at once: republishSnapshot follows the assignment with no await between",
          launchStore.range(of: "lastLaunchHomes = answer.homes").map { set in
              let rest = launchStore[set.upperBound...]
              let end = rest.range(of: "\n    }")?.lowerBound ?? rest.endIndex
              let tail = rest[..<end]
              return tail.contains("republishSnapshot()") && !tail.contains("await")
          } == true)
    // Wiring only; the answers the CLI gives are tests/smartpick W1-W8 and the built-binary E1-E6.
    check("S4 a switch, a removal's hold, undo and end, and a sign-out each tell the CLI in their own turn",
          source("Tally/Views/SettingsAccountRowStatus.swift").contains("store.commitWithdrawal(of: on ? [] : [item.id])")
              && source("Tally/Views/SettingsAccountsView.swift").contains("store.commitWithdrawal(of: on ? [] : store.accountIDs(ofProvider: id))")
              && source("Tally/Stores/PendingRemovalStore.swift").components(separatedBy: "commitWithdrawal(of:").count - 1 == 4
              && store.contains("publishNewSignOuts(accounts, dormantBefore: dormantBefore)")
              && source("Tally/Stores/UsageStorePublishing.swift").contains("withdrawn: withdrawnForSnapshot(),")
              && source("Tally/Stores/UsageStorePublishing.swift").contains("revision: AccountRevision.current"))
    // The start-up half of the restart rule (tests/smartpick W10 holds the numbers): a policy file that
    // decoded and is behind the number the app starts from is written once, in the init that read it.
    check("S4b the policy store catches a lagging state.json up at start, only inside the branch that decoded it",
          source("Tally/Stores/LaunchPolicyStore.swift").range(of: "if changed || AccountRevision.stateNeedsCatchUp(file.revision) { persist() }").map { hit in
              let src = source("Tally/Stores/LaunchPolicyStore.swift")
              let branch = src.range(of: "let (file, migrated, changed) = Self.decodeState(")!
              let other = src.range(of: "            policies = [:]")!
              return branch.lowerBound < hit.lowerBound && hit.lowerBound < other.lowerBound
          } == true)
    check("S3 both callers go through it: the round after discovery, the renewed read after the adoption",
          store.contains("publishLaunchHomes(launchFacts, ticket: launchTicket)")
              && store.range(of: "let launchTicket = launchGate.begin()").map { $0.lowerBound < store.range(of: "for provider in providers")!.lowerBound } == true
              && renewedRead.range(of: "adoptDiscovered(").map { set in
                  set.lowerBound < renewedRead.range(of: "await publishLaunchHomesNow()")!.lowerBound
                      && renewedRead.range(of: "await publishLaunchHomesNow()")!.lowerBound < renewedRead.range(of: "onChange?()")!.lowerBound
              } == true
              && !renewedRead.contains("sharedLoginDuplicates") && !renewedRead.contains("refresh("))
    let addStore = source("Tally/Stores/AddAccountStore.swift")
    check("S3b an added account's launch home is published after the adoption and before the notice that says it is showing up",
          addStore.range(of: "case .adopted:").map { adopted in
              let tail = addStore[adopted.upperBound...]
              return tail.range(of: "await UsageStore.shared.publishLaunchHomesNow()").map { publish in
                  publish.lowerBound < tail.range(of: "SystemAlert.post(title: L(\"Account added\")")!.lowerBound
              } == true
          } == true)
    check("S4 the CLI entry point wires the claim check", source("TallyCLI/main.swift").contains("wireLoginClaimCheck()"))
    let gone = ["LaunchVerdict", "LaunchSettle", "withdrawLaunchHome", "dropPendingLaunch", "settleInterruptedRenewals"]
    let treeFiles = ["Tally", "TallyCLI"].flatMap { dir in
        ((FileManager.default.enumerator(atPath: dir)?.allObjects as? [String]) ?? []).filter { $0.hasSuffix(".swift") }.map { dir + "/" + $0 }
    }
    let stillThere = gone.filter { name in treeFiles.contains { source($0).contains(name) } }
    check("S5 the verdict machinery is gone from the app and the CLI (\(stillThere))", stillThere.isEmpty)
    let loginStore = source("Tally/Stores/LoginStatusStore.swift")
    check("S6 a matched login and Keep the new account each close the claim",
          loginStore.range(of: "func adoptIdentity(").map { loginStore[$0.upperBound...].prefix(700).contains("identities.closeClaim(accountID)") } == true
              && loginStore.range(of: "func releaseIdentity(").map { loginStore[$0.upperBound...].prefix(400).contains("identities.closeClaim(accountID)") } == true)
    // An unmatched or unconfirmed landing (announceUnmatched), and "Keep the new account", read the
    // row but must not make the home a launch target: that login may be another managed home's.
    let handoff = source("Tally/Stores/RenewLoginStore+Handoff.swift")
    func body(_ from: String) -> String {
        guard let start = handoff.range(of: from),
              let end = handoff.range(of: "\n    }", range: start.upperBound..<handoff.endIndex) else { return "" }
        return String(handoff[start.lowerBound..<end.upperBound])
    }
    func renewedReadLines(_ text: String) -> [String] {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.contains("readRenewedAccount(") }
    }
    check("an unmatched renewal and Keep read the row; whether a home is published is the verdict's (LaunchHomes), not the caller's",
          !renewedRead.contains("launchable")
              && renewedReadLines(body("func announceUnmatched(")) == ["await UsageStore.shared.readRenewedAccount(accountID)"]
              && renewedReadLines(body("func keepSignedInAccount(")) == ["Task { await UsageStore.shared.readRenewedAccount(accountID) }"])

    // Update this account: the menu entry reads one account through Retry's path, the phase and the
    // availability are Rust's, and every surface mounts the one status view. The behaviour is
    // asserted in Rust (operations.rs) and in tests/probecadence (the gate's events).
    let ops = source("Tally/Stores/UsageStore+RowOperations.swift")
    let menu = source("Tally/Views/AccountCardMenu.swift")
    let compact = source("Tally/Views/SettingsAccountRowCompact.swift")
    let listRow = source("Tally/Views/AccountListRowView.swift")
    check("the operations source and the status view are readable", !ops.isEmpty && !menu.isEmpty && !compact.isEmpty && !listRow.isEmpty
          && !source("Tally/Views/AccountOperationStatusView.swift").isEmpty)
    check("Update this account asks one account through retryAccount, greyed with Rust's reason, and never refreshes the round",
          menu.contains("Button(L(\"Update this account\")) { UsageStore.shared.retryAccount(accountID, operation: .update) }")
              && menu.contains(".disabled(!readability.available)")
              && menu.contains("UsageStore.shared.readAvailability(accountID)")
              && !menu.contains("refresh(userInitiated"))
    check("the read's phase and availability come from the Rust rule, and a press is accepted before any I/O",
          ops.contains("accountReadApply(phase: readPhase(accountID), event: event)")
              && ops.contains("accountReadAvailability(facts:")
              && rows.contains("noteRead(.accepted, for: account.id)")
              && rows.contains("noteRead(.ended, for: usage.id)")
              && rows.contains("noteRead(.ended, for: accountID)"))
    check("a Claude read waits under the one shared gate, reports queued and acquired, and a voided waiter gives its place back without a process",
          ops.contains("await ClaudeProbeGate.shared.acquire { [weak self] event in")
              && ops.contains("guard ledger.accepts(accountId: id, observed: generation) else {\n            await ClaudeProbeGate.shared.release()\n            return nil")
              && ops.contains("guard ledger.accepts(accountId: accountID, observed: generation) else { return }")
              && !ops.contains("ClaudeProbeGate(")
              && rows.contains("fetchForRead(provider, account, generation: generation,"))
    check("the card, the list row and the Settings row all mount the shared status view",
          source("Tally/Views/AccountCardView.swift").contains("AccountOperationStatusView(accountID: usage.id, font: .caption2)")
              && tails.contains("AccountOperationStatusView(accountID: usage.id, font: .caption2)")
              && listRow.contains("} else if facts.isRereading {\n                readingTail")
              && compact.contains("AccountOperationStatusView(accountID: item.id,"))

    // Row 12: the last removal reaches the snapshot as an empty list.
    check("publishing asks the Rust rule and no longer needs a non-empty list",
          publishing.contains("accountSnapshotMayPublish(unshippedBuild:")
              && !publishing.contains("!lastPublishedAccounts.isEmpty"))
    check("the memory that makes an empty list an answer is kept by the Rust rule",
          publishing.contains("accountPublishMemory(hadAccounts: publishedAccountsThisLaunch")
              && store.contains("notePublished(labeled)") && publishRow.contains("notePublished(displayLabeledAccounts)"))

    // Item 1: a removed account's nickname is parked and given back at the same path.
    check("removal parks the nickname under provider + home rather than deleting it",
          removal.contains("SettingsStore.shared.forgetAccount(")
              && removal.contains("providerID: providerID, home: home")
              && settings.contains("accountLabelArchiveOnRemoval(")
              && settings.contains("archive: accountLabelArchive, providerId: providerID, home: home,"))
    check("a rediscovered home gets its parked nickname back through the Rust rule",
          settings.contains("accountLabelRestoreOnDiscovery(") && settings.contains("func restoreArchivedLabels(for accounts: [ProviderAccount])")
              && adopt.contains("SettingsStore.shared.restoreArchivedLabels(for: accounts)"))

    if failed > 0 { print("\(failed) FAILURES"); exit(1) }
}
