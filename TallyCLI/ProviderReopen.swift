import Darwin
import Foundation

// WHICH PROVIDER A NEW WINDOW OPENS WITH, at the two places a window is new: `tally start`, and a
// `tally session clear` that lands (B-1706). The answer is the project's declared default
// (`tally project set ... --default`, ProjectPolicy.swift). Account handoffs (cap, rebalance, pin,
// follow, self-update) never change provider: they carry the conversation, and a Claude transcript
// cannot be continued by Codex.

/// Whether `id`'s CLI resolves to a runnable file on PATH (Tally's own shim excluded).
func providerInstalled(_ id: String) -> Bool {
    guard let cli = providers.first(where: { $0.id == id })?.cli else { return false }
    return resolveProviderExecutable(cli).contains("/")
}

/// What `tally start` launches: the declared default when it is installed, Claude otherwise.
func startProviderID(declared: String?, installed: (String) -> Bool) -> String {
    guard let declared, declared != "claude", installed(declared) else { return "claude" }
    return declared
}

/// The provider a `tally session clear` should reopen this window as, or nil to clear the way this
/// provider always has. The table is Rust (`sendClearReopenTarget`): a Claude window keeps its own
/// `/clear` while Claude is still the default; a Codex window has no clear of its own, so it reopens
/// as the declared default, or as a fresh Codex window when nothing is declared. Only a target that is installed and that `providerLaunchable` says the launcher will
/// run supervised is offered: the reopen is an exec AFTER the child is ended, and an exec into a
/// refusal leaves the terminal with no session at all. `launchable` is asked with whether the
/// reopen's own argv carries `--spend-reserve` (`providerReopenArgv`), so the precheck predicts the
/// launch that will actually run.
func clearReopenProvider(current: String, declared: String?, spendReserve: Bool = false,
                         installed: (String) -> Bool,
                         launchable: (String, Bool) -> Bool) -> String? {
    guard let target = sendClearReopenTarget(current: current, declared: declared) else { return nil }
    let spends = providerReopenArgv(target: target, current: current, spendReserve: spendReserve)
        .contains(spendReserveFlag)
    guard installed(target), launchable(target, spends) else { return nil }
    return target
}

/// What a reopen execs. `--spend-reserve` goes along only to the same provider: the reserve the
/// person said to spend belongs to this provider's fleet, not to the other one's. `--new` because a
/// clear asked for an empty window, and the launch policy's continue-by-default would otherwise pick
/// this directory's last conversation back up. `carried` is what a same-provider reopen keeps of the
/// launch (`reopenPassthrough`), placed before `--new`.
func providerReopenArgv(target: String, current: String, spendReserve: Bool,
                        carried: [String] = []) -> [String] {
    ["tally", target] + (spendReserve && target == current ? [spendReserveFlag] : []) + carried + ["--new"]
}

/// What a reopen into the SAME provider keeps of the window's launch, from its `<pid>.launch` record
/// (`SessionLaunchRecord`): the model (`-m`, `--model`), so the new window is not moved to another one
/// by the launch policy, and Codex's `-c check_for_update_on_startup=...`, so the reopen is not stopped
/// at (or made to upgrade Codex by) the update menu. Never a resume, continue, fork or worktree flag: a
/// clear asks for an empty conversation. Codex only: the record keeps no other `-c`, by design
/// (`safeLaunchArgs`), and a Claude window never reopens as Claude.
func reopenPassthrough(provider: String, args: [String]) -> [String] {
    guard provider == "codex" else { return [] }
    var kept: [String] = []
    var index = 0
    while index < args.count {
        let token = args[index]
        index += 1
        let name = token.hasPrefix("--") ? String(token.split(separator: "=", maxSplits: 1)[0]) : token
        if name == "--model" || name == "-m" {
            kept.append(token)
            if name == token, index < args.count, !args[index].hasPrefix("-") { kept.append(args[index]); index += 1 }
        } else if token == "-c", index < args.count, isUpdateCheckOverride(args[index]) {
            kept += [token, args[index]]
            index += 1
        }
    }
    return kept
}

/// `reopenPassthrough` for the supervisor this process is: its own launch record, and only when the
/// target is the provider that record describes. Anywhere else (a `tally session clear` process) no
/// record is this process's and nothing is carried.
func reopenCarriedArgs(target: String) -> [String] {
    // The record's file name is `sessionLaunchSuffix` under `supervisorStateDir`, spelled out because
    // neither is part of every target that compiles this file.
    reopenCarriedArgs(target: target, recordData: keptRecordBytes(&ownLaunchRecordBytes,
        at: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".tally/supervisor-state/\(getpid()).launch")))
}

/// This process's own launch record, once read. The Codex supervisor sweeps its state files, this
/// record among them (`clearCodexSupervisorState`), AFTER the landing's precheck read it and BEFORE
/// `execProviderReopen` asks again, so a second read would find nothing and the exec would drop the
/// model and the update-menu switch the precheck predicted with.
nonisolated(unsafe) private var ownLaunchRecordBytes: Data?

/// `kept`, or the file's bytes when nothing is kept yet: a read that finds no file is tried again
/// next time, a file removed after a read is still answered.
func keptRecordBytes(_ kept: inout Data?, at url: URL) -> Data? {
    if kept == nil { kept = try? Data(contentsOf: url) }
    return kept
}

/// `reopenCarriedArgs` for the record's bytes. Only the two fields it needs are decoded, so the full
/// `SessionLaunchRecord` type is not needed here.
func reopenCarriedArgs(target: String, recordData: Data?) -> [String] {
    struct Launched: Decodable { var provider: String; var args: [String] }
    guard let data = recordData,
          let record = try? JSONDecoder().decode(Launched.self, from: data),
          record.provider == target else { return [] }
    return reopenPassthrough(provider: target, args: record.args)
}

/// Codex's `-c check_for_update_on_startup=true|false`, the one config override a launch record keeps
/// (`safeLaunchArgs`): its key and value are fixed words, so it cannot carry a secret.
func isUpdateCheckOverride(_ word: String) -> Bool {
    word == "check_for_update_on_startup=false" || word == "check_for_update_on_startup=true"
}

/// Whether `tally <id> --new`, exec'd with this process's environment, launches under a supervisor
/// or the Codex monitor.
func providerLaunchable(_ id: String, cwd: String, spendReserve: Bool = false) -> Bool {
    guard let provider = providers.first(where: { $0.id == id }) else { return false }
    return reopenLaunchable(provider, in: loadSnapshot().0,
                            policy: effectivePolicy(launchPolicy(id), project: projectPolicy(id, cwd: cwd)),
                            environment: ProcessInfo.processInfo.environment,
                            stdoutIsTTY: isatty(STDOUT_FILENO) == 1, spendReserve: spendReserve,
                            carried: reopenCarriedArgs(target: id))
}

/// `providerLaunchable` with its readings passed in. It is the launcher's own decision
/// (`resolveLaunch`, LaunchDecision.swift) for `tally <id> --new` with these readings, so it cannot
/// drift from what the exec it predicts will do: yes exactly when that launch is neither refused nor
/// left unsupervised (an opt-out, Claude on an exported or missing home).
///
/// `stdoutIsTTY` is the caller's terminal, read only for whether an exported home is a leak from
/// another session. The reopen itself execs in the supervisor's own terminal, so it is never a
/// one-shot run, whoever asks (`tally status --json` is usually read through a pipe).
func reopenLaunchable(_ provider: Provider, in snapshot: Snapshot?, policy: LaunchPolicy,
                      environment: [String: String], stdoutIsTTY: Bool, spendReserve: Bool = false,
                      reserves: AccountReserves = accountReserves(),
                      quarantined: Set<String>? = nil, carried: [String] = []) -> Bool {
    // The exec this predicts, minus `tally <provider>`.
    let args = Array(providerReopenArgv(target: provider.id, current: provider.id,
                                        spendReserve: spendReserve, carried: carried).dropFirst(2))
    var intent = launchIntent(provider, args: args, accountFlag: nil, stdoutIsTTY: stdoutIsTTY,
                              environment: environment)
    intent.oneShot = false
    let launched = applyLaunchDefaults(removingOption(intent.passthrough, "--new"), policy: policy,
                                       providerID: provider.id)
    let model = launchPrimaryModel(launched, providerID: provider.id) ?? policy.model
    let decision = resolveLaunch(provider, intent: intent, readings: LaunchReadings(
        snapshot: snapshot, policy: policy, pinnedBy: "pinned", primaryModel: model,
        reserves: reserves, quarantined: quarantined ?? quarantinedAccounts(forPrimary: model),
        clearance: false, now: Date()))
    if case .none = decision.supervision { return false }
    return decision.refusal == nil
}

/// The live reading behind `clearReopenProvider`. The binary and the launcher's decision are both
/// checked here, BEFORE anything is killed. Still a prediction: the snapshot and the reserves are
/// read again by the new process after the child's teardown, and can change in between.
func clearReopenTarget(current: String, cwd: String, spendReserve: Bool = false) -> String? {
    guard selfUpdateBinary() != nil else { return nil }
    return clearReopenProvider(current: current, declared: projectDefaultProvider(cwd: cwd),
                               spendReserve: spendReserve, installed: providerInstalled,
                               launchable: { providerLaunchable($0, cwd: cwd, spendReserve: $1) })
}

/// Replace this supervisor with `providerReopenArgv` in the same terminal and environment. Never
/// returns: on an exec failure the caller has already ended the child, so it can only leave.
func execProviderReopen(_ providerID: String, current: String, spendReserve: Bool) -> Never {
    if let binary = selfUpdateBinary() {
        warn("reopening this window as a fresh \(providerID) window")
        var argv: [UnsafeMutablePointer<CChar>?] = providerReopenArgv(
            target: providerID, current: current, spendReserve: spendReserve,
            carried: reopenCarriedArgs(target: providerID)).map { strdup($0) } + [nil]
        execv(binary, &argv)
    }
    warn("could not reopen as \(providerID); this window has ended")
    exit(1)
}
