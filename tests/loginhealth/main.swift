import Foundation

var passed = 0
func expect(_ value: @autoclosure () -> Bool, _ name: String) {
    guard value() else { fatalError("FAIL: " + name) }
    passed += 1
}

let now = Date(timeIntervalSince1970: 1_790_000_000)
let account = "claude:fixture"
let incident = LoginHealthSession(id: "100:101:" + account, accountID: account,
                                 childPid: 101, directory: "/fixture", failedAt: now)
var health = LoginHealthAlerts()
var local = LoginAlertState()
let localSignedIn: [String: LoginStatusCommand.Verdict] = [account: .signedIn]
let known: Set<String> = [account]

let first = health.advance(sessions: [incident])
expect(first.count == 1 && first.first?.key == incident.episode, "session failure begins an incident")
(local, _) = LoginAlertLogic.advance(state: local, verdicts: localSignedIn, known: known)
expect(health.sessions.contains(incident.episode), "local signed-in does not clear the session incident")
expect(health.advance(sessions: [incident]).isEmpty,
       "the same session incident is posted once")
health.rearm(first[0])
expect(health.advance(sessions: [incident]).count == 1,
       "a rejected notification can be submitted again")
expect(health.advance(sessions: []).isEmpty,
       "a recovered session no longer asks for an alert")
expect(health.sessions.isEmpty, "recovery retires the incident")
expect(health.advance(sessions: [incident]).count == 1,
       "a new failure after recovery is armed")
_ = health.advance(sessions: [])
expect(health.sessions.isEmpty, "ending the session retires the incident")

// A login's expiry date is no longer read. State an older build saved (already expired and expiring
// dates, plus their dedup keys) still loads: the session data stays, no date alert can come out of
// it, and the date fields are gone from the next save.
var oldDates = try JSONDecoder().decode(LoginHealthAlerts.self, from: Data(
    #"{"sessions":["a"],"deadlines":{"claude:fixture":0},"expiryKeys":["claude:fixture:0.0:expired"],"retiredAt":{"claude:other":1790000000}}"#.utf8))
expect(oldDates.sessions == ["a"] && oldDates.retiredAt.count == 1,
       "state saved with date fields still loads its session data")
let oldAlerts = oldDates.advance(sessions: [incident])
expect(oldAlerts.count == 1 && oldAlerts[0].sessionID == incident.id && oldAlerts[0].key == incident.episode,
       "an old past-deadline state yields only the session alert")
let reencoded = String(decoding: try JSONEncoder().encode(oldDates), as: UTF8.self)
expect(!reencoded.contains("deadlines") && !reencoded.contains("expiryKeys"),
       "the date fields are dropped on the next save")

// B-4530: a renewal retires the account's session failures up to the moment it landed.
let landed = now.addingTimeInterval(60)
let other = LoginHealthSession(id: "200:201:claude:other", accountID: "claude:other",
                               childPid: 201, directory: "/other", failedAt: now)
let later = LoginHealthSession(id: incident.id, accountID: account, childPid: 101,
                               directory: "/fixture", failedAt: landed.addingTimeInterval(5))
var retiring = LoginHealthAlerts()
expect(retiring.isRetired(incident) == false, "nothing is retired before a renewal")
retiring.retire(account, at: landed)
expect(retiring.isRetired(incident), "a failure before the renewal is retired")
expect(retiring.isRetired(LoginHealthSession(id: "x", accountID: account, childPid: nil, directory: nil,
                                             failedAt: landed)),
       "a failure at the very moment of the renewal is retired too")
expect(retiring.isRetired(later) == false, "a NEW failure after the renewal shows again")
expect(retiring.isRetired(other) == false, "another account's session is not retired")
let savedRetired = try JSONEncoder().encode(retiring)
let reloaded = try JSONDecoder().decode(LoginHealthAlerts.self, from: savedRetired)
expect(reloaded.isRetired(incident) && reloaded.isRetired(later) == false,
       "the retirement survives a relaunch (reloaded from the persisted state)")
let legacy = try JSONDecoder().decode(LoginHealthAlerts.self,
                                      from: Data(#"{"sessions":["a"],"deadlines":{},"expiryKeys":[]}"#.utf8))
expect(legacy.sessions == ["a"] && legacy.retiredAt.isEmpty,
       "state saved before the retirement existed still loads")
let oldSignedOut = LoginAlertLogic.advance(state: local, verdicts: [account: .signedOut], known: known)
expect(oldSignedOut.1 == [account], "the original signed-out alert remains independent")

// Drive the production usage reader with a real subprocess. No real account or credential is used.
let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let stub = dir.appendingPathComponent("claude-fixture")
func script(_ body: String) throws {
    try ("#!/bin/sh\n" + body + "\n").write(to: stub, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
}
// The old-style read only runs on a home that already holds its state file (claudeLegacyReadAllowed),
// as every real signed-in home does: the fixtures seed one, so the fallback rows keep meaning what
// they meant. The row that has none is T16 below.
func seedState(_ configDir: String) {
    let state = URL(fileURLWithPath: configDir).appendingPathComponent(".claude.json")
    try? FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
    if !FileManager.default.fileExists(atPath: state.path) { try? "{}".write(to: state, atomically: true, encoding: .utf8) }
}
func fetchSeeded(configDir: String?, userInitiated: Bool = false, executable: String? = nil,
                 probeHomeRoot: URL = ClaudeUsageCLI.probeHomeRoot, timeout: TimeInterval = ClaudeUsageCLI.readTimeout,
                 now: Date = Date()) async -> String? {
    if let configDir { seedState(configDir) }
    return await ClaudeUsageCLI.fetchUsageText(configDir: configDir, userInitiated: userInitiated, executable: executable,
                                               probeHomeRoot: probeHomeRoot, timeout: timeout, now: now)
}
var usageHealth = LoginUsageHealth()
try script("printf 'Not logged in · Please run /login\\n' >&2\nexit 1")
let failure = await fetchSeeded(configDir: dir.path, executable: stub.path,
                                                    probeHomeRoot: dir.appendingPathComponent("probe-home"))
expect(failure.map(ClaudeUsageCLI.authenticationRejected) == true, "nonzero official usage auth failure survives the reader")
usageHealth.record(accountID: account, authenticated: false)
expect(usageHealth.needsSignIn(account, local: .signedIn), "usage rejection remains visible with local auth status true")
expect(usageHealth.applying(to: localSignedIn)[account] == .signedOut, "local success cannot rearm usage rejection notifications")
for text in ["HTTP 429: rate limited", "Network disconnected", "Visit docs for /login options", ""] {
    expect(!ClaudeUsageCLI.authenticationRejected(text), "unrelated output is not an authentication rejection")
}
try script("printf 'Network disconnected\\n' >&2\nexit 1")
let network = await fetchSeeded(configDir: dir.path, executable: stub.path,
                                                    probeHomeRoot: dir.appendingPathComponent("probe-home"))
expect(network == nil, "nonzero network error remains a read failure")
expect(usageHealth.needsSignIn(account, local: .signedIn), "unknown usage failure does not clear prior authentication failure")
try script("printf 'Current session: 12%% used\\n'\nexit 0")
let success = await fetchSeeded(configDir: dir.path, executable: stub.path,
                                                    probeHomeRoot: dir.appendingPathComponent("probe-home"))
expect(success.map { !ClaudeUsageTextMapper.map(text: $0).isEmpty } == true,
       "successful official usage output produces actual metrics")
let argvFile = dir.appendingPathComponent("argv")
try script("printf '%s\\n' \"$@\" > '\(argvFile.path)'\nprintf 'Current session: 12%% used\\n'\nexit 0")
_ = await fetchSeeded(configDir: dir.path, executable: stub.path,
                                                    probeHomeRoot: dir.appendingPathComponent("probe-home"))
let probeArgv = (try? String(contentsOf: argvFile, encoding: .utf8))?.split(separator: "\n").map(String.init)
expect(probeArgv == ["-p", "/usage", "--strict-mcp-config", "--safe-mode", "--no-session-persistence"],
       "the probe runs with MCP isolation, without the user's hooks and plugins, and leaves no transcript (\(probeArgv ?? []))")
// MARK: The isolated probe home, and the old read behind it.
// Inherit an override the way a shell inside an agent team would: the old read must remove it,
// and without this every run would pass whether or not it does.
setenv("CLAUDE_SECURESTORAGE_CONFIG_DIR", "/inherited/override", 1)
let envLog = dir.appendingPathComponent("env.log")
let threeWindows = """
    printf 'Current session: 13%% used · resets Sep 27 at 5:20pm (Asia/Taipei)\\n'
    printf 'Current week (all models): 15%% used · resets Oct 3 at 6pm (Asia/Taipei)\\n'
    printf 'Current week (Fable): 0%% used · resets Oct 3 at 6pm (Asia/Taipei)\\n'
    """
let twoWindows = """
    printf 'Current session: 13%% used · resets Sep 27 at 5:20pm (Asia/Taipei)\\n'
    printf 'Current week (all models): 15%% used · resets Oct 3 at 6pm (Asia/Taipei)\\n'
    """
/// Each run appends "CLAUDE_CONFIG_DIR|CLAUDE_SECURESTORAGE_CONFIG_DIR", with <unset> for absent,
/// so an empty value and a missing one read differently.
func routedStub(isolated: String, legacy: String) throws {
    try script("""
        printf '%s|%s\\n' "${CLAUDE_CONFIG_DIR-<unset>}" "${CLAUDE_SECURESTORAGE_CONFIG_DIR-<unset>}" >> '\(envLog.path)'
        if [ "${CLAUDE_SECURESTORAGE_CONFIG_DIR+x}" = x ]; then
        \(isolated)
        else
        \(legacy)
        fi
        """)
}
func runs() -> [String] {
    ((try? String(contentsOf: envLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
}
func resetLog() { try? FileManager.default.removeItem(at: envLog) }
let probeRoot = dir.appendingPathComponent("probe-home")
let notLoggedIn = "printf 'Not logged in · Please run /login\\n' >&2\nexit 1"
func metricIDs(_ text: String?) -> Set<String> {
    Set(text.map { ClaudeUsageTextMapper.map(text: $0).map(\.id) } ?? [])
}
let fullIDs: Set<String> = ["session", "weekly_all", "weekly_model:Fable"]

// T1: a signed-in extra account is read once, from its own private empty home.
resetLog()
let t1 = dir.appendingPathComponent(".claudeT1").path
try routedStub(isolated: threeWindows, legacy: notLoggedIn)
let t1Text = await fetchSeeded(configDir: t1, executable: stub.path, probeHomeRoot: probeRoot)
expect(metricIDs(t1Text) == fullIDs, "the isolated read yields all three windows")
expect(runs() == ["\(probeRoot.path)/claudeT1|\(t1)"],
       "one run, config home in the probe root, Keychain kept on the account (\(runs()))")
let t1Mode = (try? FileManager.default.attributesOfItem(atPath: probeRoot.path + "/claudeT1"))?[.posixPermissions] as? NSNumber
expect(t1Mode?.intValue == 0o700, "the probe home is private to the user")

// T2: the default account keeps the Keychain lookup on ~/.claude through an EMPTY override.
resetLog()
try routedStub(isolated: threeWindows, legacy: notLoggedIn)
_ = await fetchSeeded(configDir: nil, executable: stub.path, probeHomeRoot: probeRoot)
expect(runs() == ["\(probeRoot.path)/claude|"],
       "the default account sets the override to the empty string, not unset (\(runs()))")

// T3 (the fallback row the brief requires): the override is not honoured (renamed in a CLI
// release), so the isolated home reads as signed out and the old read must take over.
resetLog()
let t3 = dir.appendingPathComponent(".claudeT3").path
try routedStub(isolated: notLoggedIn, legacy: threeWindows)
let t0 = Date(timeIntervalSince1970: 1_800_000_000)
let t3Text = await fetchSeeded(configDir: t3, executable: stub.path,
                                                probeHomeRoot: probeRoot, now: t0)
expect(metricIDs(t3Text) == fullIDs, "the fallback returns the old read's three windows (\(t3Text ?? "nil"))")
expect(runs() == ["\(probeRoot.path)/claudeT3|\(t3)", "\(t3)|<unset>"],
       "isolated first, then the old read with the override removed (\(runs()))")
resetLog()
_ = await fetchSeeded(configDir: t3, executable: stub.path,
                                        probeHomeRoot: probeRoot, now: t0.addingTimeInterval(60))
expect(runs() == ["\(t3)|<unset>"], "within the hold the account goes straight to the old read (\(runs()))")
resetLog()
_ = await fetchSeeded(configDir: t3, executable: stub.path, probeHomeRoot: probeRoot,
                                        now: t0.addingTimeInterval(ClaudeUsageCLI.legacyHold))
expect(runs().first == "\(probeRoot.path)/claudeT3|\(t3)", "after the hold the isolated read is tried again")

// T4: a genuinely signed-out account still reports signed out and convicts nothing, and the
// old read that failed with it is skipped for a while (B-1745: it cost 17 to 35 s every round).
resetLog()
let t4 = dir.appendingPathComponent(".claudeT4").path
try routedStub(isolated: notLoggedIn, legacy: notLoggedIn)
let t4Text = await fetchSeeded(configDir: t4, executable: stub.path, probeHomeRoot: probeRoot, now: t0)
expect(t4Text.map(ClaudeUsageCLI.authenticationRejected) == true, "signed out on both reads stays signed out")
resetLog()
let t4Again = await fetchSeeded(configDir: t4, executable: stub.path, probeHomeRoot: probeRoot,
                                                  now: t0.addingTimeInterval(60))
expect(runs() == ["\(probeRoot.path)/claudeT4|\(t4)"] && t4Again.map(ClaudeUsageCLI.authenticationRejected) == true,
       "no hold: the isolated read runs again, the failed old read is skipped, signed out is still said (\(runs()))")
resetLog()
_ = await fetchSeeded(configDir: t4, executable: stub.path, probeHomeRoot: probeRoot,
                                        now: t0.addingTimeInterval(ClaudeUsageCLI.legacySkip))
expect(runs().count == 2, "after the skip the old read is tried again (\(runs()))")

// T4b: an isolated miss whose old read also fails (a vendor-side outage) skips the old read next round.
resetLog()
let t4b = dir.appendingPathComponent(".claudeT4b").path
try routedStub(isolated: "exit 1", legacy: "exit 1")
_ = await fetchSeeded(configDir: t4b, executable: stub.path, probeHomeRoot: probeRoot, now: t0)
resetLog()
let t4bText = await fetchSeeded(configDir: t4b, executable: stub.path, probeHomeRoot: probeRoot,
                                                  now: t0.addingTimeInterval(60))
expect(runs().count == 1 && t4bText == nil, "a failed old read is not repeated next round (\(runs()))")

// T5: the isolated home drops the model window the old read has: take the old read, hold.
resetLog()
let t5 = dir.appendingPathComponent(".claudeT5").path
try routedStub(isolated: twoWindows, legacy: threeWindows)
let t5Text = await fetchSeeded(configDir: t5, executable: stub.path, probeHomeRoot: probeRoot)
expect(metricIDs(t5Text) == fullIDs, "a missing flagship window is not accepted from the isolated read")
expect(runs() == ["\(probeRoot.path)/claudeT5|\(t5)", "\(t5)|<unset>"],
       "the isolated read was tried first and the old read replaced it (\(runs()))")
resetLog()
_ = await fetchSeeded(configDir: t5, executable: stub.path, probeHomeRoot: probeRoot)
expect(runs() == ["\(t5)|<unset>"], "and the account is held on the old read")

// T6: an account with no model window at all is confirmed once, then read isolated only.
resetLog()
let t6 = dir.appendingPathComponent(".claudeT6").path
try routedStub(isolated: twoWindows, legacy: twoWindows)
_ = await fetchSeeded(configDir: t6, executable: stub.path, probeHomeRoot: probeRoot)
expect(runs().count == 2, "the first two-window reading is checked against the old read")
resetLog()
let t6Text = await fetchSeeded(configDir: t6, executable: stub.path, probeHomeRoot: probeRoot)
expect(runs() == ["\(probeRoot.path)/claudeT6|\(t6)"] && metricIDs(t6Text) == ["session", "weekly_all"],
       "once confirmed, the isolated read alone is enough")

// T7: a transient failure on the isolated read falls back but records no hold.
resetLog()
let t7 = dir.appendingPathComponent(".claudeT7").path
try routedStub(isolated: "printf 'Network disconnected\\n' >&2\nexit 1", legacy: threeWindows)
let t7Text = await fetchSeeded(configDir: t7, executable: stub.path, probeHomeRoot: probeRoot)
expect(metricIDs(t7Text) == fullIDs, "a network failure on the isolated read still gets the old read")
resetLog()
_ = await fetchSeeded(configDir: t7, executable: stub.path, probeHomeRoot: probeRoot)
expect(runs().first == "\(probeRoot.path)/claudeT7|\(t7)", "a transient failure does not hold the account")

// T8: an existing home with loose permissions is tightened before use.
resetLog()
let t8 = dir.appendingPathComponent(".claudeT8").path
let looseRoot = dir.appendingPathComponent("loose-root")
try FileManager.default.createDirectory(at: looseRoot.appendingPathComponent("claudeT8"),
                                        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: looseRoot.path)
try routedStub(isolated: threeWindows, legacy: notLoggedIn)
_ = await fetchSeeded(configDir: t8, executable: stub.path, probeHomeRoot: looseRoot)
for path in [looseRoot.path, looseRoot.path + "/claudeT8"] {
    let mode = (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber
    expect(mode?.intValue == 0o700, "loose permissions are repaired to 0700 (\(path))")
}

// T9: a home that is a file, or a root that is a symlink, is never used: old read only.
resetLog()
let t9 = dir.appendingPathComponent(".claudeT9").path
let fileRoot = dir.appendingPathComponent("file-root")
try FileManager.default.createDirectory(at: fileRoot, withIntermediateDirectories: true)
try Data().write(to: fileRoot.appendingPathComponent("claudeT9"))
try routedStub(isolated: notLoggedIn, legacy: threeWindows)
_ = await fetchSeeded(configDir: t9, executable: stub.path, probeHomeRoot: fileRoot)
expect(runs() == ["\(t9)|<unset>"], "a file in the home's place sends the read down the old path")
resetLog()
let t9b = dir.appendingPathComponent(".claudeT9b").path
let linkRoot = dir.appendingPathComponent("link-root")
try FileManager.default.createSymbolicLink(at: linkRoot, withDestinationURL: probeRoot)
_ = await fetchSeeded(configDir: t9b, executable: stub.path, probeHomeRoot: linkRoot)
expect(runs() == ["\(t9b)|<unset>"], "a symlinked root sends the read down the old path")

// T14: an isolated read the watchdog ended is not tried the old way in the same round (B-1745).
// `exec` so the sleep IS the child: a forked sleep would hold stdout open past the kill.
resetLog()
let t14 = dir.appendingPathComponent(".claudeT14").path
try routedStub(isolated: "exec sleep 5", legacy: threeWindows)
let t14Text = await fetchSeeded(configDir: t14, executable: stub.path, probeHomeRoot: probeRoot,
                                                  timeout: 1)
expect(t14Text == nil && runs().count == 1, "a timed-out isolated read skips the old read (\(runs()))")
let t14Raw = await CLIRunner.run(stub.path, arguments: [], environment: ["CLAUDE_SECURESTORAGE_CONFIG_DIR": "x"],
                                 timeout: 1)
expect(t14Raw?.timedOut == true, "the runner reports the watchdog's kill as a timeout")

// T15: a nonzero exit that is not a timeout still gets the old read, and is not called a timeout.
resetLog()
let t15 = dir.appendingPathComponent(".claudeT15").path
try routedStub(isolated: "exit 3", legacy: threeWindows)
let t15Text = await fetchSeeded(configDir: t15, executable: stub.path, probeHomeRoot: probeRoot,
                                                  timeout: 5)
expect(runs().count == 2 && metricIDs(t15Text) == fullIDs, "a nonzero exit still falls back to the old read")
let t15Raw = await CLIRunner.run(stub.path, arguments: [], environment: ["CLAUDE_SECURESTORAGE_CONFIG_DIR": "x"],
                                 timeout: 5)
expect(t15Raw?.exitCode == 3 && t15Raw?.timedOut == false, "an exit of its own is not a timeout")

// T10 to T13: a manual refresh drops the CLI's 60-second `/usage` snapshot from the probe home.
let snapshotJSON = #"{"cachedUsageUtilization":{"fetchedAtMs":1,"utilization":{}},"oauthAccount":{"emailAddress":"a@b.c"},"other":7}"#
func plantSnapshot(_ name: String, _ contents: String?) throws -> URL {
    let home = probeRoot.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let file = home.appendingPathComponent(".claude.json")
    if let contents {
        try Data(contents.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    return file
}
try routedStub(isolated: threeWindows, legacy: notLoggedIn)
let t10 = dir.appendingPathComponent(".claudeT10").path
let t10File = try plantSnapshot("claudeT10", snapshotJSON)
_ = await fetchSeeded(configDir: t10, userInitiated: true, executable: stub.path, probeHomeRoot: probeRoot)
let t10Object = (try? JSONSerialization.jsonObject(with: Data(contentsOf: t10File))) as? [String: Any]
expect(t10Object != nil && t10Object?["cachedUsageUtilization"] == nil, "a manual refresh removes the usage snapshot")
expect(t10Object?["other"] as? Int == 7 && (t10Object?["oauthAccount"] as? [String: Any])?["emailAddress"] as? String == "a@b.c",
       "the other keys survive the snapshot removal")
let t10Mode = (try? FileManager.default.attributesOfItem(atPath: t10File.path))?[.posixPermissions] as? NSNumber
expect(t10Mode?.intValue == 0o600, "the rewritten .claude.json stays 0600")

let t11 = dir.appendingPathComponent(".claudeT11").path
let t11File = try plantSnapshot("claudeT11", snapshotJSON)
_ = await fetchSeeded(configDir: t11, executable: stub.path, probeHomeRoot: probeRoot)
expect((try? Data(contentsOf: t11File)) == Data(snapshotJSON.utf8), "an ordinary tick leaves the snapshot alone")

let t12 = dir.appendingPathComponent(".claudeT12").path
let t12File = try plantSnapshot("claudeT12", nil)
_ = await fetchSeeded(configDir: t12, userInitiated: true, executable: stub.path, probeHomeRoot: probeRoot)
expect(!FileManager.default.fileExists(atPath: t12File.path), "a missing .claude.json is not created")

let t13 = dir.appendingPathComponent(".claudeT13").path
let t13File = try plantSnapshot("claudeT13", "{not json")
_ = await fetchSeeded(configDir: t13, userInitiated: true, executable: stub.path, probeHomeRoot: probeRoot)
expect((try? Data(contentsOf: t13File)) == Data("{not json".utf8), "an unparseable .claude.json is left untouched")

unsetenv("CLAUDE_SECURESTORAGE_CONFIG_DIR")

// Pure verdicts, no process.
expect(ClaudeUsageCLI.isolatedVerdict(nil, shapeVerified: true) == .fallBack(.noOutput), "nil is a transient fallback")
// B-3402: an account with no 5-hour window prints only the week; that is a complete reading.
expect(ClaudeUsageCLI.isolatedVerdict("Current week (all models): 2% used", shapeVerified: true) == .accept(sawModelWindow: false),
       "a reading with only the all-models week is complete")
expect(ClaudeUsageCLI.isolatedVerdict("Current session: 1% used", shapeVerified: true) == .fallBack(.incomplete),
       "a reading without the all-models week is still incomplete")
expect(ClaudeUsageCLI.memoryUpdate(reason: .incomplete, legacy: "Current week (all models): 2% used") == .holdLegacy,
       "an old read with only the week can convict the isolated read")
expect(ClaudeUsageCLI.memoryUpdate(reason: .noOutput, legacy: "Current session: 1% used\nCurrent week (all models): 2% used") == .none,
       "a transient failure never holds")
expect(ClaudeUsageCLI.memoryUpdate(reason: .noOutput, legacy: nil) == .skipLegacy
       && ClaudeUsageCLI.memoryUpdate(reason: .notLoggedIn, legacy: "Not logged in") == .skipLegacy
       && ClaudeUsageCLI.memoryUpdate(reason: .incomplete, legacy: "Current session: 1% used") == .skipLegacy,
       "an old read that failed too skips the old read")
expect(ClaudeUsageCLI.probeHomeName(configDir: nil) == "claude"
       && ClaudeUsageCLI.probeHomeName(configDir: "/Users/x/.claude-work") == "claude-work",
       "probe home names drop the leading dot")
usageHealth.record(accountID: account, authenticated: true)
expect(!usageHealth.needsSignIn(account, local: .signedIn), "a genuine usage success clears the failure")
expect(usageHealth.needsSignIn(account, local: .signedOut), "original signed-out verdict still warns")
var generations = LoginProbeGate.Landings()
let beforeRenewal = generations.mark
usageHealth.record(accountID: account, authenticated: true)
generations.land([account])
expect(!usageHealth.recordIfCurrent(accountID: account, authenticated: false,
                                   since: beforeRenewal, landings: generations),
       "usage rejection started before renewal cannot overwrite the renewed login")
expect(!usageHealth.needsSignIn(account, local: .signedIn), "the renewed account stays healthy")
let beforeRemoval = generations.mark
generations.land([account])
expect(!usageHealth.recordIfCurrent(accountID: account, authenticated: false,
                                   since: beforeRemoval, landings: generations),
       "a removed account cannot be revived by an old provider callback")
let afterLanding = generations.mark
expect(usageHealth.recordIfCurrent(accountID: account, authenticated: false,
                                  since: afterLanding, landings: generations),
       "a fresh provider rejection still records its evidence")
var perAccount = LoginAlertState()
let firstCallback = LoginUsageHealth.updateAlert(state: perAccount, accountID: "a", authenticated: false)
perAccount = firstCallback.0
let secondCallback = LoginUsageHealth.updateAlert(state: perAccount, accountID: "b", authenticated: false)
perAccount = secondCallback.0
expect(perAccount.announced == ["a", "b"], "partial provider callbacks preserve both account outages")
expect(LoginUsageHealth.updateAlert(state: perAccount, accountID: "a", authenticated: false).1.isEmpty,
       "the second provider callback cannot rearm the first account")
perAccount = LoginUsageHealth.updateAlert(state: perAccount, accountID: "b", authenticated: true).0
expect(perAccount.announced == ["a"], "a successful provider callback clears only its own outage")
// MARK: A slow read that answers late or lingers, and one that never answers (B-3918).
// `claude -p /usage` printed its answer 63.8 and 88.8 seconds in under load and its pipes stayed open
// about 90 to 100 seconds longer; a fixed 60 second watchdog threw the answer away. Real time here,
// with 3 seconds standing for the 64 to 89 second answers and a 5 second limit for the 120 second one.
try FileManager.default.createDirectory(at: ClaudeUsageCLI.probeDirectory, withIntermediateDirectories: true)
let answered = """
    printf 'Current week (all models): 32%% used · resets Nov 10 at 11:59pm (Asia/Taipei)\\n'
    printf 'Current week (Fable): 0%% used · resets Nov 11 at 12am (Asia/Taipei)\\n'
    """
func hasMainWindow(_ text: String?) -> Bool {
    text.map { ClaudeUsageTextMapper.map(text: $0).contains { $0.id == "weekly_all" } } ?? false
}
func slowAccount(_ name: String) -> String { let p = dir.appendingPathComponent(name).path; seedState(p); return p }
let slowRoot = dir.appendingPathComponent("probe-home")

// (a) The answer is printed at once and the CLI lingers: the read returns when the answer is in,
// not when the CLI exits or the limit arrives, and it is not called a timeout.
try script("\(answered)\nsleep 20")
var clock = Date()
let adopted = await ClaudeUsageCLI.read(binary: stub.path, environment: ["CLAUDE_CONFIG_DIR": dir.path], timeout: 10)
var took = Date().timeIntervalSince(clock)
expect(!adopted.timedOut && hasMainWindow(adopted.text) && took < 5,
       "(a) an answered read returns at once, with its answer, and is not a timeout (\(took)s)")
// (a2) The answer arrives after the old 60 second mark (3 of 5 seconds here) and still counts.
try script("sleep 3\n\(answered)\nsleep 20")
clock = Date()
let late = await ClaudeUsageCLI.fetchUsage(configDir: slowAccount("slow-a2"), executable: stub.path,
                                           probeHomeRoot: slowRoot, timeout: 5)
took = Date().timeIntervalSince(clock)
expect(!late.timedOut && hasMainWindow(late.text) && took > 2.5 && took < 5,
       "(a2) an answer that comes late but inside the limit is read, and the run ends with it (\(took)s)")
// (a3) The answer comes after the limit: that is the only kind of timeout left.
try script("sleep 4\n\(answered)\nsleep 20")
let tooLate = await ClaudeUsageCLI.fetchUsage(configDir: slowAccount("slow-a3"), executable: stub.path,
                                              probeHomeRoot: slowRoot, timeout: 1)
expect(tooLate.text == nil && tooLate.timedOut, "(a3) an answer after the limit is a timeout")
// (a4) An answer without a model week still counts; the old read confirms its shape.
try script("printf 'Current week (all models): 32%% used\\n'\nsleep 20")
let unconfirmed = await ClaudeUsageCLI.fetchUsage(configDir: slowAccount("slow-a4"), executable: stub.path,
                                                  probeHomeRoot: slowRoot, timeout: 5)
expect(!unconfirmed.timedOut && hasMainWindow(unconfirmed.text), "(a4) an answer without a model week is kept too")

// (b) The CLI ignores SIGTERM and two grandchildren keep the pipes open for 20 seconds.
let pids = dir.appendingPathComponent("grandchildren.pid")
try script("trap '' TERM\n\(answered)\nsleep 20 & echo $! >> '\(pids.path)'\nsleep 20 & echo $! >> '\(pids.path)'\nwait")
let started = Date()
let held = await CLIRunner.run(stub.path, arguments: [], timeout: 1)
let elapsed = Date().timeIntervalSince(started)
expect(held?.timedOut == true && elapsed < 10, "(b) the runner is back within seconds of the timeout, not at the grandchildren's exit (\(elapsed)s)")
expect(held?.stdout.contains("32% used") == true, "(b) what was printed before the kill is still returned")
// (b2) Same CLI, but the answer ends the run: SIGTERM is ignored, so SIGKILL lands after the grace,
// and the grandchildren holding the pipes do not hold the return.
clock = Date()
let heldAnswered = await CLIRunner.run(stub.path, arguments: [], timeout: 10,
                                       answerComplete: { $0.contains("32% used") })
took = Date().timeIntervalSince(clock)
expect(heldAnswered?.answered == true && heldAnswered?.timedOut == false && took < 6
       && heldAnswered?.stdout.contains("32% used") == true && heldAnswered?.firstByteSeconds != nil,
       "(b2) an answered run that ignores SIGTERM is back within the settle and the kill grace (\(took)s)")
for line in ((try? String(contentsOf: pids, encoding: .utf8)) ?? "").split(separator: "\n") {
    if let pid = Int32(line) { kill(pid, SIGKILL) }
}

// (b3) The model week arrives 0.8 seconds after the all-models one (more than the settle) and the CLI
// lingers: the read waits for it.
try script("printf 'Current week (all models): 32%% used · resets Nov 10 at 11:59pm (Asia/Taipei)\\n'\nsleep 0.8\nprintf 'Current week (Fable): 0%% used · resets Nov 11 at 12am (Asia/Taipei)\\n'\nsleep 20")
let chunked = await ClaudeUsageCLI.read(binary: stub.path, environment: [:], timeout: 10)
expect(chunked.text?.contains("Fable") == true && !chunked.timedOut,
       "(b3) a model week printed after the settle is still in the answer")

// (c) Nothing printed before the timeout is a timeout, an exit with an error is not.
try script("sleep 20")
let silent = await ClaudeUsageCLI.fetchUsage(configDir: slowAccount("slow-c"), executable: stub.path,
                                             probeHomeRoot: slowRoot, timeout: 1)
expect(silent.text == nil && silent.timedOut, "(c) no answer before the timeout reports a timeout")
try script("exit 1")
let broken = await ClaudeUsageCLI.fetchUsage(configDir: slowAccount("slow-c2"), executable: stub.path,
                                             probeHomeRoot: slowRoot, timeout: 1)
expect(broken.text == nil && !broken.timedOut, "(c) a failing CLI is still a read failure, not a timeout")
let providerSource = (try? String(contentsOfFile: "Tally/Providers/Claude/ClaudeProvider.swift", encoding: .utf8)) ?? ""
expect(providerSource.contains("timedOut ? L(\"This Mac is busy: the read timed out, it will retry next round\")")
       && providerSource.contains(": L(\"Claude CLI read failed\")"), "(c) the provider words a timeout apart from a read failure")
// B-3918: the read asks for a scheduling class and its CPU time is reported beside the wall time.
// A child's class cannot be read back here (a harness-clamped process tree answers 17, utility, even to a
// raw posix_spawn QoS attribute), so the pass-through is held by the sources and the run by behaviour.
let runnerSource = (try? String(contentsOfFile: "Tally/Core/CLIRunner.swift", encoding: .utf8)) ?? ""
let usageSource = (try? String(contentsOfFile: "Tally/Providers/Claude/ClaudeUsageCLI.swift", encoding: .utf8)) ?? ""
expect(runnerSource.contains("if let qualityOfService { process.qualityOfService = qualityOfService }")
       && usageSource.contains("qualityOfService: .userInitiated,\n            answerComplete:"),
       "the /usage read hands userInitiated to the Process it spawns")
expect(usageSource.contains("cpuMs=\\(cpu, privacy: .public)"), "the probe read line carries cpuMs")
let prioritised = await CLIRunner.run("/bin/sh", arguments: ["-c", "echo ok"], timeout: 10, qualityOfService: .userInitiated)
expect(prioritised?.exitCode == 0 && prioritised?.stdout == "ok\n", "a run with a quality of service still returns the child's output")
let busy = await CLIRunner.run("/bin/sh", arguments: ["-c", "i=0; while [ $i -lt 20000 ]; do i=$((i+1)); done; echo done"],
                               timeout: 30)
expect(busy?.cpuSeconds.map { $0 > 0 && $0 < 30 } == true, "a child's CPU time is reported (\(String(describing: busy?.cpuSeconds)))")
expect(abs(CLIRunner.seconds(ticks: 7_210_935, timebaseNumer: 125, timebaseDenom: 3) - 0.3005) < 0.0005
       && CLIRunner.seconds(ticks: 1_500_000_000, timebaseNumer: 1, timebaseDenom: 1) == 1.5
       && CLIRunner.seconds(ticks: 5, timebaseNumer: 1, timebaseDenom: 0) == 0,
       "rusage ticks are mach absolute time: 125/3 on Apple Silicon, not nanoseconds")
expect(CLIRunner.cpuSeconds(of: 999_999) == nil, "a pid the machine will not answer for has no CPU time (cpuMs=none)")

// MARK: An account with no plan (2026-12-14): `claude -p /usage` exits 0 and prints this single line,
// and the account's own config says billingType "none". The line is the real stdout, verbatim.
let noPlanLine = "You are currently using your subscription to power your Claude Code usage"
let noPlanBody = "printf '%s\\n' '\(noPlanLine)'"
expect(ClaudeUsageTextMapper.map(text: noPlanLine + "\n").isEmpty, "the real no-plan stdout carries zero quota windows")
func noPlanRead(_ name: String, billing: String?, isolated: String, legacy: String = "exit 1") async
    -> (noSubscription: Bool, runs: Int) {
    resetLog()
    try! routedStub(isolated: isolated, legacy: legacy)
    seedState(dir.appendingPathComponent(name).path)
    let result = await ClaudeUsageCLI.fetchUsage(configDir: dir.appendingPathComponent(name).path,
                                                 executable: stub.path, probeHomeRoot: probeRoot,
                                                 billingType: billing, now: t0)
    return (result.noSubscription, runs().count)
}
let noPlan = await noPlanRead(".claudeNP1", billing: "none", isolated: noPlanBody)
expect(noPlan.noSubscription && noPlan.runs == 1,
       "billingType none + clean exit 0 + zero windows is no subscription, settled by the isolated read alone (\(noPlan))")
let paying = await noPlanRead(".claudeNP2", billing: "stripe_subscription", isolated: noPlanBody)
expect(!paying.noSubscription && paying.runs == 2, "the same stdout on a paying account is today's path: the old read is asked too (\(paying))")
let unknownBilling = await noPlanRead(".claudeNP3", billing: nil, isolated: noPlanBody)
expect(!unknownBilling.noSubscription, "a billing type that could not be read never means no plan")
let withWindows = await noPlanRead(".claudeNP4", billing: "none", isolated: threeWindows)
expect(!withWindows.noSubscription && withWindows.runs == 1, "quota windows beat billingType none: the account reads normally")
let failing = await noPlanRead(".claudeNP5", billing: "none", isolated: noPlanBody + "\nexit 3")
expect(!failing.noSubscription, "a read that did not exit 0 is not an answer")
let viaLegacy = await noPlanRead(".claudeNP6", billing: "none", isolated: notLoggedIn, legacy: noPlanBody)
expect(viaLegacy.noSubscription && viaLegacy.runs == 2, "the old read can settle it too (\(viaLegacy))")
let afterLegacy = await noPlanRead(".claudeNP6", billing: "none", isolated: notLoggedIn, legacy: noPlanBody)
expect(afterLegacy.noSubscription && afterLegacy.runs == 2,
       "a no-plan answer teaches the route nothing: the next round still tries isolated then the old read (\(afterLegacy))")


// T16 (removed-account rows): a folder with no state file is not an account Tally may make one. The
// isolated read misses, and the old read, which would have Claude Code write `.claude.json` into the
// folder, is not run at all; the answer is a plain miss.
resetLog()
let t16 = dir.appendingPathComponent(".claudeT16").path
try FileManager.default.createDirectory(atPath: t16, withIntermediateDirectories: true)
try routedStub(isolated: notLoggedIn, legacy: threeWindows)
let t16Text = await ClaudeUsageCLI.fetchUsageText(configDir: t16, executable: stub.path, probeHomeRoot: probeRoot, now: t0)
expect(!metricIDs(t16Text).contains("session"), "a bare folder gets no old-read answer (\(t16Text ?? "nil"))")
expect(runs() == ["\(probeRoot.path)/claudeT16|\(t16)"], "only the isolated read ran (\(runs()))")
expect(!FileManager.default.fileExists(atPath: t16 + "/.claude.json"), "the read left no state file in the folder")

print("loginhealth: \(passed) passed")
