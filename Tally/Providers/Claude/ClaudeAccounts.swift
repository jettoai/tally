import Foundation
import os

/// Discovers Claude Code accounts on this machine. Discovery only PROBES that each config dir's
/// Keychain login exists (an attribute check - the secret is never read); usage itself is fetched
/// through the official CLI (`ClaudeUsageCLI`). These discovery and usage paths do not read
/// credential values, so a login's expiry date is unknown to Tally.
///
/// Claude Code namespaces its Keychain item by config dir: the default `~/.claude` uses the bare
/// service name; any dir set via `CLAUDE_CONFIG_DIR` (e.g. `~/.claude2`) appends
/// `-<first 8 hex of SHA-256 of the absolute dir path>`. This is what lets Tally monitor two Max
/// accounts independently - the whole point of the project.
enum ClaudeAccounts {
    static let providerID = "claude"

    /// Keychain service name for a given config dir. `~/.claude` → bare; others → hashed suffix.
    ///
    /// The derivation itself lives in Core/Keychain/ClaudeKeychainService.swift because `tally add`
    /// needs the identical name to tell a logged-in home from a free slot, and two copies of a hash
    /// rule fail silently when they drift (a wrong name simply finds nothing, which is
    /// indistinguishable from "not logged in").
    static func service(forConfigDir dir: URL) -> String {
        claudeKeychainService(forConfigDir: dir)
    }

    /// Human label = provider name + the dir's distinguisher: `~/.claude` → "Claude",
    /// `~/.claude2` → "Claude 2", `~/.claude-work` → "Claude work". Users can override with a nickname.
    private static func label(forConfigDir dir: URL) -> String {
        let suffix = dir.lastPathComponent.dropFirst(".claude".count)  // "", "2", "-work"
        let distinguisher = suffix.trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
        return distinguisher.isEmpty ? "Claude" : "Claude \(distinguisher)"
    }

    /// Every `~/.claude*` directory whose Keychain login exists, `~/.claude` first.
    static func discover() -> [ProviderAccount] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var dirs: [URL] = []

        let defaultDir = home.appendingPathComponent(".claude", isDirectory: true)
        dirs.append(defaultDir)
        // Names only: see AccountHomeListing for why no other home entry may be asked about.
        dirs += accountConfigDirs(base: ".claude", home: home)

        return RemovedHomes.withoutRemoved(dirs.compactMap { dir in
            let svc = service(forConfigDir: dir)
            guard KeychainReader.exists(service: svc) else { return nil }
            return ProviderAccount(
                id: "\(providerID):\(dir.lastPathComponent)",
                providerID: providerID,
                label: label(forConfigDir: dir),
                locator: ["service": svc, "configDir": dir.path],
                launchHome: dir.path
            )
        })
    }

    /// The last background scan, for readers on the main thread (Sentry TALLY-C1: `discover()` asks
    /// securityd once per home, and a stalled answer froze the launch). Nil until the first scan.
    private static let snapshot = OSAllocatedUnfairLock<[ProviderAccount]?>(initialState: nil)

    /// Set by the app at launch: until the first scan has landed, main-thread callers wait for it
    /// (`IntegrationsStore.refresh`) instead of probing. Off in tests and the CLI, which have no UI to freeze.
    nonisolated(unsafe) static var requiresFirstScan = false {
        didSet {
            #if DEBUG
            KeychainReader.forbidMainThread = requiresFirstScan // Debug builds also trap a probe on main
            #endif
        }
    }
    static var firstScanPending: Bool { requiresFirstScan && snapshot.withLock { $0 == nil } }

    /// `discover()`, except the main thread reads the last scan instead of probing the Keychain.
    /// Before the first scan it still probes, so a caller that skipped `rescan()` is slow rather
    /// than wrong (and traps in Debug, see `KeychainReader`).
    static func discoverWithoutBlocking() -> [ProviderAccount] {
        if Thread.isMainThread, let scanned = snapshot.withLock({ $0 }) { return scanned }
        return discover()
    }

    /// Probes off the main thread and publishes the answer; true when it differs from the last one.
    @discardableResult
    static func rescan() async -> Bool {
        let fresh = await Task.detached { discover() }.value
        return snapshot.withLock { let changed = $0 != fresh; $0 = fresh; return changed }
    }

    /// What the account's non-secret CLI config (`.claude.json` → `oauthAccount`) can say about the
    /// account itself. The config file carries no credentials - the OAuth token lives in the
    /// Keychain, which Tally never reads - and per-account dirs each have their own copy.
    struct Profile {
        /// e.g. `organizationRateLimitTier` "default_claude_max_20x" → "Ultra".
        var plan: String?
        /// The signed-in email, shown only as the card's hover tooltip. Never logged or published.
        var email: String?
        /// `oauthAccount.accountUuid`: which Claude account this home is signed into. Compared in
        /// memory only, to tell two homes signed into ONE account apart from two accounts
        /// (SharedLogin.swift, jettoai/tally#6). An identity, so never logged, printed, written to a
        /// file or published to the snapshot. nil when the file predates the field or is missing.
        var accountUUID: String?
        /// `oauthAccount.billingType`: "none" on an account with no plan, "stripe_subscription" on a
        /// paying one. nil when the file, the field or a string value is missing, which means "do not
        /// know" and never "no plan" (`ClaudeUsageCLI.hasNoSubscription`). Not a credential.
        var billingType: String?
    }

    /// Both config-derived account facts in one decode: the file runs to six figures of bytes
    /// (chat history lives there too), so parsing it once per refresh rather than once per field
    /// matters.
    /// Addressed through the shared `claudeStateFile(forConfigDir:)`: the default home keeps its
    /// state one level up, at `~/.claude.json`, and a `~/.claude/.claude.json` that happens to sit
    /// there is a stale copy that names whoever was signed in when it was left behind.
    static func profile(configDir: String) -> Profile {
        let url = claudeStateFile(forConfigDir: URL(fileURLWithPath: configDir, isDirectory: true))
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(Config.self, from: data),
              let account = config.oauthAccount else { return Profile() }
        return Profile(plan: account.planLabel, email: account.email, accountUUID: account.uuid,
                       billingType: account.billingType?.value)
    }

    /// The same read, skipped when an earlier one already named the account. A login lands its
    /// credential a moment before it writes `oauthAccount` (B-1702: the Keychain item and the
    /// profile fetch fell in the same second), so a read taken right as the account appears can
    /// find nobody; asking again once the usage probe returns names it on that same round.
    static func profile(configDir: String, unlessNamed earlier: Profile) -> Profile {
        earlier.email != nil ? earlier : profile(configDir: configDir)
    }

    /// A string field whose value of another type reads as absent, so one vendor format change in
    /// this field cannot cost the account its email, plan and identity.
    private struct LenientString: Decodable {
        let value: String?
        init(from decoder: Decoder) throws { value = try? decoder.singleValueContainer().decode(String.self) }
    }

    private struct Config: Decodable {
        var oauthAccount: Account?

        struct Account: Decodable {
            var organizationRateLimitTier: String?
            var organizationType: String?
            var emailAddress: String?
            var accountUuid: String?
            var billingType: LenientString?

            var uuid: String? {
                guard let value = accountUuid, !value.isEmpty else { return nil }
                return value
            }

            var email: String? {
                guard let value = emailAddress, !value.isEmpty else { return nil }
                return value
            }

            var planLabel: String? {
                if let tier = organizationRateLimitTier, !tier.isEmpty {
                    let trimmed = tier
                        .replacingOccurrences(of: "default_", with: "")
                        .replacingOccurrences(of: "claude_", with: "")
                    // Anthropic's names today: Max ($100, 5x Pro) and Ultra ($200, the old 20x tier).
                    // The tier strings still say max_5x / max_20x.
                    switch trimmed {
                    case "max_20x", "ultra": return "Ultra"
                    case "max_5x", "max": return "Max"
                    default: break
                    }
                    let pretty = trimmed.split(separator: "_")
                        .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                        .joined(separator: " ")
                    if !pretty.isEmpty { return pretty }
                }
                // Fallback: organizationType "claude_max" → "Max".
                if let type = organizationType?.split(separator: "_").last {
                    return type.prefix(1).uppercased() + type.dropFirst()
                }
                return nil
            }
        }
    }
}
