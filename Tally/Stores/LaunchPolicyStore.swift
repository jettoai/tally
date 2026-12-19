import Foundation
import Observation

/// Which account new CLI sessions launch on, per provider - the USER-INTENT half of the app↔CLI
/// contract, published to `~/.tally/state.json`. The facts half is `UsageSnapshot` (usage numbers,
/// app → CLI, read-only); this file carries choices (UI writes, the `tally` CLI reads on every
/// launch). Separate files so the two writers never race over one document.
///
/// Modes, per provider:
/// - `off`     - observe only: Tally never steers a launch (a dashboard, nothing more), and never
///               moves a RUNNING session between accounts either - no cap handoff, no rebalance,
///               no repick when a window closes, no move at a `tally session clear`. The supervisor
///               still runs everything that is not an account decision (the status line, the board,
///               `tally session send`, the model follow, self-update). Asking `tally claude` for a
///               launch is still an explicit ask and still picks; what off forbids is the choices
///               nobody asked for. The CLI end is TallyCLI/AutoSteering.swift, which lists every
///               mover this reaches.
/// - `manual`  - the user pinned one account (clicking a card in the panel); every launch uses it.
/// - `auto`    - every launch picks the account with the most proven headroom at that moment.
@MainActor
@Observable
final class LaunchPolicyStore {
    enum Mode: String, Codable, CaseIterable { case off, manual, auto }

    /// How much a launched session may do without asking ("default" injects nothing). ONE setting
    /// for every provider, injected in whichever flags that provider's own CLI reads
    /// (TallyCLI/Snapshot.swift `applyLaunchDefaults`): Claude Code's `--permission-mode` and
    /// `--dangerously-skip-permissions`, codex's sandbox policy and approval policy. The case names
    /// are Claude Code's spelling because it was the first provider here; the UI words each one in
    /// the provider's own vocabulary (`label`). User-typed permission flags always win over this
    /// setting.
    enum PermissionMode: String, Codable, CaseIterable {
        case standard = "default", plan, acceptEdits, bypass

        /// This mode in `providerID`'s own vocabulary, which is the wording the person will see the
        /// session come up in: the same steps are plan / accept edits / full access in Claude Code
        /// and read-only / workspace-write / full access in codex. The screens show
        /// `displayName` (the last step translated); this table is the English key. Offering codex claude's words would
        /// name modes codex does not have; giving it its own enum would make one setting into two.
        ///
        /// ONE table for both readers, the Settings picker that offers the choice
        /// (SettingsLaunchRows.swift) and the panel chip that reports it (PopoverLaunchViews.swift),
        /// so a chip can never name a mode by a word Settings does not use.
        func label(_ providerID: String) -> String {
            let codex = providerID == "codex"
            switch self {
            case .standard: return "default"
            case .plan: return codex ? "read-only" : "plan"
            case .acceptEdits: return codex ? "workspace-write" : "accept edits"
            case .bypass: return "Full access"
            }
        }
    }

    struct ProviderPolicy: Codable, Equatable {
        var mode: Mode = .auto
        /// The pinned account (manual mode): id for the UI, launch home denormalized alongside so
        /// the CLI can still launch it even when the account drops out of the snapshot briefly.
        var pinnedAccountID: String?
        var pinnedHome: String?
        var permissionMode: PermissionMode?
        /// "continue" = bare launches resume the directory's latest conversation (escape hatch:
        /// `tally <provider> --new`). nil = start fresh, the CLI's own default.
        var startMode: String?
        /// Launch defaults appended by the tally launcher; nil = inject nothing. Free text for
        /// model names (they drift too fast for a hard-coded picker).
        var model: String?
        var fallbackModel: String?
        var effort: String?
        /// Fallback pairing, applied by the supervisor ONLY after the session's actual model
        /// has degraded to the fallback: a weaker model can deserve a different depth and flags.
        var fallbackEffort: String?
        var fallbackArgs: String?
    }

    static let shared = LaunchPolicyStore()
    static let fileURL = UsageSnapshot.directory.appendingPathComponent("state.json")

    /// Version 2 is the first build that stores Codex's model as a family word; a file below it may
    /// still hold a concrete slug that was the old picker's "tier" and migrates once on its next read.
    nonisolated static let stateVersion = 2

    /// "The Codex migration has run on this machine", kept in a file of its own: `state.json`'s version
    /// does not hold it, because every build that predates version 2 rewrites the whole document with
    /// `version` 1, which would make the next new build migrate a version the person picked in Settings
    /// (`gpt-6.1-sol` becoming `sol`). Same reason as TallyCLI/SelfUpdatePacing.swift's own file.
    nonisolated static let migrationMarkerURL = UsageSnapshot.directory.appendingPathComponent("codex-family-migrated")

    struct StateFile: Codable {
        /// Optional so a file that never carried the key still decodes, read as version 1.
        var version: Int? = LaunchPolicyStore.stateVersion
        var launch: [String: ProviderPolicy]
        /// RETIRED with the Artifact publishing guard: never read, never changed by this build, and
        /// written back exactly as it was found. The schema only ever gains keys, so an older build
        /// reading this file still finds the answer it wrote. Removed with
        /// Tally/Stores/IntegrationsArtifactHook.swift (its header says when).
        var artifactAccount: String?
        /// Per-account settings, keyed by config home: which account the person browses on, and how
        /// much of its quota Tally's own choices must leave them (Tally/Core/AccountReserve.swift).
        ///
        /// TOP LEVEL and keyed by HOME for two reasons: it is not a launch decision, and the thing
        /// it names is a directory rather than an account id. Added under the same
        /// only-ever-gains-keys rule, and omitted entirely while it holds nothing, so a machine
        /// that never marked an account writes the document it always wrote.
        var accounts: [String: AccountRoleSetting]?
        /// The account id Claude in Chrome is signed in to (TallyCLI/ChromeReach.swift routes by it).
        var chromeAccount: String?
        /// The write of the published account state this file belongs to (`AccountRevision`); the
        /// snapshot carries the same number. Only gains keys: nil from a build that predates it.
        var revision: UInt64?
    }

    private(set) var policies: [String: ProviderPolicy]

    /// The retired Artifact setting, carried from the file to the file (StateFile says why).
    private var retiredArtifactAccount: String?

    /// Per-account settings, keyed by config home (Tally/Core/AccountReserve.swift): which account
    /// the user browses claude.ai on, and the slice of its quota Tally's own choices must leave
    /// standing. Empty on a machine where nobody has marked one, which is most of them.
    private(set) var accountSettings: [String: AccountRoleSetting] { didSet { roleAnswers = [:] } }
    private(set) var chromeAccount: String?
    /// Per home, the two role answers for the current `accountSettings`. Both are read from SwiftUI
    /// bodies on every render, and the normalization under them resolves symlinks on disk once per
    /// stored key (`normalizedConfigHome`; Sentry TALLY-T, 2026-09-26), so each home pays that once
    /// per change of the settings rather than once per frame.
    @ObservationIgnored private var roleAnswers: [String: (personal: Bool, reserve: Int)] = [:]

    private init() {
        let migrationRecorded = Self.migrationRecorded()
        defer { Self.recordMigration() }
        if let data = try? Data(contentsOf: Self.fileURL),
           let (file, migrated, changed) = Self.decodeState(data, migrationRecorded: migrationRecorded) {
            policies = migrated
            retiredArtifactAccount = file.artifactAccount
            accountSettings = file.accounts ?? [:]
            chromeAccount = file.chromeAccount
            // The last run died between its two file writes: this file is a number behind the
            // snapshot the app continues from, and nothing else would write it before a launch is
            // refused for the disagreement. Only a file that decoded is rewritten, never a damaged one.
            if changed || AccountRevision.stateNeedsCatchUp(file.revision) { persist() }
        } else {
            policies = [:]
            accountSettings = [:]
        }
    }

    /// Factory defaults for a provider the user has never configured (Albert's call, 2026-07-20):
    /// the target user runs several paid accounts hard, so bare launches continue the last
    /// conversation without permission prompts, on the flagship tier with a deep-reasoning
    /// fallback pairing. "fable" / "opus" are stable aliases (tier 1 / tier 2); "ultracode" is
    /// accepted by `claude --effort` even though its help enum omits it (parse-verified on
    /// 2.1.215). The first user edit persists an entry and wins forever after.
    static func factoryDefault(_ providerID: String) -> ProviderPolicy {
        var policy = ProviderPolicy()
        policy.permissionMode = .bypass
        policy.startMode = "continue"
        if providerID == "claude" {
            policy.model = "fable"
            policy.effort = "high"
            policy.fallbackModel = "opus"
            policy.fallbackEffort = "ultracode"
        } else {
            policy.model = "sol"   // tier 1 (the newest Sol in Codex's list at launch), same rationale as fable above
            policy.effort = "xhigh"
        }
        return policy
    }

    /// What `init` makes of the bytes of state.json. The Codex migration runs only on a file written
    /// before version 2 and only until a build has recorded it (`migrationRecorded`); from then on a slug
    /// in the file is something the person chose in Settings (the picker lists concrete versions) and is
    /// left exactly as stored, whatever version an older build wrote back. `changed` is true when the
    /// file has to be written back, with the migration or just to carry the new version.
    nonisolated static func decodeState(_ data: Data, migrationRecorded: Bool = false)
        -> (file: StateFile, policies: [String: ProviderPolicy], changed: Bool)? {
        guard let file = try? JSONDecoder().decode(StateFile.self, from: data) else { return nil }
        guard !migrationRecorded, (file.version ?? 1) < stateVersion else { return (file, file.launch, false) }
        return (file, migratingCodexModel(file.launch).policies, true)
    }

    nonisolated static func migrationRecorded(at url: URL = migrationMarkerURL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// Written on the first start of a build that is installed, whether or not there was anything to
    /// migrate: a file that never held a slug can still be rewritten with version 1 by an older build.
    /// A build nobody installed writes nothing, like `persist`.
    nonisolated static func recordMigration(at url: URL = migrationMarkerURL, unshipped: Bool = BuildVariant.isUnshipped) {
        guard !unshipped, !migrationRecorded(at: url) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("codex model family migration recorded\n".utf8).write(to: url, options: .atomic)
    }

    /// The bytes `persist` writes for a state document.
    nonisolated static func encodeState(_ file: StateFile) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(file)
    }

    /// Codex's launch default used to be picked from a list of concrete slugs, so a stored
    /// slug meant "that model's tier" rather than "this exact version". It is now stored as the
    /// family word and resolved at launch (CodexModelFamily.swift), so a value of exactly that shape
    /// becomes its family. Run by `decodeState` on a pre-version-2 file only: it cannot tell an old
    /// build's slug from one the person picks now, so it must not see the latter. Idempotent: `sol`
    /// is not a slug and is left alone. Project files are not touched (what a person typed there is
    /// a pin).
    nonisolated static func migratingCodexModel(_ policies: [String: ProviderPolicy]) -> (policies: [String: ProviderPolicy], changed: Bool) {
        guard var codex = policies["codex"], let family = codexFamilyMigration(of: codex.model) else {
            return (policies, false)
        }
        codex.model = family
        var next = policies
        next["codex"] = codex
        return (next, true)
    }

    func policy(_ providerID: String) -> ProviderPolicy {
        policies[providerID] ?? Self.factoryDefault(providerID)
    }

    func mode(_ providerID: String) -> Mode { policy(providerID).mode }

    func setMode(_ providerID: String, _ mode: Mode) {
        var updated = policy(providerID)
        updated.mode = mode
        policies[providerID] = updated
        persist()
    }

    func setPermissionMode(_ providerID: String, _ mode: PermissionMode) {
        var updated = policy(providerID)
        updated.permissionMode = mode == .standard ? nil : mode
        policies[providerID] = updated
        persist()
    }

    /// Generic launch-default setter: empty/whitespace collapses to nil (= inject nothing).
    func setLaunchDefault(_ providerID: String, _ keyPath: WritableKeyPath<ProviderPolicy, String?>,
                          _ value: String?) {
        var updated = policy(providerID)
        let trimmed = value?.trimmingCharacters(in: .whitespaces)
        updated[keyPath: keyPath] = (trimmed?.isEmpty == false) ? trimmed : nil
        policies[providerID] = updated
        persist()
    }

    /// Write the model+effort pair in ONE persist, so a running session's follow sees a single
    /// atomic change rather than two writes seconds apart (model, then effort) that the supervisor
    /// had to debounce. The Settings row stages both and calls this once on Apply. Empty/whitespace
    /// collapses to nil, same rule as `setLaunchDefault`.
    func setLaunchPair(_ providerID: String, model: String?, effort: String?) {
        func clean(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespaces)
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }
        var updated = policy(providerID)
        // A Codex family word typed in any case is stored lowercase (`Sol`, `SOL` -> `sol`).
        updated.model = clean(model).map { providerID == "codex" ? normalizedCodexModelInput($0) : $0 }
        updated.effort = clean(effort)
        policies[providerID] = updated
        persist()
    }

    /// Never seeded by an install and never inferred: the CLI routes Chrome work by this alone.
    func setChromeAccount(_ accountID: String?) {
        chromeAccount = accountID.flatMap { $0.isEmpty ? nil : $0 }
        persist()
    }

    // MARK: The personal account and its reserve

    /// The config home the user browses claude.ai on, or nil while nobody has marked one.
    var personalAccountHome: String? { AccountRoles.personalHome(accountSettings) }

    func isPersonalAccount(home: String?) -> Bool { roleAnswer(home).personal }

    /// The slice of that account's quota Tally's own choices must leave standing, 0 by default.
    func reserve(home: String?) -> Int { roleAnswer(home).reserve }

    private func roleAnswer(_ home: String?) -> (personal: Bool, reserve: Int) {
        // Read on every call, cache hit or not: it is what a body observing these answers tracks.
        let settings = accountSettings
        if let home, let known = roleAnswers[home] { return known }
        let answer = (personal: AccountRoles.isPersonal(settings, home: home),
                      reserve: AccountRoles.reserve(settings, home: home))
        if let home { roleAnswers[home] = answer }
        return answer
    }

    /// Mark one account as the personal one (single select), or nil to unmark whichever holds it.
    func setPersonalAccount(_ home: String?) {
        accountSettings = AccountRoles.settingPersonal(accountSettings, home: home)
        persist()
    }

    /// Set that account's reserve (0-100, clamped). A no-op for an account that is not the marked
    /// one - the rule and its reason live with the reserve itself (AccountReserve.swift).
    func setReserve(_ home: String?, _ percent: Int) {
        accountSettings = AccountRoles.settingReserve(accountSettings, home: home, percent: percent)
        persist()
    }

    /// Pin one account (and switch the provider to manual - pinning IS choosing manual).
    /// Mutates in place so unrelated settings (e.g. permission mode) survive the click.
    func pin(_ providerID: String, accountID: String, home: String?) {
        var updated = policy(providerID)
        updated.mode = .manual
        updated.pinnedAccountID = accountID
        updated.pinnedHome = home
        policies[providerID] = updated
        persist()
    }

    /// Let go of the denormalized launch home of any pin whose account has gone DORMANT (signed out
    /// with its config home still on disk).
    ///
    /// The home is the half the CLI can act on without asking anything: `pinnedHome` is published so
    /// a pin survives its account briefly dropping out of the snapshot, so a stale one kept `tally`
    /// exec'ing a signed-out config dir long after the panel stopped offering the pin (2026-08-03).
    /// The launcher ignores it too (`pinnedLaunchHome`, TallyCLI/AccountPick.swift) - both halves,
    /// because either alone still leaves a version of the pair that launches a dormant home.
    ///
    /// The pinned ID deliberately STAYS: the pin is the user's choice, and renewing the login makes
    /// it steer launches again with no second click. And this is driven by a POSITIVE fact (this
    /// account exists and is dormant), never by absence - a discovery hiccup must not silently
    /// rewrite what the user chose.
    func releasePinnedHome(dormant: Set<String>) {
        guard !dormant.isEmpty else { return }
        var changed = false
        for (providerID, policy) in policies where policy.pinnedHome != nil {
            guard let pinnedID = policy.pinnedAccountID, dormant.contains(pinnedID) else { continue }
            var updated = policy
            updated.pinnedHome = nil
            policies[providerID] = updated
            changed = true
        }
        if changed { persist() }
    }

    /// Drop a pin whose account has been REMOVED (its config home is in the Trash).
    ///
    /// Both halves go, unlike `releasePinnedHome` above: that one keeps the id because a signed-out
    /// account can be renewed and should steer launches again with no second click, while this one
    /// is about an account that no longer exists. Manual mode goes back to Smart with it - manual
    /// with nothing pinned is a provider whose launches are steered by an id that resolves to
    /// nothing.
    func forget(accountID: String, home: String) {
        // THE PERSONAL MARKING IS KEYED BY A DIRECTORY, so the id above cannot reach it: the marking
        // and the reserve under it. Left standing, they name a folder in the Trash as the
        // account this machine browses on, hold quota back on nothing, and hand the role plus a
        // number nobody chose to the next `~/.claudeN` created in that slot.
        accountSettings = AccountRoles.removingHome(accountSettings, home: home)
        if chromeAccount == accountID { chromeAccount = nil }
        for (providerID, policy) in policies where policy.pinnedAccountID == accountID {
            var updated = policy
            updated.pinnedAccountID = nil
            updated.pinnedHome = nil
            if updated.mode == .manual { updated.mode = .auto }
            policies[providerID] = updated
        }
        // Written whether or not a PIN moved: the account being removed is frequently not the pinned
        // one, and a clearing that only reached the disk when something else also changed is a
        // clearing that survives in memory and nowhere else.
        persist()
    }

    func isPinned(_ accountID: String, providerID: String) -> Bool {
        let p = policy(providerID)
        return p.mode == .manual && p.pinnedAccountID == accountID
            && !accountIsLeaving(accountID)
    }

    /// Whether an account is inside its removal grace period (PendingRemovalStore wires the answer
    /// in; nothing is leaving until it does).
    var accountIsLeaving: (String) -> Bool = { _ in false }

    /// Write the file again after an account entered or left its removal grace period: the pin of an
    /// account being removed is left out of what the CLI reads, while `policies` itself is untouched,
    /// so Undo has nothing to restore here beyond this write.
    func republish() { persist() }

    private func publishedPolicies() -> [String: ProviderPolicy] {
        policies.reduce(into: [:]) { published, entry in
            let (providerID, policy) = entry
            guard let id = policy.pinnedAccountID else { published[providerID] = policy; return }
            var held = policy
            if accountIsLeaving(id) {
                held.pinnedHome = nil
                if held.mode == .manual { held.mode = .auto }
            } else if accountIsSwitchedOff(id, providerID) {
                // The pin's INTENT stays (switching back on makes it steer again); the home goes, so
                // a reader that finds no row for the account has nothing to fall back to.
                held.pinnedHome = nil
            }
            published[providerID] = held
        }
    }

    /// Whether the account, or its whole provider, is switched off in Settings.
    /// Wired by the Settings store, which owns the switches (this file reads none of them).
    var accountIsSwitchedOff: (String, String) -> Bool = { _, _ in false }

    private func persist() {
        // A build nobody installed edits its policies in memory only (the UI stays testable) but
        // never publishes: ~/.tally/state.json is what the CLI steers real launches by, and that
        // contract belongs to the installed release app alone. The dev variant is one such build; a
        // locally built Release is the other, and it would pin the user's real launches to whichever
        // account a test window happened to select (`isUnshipped`).
        guard !BuildVariant.isUnshipped else { return }
        // The per-account block is omitted while it holds nothing rather than written as an empty
        // object: a machine where nobody has marked an account publishes exactly the document every
        // previous build published.
        let revision = AccountRevision.current
        guard let data = Self.encodeState(
            StateFile(launch: publishedPolicies(), artifactAccount: retiredArtifactAccount,
                      accounts: accountSettings.isEmpty ? nil : accountSettings,
                      chromeAccount: chromeAccount, revision: revision))
        else { return }
        try? FileManager.default.createDirectory(at: UsageSnapshot.directory,
                                                 withIntermediateDirectories: true)
        let landed = (try? data.write(to: Self.fileURL, options: .atomic)) != nil
        AccountRevision.noteWritten(.state, revision: revision, ok: landed)
    }

    // MARK: Auto-pick preview

    /// How long a quarantine read is reused. `autoPickID` runs inside a SwiftUI body (once per
    /// account card, on every redraw) and the records are files, so reading them straight would
    /// put a directory scan plus a read per record on the render path. Missing a cap for a few
    /// seconds costs nothing: the badge is a prediction that redraws continuously, and the
    /// launcher itself never uses this cache - it reads the records fresh on every launch.
    private static let quarantineCacheTTL: TimeInterval = 5

    /// The last read per primary model, so providers on different models never evict each other.
    /// Observed so the badge redraws when a background read lands; written only when it changes.
    private var quarantineByModel: [String?: Set<String>] = [:]
    /// Touched from a body, so kept out of the observation graph.
    @ObservationIgnored private var quarantineReadAt: [String?: Date] = [:]
    @ObservationIgnored private var quarantineReading: Set<String?> = []

    /// Memory only here: a stale entry starts one background read (the directory scan froze the
    /// menu bar, Sentry TALLY-1Y) and the last read answers meanwhile, empty before the first.
    func quarantinedNow(primaryModel: String?, now: Date) -> Set<String> {
        let fresh = quarantineReadAt[primaryModel].map {
            now.timeIntervalSince($0) < Self.quarantineCacheTTL && $0 <= now } ?? false
        if !fresh, quarantineReading.insert(primaryModel).inserted {
            Task { [weak self] in
                let live = await Task.detached {
                    quarantinedAccounts(forPrimary: primaryModel, now: now) }.value
                guard let self else { return }
                self.quarantineReading.remove(primaryModel)
                self.quarantineReadAt[primaryModel] = now
                if self.quarantineByModel[primaryModel] != live {
                    self.quarantineByModel[primaryModel] = live }
            }
        }
        return quarantineByModel[primaryModel] ?? []
    }

    /// Live sessions per account for the follow and move gates, nil until the first background read
    /// lands and whenever that read is unknown (`liveSessionCounts`); both read as full. Same cache
    /// and reasons as the quarantine read above.
    private var liveSessions: [String: Int]?
    /// The same read over WORKING sessions only: what a new conversation's clearance cap and load gate count (B-4937). Set
    /// beside `liveSessions`, nil on the same unknown.
    private var liveWorking: [String: Int]?
    @ObservationIgnored private var liveSessionsReadAt: Date?
    @ObservationIgnored private var liveSessionsReading = false

    func liveSessionsNow(now: Date) -> [String: Int]? {
        let fresh = liveSessionsReadAt.map {
            now.timeIntervalSince($0) < Self.quarantineCacheTTL && $0 <= now } ?? false
        if !fresh, !liveSessionsReading {
            liveSessionsReading = true
            Task { [weak self] in
                let (counts, working) = await Task.detached {
                    (liveSessionCounts(), liveWorkingSessionCounts()) }.value
                guard let self else { return }
                self.liveSessionsReading = false
                self.liveSessionsReadAt = now
                if self.liveSessions != counts { self.liveSessions = counts }
                if self.liveWorking != working { self.liveWorking = working }
            }
        }
        return liveSessions
    }

    /// The working-only counts as of the last `liveSessionsNow` read (which starts it).
    var liveWorkingNow: [String: Int]? { liveWorking }
}
