import Foundation

// The add-account chain, end to end without a real login: prepare a config home, drive the
// provider's login command against it, and check that what comes out is exactly what makes an
// account APPEAR in Tally.
//
// The login is a stub CLI this file writes (as tests/renewlogin does), never a vendor's OAuth: a
// real one would spend the machine's own credentials, and the question here is the wiring, not the
// vendor's sign-in. Codex is the provider under test because its logged-in signal is a FILE
// (`auth.json`), so the last link of the chain can be asserted directly against the same predicate
// `CodexAccounts.discover()` uses, rather than against a mock of it.
//
// What the sheet adds on top of this is SwiftUI state (which phase is on screen); what it must never
// add is a second copy of the steps, which tests/addshare pins by source.

var failures = 0
func expect(_ condition: Bool, _ name: String) {
    if condition { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
}

let fm = FileManager.default
let tmp = fm.temporaryDirectory.appendingPathComponent("tally-addaccount-\(UUID())")
try! fm.createDirectory(at: tmp, withIntermediateDirectories: true)
let noKeychain: (URL) -> Bool = { _ in false }
let realFiles: (String) -> Bool = { fm.fileExists(atPath: $0) }

/// An executable stand-in for `codex login`, doing the one thing a finished login leaves behind.
func stub(_ name: String, _ body: String) -> String {
    let url = tmp.appendingPathComponent(name)
    try! ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url.path
}

// A machine that already has one codex account, so the new one is the next number.
let home = tmp.appendingPathComponent("home")
let mainHome = home.appendingPathComponent(".codex")
try! fm.createDirectory(at: mainHome, withIntermediateDirectories: true)
try! "auth".write(to: mainHome.appendingPathComponent("auth.json"), atomically: true, encoding: .utf8)
try! "codex instructions".write(to: mainHome.appendingPathComponent("AGENTS.md"),
                                atomically: true, encoding: .utf8)
try! fm.createDirectory(at: mainHome.appendingPathComponent("sessions"), withIntermediateDirectories: true)

// MARK: the failed run, first - because its whole point is that it leaves the number alone

let refused = try! prepareAddedAccountHome(providerID: "codex", share: true, home: home,
                                           fileExists: realFiles, keychainLogin: noKeychain)
expect(refused.name == ".codex2", "the flow prepares the next free home")
let plan = RenewLoginCommand.plan(providerID: "codex")!
let envKey = "CODEX_HOME"
let refusedOutcome = await RenewLoginRunner.run(
    executable: stub("refuse", "exit 3\n"), plan: plan,
    environment: RenewLoginCommand.environment(envKey: envKey, home: refused.dir.path,
                                               providerID: "codex", userHome: home),
    overallLimit: 10)
expect(refusedOutcome == .failed(.reported), "a login that refuses is reported as refused")
expect(!fm.fileExists(atPath: refused.dir.appendingPathComponent("auth.json").path),
       "and leaves no logged-in signal behind")
// The cleanup decision, pinned: the home STAYS. It holds the share links this run created, and the
// next attempt resumes it rather than taking the next number - so an abandoned attempt costs the
// user nothing and deletes nothing.
expect(fm.fileExists(atPath: refused.dir.path), "the prepared home survives a failed login")
expect(refused.linked.contains("AGENTS.md"), "with the share it was given")
let retried = try! prepareAddedAccountHome(providerID: "codex", share: true, home: home,
                                           fileExists: realFiles, keychainLogin: noKeychain)
expect(retried.name == refused.name, "retrying resumes that same home, burning no number")
expect(retried.kept.contains("AGENTS.md") && retried.linked.isEmpty,
       "and links nothing twice")

// MARK: the successful run - the chain that ends in a card

// The stub writes the vendor's own logged-in signal into whatever home the environment names, which
// is the only way this can pass: if the config-home variable were mis-set, the file would land
// somewhere else and every assertion below would fail.
let loginStub = stub("login", "printf 'ok' > \"$CODEX_HOME/auth.json\"\nexit 0\n")
let added = try! prepareAddedAccountHome(providerID: "codex", share: true, home: home,
                                         fileExists: realFiles, keychainLogin: noKeychain)
let outcome = await RenewLoginRunner.run(
    executable: loginStub, plan: plan,
    environment: RenewLoginCommand.environment(envKey: envKey, home: added.dir.path,
                                               providerID: "codex", userHome: home),
    overallLimit: 10)
expect(outcome == .renewed, "a login that completes is reported as completed")
expect(fm.fileExists(atPath: added.dir.appendingPathComponent("auth.json").path),
       "the credential landed in the home the flow created, not in the main one")
expect((try? String(contentsOf: mainHome.appendingPathComponent("auth.json"), encoding: .utf8)) == "auth",
       "and the existing account's own credential was never touched")

// The last link: what the app does with that. Discovery's signal for a codex account is exactly the
// file above; the watcher decides whether the app looks before the next poll.
expect(accountDirEventIsInteresting(path: added.dir.path, home: home.path),
       "a write inside the new home wakes the watcher")
expect(accountDirEventIsInteresting(path: home.path, home: home.path),
       "and so does the home directory itself, which is how a NEW directory is reported")
expect(!accountDirEventIsInteresting(path: home.appendingPathComponent("Documents/notes").path,
                                     home: home.path),
       "while the rest of the home directory is left alone")
func account(_ dir: URL) -> ProviderAccount {
    ProviderAccount(id: "codex:\(dir.lastPathComponent)", providerID: "codex",
                    label: dir.lastPathComponent, locator: [:], launchHome: dir.path)
}
expect(accountSetChanged(from: [account(mainHome)], to: [account(mainHome), account(added.dir)]),
       "the account that just appeared is a change worth a refresh")
expect(!accountSetChanged(from: [account(mainHome)], to: [account(mainHome)]),
       "while an unchanged set buys nothing")

// The default home is the exception the environment has to get right: it runs with the variable
// UNSET, because the CLI namespaces its own storage by the exact variable string.
let firstEver = tmp.appendingPathComponent("empty-home")
try! fm.createDirectory(at: firstEver, withIntermediateDirectories: true)
let first = try! prepareAddedAccountHome(providerID: "codex", share: true, home: firstEver,
                                         fileExists: realFiles, keychainLogin: noKeychain)
expect(first.isMainHome, "the first account of all is the default home")
expect(RenewLoginCommand.environment(envKey: envKey, home: first.dir.path, providerID: "codex",
                                     userHome: firstEver)[envKey] == .some(nil),
       "which the login runs against with the variable removed, not spelled out")

// THE GATE IS ASYNC AND SERIALIZED (2026-09-26): its owner reads off the main thread, so a debounce
// that settles while one is running folds into one follow-up, and a torn-down watcher reports nothing.
let watcherGateSource = (try? String(contentsOfFile: "Tally/Core/AccountDirWatcher.swift",
                                     encoding: .utf8)) ?? ""
expect(watcherGateSource.contains("guard gate.request() else { return }")
        && watcherGateSource.contains("} while self.gate.finish()"),
       "the watcher never runs two gates at once")
expect(watcherGateSource.contains("generation += 1")
        && watcherGateSource.contains("if changed, self.generation == started { self.onChange() }"),
       "a torn-down watcher reports nothing")

// THE STREAM STARTS OFF THE MAIN THREAD (Sentry TALLY-1N): FSEventStreamStart is a synchronous RPC
// to fseventsd and hung launch for seconds on a loaded machine. So a start is in flight for a while,
// and these run a REAL stream through the two races that opens: stop-then-start while the first start
// is still in flight must still end up watching, and a bare stop must not adopt the stream that lands.
@MainActor
func watcherSees(_ name: String, restart: Bool) async -> Bool {
    let dir = tmp.appendingPathComponent(name)
    try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
    var fired = false
    let watcher = AccountDirWatcher(roots: [dir], debounce: .milliseconds(50), isInteresting: { _ in true },
                                    discoverChanged: { true }, onChange: { fired = true })
    watcher.start()
    watcher.stop()
    if restart { watcher.start() }
    // Keep writing rather than write once: on a loaded machine fseventsd can take seconds to
    // register the stream, and a write before that is invisible to a since-now stream.
    for i in 0 ..< 50 where !fired {
        try! "\(i)".write(to: dir.appendingPathComponent("probe"), atomically: true, encoding: .utf8)
        try? await Task.sleep(for: .milliseconds(200))
    }
    watcher.stop()
    return fired
}
expect(await watcherSees("watch-restart", restart: true),
       "a start asked for while one is in flight still ends up watching")
expect(!(await watcherSees("watch-stopped", restart: false)),
       "a stop while the start is in flight leaves nothing watching")

// THE STOP IS FINAL (B-4804): a stop could not reach a stream whose start was still in flight, so the
// events that stream delivered after the stop reached onChange. The watcher's one entry point now
// refuses them. These two pin that with no stream at all (empty roots), so the race does not have to
// be won for the rule to be tested, and the first proves the direct path reaches onChange at all.
@MainActor
func directEventFires(afterStop: Bool) async -> Bool {
    var fired = false
    let watcher = AccountDirWatcher(roots: [], debounce: .milliseconds(20), isInteresting: { _ in true },
                                    discoverChanged: { true }, onChange: { fired = true })
    watcher.start()
    if afterStop { watcher.stop() }
    watcher.handle()
    // Poll rather than sleep once: on a loaded machine the debounce and the gate hop can run late.
    for _ in 0 ..< 50 where !fired { try? await Task.sleep(for: .milliseconds(40)) }
    watcher.stop()
    return fired
}
expect(await directEventFires(afterStop: false),
       "an event delivered while watching reaches onChange")
expect(!(await directEventFires(afterStop: true)),
       "an event delivered after a stop reaches nothing")

// THE MARKER SWEEP RUNS OFF THE MAIN THREAD (Sentry TALLY-38): discovery's callers clear the
// pending-add markers (and write the onboarding note) beside the listing, not in the reconcile.
let sweep = tmp.appendingPathComponent("sweep")
let pendingHome = sweep.appendingPathComponent(".claude7")
let settledHome = sweep.appendingPathComponent(".claude8")
for dir in [pendingHome, settledHome] { try! fm.createDirectory(at: dir, withIntermediateDirectories: true) }
let marker = pendingHome.appendingPathComponent(addAccountPendingMarker)
try! "".write(to: marker, atomically: true, encoding: .utf8)
func claudeAccount(_ home: URL) -> ProviderAccount {
    ProviderAccount(id: "claude:\(home.lastPathComponent)", providerID: "claude",
                    label: home.lastPathComponent, locator: [:], launchHome: home.path)
}
let (pendingAccount, settledAccount) = (claudeAccount(pendingHome), claudeAccount(settledHome))
expect(KnownAccountsStore.clearPendingMarkers([pendingAccount, settledAccount], unshipped: true).isEmpty
        && fm.fileExists(atPath: marker.path),
       "an unshipped build's sweep leaves every marker where it is")
let onboarded = { (home: URL) in
    (try? String(contentsOf: home.appendingPathComponent(".claude.json"), encoding: .utf8))?
        .contains("hasCompletedOnboarding") == true
}
let swept = await Task.detached {
    KnownAccountsStore.clearPendingMarkers([pendingAccount, settledAccount], unshipped: false)
}.value
expect(swept.map(\.id) == [pendingAccount.id] && !fm.fileExists(atPath: marker.path),
       "the sweep answers with exactly the accounts whose marker it removed, off the main actor")
expect(onboarded(pendingHome) && !onboarded(settledHome),
       "…and writes the onboarding note for that account only, in the same pass")
expect(KnownAccountsStore.clearPendingMarkers([pendingAccount, settledAccount], unshipped: false).isEmpty,
       "…and a second sweep has nothing left to report")
let knownStoreSource = (try? String(contentsOfFile: "Tally/Stores/KnownAccountsStore.swift", encoding: .utf8)) ?? ""
let usageStoreSource = (try? String(contentsOfFile: "Tally/Stores/UsageStore.swift", encoding: .utf8)) ?? ""
expect(knownStoreSource.contains("nonisolated static func clearPendingMarkers(")
        && knownStoreSource.contains("nonisolated static func discoverClearingMarkers(")
        && usageStoreSource.components(separatedBy: "KnownAccountsStore.discoverClearingMarkers(").count == 4
        && usageStoreSource.contains("Task.detached(priority: .utility) {\n"
            + "            KnownAccountsStore.discoverClearingMarkers(providers)")
        && usageStoreSource.contains("Task.detached(priority: .utility) {\n"
            + "                KnownAccountsStore.discoverClearingMarkers([provider])")
        && usageStoreSource.contains("let found = await Task.detached { KnownAccountsStore.discoverClearingMarkers(providers) }.value")
        && usageStoreSource.contains("KnownAccountsStore.shared.reconcile(discovered: found).all")
        && !knownStoreSource.contains("cleared:"),
       "all three discovery paths sweep before they reconcile, all of them inside the detached pass")

// THE ROW BEFORE THE NOTICE (B-1033): the add flow adopts the new account through the watcher's own
// fast path before it posts "Account added", rather than waiting on a refresh round that polls every
// Claude account first; and a round that started before such an adopt does not overwrite it.
let addStoreSource = (try? String(contentsOfFile: "Tally/Stores/AddAccountStore.swift", encoding: .utf8)) ?? ""
// The old assertion also demanded a full `refresh(userInitiated: true)` after the notice. The new
// account is read once by the first-read single-row path (UsageStore.applyTransitions), so land()
// must NOT start a full round: it would read the same account a second time.
if let adopt = addStoreSource.range(of: "await UsageStore.shared.adoptFreshDiscovery()"),
   let notice = addStoreSource.range(of: "L(\"Account added\")") {
    expect(adopt.lowerBound < notice.lowerBound
            && !addStoreSource.contains("UsageStore.shared.refresh("),
           "land adopts the new account, then posts the notice, and starts no full refresh")
} else {
    expect(false, "land adopts the new account, then posts the notice, and starts no full refresh")
}
expect(usageStoreSource.contains("discoverChanged: { [weak self] in await self?.adoptFreshDiscovery() ?? false }")
        && usageStoreSource.components(separatedBy: "func adoptFreshDiscovery()").count == 2,
       "the watcher and the add flow share one fast path")
expect(usageStoreSource.contains("let epochAtStart = discoveryEpoch")
        && usageStoreSource.contains("if discoveryEpoch == epochAtStart { adoptDiscovered(known) }"),
       "a round that started before a mid-round adopt leaves that adopt standing")

// THE ROW STANDING IN FOR AN ADD NAMES ITS HOME (B-1354): a login handed to Terminal or the
// clipboard leaves the flow on .pending while the user finishes it there, and the Settings list keys
// the stand-in row by the account id its home will have (Rust adoption.rs slots, accountrow suite),
// so the phase has to say which home that is. Phases with no login in them have none.
for handoff in [AddAccountHandoff.terminal, .clipboard] {
    expect(AddAccountPhase.pending(name: ".claude3", reason: "r", handoff: handoff).homeName == ".claude3",
           "a handed-off login names the home it is adding (\(handoff))")
}
expect(AddAccountPhase.signingIn(name: ".claude3").homeName == ".claude3",
       "a running login names the home it is adding")
expect(AddAccountPhase.pending(name: ".claude4", reason: "r", handoff: .terminal).homeName == ".claude4"
        && AddAccountPhase.signingIn(name: ".claude4").homeName == ".claude4",
       "a login's home name is its own, not another account's")
expect(AddAccountPhase.failed(reason: "r").homeName == nil
        && AddAccountPhase.preparing.homeName == nil,
       "phases with no home name none")

// "No CLI yet" is a phase with no login in it: nothing runs, nothing is created, and a new run (the
// retry once the CLI is installed) is allowed from it.
for waiting in [false, true] {
    let needs = AddAccountPhase.needsCLI(providerID: "claude", waiting: waiting)
    expect(!needs.isRunning && needs.allowsNewRun && !needs.holdsTerminalLogin
            && !needs.allowsTerminalHandoff && !needs.allowsRecheck && needs.homeName == nil,
           "the install-needed phase (waiting: \(waiting)) holds no login and allows a new run")
}

// The in-app install is Tally's own work: no new run, no reset, no provider switch while it goes.
let installing = AddAccountPhase.installing(providerID: "claude")
expect(installing.isRunning && !installing.allowsNewRun && !installing.holdsTerminalLogin
        && installing.homeName == nil,
       "an in-app install is running: no new run, no reset, no provider switch")

// A login landing while the app runs is an ARRIVAL; a dormant account signing back in is not (B-1702).
func account(_ id: String, dormant: Bool = false) -> ProviderAccount {
    var a = ProviderAccount(id: id, providerID: "claude", label: id, locator: [:], launchHome: "/h/" + id)
    a.isDormant = dormant
    return a
}
expect(accountsArrived(from: [account("A")], to: [account("A"), account("B")]) == ["B"],
       "an account a later discovery adds has arrived")
expect(accountsArrived(from: [account("A")], to: [account("A"), account("B", dormant: true)]).isEmpty,
       "a dormant account is not an arrival")
expect(accountsArrived(from: [account("A"), account("B")], to: [account("A"), account("B")]).isEmpty
        && accountsArrived(from: [account("A"), account("B")], to: [account("A")]).isEmpty,
       "the same set, or a smaller one, has no arrivals")


// A HOME THE ADD FLOW STILL HOLDS IS NOT DISCOVERED (the watcher only reports facts): while an in-app
// login runs, and while a duplicate sign-in waits on its sheet, no pass lists it, so none can adopt it,
// read it or clear its marker; once the flow lets go, the next pass lists it like any other home.
struct HeldStubProvider: UsageProvider {
    let id = "claude"
    let displayName = "Claude"
    let accounts: [ProviderAccount]
    func discoverAccounts() -> [ProviderAccount] { accounts }
    func fetchUsage(for account: ProviderAccount, userInitiated: Bool) async -> AccountUsage { fatalError("not read here") }
}
let heldProvider = HeldStubProvider(accounts: [pendingAccount, settledAccount])
let heldIDs = { KnownAccountsStore.discoverClearingMarkers([heldProvider]).map(\.id) }
try! "".write(to: marker, atomically: true, encoding: .utf8)
AddAccountHold.hold(pendingHome.path)
expect(heldIDs() == [settledAccount.id] && fm.fileExists(atPath: marker.path),
       "a held home is left out of discovery and keeps its marker; every other home is listed")
expect(AddAccountHold.holds(pendingHome.path) && AddAccountHold.holds(pendingHome.path + "/../.claude7")
        && !AddAccountHold.holds(settledHome.path),
       "the hold is on the resolved directory, not on one spelling of it")
AddAccountHold.release(pendingHome.path)
expect(heldIDs() == [pendingAccount.id, settledAccount.id],
       "once the flow lets go the home is listed like any other")

// A removed slot is retired (the ledger, Rust): the walk, the real preparation and the discovery pass
// all treat it as taken, whatever sits at the path. Scratch ledger and scratch home only.
RemovedHomes.file = tmp.appendingPathComponent("removed-homes.json").path
let slotHome = tmp.appendingPathComponent("slot-home")
try! fm.createDirectory(at: slotHome, withIntermediateDirectories: true)
let walk = { (provider: String) in
    nextFreeSlot(base: ".codex", authFile: "auth.json", home: slotHome, fileExists: realFiles,
                 keychainLogin: noKeychain, retired: RemovedHomes.retiredSlot(providerID: provider))?.name
}
expect(walk("codex") == ".codex", "no ledger entry: the first slot is free")
expect(removedHomesRecord(file: RemovedHomes.file, providerId: "codex",
                          home: slotHome.appendingPathComponent(".codex").path, nowMs: 1) == .new,
       "the removal of the first slot is written down")
expect(walk("codex") == ".codex2", "a removed slot is skipped: the next number is handed out")
expect(walk("claude") == ".codex", "the ledger is keyed by provider as well as path")
let retiredPrepared = try! prepareAddedAccountHome(providerID: "codex", share: false, home: slotHome,
                                                   fileExists: realFiles, keychainLogin: noKeychain,
                                                   retired: RemovedHomes.retiredSlot(providerID: "codex"))
expect(retiredPrepared.name == ".codex2" && !fm.fileExists(atPath: slotHome.appendingPathComponent(".codex").path),
       "the real preparation takes the next number and never creates the removed one")
let keptAccount = claudeAccount(settledHome)
let goneAccount = claudeAccount(slotHome.appendingPathComponent(".claude2"))
_ = removedHomesRecord(file: RemovedHomes.file, providerId: "claude", home: goneAccount.launchHome!, nowMs: 2)
let droppedBeforePass = RemovedHomes.droppedThisLaunch
expect(RemovedHomes.withoutRemoved([goneAccount, keptAccount]).map(\.id) == [keptAccount.id]
        && RemovedHomes.droppedThisLaunch == droppedBeforePass + 1,
       "a discovery pass drops the account at a removed home, keeps every other one, and counts the drop")

/// A removal as it happens: written down while the folder stands, the folder leaves (the Trash keeps
/// the original), and something else recreates the path as a new folder.
func removedThenRecreated(_ provider: String, _ home: URL, nowMs: UInt64) {
    _ = removedHomesRecord(file: RemovedHomes.file, providerId: provider, home: home.path, nowMs: nowMs)
    try! fm.moveItem(at: home, to: home.deletingLastPathComponent().appendingPathComponent(home.lastPathComponent + "-trashed-\(nowMs)"))
    try! fm.createDirectory(at: home, withIntermediateDirectories: true)
}

// The memory (reconcile) agrees with discovery: before the removal a signed-out account at an
// existing home stays on as dormant; after it, the same home is not brought back at all.
let memHome = tmp.appendingPathComponent(".claude8")
try! fm.createDirectory(at: memHome, withIntermediateDirectories: true)
let memAccount = claudeAccount(memHome)
let (seenAll, _) = await KnownAccountsStore.shared.reconcile(discovered: [memAccount])
expect(seenAll.contains { $0.id == memAccount.id }, "an account found signed in is listed")
let (_, dormantBefore) = await KnownAccountsStore.shared.reconcile(discovered: [])
expect(dormantBefore.contains { $0.id == memAccount.id }, "signed out with its home on disk: dormant")
removedThenRecreated("claude", memHome, nowMs: 3)
let (allAfter, dormantAfter) = await KnownAccountsStore.shared.reconcile(discovered: [memAccount])
expect(!allAfter.contains { $0.id == memAccount.id } && !dormantAfter.contains { $0.id == memAccount.id },
       "after the removal the same home is neither listed nor revived, even with its credential found")
let (_, dormantLater) = await KnownAccountsStore.shared.reconcile(discovered: [])
expect(!dormantLater.contains { $0.id == memAccount.id }, "and it is gone from the memory too")

let cliAddSource = (try? String(contentsOfFile: "TallyCLI/AddCommand.swift", encoding: .utf8)) ?? ""
let setupSource = (try? String(contentsOfFile: "Tally/Views/SettingsAddAccountView.swift", encoding: .utf8)) ?? ""
expect(cliAddSource.contains("retired: RemovedHomes.retiredSlot(providerID: provider.id)")
        && setupSource.contains("retired: RemovedHomes.retiredSlot(providerID: flow.providerID)")
        && addStoreSource.contains("retired: RemovedHomes.retiredSlot(providerID: providerID)"),
       "both add entrances and the preview they show hand the ledger to the slot walk")

expect(knownStoreSource.range(of: "let found = RemovedHomes.withoutRemoved(listed)").flatMap { roster in
           knownStoreSource.range(of: "clearPendingMarkers(found)").map { roster.lowerBound < $0.lowerBound } } == true,
       "discovery asks the roster before any marker is swept")

// Item: discovery itself (not a source-order check): a provider that still reports an account whose
// home is in the ledger gets it filtered out of what the whole app sees, the others untouched.
struct StubProvider: UsageProvider {
    let id = "claude"
    let displayName = "Stub"
    let accounts: [ProviderAccount]
    func discoverAccounts() -> [ProviderAccount] { accounts }
    func fetchUsage(for account: ProviderAccount, userInitiated: Bool) async -> AccountUsage {
        fatalError("discovery never reads usage")
    }
}
let discovered = await Task.detached {
    KnownAccountsStore.discoverClearingMarkers([StubProvider(accounts: [goneAccount, keptAccount])])
}.value
expect(discovered.map(\.id) == [keptAccount.id],
       "discoverClearingMarkers returns no account whose home is in the ledger")
removedThenRecreated("claude", URL(fileURLWithPath: keptAccount.launchHome!), nowMs: 4)
let discoveredAfter = await Task.detached {
    KnownAccountsStore.discoverClearingMarkers([StubProvider(accounts: [goneAccount, keptAccount])])
}.value
expect(discoveredAfter.isEmpty, "…and returns every account once all their homes are in it")

// record says whether it added the entry (only a new one may be taken back when the Trash refuses).
let outcomeHome = tmp.appendingPathComponent(".claude9").path
expect(RemovedHomes.record(providerID: "claude", home: outcomeHome, unshipped: false) == .new
        && RemovedHomes.record(providerID: "claude", home: outcomeHome, unshipped: false) == .existing
        && RemovedHomes.record(providerID: "claude", home: outcomeHome, unshipped: true) == .failed,
       "record answers new, then existing, and failed for a build nobody installed")
RemovedHomes.unrecord(providerID: "claude", home: outcomeHome)
expect(!RemovedHomes.isRemoved(providerID: "claude", home: outcomeHome), "unrecord takes the entry back")

// C1: the entry goes down before the folder moves. A Trash that refused (rollback or not) leaves the
// folder where it was, and the account must stay visible; only a folder that left is hidden.
let stillHome = tmp.appendingPathComponent(".claude10")
try! fm.createDirectory(at: stillHome, withIntermediateDirectories: true)
expect(RemovedHomes.record(providerID: "claude", home: stillHome.path, unshipped: false) == .new
        && !RemovedHomes.isRemoved(providerID: "claude", home: stillHome.path)
        && RemovedHomes.withoutRemoved([claudeAccount(stillHome)]).count == 1,
       "recorded but never moved (refused Trash, rollback lost, process ended): the account is still listed")
try! fm.moveItem(at: stillHome, to: tmp.appendingPathComponent(".claude10-trashed"))
expect(RemovedHomes.isRemoved(providerID: "claude", home: stillHome.path)
        && RemovedHomes.withoutRemoved([claudeAccount(stillHome)]).isEmpty,
       "once the folder left, the same entry hides the account")

// C3: a removal from the `.CODEX2` spelling retires the slot for `.codex2` too.
_ = RemovedHomes.record(providerID: "codex", home: slotHome.appendingPathComponent(".CODEX7").path, unshipped: false)
expect(RemovedHomes.isRemoved(providerID: "codex", home: slotHome.appendingPathComponent(".codex7").path),
       "another case spelling of a removed home is the same removed home")

// C2: the last account removed before this launch's first publish. Its folder is gone, so discovery
// never drops it; the removal itself counts, and an empty list is then an answer the snapshot gets.
let before = RemovedHomes.droppedThisLaunch
let lastHome = tmp.appendingPathComponent(".claude11")
try! fm.createDirectory(at: lastHome, withIntermediateDirectories: true)
expect(!accountPublishMemory(hadAccounts: false, listed: 0, droppedByLedger: 0),
       "no removal this launch: an empty first list is not yet an answer")
expect(RemovedHomes.record(providerID: "claude", home: lastHome.path, unshipped: false) == .new
        && RemovedHomes.droppedThisLaunch == before + 1
        && accountPublishMemory(hadAccounts: false, listed: 0, droppedByLedger: RemovedHomes.droppedThisLaunch),
       "a removal this launch makes the empty list the published answer")
RemovedHomes.unrecord(providerID: "claude", home: lastHome.path)
expect(RemovedHomes.droppedThisLaunch == before, "a removal taken back is not counted")

// C2: a snapshot row, a signed-out one with no launch home included, at a removed home is not listed.
let dormantHome = tmp.appendingPathComponent(".claude12")
_ = removedHomesRecord(file: RemovedHomes.file, providerId: "claude", home: dormantHome.path, nowMs: 5)
let snapRemoved = RemovedHomes.removedInSnapshot(
    rows: [(id: "claude:.claude", provider: "claude", home: "/h/.claude"),
           (id: "claude:.claude12", provider: "claude", home: nil)],
    withdrawn: [(id: "claude:.claude12", provider: "claude", home: dormantHome.path)])
expect(snapRemoved.rows == [1] && snapRemoved.withdrawn == [0],
       "dormant snapshot: the signed-out row is known only by its withdrawal's home: the row goes, the withdrawal is marked removed")

// Every list of accounts the app builds comes from the two providers' discovery; the ledger is applied
// at that one place, so the direct callers (integrations, token stats, model catalog, hint notifier)
// need no check of their own. The Codex fallback is asked AFTER the filter.
let claudeAccountsSource = (try? String(contentsOfFile: "Tally/Providers/Claude/ClaudeAccounts.swift", encoding: .utf8)) ?? ""
let codexAccountsSource = (try? String(contentsOfFile: "Tally/Providers/Codex/CodexAccounts.swift", encoding: .utf8)) ?? ""
expect(claudeAccountsSource.contains("return RemovedHomes.withoutRemoved(dirs.compactMap { dir in")
        && codexAccountsSource.range(of: "var accounts = RemovedHomes.withoutRemoved(dirs.compactMap")
            .flatMap { filtered in codexAccountsSource.range(of: "if accounts.isEmpty,")
                .map { filtered.lowerBound < $0.lowerBound } } == true
        && codexAccountsSource.contains("accounts += RemovedHomes.withoutRemoved([fallback])"),
       "both providers apply the ledger inside discovery, and before the Codex XDG fallback is considered")

// TALLY-C1 re-check: the probe runs off main, so a second press must not start another one, and an answer
// that returns after the phase moved (Try again, cancel) must be dropped BEFORE it writes the phase.
let recheckBody = addStoreSource.range(of: "func recheck()").map { String(addStoreSource[$0.lowerBound...].prefix(1400)) } ?? ""
let staleGuard = recheckBody.range(of: "guard serial == phaseSerial else { return }")
let firstPhaseWrite = recheckBody.range(of: "phase = .pending(")
expect(recheckBody.contains("guard !rechecking, phase.allowsRecheck")
        && addStoreSource.contains("didSet { phaseSerial += 1;")
        && recheckBody.contains("let serial = phaseSerial")
        && staleGuard != nil && firstPhaseWrite != nil
        && staleGuard!.lowerBound < firstPhaseWrite!.lowerBound
        && staleGuard!.lowerBound > (recheckBody.range(of: "Task.detached")?.upperBound ?? recheckBody.endIndex),
       "recheck ignores a second press while probing and drops a stale answer before any phase write")

try? fm.removeItem(at: tmp)
print(failures == 0 ? "ALL PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
