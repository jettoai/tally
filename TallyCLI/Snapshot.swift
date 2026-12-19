import Darwin
import Foundation

// Snapshot model + launch plumbing shared by every subcommand; the account pick itself (scoring,
// `best`, and the picks built on it) lives next door in AccountPick.swift.
//
// The CLI NEVER calls a usage API - Tally.app is the only poller (the Anthropic usage endpoint
// rate-limits; see the app's UsageSnapshot.swift). It reads the app's published snapshot
// (~/.tally/snapshot.json), picks the eligible account whose binding quota window can sustain
// the highest spend rate (see `smartScore`), sets the provider's config-home env var, and runs
// the provider's own CLI. No usage API is called from here and no LOGIN credential is ever read or
// written; the single credential this binary does touch is the MCP authorization subtree it seeds
// into the home a session is about to start in (MCPAuthSync.swift, which states its own limits).

/// Mirror of the app's `UsageSnapshot` (kept dependency-free).
struct Snapshot: Decodable {
    /// Equatable: the synthesized member-by-member comparison (switch target state, assertions).
    struct Account: Decodable, Equatable {
        var id: String
        var provider: String
        var label: String
        /// The subscribed plan ("Max 20x", "Pro", "Team"); absent in snapshots from older apps,
        /// which just leaves the advisor's tier split unnamed.
        var plan: String?
        var launchHome: String?
        var sessionRemaining: Double?
        var weeklyRemaining: Double?
        var modelRemaining: Double?
        // v2 fields (absent in old snapshots; scoring then degrades to plain headroom order).
        var sessionResetsAt: Date?
        var weeklyResetsAt: Date?
        var modelResetsAt: Date?
        var modelWindowName: String?
        /// Codex reset banking: banked resets the account can redeem (read-only signal).
        var resetCreditsAvailable: Int?
        /// The soonest banked expiry, whether any expiry is unreported, and the account's reset
        /// state (available / used / notSupported / unknown). All absent from older apps.
        var resetCreditsNextExpiry: Date?
        var resetCreditsExpiryUnknown: Bool?
        var resetState: String?
        var isStale: Bool
        var error: String?
        /// When THIS ACCOUNT's numbers were fetched, which is a different question from when the
        /// file was written: the app rebuilds the whole document from its cached accounts whenever
        /// a setting changes, so `generatedAt` can be seconds old while every reading in it is
        /// minutes old (`republishSnapshot`, Tally/Stores/UsageStorePublishing.swift). Only this
        /// stamp can tell a supervisor whether a reading describes the wall its session just hit.
        ///
        /// SECOND GRANULARITY, deliberately: the writer encodes dates with `.iso8601` and no
        /// fractional seconds, so this arrives floored to the second while the cap's own instant
        /// comes from a transcript line that keeps its milliseconds. Every comparison against it is
        /// therefore biased toward "cannot tell", which is the safe direction here and the reason
        /// the writer is left alone - turning fractional seconds on there would change the encoding
        /// of every date in the file for supervisors from earlier builds that are still running.
        ///
        /// nil in a snapshot from an app that predates the field (the schema only ever gains
        /// fields), and readers must treat that as "cannot tell" rather than as "fresh".
        var refreshedAt: Date?
        /// Whether this account's LATEST poll failed, so every number in this row is held over from
        /// an earlier round. Published from the first failure with no debounce, which is the whole
        /// reason it exists beside `isStale`: that one waits for a second consecutive failure so the
        /// app's "Outdated" badge does not flicker on a token rotation, and the interval between the
        /// two failures is a row that reads as freshly fetched and is not.
        ///
        /// nil from an app that predates the field, which is "cannot tell" and not "the poll
        /// succeeded": a reader that must not act on held-over numbers falls back to `isStale` and
        /// `error` there, and accepts that such an app leaves the first failure unannounced.
        var lastRefreshFailed: Bool?
        var sameAccountAs: String?  // #6: kept account's id on a home sharing its Claude login
        /// True once this account's polls have failed twice running (the app's own "Outdated"
        /// debounce, `AccountUsage.pollsKeepFailing`). nil from an app that predates the field,
        /// which falls back to `isStale` (jettoai/tally#23).
        var pollsKeepFailing: Bool?
        /// True while the provider's own usage read said this account is not logged in. Stronger
        /// than a failed poll, so a launch need not wait out the debounce. nil from an older app.
        var usageLoginRejected: Bool?
        /// True on a Claude account signed in with no plan: no numbers, never a launch target.
        /// nil from an older app and on every other row.
        var noSubscription: Bool?
        /// Who this home was meant for while a sign-in for it is open, as sha256 hex (never the
        /// values). `readSnapshot` drops `launchHome` when the home's own file now says somebody else.
        var loginClaim: LoginClaim? = nil
        struct LoginClaim: Decodable, Equatable { var uuid: String?; var email: String? }
    }

    var version: Int
    var generatedAt: Date
    var accounts: [Account]
    /// Account ids in the panel's order (the user's drag order); absent from older apps = as-is.
    var accountOrder: [String]?
    /// Accounts the app has taken out of the launchable set and says so by name: removing, disabled,
    /// signed out, no subscription (AccountRevocation.swift). Absent from older apps = nothing named.
    var withdrawn: [Revoked]?
    /// Which write of the app's published state this file belongs to; the policy file carries the
    /// same number. Absent from older apps (AccountRevocation.swift).
    var revision: UInt64?
    /// User preference: the status line renders the full quota line even when wrapping a
    /// custom status line (absent in old snapshots → minimal signal).
    var statuslineFullQuota: Bool?
    /// The panel's used/remaining toggle ("used" | "remaining"); the status line follows it.
    var displayMode: String?
    /// Per-provider fleet pools (app's fleet gauge on, 2+ accounts). Units: one account's full
    /// weekly window = 100.
    struct Fleet: Codable {
        var remaining: Double
        var capacity: Double
        var dryAt: Date?
        var sustainable: Bool
        var poolName: String? // the model pool leading the gauge ("Fable"); nil = the weekly pool
        var plan: String? = nil // plan when split by plan ("Pro", "unknown"); nil = whole provider
        var capacityWeight: Double? = nil // one account of `plan`, in lowest-paid-plan units
        var weightSource: String? = nil // "detected" | "config" | "assumed"
    }
    var fleet: [String: Fleet]?
    /// The panel's ordered pool list per provider, leading pool first. Absent from older apps;
    /// the status line then falls back to the single headline pool in `fleet`.
    var fleetPools: [String: [Fleet]]?
    /// Plan-weighted weekly remaining per provider (app's FleetMath.weighted); absent if older.
    struct Weighted: Codable { var remainingPercent: Double; var weightSource: String }
    var fleetWeighted: [String: Weighted]?
}

let snapshotURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/snapshot.json")
let snapshotMaxAge: TimeInterval = 15 * 60

struct Provider {
    let id: String
    let cli: String
    let envKey: String
    /// The environment variable that tells this CLI which model to run, or nil when it has none.
    ///
    /// Only the ENVIRONMENT reaches a launch nobody passed arguments to - the PATH shim's bare
    /// `claude` (IntegrationsStore.shimScript). So this is also what decides whether a bare launch
    /// may be STEERED by a model: scoring accounts for a model that cannot be handed to the child
    /// picks an account for a session that will not run it, which is worse than not steering.
    ///
    /// claude: verified against 2.1.222 by reading the binary, never by running it (this repo does
    /// not probe `claude -p`). The CLI resolves `t.model || process.env.ANTHROPIC_MODEL`, prefers
    /// the env var over the settings file, and its own startup telemetry names the three sources in
    /// that order (`cli_flag`, `env_var`, `settings_file`). codex 0.146.0 exposes no counterpart:
    /// its CODEX_* variables cover auth, home, and transport, and none of them names a model.
    let modelEnvKey: String?
}

let providers = [
    Provider(id: "claude", cli: "claude", envKey: "CLAUDE_CONFIG_DIR",
             modelEnvKey: "ANTHROPIC_MODEL"),
    Provider(id: "codex", cli: "codex", envKey: "CODEX_HOME", modelEnvKey: nil),
]

/// The user-intent half of the app↔CLI contract (`~/.tally/state.json`, written by the app's
/// LaunchPolicyStore): which account new sessions launch on. Missing file/entry = "auto"
/// (headroom pick), the launcher's historical behavior.
struct LaunchPolicy {
    var mode = "auto"
    var pinnedAccountID: String?
    var pinnedHome: String?
    /// The permission mode chosen in the app ("plan" / "acceptEdits" / "bypass"); nil = inject
    /// nothing. ONE setting for every provider, injected in whichever flags that provider's own CLI
    /// reads (`applyLaunchDefaults`). Flags the user typed always outrank it.
    var permissionMode: String?
    /// Launch defaults chosen in the app; nil = inject nothing. Same rule: typed flags win.
    var startMode: String?
    var model: String?
    var fallbackModel: String?
    var effort: String?
    var fallbackEffort: String?
    var fallbackArgs: String?
}

let stateURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/state.json")

func launchPolicy(_ providerID: String) -> LaunchPolicy {
    struct StateFile: Decodable {
        struct Policy: Decodable {
            var mode: String?
            var pinnedAccountID: String?
            var pinnedHome: String?
            var permissionMode: String?
            var startMode: String?
            var model: String?
            var fallbackModel: String?
            var effort: String?
            var fallbackEffort: String?
            var fallbackArgs: String?
        }
        var launch: [String: Policy]?
    }
    guard let data = try? Data(contentsOf: stateURL),
          let file = try? JSONDecoder().decode(StateFile.self, from: data),
          let policy = file.launch?[providerID] else {
        // Mirror of LaunchPolicyStore.factoryDefault (the app side): a provider the user never
        // configured launches with the power-user defaults, not with nothing.
        var fresh = LaunchPolicy()
        fresh.permissionMode = "bypass"
        fresh.startMode = "continue"
        if providerID == "claude" {
            fresh.model = "fable"
            fresh.effort = "high"
            fresh.fallbackModel = "opus"
            fresh.fallbackEffort = "ultracode"
        } else {
            fresh.model = "sol"
            fresh.effort = "xhigh"
        }
        return fresh
    }
    return LaunchPolicy(mode: policy.mode ?? "auto",
                        pinnedAccountID: policy.pinnedAccountID,
                        pinnedHome: policy.pinnedHome,
                        permissionMode: policy.permissionMode,
                        startMode: policy.startMode,
                        model: policy.model,
                        fallbackModel: policy.fallbackModel,
                        effort: policy.effort,
                        fallbackEffort: policy.fallbackEffort,
                        fallbackArgs: policy.fallbackArgs)
}

/// What reading the snapshot file found. `missing` carries whether the app is up, because the app
/// publishes nothing while it holds zero accounts (`republishSnapshot`,
/// Tally/Stores/UsageStorePublishing.swift): a file that is not there with the app running means
/// "nobody has signed in yet", not "the app is not running".
enum SnapshotRead {
    case loaded(Snapshot, stale: String?)
    case missing(appRunning: Bool)
    case unreadable
}

let noAccountsYetText = "no accounts yet, sign in to Claude or Codex"
let noAccountsYetNextStep = "open Tally from the menu bar to sign in, or run `tally add claude` / `tally add codex`;"
    + " if you just signed in, give Tally a minute and run tally again"

/// Whether the app this CLI ships inside is running, asked only when the snapshot file is missing.
/// Defaults to "no" so a test suite that compiles this file alone keeps the old wording; the binary
/// wires the real probe at entry (main.swift), as `wireClearanceSessionCounter` does.
nonisolated(unsafe) var snapshotAppRunning: () -> Bool = { false }

/// Whether a home's state file now names somebody else than its login claim. Defaults to "no" for the
/// same reason as above; the binary wires the real check at entry (LoginClaimCheck.swift).
nonisolated(unsafe) var snapshotLoginClaimDisplaced: (_ home: String, _ claim: Snapshot.Account.LoginClaim) -> Bool = { _, _ in false }

/// Which rows (indices) name a home the user removed in Tally, and which withdrawn entries sit at
/// one. Defaults to "none" for the same reason; the binary wires the real check at entry
/// (RemovedHomesCheck.swift). A snapshot written before the removal, or one a stale app never
/// rewrote, can still name the account: its row is dropped here and its withdrawal is kept as a
/// removal. A signed-out row has no `launchHome`; its home is on its withdrawal.
nonisolated(unsafe) var snapshotRemovedEntries: (
    _ rows: [(id: String, provider: String, home: String?)],
    _ withdrawn: [(id: String, provider: String, home: String?)]
) -> (rows: Set<Int>, withdrawn: Set<Int>) = { _, _ in ([], []) }

func readSnapshot(url: URL = snapshotURL, appRunning: () -> Bool = snapshotAppRunning) -> SnapshotRead {
    let data: Data
    do { data = try Data(contentsOf: url) } catch {
        // Only "the file is not there" means nobody has published yet. A file that exists but cannot
        // be read (permissions, a directory in its place, a locked parent) is `.unreadable`, so it
        // does not get the "no accounts yet" sentence (B-4605).
        let ns = error as NSError
        let absent = (ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError)
            || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT))
            || ((ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { $0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOENT) } ?? false)
        return absent ? .missing(appRunning: appRunning()) : .unreadable
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard var snapshot = try? decoder.decode(Snapshot.self, from: data) else { return .unreadable }
    // A row at a home the user removed is not an account at all (only a home the snapshot itself names
    // can be matched: no id or folder name is guessed into a path). Its withdrawal stays, read as
    // `removing`: the launch's last look and a typed name refuse on it, so a launch chosen before the
    // removal cannot recreate the folder it left.
    let removed = snapshotRemovedEntries(
        snapshot.accounts.map { ($0.id, $0.provider, $0.launchHome) },
        (snapshot.withdrawn ?? []).map { ($0.id, $0.provider, $0.home) })
    snapshot.accounts = snapshot.accounts.enumerated().filter { !removed.rows.contains($0.offset) }.map(\.element)
    for i in removed.withdrawn { snapshot.withdrawn?[i].reason = accountEligibilityName(value: .removing) }
    // THE check that a home is still who it was meant for; a refused home reads as unlaunchable (nil).
    for i in snapshot.accounts.indices where snapshot.accounts[i].provider == "claude" {
        if let claim = snapshot.accounts[i].loginClaim, let home = snapshot.accounts[i].launchHome,
           snapshotLoginClaimDisplaced(home, claim) { snapshot.accounts[i].launchHome = nil }
    }
    // A row the app has also named as withdrawn is not launchable, whatever else the row says (a
    // republish can carry a held-over row beside the withdrawal).
    for i in snapshot.accounts.indices
    where revokedReason(id: snapshot.accounts[i].id, home: nil, in: snapshot) != nil {
        snapshot.accounts[i].launchHome = nil
    }
    let age = Date().timeIntervalSince(snapshot.generatedAt)
    if age > snapshotMaxAge {
        return .loaded(snapshot, stale: "snapshot is \(Int(age / 60))m old - is Tally.app running?")
    }
    return .loaded(snapshot, stale: nil)
}

/// The (snapshot, problem) pair every caller of `loadSnapshot` has always received.
func snapshotPair(_ read: SnapshotRead, url: URL = snapshotURL) -> (Snapshot?, String?) {
    switch read {
    case .loaded(let snapshot, let stale): return (snapshot, stale)
    case .missing(appRunning: true): return (nil, "\(noAccountsYetText) - \(noAccountsYetNextStep)")
    case .missing(appRunning: false): return (nil, "no snapshot at \(url.path) - is Tally.app running?")
    case .unreadable: return (nil, "unreadable snapshot - update Tally.app?")
    }
}

func loadSnapshot() -> (Snapshot?, String?) { snapshotPair(readSnapshot()) }

/// Compact two-unit countdown ("4h22m", "4d3h", "45m") - one unit hid too much ("(5d)" for
/// 5d 23h), and the status line inherited the coarseness user-visibly.
func shortETA(_ seconds: TimeInterval) -> String {
    let minutes = max(Int((seconds / 60).rounded()), 0)
    if minutes < 60 { return "\(minutes)m" }
    let hours = minutes / 60
    if hours < 48 {
        let m = minutes % 60
        return m > 0 ? "\(hours)h\(m)m" : "\(hours)h"
    }
    let days = hours / 24
    let h = hours % 24
    return h > 0 ? "\(days)d\(h)h" : "\(days)d"
}

/// What marks a line on stderr as ours. A NAMED VALUE because one sentence reaches a terminal
/// without going through `warn` at all: the shim throws this process's stderr away, so a reserve
/// notice travels as a line of the script it evals and is printed by the user's own shell
/// (`launchExportLines`, LaunchDir.swift). It has to read like every other line Tally prints, and a
/// second spelling of the prefix is exactly how it would stop doing so.
let warnPrefix = "[tally] "

/// Hears every `warn` of this process. Only a suite sets it now: a send records how it ended and in which
/// sentence on its `SessionLineTrace`, so nothing in the product reads what was warned.
nonisolated(unsafe) var warnTee: ((String) -> Void)?

/// Set by the supervisor for the ticks a move is held for want of a trusted conversation (c11): the
/// planners would otherwise print the same "switching" line into the live child's terminal every tick.
nonisolated(unsafe) var warnMuted = false

func warn(_ message: String) {
    warnTee?(message)
    if warnMuted { return }
    FileHandle.standardError.write(Data("\(warnPrefix)\(message)\n".utf8))
}

/// Replace this process with the provider CLI (never returns on success).
func exec(_ cli: String, args: [String], env: (key: String, value: String)?) -> Never {
    if let env { setenv(env.key, env.value, 1) }
    // Every launch that went through tally is marked, so the status line can show ✦.
    setenv("TALLY_LAUNCHED", "1", 1)
    // A plain exec is deliberately unsupervised (--account pin, --no-handoff, bare fallback): mark
    // it so the status line stays quiet instead of nagging "supervisor unknown". The resident
    // supervisor spawns its child without this marker, so it reads as supervised.
    setenv("TALLY_SUPERVISED", "0", 1)
    // AND NO LAUNCH FROM HERE STOPS AT THE RESUME PROMPT EITHER. The supervised spawn suppresses it
    // in the environment it assembles (SupervisorRuntime.swift); these are the same launches with
    // no supervisor in front of them, and leaving them out would make "Tally never asks" true of
    // `tally claude` and false of `tally claude --account X --continue`, which is the shape a person
    // reads as a bug rather than as a policy (owner ruling, 2026-08-10).
    //
    // The one rule, asked of the environment execvp is about to inherit, rather than a second copy
    // of it here: that is also where "a value somebody exported is never overwritten" lives, so an
    // answer at all means this process carries none (ResumePrompt.swift).
    for (key, value) in resumePromptSuppression(ProcessInfo.processInfo.environment) {
        setenv(key, value, 1)
    }
    for key in unsupervisedLaunchUnsets(ProcessInfo.processInfo.environment) { unsetenv(key) }
    if clearsEntrypointMarker(provider: providers[0], args: args, stdoutIsTTY: isatty(STDOUT_FILENO) == 1),
       cli == providers[0].cli { unsetenv(claudeEntrypointKey) }
    let argv = [cli] + args
    var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
    cargs.append(nil)
    // Past Tally's PATH shim (ProviderExecutable.swift): every caller of this function has already
    // chosen the account, and the shim, seeing the default home's unset CLAUDE_CONFIG_DIR, would
    // read that as a fresh launch and choose again (session c80ebeb2, 2026-07-26). ClaudeStableExecutable.swift: B-565.
    execvp(claudeStableExecutable(resolveProviderExecutable(cli)), cargs)
    let failure = errno
    warn("cannot exec `\(cli)`: \(String(cString: strerror(failure)))")
    warnMissingCLIHint(cli, notFound: failure == ENOENT, warn: warn)
    exit(127)
}

/// The env to launch an account with. The DEFAULT home (~/.claude, ~/.codex) must launch with the
/// variable UNSET: the CLI namespaces its Keychain item by the exact CLAUDE_CONFIG_DIR string, so
/// explicitly setting it to the default path makes the CLI look up a hashed item that doesn't exist
/// ("Not logged in" - verified 2026-07-16).
func launchEnv(_ provider: Provider, home: String) -> (key: String, value: String)? {
    if home == defaultHome(provider) {
        unsetenv(provider.envKey)
        return nil
    }
    return (provider.envKey, home)
}

/// Claude Code's marker for a session it started itself. It is set on the child's environment, so
/// every process that inherits that environment carries it too - including one that is not a child
/// session at all, which is the whole point of the check below.
let childSessionMarker = "CLAUDE_CODE_CHILD_SESSION"

/// Whether this process's environment was INHERITED from a running Claude Code session rather than
/// written by the person at the keyboard. The two arrive as the same variables, and only one of them
/// is a choice.
///
/// The tell is Claude Code's own child marker contradicting itself. It marks the sessions Claude
/// Code spawns, and it spawns them through a pipe; a marker sitting in the environment of a command
/// somebody TYPED (stdout on a terminal) therefore cannot be describing this process. What it does
/// describe is a terminal that was itself started from inside a session and took the whole
/// environment with it, so every window opened afterwards carries that one session's config home
/// and its child marker (owner-reported 2026-08-13).
///
/// Claude only: the marker is Claude Code's, and a codex environment says nothing by carrying it.
///
/// KNOWN EDGE, accepted rather than closed: a pipeline the user assembles THEMSELVES inside a
/// leaked terminal (`tally claude --print | jq`) has its stdout on a pipe too, so it reads as a
/// real child and keeps the leaked home. There is no stronger signal to tell those two apart - a
/// genuine child session arrives as exactly the same marker on exactly the same kind of stdout -
/// and the direction of the mistake is the survivable one: a launch that keeps a home it should
/// have dropped, rather than a session torn off its parent's account halfway through. Same family
/// as the cost the launcher already names for `! tally claude` typed inside a session (main.swift):
/// this test reads the shape of the launch, and a launch can be shaped like the other thing.
func inheritedSessionEnvironment(
    providerID: String, stdoutIsTTY: Bool,
    environment: [String: String] = ProcessInfo.processInfo.environment
) -> Bool {
    providerID == "claude" && stdoutIsTTY && environment[childSessionMarker] != nil
}

/// The provider's own config home (~/.claude, ~/.codex) - where a launch that sets no env var
/// ends up, which is what the bare-CLI fallbacks run under.
func defaultHome(_ provider: Provider) -> String {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(provider.id == "claude" ? ".claude" : ".codex").path
}

/// Session flags that mean the user already chose how this launch starts. Tally's own injection
/// stands down for any of them; `--print`/`-p` is here because a one-shot run is not a session.
let sessionFlags: Set<String> = ["--continue", "-c", "--resume", "-r", "--print", "-p"]

/// The two halves of `sessionFlags` above, partitioned rather than listed again so a flag
/// added there lands in one of them instead of being silently uncovered (`resumeFlags`,
/// LaunchFlags.swift).
let printFlags: Set<String> = ["--print", "-p"]

/// The part of an argument vector that is still OPTIONS: everything before the first bare `--`.
///
/// claude's CLI takes `claude [options] [command] [prompt]` and parses it the POSIX way, so a bare
/// `--` ends the options and everything after it is the prompt. `tally claude -- --print summarise`
/// is therefore an interactive session whose prompt happens to begin with the word `--print`, and
/// every question Tally asks about a launch ("did they opt out", "is this a one-shot run", "can this
/// be carried") has to stop at the same place the CLI stops - otherwise Tally reads a prompt as an
/// instruction about itself.
///
/// Lives here rather than with the readers in LaunchFlags.swift because `sessionFlags` does: this is
/// the vocabulary both files share, and the dependency stays one-way (LaunchFlags reads Snapshot,
/// never the reverse), which is also what keeps the smaller test runners compiling.
func optionsOnly(_ args: [String]) -> [String] {
    guard let end = args.firstIndex(of: "--") else { return args }
    return Array(args[..<end])
}

/// Claude Code's launch-surface marker. The inbox hook reads `sdk-*` as an unattended run and stops
/// delivering mail, so a window a person opens must not inherit one from a polluted tmux or an outer
/// SDK process (B-3646). Print runs (`-p`, `--print`, or stdout not a terminal) keep it untouched.
let claudeEntrypointKey = "CLAUDE_CODE_ENTRYPOINT"

func clearsEntrypointMarker(provider: Provider, args: [String], stdoutIsTTY: Bool) -> Bool {
    provider.id == "claude" && stdoutIsTTY
        && !resumeSelectors(args).print
}

/// `args` with Tally's own flags inserted where they will be READ: before the first bare `--`, not
/// appended after everything.
///
/// Appending looked equivalent because it usually is - with no `--` there is nothing to be after.
/// With one, the injected flag lands in the PROMPT: claude never parses it, and Tally cannot see it
/// either (every reader stops at the marker), so the launch runs without the default it thinks it
/// applied, `FollowState` reads no `--model` and schedules an adoption for a setting that never
/// changed, and each relaunch stacks another copy onto the end of what the user said.
func injectingOptions(_ args: [String], _ flags: [String]) -> [String] {
    let options = optionsOnly(args)
    return options + flags + args[options.count...]
}

/// `args` with one of Tally's own flags dropped from the OPTIONS only. The same word past the marker
/// is a word in the prompt, and removing it edits what the user said.
func removingOption(_ args: [String], _ flag: String) -> [String] {
    let options = optionsOnly(args)
    return options.filter { $0 != flag } + args[options.count...]
}

/// `args` without a hand-typed `--continue` / `-c` / `--resume <id>` / `-r <id>`, options only.
/// `--resume`'s value is the next word unless it looks like another flag. Here with `removingOption`
/// because both the launch (LaunchResume.swift) and the worktree path (Worktree.swift) strip it.
func removingHandTypedSession(_ args: [String]) -> [String] {
    terminalHostRemovingHandTypedSession(args: args)
}

/// The value following `flag` in an argument vector (nil when absent or dangling). Read from the
/// OPTIONS only: past a bare `--` the same word is part of the user's prompt, and `--model` there is
/// something they wrote, not something they asked for.
///
/// Lives here with `optionsOnly`, the rule it is an application of, rather than with the launch-flag
/// readers in LaunchFlags.swift: everything that asks what a launch will RUN needs it, including the
/// account pick, which must compile without the supervisor.
func flagValue(_ args: [String], _ flag: String) -> String? {
    let options = optionsOnly(args)
    guard let index = options.firstIndex(of: flag), index + 1 < options.count else { return nil }
    return options[index + 1]
}

/// What the OPTIONS say about `--resume` / `-r`, read ONE way for every caller (jettoai/tally#30:
/// each reader used to take "the next word" itself, so `--resume --model sonnet` was an id to some
/// of them and the picker to others). `--resume` is commander's `[value]`: the next word is its
/// value only when it is not itself a flag, and `--resume=<value>` carries its own. A bare flag
/// opens Claude Code's conversation picker and has no value; an empty `--resume=` offers neither.
/// The reading itself is Rust (`start_mode::selectors`, terminal-host), shared with the launch lock
/// and the relaunch; this only hands the arguments over.
func resumeSelectors(_ args: [String]) -> FfiResumeSelectors {
    terminalHostResumeSelectors(args: args)
}

/// Whether the launch opens Claude Code's conversation picker: a bare `--resume` / `-r` and no
/// selector anywhere beside it. The only start mode whose conversation is chosen LATER, by a person.
func opensResumePicker(_ args: [String]) -> Bool {
    terminalHostOpensResumePicker(args: args)
}

/// What a hand-typed `--resume` / `-r` names: its next word, unless that word is another flag. A search
/// term after it is still a value. nil when no spelling carries one, which is also how a bare flag reads.
func typedResumeValue(_ args: [String]) -> String? {
    resumeSelectors(args).chosen
}

/// The model an argument vector will actually run under, in whichever spelling that provider uses:
/// `--model` for claude, and for codex every spelling its own parser takes, which is a table rather
/// than a rule and lives with the rest of that table (`codexModelChoice`).
///
/// Through that ONE reader rather than a second list of spellings here, because the two lists
/// drifted: the injection's guard and this one each knew `-m` and `--model` as separate words, so a
/// launch that typed `--model=x`, `-mx` or `-c model=x` was both injected behind AND scored for the
/// configured default, and the account it was given was the one for a model it was not running.
///
/// Read off the args AFTER `applyLaunchDefaults` has run, which is the whole point: that injection
/// has already settled typed > project > app, so the account pick reads the ANSWER rather than
/// ranking the three sources a second time. A second ranking is a second chance to rank them
/// differently, and it did: `tally claude --model opus` reached the child as opus while the pick
/// went on scoring accounts for the configured default, so a session deliberately launched a tier
/// down was still refused an account whose flagship window was dry.
///
/// nil means the launch declares no model at all (nothing configured and nothing typed) - or that
/// the user typed a dangling `--model` with no value, which suppresses the injection and leaves the
/// CLI to complain about its own flag. Callers fall back to the configured default.
func launchPrimaryModel(_ args: [String], providerID: String) -> String? {
    if providerID == "codex" { return codexModelChoice(optionsOnly(args)).value }
    // A value that is itself a flag is not a model. Measured 2026-08-06: `tally claude --model`
    // with no value suppresses the model injection (the axis was typed) and the NEXT injection
    // lands right behind it, so the vector reads `--model --fallback-model opus …` and a plain
    // read hands back `--fallback-model` as the model this launch runs. Harmless while that value
    // only became a flag; it is not harmless now that it also decides which accounts are eligible.
    guard let model = flagValue(args, "--model"), !model.hasPrefix("-") else { return nil }
    return model
}

/// Applies the launch defaults that can be decided BEFORE the account is known - the permission
/// mode, the model, the fallback model and the effort - to a launch's arguments.
///
/// `policy` is the effective policy: the app's defaults with this project's profile already laid
/// over them (ProjectPolicy.swift). Which is why every check here is against what the user TYPED
/// rather than against the app's own values: the rule is one rule at both scopes ("a flag you typed
/// wins"), and a project that declares opus must inject opus exactly as Settings would.
///
/// Both halves of every check stop at the first bare `--`: the question is what the user CHOSE, and
/// the answer goes where it will be read (`optionsOnly`, `injectingOptions`).
func applyLaunchDefaults(_ args: [String], policy: LaunchPolicy, providerID: String) -> [String] {
    var next = args
    if providerID == "claude" {
        let typed = optionsOnly(args)
        if let mode = policy.permissionMode,
           !typed.contains("--dangerously-skip-permissions"),
           !typed.contains("--permission-mode") {
            switch mode {
            case "plan": next = injectingOptions(next, ["--permission-mode", "plan"])
            case "acceptEdits": next = injectingOptions(next, ["--permission-mode", "acceptEdits"])
            case "bypass": next = injectingOptions(next, ["--dangerously-skip-permissions"])
            default: break
            }
        }
        if let model = policy.model, !typed.contains("--model") {
            next = injectingOptions(next, ["--model", model])
        }
        if let fallback = policy.fallbackModel, !typed.contains("--fallback-model") {
            next = injectingOptions(next, ["--fallback-model", fallback])
        }
        if let effort = policy.effort, !typed.contains("--effort") {
            next = injectingOptions(next, ["--effort", effort])
        }
    }
    // The permission mode is ONE setting, so it is one rule, said in each CLI's own vocabulary. For
    // codex that vocabulary is a set of TABLES - which spellings of a flag its parser takes, and
    // which of its subcommands take a session flag at all - so the whole of its half lives next
    // door in CodexLaunchArgs.swift, measured against the binary rather than derived from here.
    if providerID == "codex" {
        next = applyCodexLaunchDefaults(next, policy: policy)
    }
    return next
}

// The start mode - which CONVERSATION a launch picks up, and the `--resume <id>` it injects to
// say so - lives in LaunchResume.swift. It reads this file (the policy, the flag vocabulary,
// the injection helpers) and this file must not read it back: every small test runner compiles
// Snapshot.swift, and a dependency pointing the other way would drag the transcript readers
// into all of them (the rule LaunchFlags.swift already states).

func fmt(_ value: Double?) -> String {
    value.map { "\(Int($0.rounded()))%" } ?? "—"
}

/// The transcript-directory slug Claude Code uses for a working directory: `claudeProjectDirName`
/// of the path `claudeRealPath` resolves (/tmp → /private/tmp).
func projectSlug(forCwd rawCwd: String) -> String {
    claudeProjectDirName(claudeRealPath(rawCwd))
}

func parseISO(_ string: String) -> Date? {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: string) { return date }
    let plain = ISO8601DateFormatter()
    return plain.date(from: string)
}

// Lives here so the launch decision and the start mode can name it without linking the pin store
// (ConversationPin.swift, which makes it).
/// What a launch of a conversation with a saved pin does.
enum ConversationPinChoice: Equatable {
    /// Land on this account, supervised, with the pin carried into the session.
    case account(Snapshot.Account)
    /// The pinned account cannot take it right now: the launch is refused with this sentence and the
    /// pin is kept. Landing somewhere else would put the conversation on an account that is not its.
    case refusal(String)
    /// The pin can never apply again (the account left the fleet, or its home now belongs to another
    /// login); it was dropped and the launch goes on as if there had been none.
    case dropped(String)
}
