import Foundation

/// The Claude (Max/Pro) usage provider - read entirely through the official CLI
/// (`claude -p "/usage"` per account). This provider does not read tokens or call vendor endpoints.
/// The CLI runs with its own first-party identity, refreshes its own token when expired, and its
/// requests land in the identified client's rate-limit bucket. See NORTH_STAR "不在範圍".
struct ClaudeProvider: UsageProvider {
    let id = ClaudeAccounts.providerID
    let displayName = "Claude"

    func discoverAccounts() -> [ProviderAccount] {
        ClaudeAccounts.discover()
    }

    func fetchUsage(for account: ProviderAccount, userInitiated: Bool) async -> AccountUsage {
        guard let home = account.launchHome else {
            return .failure(account: account, providerID: id, message: L("No usage data"))
        }
        // Who the account is comes from a plain local file, not from the poll, so it is read up
        // front and carried by every outcome: a card whose first poll failed still names its
        // account, and a config dir signed in as somebody else reports the new identity even while
        // the last-good numbers are the old account's. Read once more after the probe when the
        // first read named nobody.
        var profile = ClaudeAccounts.profile(configDir: home)
        func failed(_ message: String, detail: String? = nil) -> AccountUsage {
            .failure(account: account, providerID: id, message: message,
                     planName: profile.plan, accountEmail: profile.email, errorDetail: detail)
        }
        guard CLIRunner.resolve("claude") != nil else {
            return failed(L("Claude CLI not found"))
        }
        // Default home runs with CLAUDE_CONFIG_DIR unset on the old read and with an empty
        // CLAUDE_SECURESTORAGE_CONFIG_DIR on the isolated one (Keychain-namespacing rule; see
        // ClaudeUsageCLI.fetchUsageText).
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude").path
        let configDir = (home == defaultHome) ? nil : home

        let authMark = await LoginStatusStore.shared.beginUsageAuthentication()
        let (text, timedOut, noSubscription) = await ClaudeUsageCLI.fetchUsage(
            configDir: configDir, userInitiated: userInitiated, billingType: profile.billingType)
        // The probe takes seconds; a login that had only just landed has written its profile by
        // now, so a card no longer waits a whole retry to say whose it is (B-1702).
        profile = ClaudeAccounts.profile(configDir: home, unlessNamed: profile)
        guard let text else {
            // Out of time with nothing printed: the Mac was too busy, which the next round retries.
            // Apart from "read failed" so a slow round does not read as a broken account.
            return failed(timedOut ? L("This Mac is busy: the read timed out, it will retry next round")
                                   : L("Claude CLI read failed"))
        }
        if ClaudeUsageCLI.authenticationRejected(text) {
            await LoginStatusStore.shared.usageAuthentication(account: account, authenticated: false, since: authMark)
            return failed(L("No credentials: run `claude` to sign in"))
        }
        let metrics = ClaudeUsageTextMapper.map(text: text)
        if noSubscription {
            // Signed in and answering, with no plan behind the login: a known state, not a failed
            // read, so no error, no numbers and nothing to retry. The next round asks again and the
            // row is an ordinary one the moment the account has a plan.
            await LoginStatusStore.shared.usageAuthentication(account: account, authenticated: true, since: authMark)
            return AccountUsage(
                id: account.id, providerID: id, accountLabel: account.label,
                planName: profile.plan, accountEmail: profile.email, metrics: [],
                refreshedAt: Date(), error: nil, noSubscription: true
            )
        }
        guard !metrics.isEmpty else {
            // The CLI ran and was not refused, yet printed no `Current ...` line: Claude answered
            // without this account's limits (2026-09-28, a 403 behind a clean exit). Say what to
            // do, the way the credentials line above does; the longer why hovers.
            return failed(L("No quota returned: if it persists, run /login"),
                          detail: L("Claude Code answered /usage for this account without its limits. It usually clears on a later refresh; if it keeps happening, run /login in a Claude Code session on this account."))
        }
        await LoginStatusStore.shared.usageAuthentication(account: account, authenticated: true, since: authMark)
        return AccountUsage(
            id: account.id, providerID: id, accountLabel: account.label,
            planName: profile.plan, accountEmail: profile.email, metrics: metrics,
            refreshedAt: Date(), error: nil
        )
    }
}
