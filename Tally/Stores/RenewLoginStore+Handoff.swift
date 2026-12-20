import Foundation

// The part of "Renew login" that runs after Tally has handed the sign-in to a Terminal window it
// cannot watch, and what a landing that is not the right account says (split out of
// RenewLoginStore.swift for its line limit; the stored state it uses lives there).

extension RenewLoginStore {

    /// A login Tally handed to a Terminal window and cannot watch. Two things follow, and the
    /// second is why the first is not enough on its own:
    ///
    /// The probe gate stops skipping rounds for this account, so whichever round happens next is
    /// allowed to ask rather than being held by the five-minute throttle. But FORCING a round is
    /// not the same as having one: this call returns while the user is still typing in a window
    /// Tally cannot see, and the only thing that would otherwise notice the login landing is the
    /// config-dir watcher, whose whole contract is to be fail-open (AccountDirWatcher). With
    /// neither, the account sits dormant with its red chip until the poll timer comes round, which
    /// is up to fifteen minutes at the interval the user can set (codex review, 2026-08-03).
    ///
    /// So a ladder runs behind the handoff, on two clocks that are deliberately not the same one.
    /// The person's clock is `LoginProbeGate.handoffPatience` - minutes, because a sign-in is a
    /// browser round trip with a human in it. The probe's clock is the gate's `roundsLeft` - a
    /// handful, for the seconds between a credential appearing and the CLI agreeing that it has.
    ///
    /// Every tick looks at the credential itself first: a `stat` and a Keychain attribute, no CLI
    /// and no network. Only a tick that sees it CHANGE asks for a refresh, which rediscovers the
    /// account (a landed credential makes it live again, which is what clears the chip and the
    /// "Login expired" row together) and carries the forced probe with it. Spending a round per
    /// tick instead made three of them the deadline for the user as well, so anyone slower than
    /// thirty seconds finished their login into a ladder that had already stopped (codex review,
    /// 2026-08-03).
    ///
    /// It stops at the first round that says the account is no longer waiting on a login, and at
    /// the deadline either way, so a login abandoned in that Terminal window costs a file check
    /// every ten seconds for five minutes and nothing else.
    ///
    /// A landed credential is not yet the RIGHT account (B-4530). This path used to take the
    /// landing at its word: it never looked at who had signed in, and it never retired the
    /// account's session marks either, so a correct sign-in left the red marker up and a wrong one
    /// went unnoticed. The landing is now checked the way a background login is (`expected` is
    /// who the home was meant to be, `stateBefore` the state file's time at the handoff): a match
    /// retires the marks, a mismatch says so and stops, and a home that would not say who is in it
    /// is reported as unconfirmed without retiring anything.
    ///
    /// A hand-off that ends with nothing changed (the window closed, the person walked away) is
    /// neither a success nor a cancellation Tally can see, so the row keeps "unconfirmed" with
    /// Retry (`attempt` is the one this hand-off belongs to; a newer press makes it stale). The
    /// last beat looks at the credential BEFORE the deadline is judged, so a login finished in the
    /// final seconds still counts.
    func handOff(_ accountID: String, providerID: String, home: String, named: String,
                 expected: RenewalIdentity.Who?, stateBefore: Date?,
                 profileBefore: RenewalIdentity.Who?, attempt: UInt64) {
        LoginStatusStore.shared.loginHandedOff(accountID)
        handoffPolls[accountID]?.cancel()
        handoffPolls[accountID] = Task {
            // Keychain probes run off the main thread (Sentry TALLY-C1).
            let before = await Task.detached { Self.credentialStamp(providerID: providerID, home: home) }.value
            let started = Date()
            var landed = false
            while true {
                try? await Task.sleep(for: .seconds(LoginProbeGate.handoffPollDelay))
                guard !Task.isCancelled else { return }
                if !landed, await Task.detached(operation: { Self.credentialStamp(providerID: providerID, home: home) })
                    .value.landed(after: before) {
                    landed = true
                    // The gate's rounds start HERE, not at the handoff: any spent while the user
                    // was still typing were spent on a question nothing on disk could answer yet.
                    LoginStatusStore.shared.loginHandedOff(accountID)
                    if providerID == ClaudeAccounts.providerID {
                        let verdict = await RenewalIdentity.confirm(expected: expected,
                                                                    before: stateBefore,
                                                                    profileBefore: profileBefore) {
                            Self.claudeReading(home: home)
                        }
                        guard !Task.isCancelled else { return }
                        if verdict == .match {
                            LoginStatusStore.shared.releaseIdentity(accountID: accountID)
                            _ = LoginHealthStore.shared.retireSessions(accountID, at: Date())
                            noteRenewal(.succeeded(attempt: attempt, nowMs: clock()), for: accountID)
                            startCooldown(accountID)
                        } else {
                            await announceUnmatched(verdict, accountID: accountID, named: named,
                                                    expected: expected, attempt: attempt)
                            if case .mismatch = verdict { return }
                        }
                    } else {
                        // Codex names nobody to check against (CodexIdentity), so a landed
                        // credential is the success. Without this the attempt stays `running` for
                        // good and "Renew login…" is greyed until the app restarts.
                        noteRenewal(.succeeded(attempt: attempt, nowMs: clock()), for: accountID)
                        startCooldown(accountID)
                    }
                }
                let tick = LoginProbeGate.handoffTick(
                    elapsed: Date().timeIntervalSince(started), credentialLanded: landed,
                    awaitingLogin: LoginStatusStore.shared.isAwaitingLogin(accountID))
                if tick == .stop {
                    // Nothing landed, so the home is what it was before the login was started. The
                    // claim stays: a window left open may still land later, and the CLI judges the
                    // home by what its file says whenever it is used.
                    if !landed { fail(.unconfirmed, attempt: attempt, accountID: accountID) }
                    return
                }
                guard tick != .wait else { continue }
                // This account only: a whole round would wait on every other account's CLI.
                await UsageStore.shared.readRenewedAccount(accountID)
                if tick == .askThenStop { return }
            }
        }
    }

    // MARK: Whose login landed (B-4530)

    /// Says what a landing that is NOT a match means, with no success effect behind it, then asks
    /// for a read of THIS account so the card shows what is true now (a home that took somebody
    /// else's login reads as a duplicate of that account's own home from here on). The row keeps
    /// the verdict first, before any notification can be refused or ignored.
    func announceUnmatched(_ verdict: RenewalIdentity.Verdict, accountID: String,
                           named: String, expected: RenewalIdentity.Who?, attempt: UInt64) async {
        NotificationRouter.shared.refreshCategories()
        switch verdict {
        case .match:
            return
        case .mismatch(let signedIn):
            fail(.wrongAccount, attempt: attempt, accountID: accountID)
            // The refresh below (and every poll after it) reads the wrong account out of this home;
            // the memory must keep who it was meant for so the next attempt asks for that one.
            LoginStatusStore.shared.holdIdentity(accountID: accountID, email: expected?.email)
            _ = await SystemAlert.post(
                title: "\(named) · " + L("Wrong account"),
                body: WrongAccountNotice.body(signedIn: signedIn, expected: expected?.email),
                categoryID: WrongAccountNotice.categoryID,
                userInfo: [WrongAccountNotice.accountKey: accountID])
        case .unconfirmed:
            fail(.unconfirmed, attempt: attempt, accountID: accountID)
            _ = await SystemAlert.post(
                title: "\(named) · " + L("Login not confirmed"),
                body: L("Tally could not read which account signed in. If this account still shows signed out, sign in again."))
        }
        await UsageStore.shared.readRenewedAccount(accountID)
    }

    /// The notification's "Keep the new account": the person signed in as somebody else ON
    /// PURPOSE, so the home's identity is updated to who it now holds and the login counts as
    /// renewed. Only this press changes what Tally remembers; a mismatch on its own never does.
    func keepSignedInAccount(accountID: String) {
        guard let account = UsageStore.shared.discoveredAccounts.first(where: { $0.id == accountID }),
              let home = account.launchHome,
              let email = ClaudeAccounts.profile(configDir: home).email else { return }
        LoginStatusStore.shared.adoptIdentity(accountID: accountID, email: email)
        LoginStatusStore.shared.loginRenewed(accountID)
        markClaudeOnboardingComplete(providerID: account.providerID, home: home)
        noteRenewal(.adopted, for: accountID)
        Task { await UsageStore.shared.readRenewedAccount(accountID) }
    }
}
