import Foundation
import Observation

/// The account cards' "Renew login": start the provider's own login for ONE account in the
/// background, keep the card honest about it while it runs, and say how it ended.
///
/// Nothing is silent. A renewal that nobody can see is a process holding an account's config home
/// with no way to tell whether it worked, so it announces itself when it starts, marks the card
/// while it runs, and posts its verdict either way. A verdict of "no" opens a real Terminal window
/// on the same command, because the fallback for automation the user cannot watch has to be
/// something they can.
@MainActor
@Observable
final class RenewLoginStore {
    static let shared = RenewLoginStore()

    /// Accounts with a login running right now: two racing each other would write the same
    /// credential twice.
    private(set) var inFlight: Set<String> = DemoUsage.renewingLoginPreview

    /// …and the ones whose login has succeeded but whose discovery has not caught up yet
    /// (AccountSignIn.swift owns that rule and the bug it closes). Observable state, so the moment
    /// an account leaves this set every surface showing it re-renders on its own - the first
    /// version compared a deadline against `Date()` inside a view body, which nothing schedules a
    /// redraw for, so an expired settle could sit on screen until the next poll (codex review,
    /// 2026-08-04).
    private var settling = RenewalSettling()

    /// One deadline task per settling account, so a second renewal replaces the first's rather than
    /// racing it.
    private var settleTasks: [String: Task<Void, Never>] = [:]

    /// What each row keeps of its renewals: running, the result of one that did not finish, and the
    /// last success. Every rule (what clears a result, how long the cooldown runs) is Rust's
    /// (accounts/renewal.rs); this holds the value and feeds it events. Observable, so a result
    /// stays on the row when the panel closes and reopens, and goes only when Rust says it does.
    private(set) var renewalStates: [String: FfiRenewalState] = [:]
    private var lastAttempt: UInt64 = 0

    /// Bumped when a cooldown runs out: availability reads it, so every surface that greyed its
    /// button re-reads the answer at the moment the minute ends rather than at the next redraw.
    private(set) var cooldownTick = 0

    /// Monotonic milliseconds (a sleeping Mac still counts, a changed system clock does not).
    /// Replaceable so a suite can step time without waiting.
    var clock: () -> UInt64 = { RenewLoginStore.monotonicMilliseconds() }
    nonisolated private static let clockOrigin = ContinuousClock.now
    nonisolated static func monotonicMilliseconds() -> UInt64 {
        UInt64(AccountOperationTrace.milliseconds(ContinuousClock.now - clockOrigin))
    }

    func renewalState(_ accountID: String) -> FfiRenewalState {
        renewalStates[accountID] ?? accountRenewalInitial()
    }

    /// How the last attempt on this row ended, if it did not end in a login the row can trust.
    func renewalResult(_ accountID: String) -> FfiRenewalResult? { renewalState(accountID).result }

    func noteRenewal(_ event: FfiRenewalEvent, for accountID: String) {
        renewalStates[accountID] = accountRenewalApply(state: renewalState(accountID), event: event)
    }

    private var readStamps: UInt64 = 0

    /// The next place in the order reads and results happen in. A read takes one when it STARTS
    /// (round or single read alike) and a failed attempt takes one when it is filed, so "started
    /// after the result" is a comparison of two numbers. The ledger generation cannot say it: a
    /// background round never moves it, so a round begun after a failure looked like one begun before.
    func readStamp() -> UInt64 {
        readStamps += 1
        return readStamps
    }

    func fail(_ result: FfiRenewalResult, attempt: UInt64, accountID: String) {
        noteRenewal(.failed(attempt: attempt, result: result, stamp: readStamp()), for: accountID)
    }

    /// A read of this account that started at `stamp` came back with numbers (UsageStore).
    func noteReadSucceeded(_ accountID: String, stamp: UInt64) {
        guard renewalStates[accountID]?.result != nil else { return }
        noteRenewal(.readSucceeded(stamp: stamp), for: accountID)
    }

    /// Whether a login is happening for this account: running, or succeeded and still settling.
    /// THE question every surface asks - the card's chip, the Settings row, both context menus and
    /// the notification's action all read this one answer rather than each assembling their own.
    func isRenewing(_ accountID: String) -> Bool {
        inFlight.contains(accountID) || settling.contains(accountID)
    }

    /// Whether Tally can renew this account RIGHT NOW, and if not, why: it knows how (a config
    /// home to point at, a login command for the provider, and the name of the variable that
    /// selects the home), nothing is already doing it, and the last success is over a minute old.
    ///
    /// Never in demo mode. Those cards are fixtures with no config home behind them, so the entry
    /// could only ever fail, and a menu item that cannot work must not look like one that can.
    ///
    /// The account id is part of the question rather than something each caller checks afterwards:
    /// every entry point that offers a renewal disables itself on this one answer, and the entry
    /// that has no UI to disable (the expiry notification's button) is caught by the same rule
    /// inside `renew` below.
    func availability(accountID: String, providerID: String, home: String?) -> FfiRenewalAvailability {
        _ = cooldownTick
        return accountRenewalAvailability(
            state: renewalState(accountID),
            facts: FfiRenewalFacts(
                demo: DemoUsage.isActive,
                canStart: home != nil && RenewLoginCommand.plan(providerID: providerID) != nil
                    && IntegrationsStore.Shim(rawValue: providerID) != nil,
                settling: isRenewing(accountID)),
            nowMs: clock())
    }

    func canRenew(accountID: String, providerID: String, home: String?) -> Bool {
        availability(accountID: accountID, providerID: providerID, home: home).available
    }

    /// The same answer from an id alone (the status line's Retry has nothing else), `nil` when it
    /// can be pressed.
    func unavailableReason(accountID: String) -> String? {
        guard let account = UsageStore.shared.discoveredAccounts.first(where: { $0.id == accountID })
        else { return nil }
        return unavailableReason(accountID: accountID, providerID: account.providerID,
                                 home: account.launchHome)
    }

    /// Why the sign-in button is greyed, in words, for its tooltip.
    func unavailableReason(accountID: String, providerID: String, home: String?) -> String? {
        guard let reason = availability(accountID: accountID, providerID: providerID, home: home)
            .reason else { return nil }
        switch reason {
        case .demo: return L("Not available in demo mode.")
        case .cannotStart: return L("Tally does not know how to sign this account in.")
        case .running, .settling: return L("A sign-in is already in progress for this account.")
        case .cooldown(let remainingMs):
            return String(format: L("Signed in a moment ago. You can sign in again in %d seconds."),
                          Int((remainingMs + 999) / 1000))
        }
    }

    /// A success starts the minute; the button wakes when it ends. How long that is stays Rust's.
    func startCooldown(_ accountID: String) {
        let verdict = accountRenewalAvailability(
            state: renewalState(accountID),
            facts: FfiRenewalFacts(demo: false, canStart: true, settling: false), nowMs: clock())
        guard case .cooldown(let remainingMs)? = verdict.reason else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(remainingMs) + 50))
            self?.cooldownTick += 1
        }
    }

    /// Renew from an account id alone, resolving the provider, the display name and the config home
    /// from the stores. What the surfaces that only ever HAVE an id need: the expiry notification's
    /// button and the card's "Login expired" chip. An account that has since gone (a config home
    /// deleted while the alert sat on screen) simply does nothing.
    func renew(accountID: String) {
        guard let account = UsageStore.shared.discoveredAccounts.first(where: { $0.id == accountID }),
              let home = account.launchHome else { return }
        renew(accountID: accountID, providerID: account.providerID,
              label: SettingsStore.shared.displayLabel(accountID: accountID,
                                                       fallback: account.label),
              home: home)
    }

    func renew(accountID: String, providerID: String, label: String, home: String) {
        // `isRenewing`, not the in-flight set: an account whose renewal just succeeded is still
        // being resolved, and the surface that gets here without a button to disable (the expiry
        // notification's action) has nothing else standing between it and a second login.
        guard availability(accountID: accountID, providerID: providerID, home: home).available,
              // The config-home variable, read from the same place the PATH shims read it, so a
              // third spelling of CLAUDE_CONFIG_DIR / CODEX_HOME can never drift in.
              let envKey = IntegrationsStore.Shim(rawValue: providerID)?.envKey
        else { return }
        // Who this home is MEANT to be, taken BEFORE the login can change what the home says
        // (B-4530): the login is asked for that address and then held to it once it lands. Claude
        // only: Codex keeps its identity in a file Tally never opens.
        let isClaude = providerID == ClaudeAccounts.providerID
        let expected = isClaude ? Self.expectedIdentity(accountID: accountID, home: home) : nil
        let readingBefore = isClaude ? Self.claudeReading(home: home) : nil
        let stateBefore = readingBefore?.modifiedAt
        // What the file says now, apart from who the home is MEANT to be: after a wrong login the
        // two differ, and the landing check has to tell a file that has not been rewritten yet from
        // one that was.
        let profileBefore = readingBefore?.who
        guard let plan = RenewLoginCommand.plan(providerID: providerID,
                                                loginHint: expected?.email) else { return }
        // The signed-in address names the account; the nickname ("Claude 5") only does to the user
        // who chose it, and a notification is read away from every list that pairs the two. The
        // account being renewed is often one no poll has named yet, so Claude's own config file
        // (no credentials in it) stands in. Codex has no such file: its address comes only from the
        // CLI, and auth.json is not opened (CodexIdentity).
        let polled = UsageStore.shared.accounts.first { $0.id == accountID }?.accountEmail
            ?? (providerID == ClaudeAccounts.providerID
                ? ClaudeAccounts.profile(configDir: home).email : nil)
        let named = LoginStatusStore.shared.identityEmail(accountID: accountID, polled: polled) ?? label
        let executable = Self.providerExecutable(providerID)
        let environment = RenewLoginCommand.environment(envKey: envKey, home: home,
                                                        providerID: providerID)
        // Before anything asynchronous can happen, so the card is already marked by the time the
        // menu closes: a click that produces no visible change reads as a broken button.
        // The operation clock starts here, at the click: everything below is what the person waits through.
        let trace = AccountOperationTrace.begin(providerID: providerID, kind: .relogin)
        inFlight.insert(accountID)
        // A previous success is over: this attempt's own outcome is the only one worth settling,
        // or an old deadline would still be running against a renewal that has since been retried.
        endSettling(accountID)
        lastAttempt += 1
        let attempt = lastAttempt
        noteRenewal(.accepted(attempt: attempt), for: accountID)
        // Who the home is meant for is on record, and published, before anything below can start a
        // login that may put another account in it: from then on the CLI reads the home's own file
        // when it is about to use it and refuses one that names somebody else.
        if isClaude {
            LoginStatusStore.shared.openLoginClaim(accountID, expected: expected)
            UsageStore.shared.republishSnapshot()
        }
        trace.mark(.enqueue)
        Task {
            // Bounded wait: with notification permission still undecided the post sits on the
            // system's permission banner, and the login must start within seconds regardless.
            let announced = await SystemAlert.postWithin(
                1.5, title: "\(named) · " + L("Renewing login"),
                body: L("Finish the sign-in in your browser; Tally will say when it lands."))
            // The card's own line is the other signal, but it is only a signal where a card is on
            // screen - the popover closes along with the menu that was clicked in it. With
            // notifications switched off there would be nothing left to see AND nothing to hear
            // at the end either, so the renewal is done where it cannot be missed instead: a
            // Terminal window the user watches, running the very same command.
            guard announced else {
                // Terminal (or the clipboard) runs the login: no process of ours to time.
                trace.missing(.processStart, .terminalHandoff)
                trace.missing(.processExit, .terminalHandoff)
                trace.missing(.rowLanded, .terminalHandoff)
                _ = await openTerminal(executable: executable, envKey: envKey, home: home,
                                       providerID: providerID, plan: plan)
                // Tally is blind from here (LoginTerminalFallback waits for the WINDOW, not for the
                // login in it), so the login-status probe is told to stop skipping rounds for this
                // account - otherwise a sign-in finished in that window leaves the "Login expired"
                // chip up for the rest of the probe interval.
                handOff(accountID, providerID: providerID, home: home, named: named,
                        expected: expected, stateBefore: stateBefore,
                        profileBefore: profileBefore, attempt: attempt)
                inFlight.remove(accountID)
                return
            }
            let outcome = await RenewLoginRunner.run(executable: executable, plan: plan,
                                                    environment: environment, trace: trace)
            // A login that reports success is not yet a login into THIS account (B-4530): the CLI
            // writes whoever the browser was signed in as. The check runs before every success
            // effect below, so a wrong account earns no cooldown, no settling, no retired session
            // marks and no onboarding note - only the notice that says what happened.
            var landing = RenewalIdentity.Verdict.match
            if case .renewed = outcome, isClaude {
                landing = await RenewalIdentity.confirm(expected: expected, before: stateBefore,
                                                        profileBefore: profileBefore) {
                    Self.claudeReading(home: home)
                }
                if landing == .match { LoginStatusStore.shared.releaseIdentity(accountID: accountID) }
            }
            // Entered BEFORE the in-flight flag drops, in the same synchronous step: the instant
            // that flag goes every surface re-renders and offers the sign-in again, while discovery
            // still has this account down as signed out (AccountSignIn.swift).
            if case .renewed = outcome, landing == .match {
                noteRenewal(.succeeded(attempt: attempt, nowMs: clock()), for: accountID)
                trace.mark(.rowLanded)
                startCooldown(accountID)
                beginSettling(accountID, attempt: attempt)
            }
            inFlight.remove(accountID)
            switch outcome {
            case .renewed:
                guard landing == .match else {
                    await announceUnmatched(landing, accountID: accountID, named: named,
                                            expected: expected, attempt: attempt)
                    trace.mark(.rowLanded)
                    return
                }
                // The login is in, and that is all the login wrote. Claude Code's first-run wizard
                // is what records having BEEN through it, so a home signed in this way still opens
                // on the theme picker and asks for a sign-in that already happened - which is the
                // first thing the user sees when they launch the account they just added
                // (ClaudeOnboarding.swift). Claude only, this home only, and a no-op for every
                // account that has ever been launched.
                markClaudeOnboardingComplete(providerID: providerID, home: home)
                // Before anything asynchronous: the card's "Login expired" chip is read off the
                // last probe's verdict, and the CLI that just signed in knows better than a probe
                // that ran before it. The forced round behind this replaces the assumption with an
                // answer within seconds (LoginProbeGate.swift).
                LoginStatusStore.shared.loginRenewed(accountID)
                // The reason to renew is usually that this account stopped reading, so ask again
                // now: this one account only (never a round, which waits on every other CLI), and
                // started before the notice so the row is already reading when it arrives.
                Task { await UsageStore.shared.readRenewedAccount(accountID, trace: trace.scoped(.read)) }
                // The account's session marks go with the renewal (B-4530). That is an inference:
                // Tally cannot see what credential each running session holds, so the notice asks
                // for a message in each one that was cleared to confirm it recovered.
                let retired = LoginHealthStore.shared.retireSessions(accountID, at: Date())
                let body = AccountSignIn.renewedBody(
                    L("This account is signed in again."),
                    sessionNote: String(format: L("Sessions that failed earlier (%d): send a message in each, or run /login, to confirm they recovered."), retired),
                    retiredCount: retired)
                _ = await SystemAlert.post(title: "\(named) · " + L("Login renewed"), body: body)
            case .failed(let failure):
                // The row keeps how this ended, whatever the Terminal window below goes on to do.
                fail(Self.result(failure), attempt: attempt, accountID: accountID)
                trace.mark(.rowLanded)
                let opened = await openTerminal(executable: executable, envKey: envKey, home: home,
                                                providerID: providerID, plan: plan)
                // Same reason as the announcement-refused path above, and this is the one the user
                // actually hit: the first attempt failed, they finished the login in the Terminal
                // window (or retried), and the chip has to come down on its own.
                handOff(accountID, providerID: providerID, home: home, named: named,
                        expected: expected, stateBefore: stateBefore,
                        profileBefore: profileBefore, attempt: attempt)
                _ = await SystemAlert.post(
                    title: "\(named) · " + L("Login not renewed"),
                    body: Self.reason(failure) + " " + (opened
                        ? L("A Terminal window is open on the same command, so you can finish it there.")
                        : L("The login command is on the clipboard: paste it into a terminal.")))
            }
        }
    }

    // MARK: The settling window

    /// A renewal reported success. Which accounts that is worth bridging for is the set's own rule
    /// (`RenewalSettling.begin`); all this contributes is what discovery currently says.
    private func beginSettling(_ accountID: String, attempt: UInt64) {
        let isDormant = UsageStore.shared.discoveredAccounts
            .first { $0.id == accountID }?.isDormant == true
        guard settling.begin(accountID, isDormant: isDormant) else { return }
        settleTasks[accountID]?.cancel()
        // The deadline is a scheduled change of state, not a timestamp for a view to compare
        // against: when it fires it MUTATES the set, which is what makes every surface redraw. A
        // view reading a clock would have gone on saying "renewing" until something else happened
        // to redraw it, which at the poll interval the user can set is up to fifteen minutes.
        settleTasks[accountID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(RenewalSettling.window))
            guard !Task.isCancelled else { return }
            self?.endSettling(accountID)
            // The login reported success and discovery never agreed: the row says so rather than
            // quietly going back to a red chip with no word about what happened.
            if UsageStore.shared.discoveredAccounts.first(where: { $0.id == accountID })?.isDormant == true,
               let self { fail(.unconfirmed, attempt: attempt, accountID: accountID) }
        }
    }

    private func endSettling(_ accountID: String) {
        settleTasks.removeValue(forKey: accountID)?.cancel()
        settling.end(accountID)
    }

    /// Discovery spoke, and it is the better witness: an account it no longer calls dormant is
    /// signed in again, so its settling ends now instead of running out the deadline. Called with
    /// the whole round (`UsageStore.refresh`), so no account can be forgotten by a caller.
    func discoveryReported(dormant: Set<String>) {
        guard settling.discovered(dormant: dormant) else { return }
        for id in settleTasks.keys.filter({ !settling.contains($0) }) {
            settleTasks.removeValue(forKey: id)?.cancel()
        }
    }

    /// Rounds a handed-off login has asked for on its own, one task per account, so a second
    /// handoff replaces the first ladder rather than running beside it.
    var handoffPolls: [String: Task<Void, Never>] = [:]

    /// Who the home is meant to be: Tally's remembered address first, the home's own file second
    /// (RenewalIdentity.expectedIdentity says why in that order).
    private static func expectedIdentity(accountID: String, home: String) -> RenewalIdentity.Who? {
        // An open claim recorded who the home was meant for, uuid included: after a refused login
        // the home's own file names the wrong account, and an address alone may not exist.
        if let held = LoginStatusStore.shared.loginClaim(accountID) {
            return RenewalIdentity.Who(email: held.email ?? LoginStatusStore.shared.expectedEmail(accountID),
                                       uuid: held.uuid)
        }
        let profile = ClaudeAccounts.profile(configDir: home)
        return RenewalIdentity.expectedIdentity(
            remembered: LoginStatusStore.shared.expectedEmail(accountID),
            profile: RenewalIdentity.Who(email: profile.email, uuid: profile.accountUUID))
    }

    /// What the home's state file says now, and when it last changed. Not main-actor work in
    /// spirit (a file read), so it is `nonisolated`; the reads happen a few at a time while a
    /// landing is confirmed.
    nonisolated static func claudeReading(home: String) -> RenewalIdentity.Reading {
        let url = claudeStateFile(forConfigDir: URL(fileURLWithPath: home, isDirectory: true))
        let profile = ClaudeAccounts.profile(configDir: home)
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        return (RenewalIdentity.Who(email: profile.email, uuid: profile.accountUUID), modified)
    }

    /// Reads the credential fingerprint in one config home. Every part of it is an attribute read:
    /// no credential is opened, and the Keychain query returns no secret and raises no consent
    /// prompt (the same probe discovery uses, AddAccountProbe). What a difference between two of
    /// them means is the gate's (LoginProbeGate.CredentialStamp).
    nonisolated static func credentialStamp(providerID: String,
                                        home: String) -> LoginProbeGate.CredentialStamp {
        let dir = URL(fileURLWithPath: home)
        let file = dir.appendingPathComponent(addAccountAuthFile(providerID: providerID))
        // Existence is read on its own rather than inferred from the attributes: a `stat` that
        // fails says nothing about whether the file is there, and a credential appearing where
        // there was none is the whole signal for a provider that keeps no Keychain item.
        let exists = FileManager.default.fileExists(atPath: file.path)
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        // Only Claude Code keeps a login in the Keychain; asking about a codex one would be asking
        // a question with no answer.
        let service = providerID == "claude" ? claudeKeychainService(forConfigDir: dir) : nil
        return LoginProbeGate.CredentialStamp(
            fileExists: exists,
            fileModifiedAt: attributes?[.modificationDate] as? Date,
            fileSize: (attributes?[.size] as? NSNumber)?.intValue,
            keychain: service.map { KeychainReader.exists(service: $0) } ?? false,
            keychainModifiedAt: service.flatMap { KeychainReader.modifiedAt(service: $0) })
    }

    /// How a login command that ended without signing in is filed on the row.
    static func result(_ failure: RenewLoginRunner.Failure) -> FfiRenewalResult {
        switch failure {
        case .notInstalled, .couldNotStart: return .startFailed
        case .cancelled: return .cancelled
        case .reported: return .rejected
        case .timedOut: return .timedOut
        }
    }

    /// Also the add-account flow's wording (AddAccountStore), so the two stay one table.
    static func reason(_ failure: RenewLoginRunner.Failure) -> String {
        switch failure {
        case .notInstalled: return L("Tally could not find the login command on this Mac.")
        case .couldNotStart: return L("Tally could not start the login command.")
        case .cancelled: return L("The sign-in was cancelled.")
        case .reported: return L("The login command ended without signing in.")
        case .timedOut: return L("The sign-in did not finish in time.")
        }
    }

    /// The visible fallback: the same command, in a Terminal window the user drives themselves.
    /// Shared with the add-account flow (LoginTerminalFallback), which needs the identical escape
    /// hatch for the identical reason.
    private func openTerminal(executable: String, envKey: String, home: String, providerID: String,
                              plan: RenewLoginCommand.Plan) async -> Bool {
        await LoginTerminalFallback.openTerminal(executable: executable, envKey: envKey, home: home,
                                                 providerID: providerID, plan: plan)
    }

    /// The provider CLI (named after the provider), resolved to a REAL binary and never to Tally's
    /// own PATH shim - the shared rule, because the login-status probe has to spawn the very same
    /// binary against the very same account (see ProviderCLI).
    ///
    /// `-TallyRenewLoginCLI` is the dev-build hook, the same shape as -TallyDryNotifyTest and
    /// -TallyResetHintTest: point the renewal at a stand-in CLI so the whole chain (menu →
    /// notification → card → runner → verdict → fallback) can be exercised without spending a real
    /// credential on a real login.
    private static func providerExecutable(_ cli: String) -> String {
        ProviderCLI.executable(cli, devOverrideKey: "TallyRenewLoginCLI")
    }
}
