import Darwin
import Foundation

// Brings an interactive Codex launch past codex's own startup update menu, which nobody answers in
// a window Tally opened unattended: update first with `codex update` (the same action the menu's
// "Update now" runs, same install-method detection, no confirmation), and open with the menu
// switched off only when that could not be done. Switching it off unconditionally would also stop
// codex refreshing version.json, so Tally would never see a newer version again.

let codexUpdateTimeout: TimeInterval = 180
let codexUpdateStateDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tally")
/// The last failed update (`CodexUpdateAttempt`), shared with `tally codex-update` (CodexUpdateCommand.swift).
let codexUpdateAttemptURL = codexUpdateStateDir.appendingPathComponent("codex-update-attempt.json")
func loadCodexUpdateAttempt() -> CodexUpdateAttempt? {
    (try? Data(contentsOf: codexUpdateAttemptURL)).flatMap(decodeCodexUpdateAttempt)
}
/// Once per process: true when the launch must open with the menu switched off.
nonisolated(unsafe) private var codexUpdateSkipMenu: Bool?

func prepareCodexLaunch(_ args: [String], home: String, interactive: Bool) -> [String] {
    let typed = optionsOnly(args)
    guard interactive, !typed.contains(where: { ["--help", "-h", "--version", "-V"].contains($0) }),
          [nil, "resume", "fork"].contains(codexSubcommand(typed)),
          !codexTypedConfigOverride(typed, keys: ["check_for_update_on_startup"]) else { return args }
    let skip = codexUpdateSkipMenu ?? runCodexUpdatePreflight(home: home)
    codexUpdateSkipMenu = skip
    return skip ? injectingOptions(args, ["-c", "check_for_update_on_startup=false"]) : args
}

/// True when the update menu would still come up and has to be switched off for this launch.
private func runCodexUpdatePreflight(home: String) -> Bool {
    let homeURL = URL(fileURLWithPath: home)
    let config = (try? String(contentsOf: homeURL.appendingPathComponent("config.toml"), encoding: .utf8)) ?? ""
    // Files only on the common path: `codex --version` runs only when the cache names a candidate.
    guard let candidate = codexCachedUpdateCandidate(
        cache: try? Data(contentsOf: homeURL.appendingPathComponent("version.json")),
        checkDisabled: codexConfigDisablesUpdateCheck(config)) else { return false }
    let codex = resolveProviderExecutable("codex")
    switch codexUpdateNeed(candidate: candidate, installed: codexInstalledVersionRemembered(codex)) {
    case .none:
        return false
    case .installedUnknown(let latest):
        warn(codexUpdateFailureLine(latest: latest, reason: "could not read the installed codex version"))
        return true
    case .available(let latest):
        return !updateCodex(codex, to: latest, home: home)
    }
}

func updateCodex(_ codex: String, to latest: String, home: String,
                 timeout: TimeInterval = codexUpdateTimeout, announce: String? = nil,
                 automatic: Bool = true, deferred: () -> Void = {}) -> Bool {
    let begun = Date()
    func backedOff() -> Bool {
        guard let attempt = loadCodexUpdateAttempt(),
              codexUpdateBackedOff(attempt: attempt, latest: latest, timeout: timeout, now: Date()) else { return false }
        let minutes = Int(Date().timeIntervalSince(attempt.failedAt) / 60)
        warn(attempt.reached.map { codexUpdateUnpublishedLine(latest: latest, detail: "still at \($0), checked \(minutes)m ago") }
            ?? codexUpdateFailureLine(latest: latest, reason: "last attempt failed \(minutes)m ago"))
        return true
    }
    if backedOff() { return false }
    let announcement = announce ?? "Codex \(latest) is available; running `codex update` before opening (up to 3 min)..."
    let deadline = Date().addingTimeInterval(timeout)
    func save(_ record: CodexUpdateAttempt) {
        if let data = encodeCodexUpdateAttempt(record) {
            try? data.write(to: codexUpdateAttemptURL, options: .atomic)
        }
    }
    func fail(_ reason: String, timedOut: Bool = false) -> Bool {
        save(CodexUpdateAttempt(version: latest, failedAt: Date(), timedOutAfter: timedOut ? timeout : nil))
        warn(codexUpdateFailureLine(latest: latest, reason: reason))
        return false
    }

    // Several windows opening at once update once: the rest wait here, then find it done.
    try? FileManager.default.createDirectory(at: codexUpdateStateDir, withIntermediateDirectories: true)
    let lock = open(codexUpdateStateDir.appendingPathComponent("codex-update.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    defer { if lock >= 0 { close(lock) } }
    while lock >= 0, flock(lock, LOCK_EX | LOCK_NB) != 0 {
        guard Date() < deadline else { return fail("timed out after \(Int(timeout))s", timedOut: true) }
        usleep(200_000)
    }
    // The window that held the lock may have just recorded a failure this one could not see before.
    if backedOff() { return false }
    if let installed = codexInstalledVersion(codex), !codexIsNewer(latest, than: installed) { return true }

    // Evaluate inside the update lock, including a window that opened while we waited.
    // The scheduler, preflight and a skipped startup menu all share this check.
    if automatic {
        let providers = liveSupervisorPids().map { SessionLaunchRecord.read(pid: String($0))?.provider }
        if lock < 0 || codexUpdateMustWait(providers: providers)
            || codexInstallInUse(executable: codex, directory: codexUpdateStateDir.path) {
            deferred()
            warn("Codex update deferred to protect running windows.")
            return false
        }
    }
    warn(announcement)
    let run = codexRunInherited([codex, "update"], home: home, deadline: deadline)
    if run.timedOut { return fail("timed out after \(Int(timeout))s", timedOut: true) }
    guard let status = run.status else { return fail("codex update could not start") }
    guard status == 0 else { return fail("codex update exited with status \(status)") }
    // rc 0 alone is not proof: a package manager that finds nothing to do also exits 0.
    // The remembered form, so the record `tally interrupt` checks follows the file the update just replaced.
    guard let after = codexInstalledVersionRemembered(codex) else { return fail("could not read the installed codex version") }
    guard !codexIsNewer(latest, than: after) else {
        // Stamped from before the update ran, so the next hourly check finds the hour already over.
        save(CodexUpdateAttempt(version: latest, failedAt: begun, reached: after))
        warn(codexUpdateUnpublishedLine(latest: latest, detail: "still at \(after)"))
        return false
    }
    try? FileManager.default.removeItem(at: codexUpdateAttemptURL)
    warn("Codex updated to \(after)")
    return true
}

/// What `codex --version` said for one executable file. The cache usually names the installed
/// version itself, so without this every launch would run a child process to learn nothing new.
private struct CodexInstalledStamp: Codable {
    var path: String
    var modified: Double
    var size: UInt64
    var version: String
}

/// `codex --version`, read back while the resolved executable is the same file (path, mtime, size).
/// An upgrade replaces that file (brew points the link at a new Caskroom directory), so it asks again.
func codexInstalledVersionRemembered(_ codex: String) -> String? {
    let url = codexUpdateStateDir.appendingPathComponent("codex-installed-version.json")
    let resolved = URL(fileURLWithPath: codex).resolvingSymlinksInPath().path
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved),
          let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970,
          let size = (attributes[.size] as? NSNumber)?.uint64Value else { return codexInstalledVersion(codex) }
    if let data = try? Data(contentsOf: url),
       let stamp = try? JSONDecoder().decode(CodexInstalledStamp.self, from: data),
       stamp.path == resolved, stamp.modified == modified, stamp.size == size {
        return stamp.version
    }
    guard let version = codexInstalledVersion(codex) else { return nil }
    if let data = try? JSONEncoder().encode(CodexInstalledStamp(path: resolved, modified: modified,
                                                                size: size, version: version)) {
        try? FileManager.default.createDirectory(at: codexUpdateStateDir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
    return version
}

private func codexInstalledVersion(_ codex: String) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [codex, "--version"]
    process.standardInput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    let pipe = Pipe()
    let reader = pipe.fileHandleForReading
    defer { try? reader.close() }
    process.standardOutput = pipe
    guard (try? process.run()) != nil else { return nil }
    let deadline = Date().addingTimeInterval(10)
    while process.isRunning, Date() < deadline { usleep(20_000) }
    if process.isRunning {
        process.terminate()
        return nil
    }
    return codexVersionFromOutput(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
}

/// Runs `argv` with the terminal's output (the person or the tmux pane sees the package manager's
/// progress, as with the menu's own update) and stdin on /dev/null, so a prompt fails instead of
/// hanging. Its own process group, so a timeout takes the package manager's children with it.
private func codexRunInherited(_ argv: [String], home: String, deadline: Date) -> (status: Int32?, timedOut: Bool) {
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else { return (nil, false) }
    defer { posix_spawn_file_actions_destroy(&actions) }
    guard posix_spawnattr_init(&attributes) == 0 else { return (nil, false) }
    defer { posix_spawnattr_destroy(&attributes) }
    guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
          posix_spawnattr_setpgroup(&attributes, 0) == 0,
          posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP)) == 0 else { return (nil, false) }
    var environment = ProcessInfo.processInfo.environment
    environment["CODEX_HOME"] = home
    var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
    cArgs.append(nil)
    var cEnv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
    cEnv.append(nil)
    defer { for pointer in cArgs + cEnv { free(pointer) } }

    var pid: pid_t = 0
    guard posix_spawnp(&pid, argv[0], &actions, &attributes, cArgs, cEnv) == 0 else { return (nil, false) }
    var status: Int32 = 0
    while waitpid(pid, &status, WNOHANG) != pid {
        guard Date() < deadline else {
            killpg(pid, SIGTERM)
            let graceEnd = Date().addingTimeInterval(5)
            var reaped = false
            while Date() < graceEnd {
                if waitpid(pid, &status, WNOHANG) == pid { reaped = true; break }
                usleep(100_000)
            }
            killpg(pid, SIGKILL)
            if !reaped { _ = waitpid(pid, &status, 0) }
            return (nil, true)
        }
        usleep(100_000)
    }
    let signal = status & 0x7f
    return (signal == 0 ? (status >> 8) & 0xff : 128 + signal, false)
}
