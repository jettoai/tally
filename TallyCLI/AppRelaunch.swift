import CryptoKit
import Darwin
import Foundation

// Opening the app again when a silent Sparkle update took it away and never brought it back.
//
// THE INCIDENT (2026-09-05 19:23, v0.71.0). Sparkle installed the update in the background, the app
// quit for the swap as it always does, and nothing started it again: the menu bar icon was simply
// gone, and the user's first sign of an update was its absence. Two other automatic updates the
// same day relaunched normally, so the app itself is not at fault and nothing it could do would
// help. The relaunch is decided inside Sparkle's installer, in
// `InstallerProgressAppController.m registerApplicationBundlePath:reply:`: the moment the progress
// agent registers, it asks `runningApplicationsWithBundleIdentifier:` whether the app is still
// there, and an empty answer is recorded as `targetDead = YES`. `AppInstaller.m` then finishes the
// install and returns without launching anything. The app is already on its way out at that point
// and never learns the verdict, and 2.9.5 and 2.9.6 carry the same code.
//
// SO THE SUPERVISOR WATCHES FROM OUTSIDE. Every `tally claude` session has one, each already
// re-reads its own bundle's Info.plist on every tick (`supervisorBuildVersion`), and SelfUpdate.swift
// already turns "the installed version is newer than the one I captured" into a decision. This adds
// one more reading over the same fact: the app was running before the bundle was swapped, the swap
// happened, and the app has stayed away since. That triple only occurs when a relaunch was owed and
// did not happen, which is why it needs no cooperation from Sparkle and no new signal from the app.
//
// "STAYED AWAY SINCE" IS JUDGED AFTER THE SWAP, NEVER AT IT. The install finished at .751 the day of
// the incident and the app died at .775, so for those 24 milliseconds the bundle already carried the
// new version while the app was still running, and this station's reading of the process table can
// be five seconds older again. A rule that asked "is the app gone at the tick where the version
// changed" would therefore answer "no" in the very case it was written for. What the swap does is
// ARM; the two things that can happen next are the app returning (Sparkle's own relaunch, so there
// is nothing to do) and the app never leaving for a whole minute (this update was not what would
// have taken it away, so a quit hours later is the user's own).
//
// AND THE SWAP ARMS THROUGH A SHORT MEMORY OF THE APP, not off the single reading before it. The
// 2026-09-22 report is NOT the evidence for that, and the sentence that used to claim it here was
// an inference nobody had measured. What the machine actually recorded that day: `/Applications`
// and Sparkle's `Installation/` directory carry the same mtime, 12:24:01, so the swap landed in the
// same second the app died rather than seconds before it; `loginwindow` logged appDeath for
// ai.jetto.tally at 12:24:01.606; Autoupdate (21396) and Updater (21398) both exited between .61
// and .63 without starting anything, which is the `targetDead` path this header opens with. The app
// was back at 12:24:04.587 (`open[38895]`, then Tally[38896] at .631, its status item at .913, and
// `ps -o lstart` on that pid agrees), so it was away 3.0 seconds, a fifth of the grace. That `open
// -g` was neither the user nor this station: a Claude session's install-verification script (`if !
// pgrep -x Tally; then open -g ...`) reached it first, and its own output still reads `12:24:04
// version=0.77.0 running=none`. So the answer this station owed that night, on the old code and on
// this one alike, is the same one: the app returned, disarm, no claim taken. It was not silent for
// want of a working arming; it was beaten to the open by three seconds, and to this day nothing it
// does has been verified against a real update.
//
// THE ARGUMENT FOR THE MEMORY IS THE GRID, THEN, AND NOT THAT NIGHT. The readings are on one: the
// process table is walked at most every `appRelaunchScanInterval` and the loop ticks every two
// seconds, so whether the reading the swap tick carries forward still says "alive" depends on
// nothing but WHEN THAT SUPERVISOR STARTED. Swept across one scan interval in quarter-second steps
// (apprelaunchchecks.swift, section 32), a third of the start phases read the app as already gone
// at the swap and armed nothing. Ten supervisors were resident on the 22nd, started at ten
// unrelated moments. So what the arming asks is how long the app has been KNOWN gone when the swap
// is noticed, and a run of absence no longer than the grid itself (`appRelaunchAbsenceMemory`)
// reads as "it was here when this started".
//
// WHAT THAT COSTS, and it is the only thing it costs: an app the user quit within those few seconds
// of a swap landing is opened once. The swap is normally performed BY the running app (Sparkle
// installs in-process), so the case needs somebody to drop a new build in by hand within seconds of
// quitting; the arming window above already accepts the mirror image of that cost for a whole
// minute on the other side.
//
// AND THE BUNDLE HAS TO BE RUNNABLE BEFORE ANY OF THIS IS ASKED. A swap in progress takes
// `Contents/MacOS/<name>` away for a moment, and opening the bundle then is opening a half-installed
// app. `selfUpdateBinary` (SelfUpdate.swift) spends the same filesystem check on the same fact for
// the same reason: a tick that finds nothing does nothing, and the next one asks again.
//
// EVERY DECISION LEAVES A LINE, in `~/.tally/logs/app-relaunch.log`. Three incidents were reported
// against this chain, and only the first two are this chain failing: the third is the same symptom
// with a different cause, an app that did come back (three seconds ahead of this station, and
// disarming was the right answer). Telling that third one apart cost hours, which is the whole
// reason for the file, because a station that decides nothing and a station that was never watching
// look identical from outside: silence.
// `warn` goes to a terminal that scrolls away, so the durable line is the one that answers it. A
// supervisor that starts watching says so once, and after that every arming, every disarming with
// the reason for it, every open and every claim lost to another supervisor is one line. What the
// file has to settle in thirty seconds is which of the four happened: no lines at all (nobody was
// watching), watching but never armed (the swap was not recognised), armed and disarmed (and the
// reason is on the line), or opened.
//
// WHICH APP COUNTS AS ALIVE is the bundle THIS supervisor lives inside, matched on the executable
// path a process actually runs (`Contents/MacOS/<name>`), not on a process name: a second copy
// elsewhere on the machine, or the separately named Debug build, must not stand in for the one that
// just vanished. Both ways the reading can be wrong are safe. A false "dead" (a path we compare
// literally, a process we may not inspect) costs one `open -g` against an app that is already
// running, which macOS answers by doing nothing. A false "alive" costs nothing at all: the station
// stays quiet and the user opens the app by hand, which is exactly today's behaviour.
//
// THAT PRICE IS PER OCCURRENCE, AND ONLY AN OCCASIONAL FALSE "DEAD" PAYS IT. A reading that is
// wrong the SAME way every time never costs an open at all: it costs the arming, because the app is
// then never known to have been there for a swap. It is the failure both shapes of this record have
// had. The reading this replaced (`seenAlive`, a boolean off the last sample) is false at every
// swap if the probe never sees the app, and the one here (`absentSince`) is older than
// `appRelaunchAbsenceMemory` at every swap for the same reason, so either way the station watches
// forever and arms never. Which is why the probe is asserted against a path a bundle declares
// rather than a name we assume, and why a station that is watching but has never armed is one of
// the four things the log has to be able to settle.
//
// ONE OPEN PER UPDATE, ACROSS EVERY SUPERVISOR ON THE MACHINE. Ten of them were resident on
// 2026-09-22, all watching the same bundle and all reaching the same conclusion within a few
// seconds of each other. The version being opened for is claimed as a filename under the supervisor
// state directory with `O_CREAT | O_EXCL`, so the create IS the decision and exactly one process
// wins it; the losers record the version as handled and stop asking.
//
// AN ARMED STATION HOLDS THE SUPERVISOR'S OWN SELF-UPDATE BACK, and without that the station would
// never fire at all on the night it matters. The same app update that swaps the bundle also makes
// every supervisor on the machine due for a self-update, which is an `execv` that keeps the pid and
// loses everything in memory - including this station's record that the app was alive a moment ago.
// An automatic update lands when the machine is idle, which is exactly when every session passes
// the self-update's idle gate, so all of them would replace themselves on the very tick that armed
// and none would still be watching fifteen seconds later. So `isArmed` is read at BOTH places this
// process can replace itself: the loop's standalone `selfUpdateDue`, and the fold that rides along
// on a restart something else is making (`selfUpdateFold`, SelfUpdate.swift).
//
// WHAT THE 75 SECONDS BOUNDS IS THIS HOLD, AND ONLY THIS HOLD, which the sentence that used to
// stand here got wrong: it read as though the upgrade happened on the next tick after the arming
// window and the grace, and it does not. Past the hold each path goes back to its OWN gates - the
// standalone one still wants a quiet session and a child past `selfUpdateMinUptime`, the fold still
// wants a relaunch to ride on - so the honest statement is that this station delays an upgrade by
// at most 75 seconds and decides nothing else about when it happens.
//
// THE FOLD HAD TO BE HELD BACK TOO, and covering only the standalone call would have left the most
// likely path open. `tally reload` is a request every supervisor on the machine answers in the same
// window, and asking for one is a normal thing to do right after an update: every session would
// then restart its child, fold the upgrade into that restart, and exec away its arming together.
// The cost of holding it is one extra visible restart for a session that happens to take a reload
// or a cap handoff inside those 75 seconds: it comes back on the build it already had, and takes
// the upgrade at the next idle tick instead.
//
// KNOWN BLIND SPOT, what is left of it. The supervisor PROCESS ending takes the arming with it,
// which no gate here can hold back: a crash, or the user closing the terminal. Accepted rather than
// carried across; `ResuperviseContract.swift` is the argv contract two different BUILDS have to
// agree on, and the recovery is one `open` of an app the user can also open themselves.

/// How long the app may stay away after the swap before this supervisor opens it. A normal Sparkle
/// relaunch has the app back within a second or two (measured on the two updates that worked the
/// same day), so this waits well past that: the cost of being early is a second app launch racing
/// Sparkle's own, and the cost of being late is fifteen quiet seconds nobody sees.
let appRelaunchGrace: TimeInterval = 15

/// How long after the swap the app may still be running before this station concludes the update
/// did not take it away. A Sparkle install sends the app its quit within a second of finishing, and
/// the incident's own timing had them 24 milliseconds apart, so an app still running a minute later
/// was never going anywhere: somebody dropped a new build over the top while the old code kept
/// running, and whenever they quit it after that is their business, not an owed relaunch.
//
// INSIDE the window there is no such judgement to make, and that is a cost taken knowingly: nothing
// here can tell an app Sparkle is about to quit from one the user quits themselves a few seconds
// after dropping a new build in. Somebody who does both within a minute has the app reopened once.
// The alternative is asking Sparkle, which is the thing that cannot be relied on here at all.
let appRelaunchArmWindow: TimeInterval = 60

/// The shortest gap between two walks of the process table. The poll tick is far faster than this
/// and a machine can carry a dozen of them, so the scan is throttled rather than run per tick; the
/// app's absence is a state that lasts, so a reading up to this old changes nothing.
let appRelaunchScanInterval: TimeInterval = 5

/// How long the app may ALREADY have been read as gone when a swap is noticed and still count as
/// having been there for it. The readings this rests on are a grid: one walk of the process table
/// every `appRelaunchScanInterval` at most, sampled by a loop that ticks every two seconds, so the
/// freshest thing a tick can know about the app is up to seven seconds old and the swap itself is
/// noticed up to two seconds after it lands. Seven seconds is that grid, and the header states both
/// what the number buys (the incident's own timeline arms from every start phase) and what it costs
/// (an app quit within seven seconds of somebody dropping a new build in is opened once).
let appRelaunchAbsenceMemory: TimeInterval = 7

/// One file per version some supervisor has already opened the app for, under a directory per app
/// bundle. A directory inside the supervisor state directory rather than beside its per-pid files:
/// the sweeps there read a filename as a pid (`supervisorStatePid`), and this is not one.
let appRelaunchClaimDir = supervisorStateDir.appendingPathComponent("app-relaunch")

/// What one tick sees: the version installed in this supervisor's bundle right now, whether the app
/// from that bundle is running, and when the reading was taken.
struct AppPresence: Equatable {
    var installedVersion: String?
    var appAlive: Bool
    var at: Date
}

/// The process table, asked at most every `appRelaunchScanInterval` and answered from the last walk
/// in between.
struct AppPresenceScan: Codable, Equatable {
    private var lastAt: Date?
    private var lastAlive = false

    mutating func alive(now: Date, interval: TimeInterval = appRelaunchScanInterval,
                        probe: () -> Bool) -> Bool {
        if let lastAt, now.timeIntervalSince(lastAt) < interval { return lastAlive }
        lastAt = now
        lastAlive = probe()
        return lastAlive
    }
}

/// Everything this station remembers between ticks. All of it in memory, for the reason the header
/// gives: nothing here outlives the process, and nothing here is worth an exec contract.
struct AppRelaunchState: Codable, Equatable {
    /// The most recent version observed, and when the app's current run of absence began (nil while
    /// it is running). The pair is what tells "the user quit the app and an update landed later"
    /// (nothing to do) from "the update took the app away" (the case this station exists for).
    ///
    /// A TIME RATHER THAN THE LAST READING'S BOOLEAN, which is the 2026-09-22 fix: the boolean was a
    /// single sample off a grid coarser than the gap it was being asked about, so it answered by
    /// start phase rather than by fact (header, `appRelaunchAbsenceMemory`).
    var seenVersion: String?
    var absentSince: Date?
    /// The version a swap moved to while the app was running, when that arming happened, and when
    /// the app was first seen missing under that version. Cleared the moment the app comes back,
    /// which is what a Sparkle relaunch that worked looks like from here.
    var pendingVersion: String?
    var armedAt: Date?
    var missingSince: Date?
    /// The versions this process has already settled: opened the app for, or lost the claim on.
    var openedVersions: Set<String> = []
    var scan = AppPresenceScan()
    /// What this station decided since the last tick drained it, on its way to the log. Held on the
    /// state rather than returned, so the decision stays the pure function every gate above is
    /// tested through and the writing stays with the caller that owns the filesystem.
    var events: [AppRelaunchEvent] = []

    /// Whether this station is waiting on an update right now: armed by a swap and not yet settled
    /// one way or the other. The poll loop reads it to hold its OWN self-update back, for the reason
    /// the header gives - that exec would take this record with it, on the one night it is needed.
    var isArmed: Bool { pendingVersion != nil }
}

/// Fold `observation` into `state` and answer with the version this supervisor should open the app
/// for, or nil to do nothing. Pure apart from `claim`, so every gate is testable without a bundle,
/// a process table, or a filesystem.
///
/// The order of the gates is the order of the facts they rest on: a version must be readable at all
/// (a dev or standalone build reports nil and is never in this game), the version must have moved
/// FORWARD (`isNewerBuild`, shared with the self-update so a downgrade or an unparseable version
/// reads the same way in both places), the app must have been running immediately before that move,
/// and it must still be missing once the grace has passed.
///
/// ARMING ON THE SWAP, NOT ON THE APP BEING GONE AT THAT INSTANT. The tick that notices the swap
/// very often still reads the app as alive: the installer finished 24 milliseconds before the app
/// died the day of the incident, and the reading itself can be `appRelaunchScanInterval` older than
/// that again. So the swap arms, and what happens afterwards decides. The app coming back after an
/// absence is Sparkle's own relaunch and disarms; the app never going away at all for
/// `appRelaunchArmWindow` means this update was not what would have taken it, which disarms too.
func appRelaunchDue(_ state: inout AppRelaunchState, observation: AppPresence,
                    grace: TimeInterval = appRelaunchGrace,
                    claim: (String) -> Bool) -> String? {
    guard let installed = observation.installedVersion else { return nil }
    let previousVersion = state.seenVersion
    defer {
        state.seenVersion = installed
        state.absentSince = observation.appAlive ? nil : (state.absentSince ?? observation.at)
    }
    if previousVersion == nil { state.events.append(.watching(installed)) }
    // "Here for the swap" spans the reading grid rather than the last sample off it: a run of
    // absence no longer than the grid is one this tick cannot tell from an app that was running.
    let hereForTheSwap = state.absentSince.map {
        observation.at.timeIntervalSince($0) < appRelaunchAbsenceMemory
    } ?? true
    if let previous = previousVersion, previous != installed,
       isNewerBuild(installed, than: previous), hereForTheSwap {
        state.pendingVersion = installed
        state.armedAt = observation.at
        state.missingSince = nil
        state.events.append(.armed(installed))
    }
    guard let pending = state.pendingVersion, pending == installed else { return nil }
    func disarm(_ reason: String? = nil) {
        if let reason { state.events.append(.disarmed(pending, reason: reason)) }
        state.pendingVersion = nil
        state.armedAt = nil
        state.missingSince = nil
    }
    if observation.appAlive {
        // The app was here a moment ago and is here now. Which of the two that means depends on
        // whether it has been away in between: if it has, Sparkle brought it back on its own, which
        // is what happens every other time. If it has not, the app simply has not gone yet - the
        // reading can be `appRelaunchScanInterval` old and the incident's app outlived its own
        // installer by 24 milliseconds - so keep waiting, up to the arming window.
        guard state.missingSince == nil else { disarm("app-returned"); return nil }
        guard let armedAt = state.armedAt,
              observation.at.timeIntervalSince(armedAt) < appRelaunchArmWindow else {
            disarm("app-never-left")
            return nil
        }
        return nil
    }
    guard let since = state.missingSince else {
        state.missingSince = observation.at
        return nil
    }
    guard observation.at.timeIntervalSince(since) >= grace,
          !state.openedVersions.contains(pending) else { return nil }
    // Settled either way: this supervisor opens the app, or another one already has.
    state.openedVersions.insert(pending)
    disarm()
    let won = claim(pending)
    state.events.append(won ? .opened(pending) : .claimLost(pending))
    return won ? pending : nil
}

/// A bundle's identity as a filename: the first 16 hex of the SHA-256 of its path, spelled the way
/// the Keychain service name spells the same idea (ClaudeKeychainService.swift), canonical mapping
/// included so a path arriving in either Unicode normalisation answers the same key.
///
/// A path rather than a bundle id on purpose: `bundledAppPaths` already distinguishes bundles by
/// their location, because two copies of Tally in two places are two apps to this station, and the
/// Debug build's own id would collide with nothing anyway. A digest rather than the path itself
/// because the path is not a filename, and `String.hash` because it is not stable across processes.
func appRelaunchBundleKey(_ bundle: String) -> String {
    let normalized = bundle.precomposedStringWithCanonicalMapping
    return SHA256.hash(data: Data(normalized.utf8)).prefix(appRelaunchBundleKeyBytes)
        .map { String(format: "%02x", $0) }.joined()
}

/// How many bytes of that digest the key is made of, printed `%02x` so the key is twice this many
/// characters. Named rather than inlined for the reason its neighbour in ClaudeKeychainService.swift
/// is: one constant is a question with one answer, two are two that agree until somebody edits one.
private let appRelaunchBundleKeyBytes = 8

/// Claim the one open this version of this bundle gets across every supervisor on the machine. True
/// means this process won it. `O_CREAT | O_EXCL` on a name every supervisor derives the same way, so
/// the create is the whole decision and there is nothing else to protect; a claim that cannot be
/// written loses, on the same terms as everything else here (not opening costs the user one manual
/// launch, opening nine times costs them nine).
///
/// KEYED BY BUNDLE AS WELL AS VERSION, because everything else about this station is. Two copies of
/// Tally in two places are two apps here - `bundledAppPaths` watches for the executable of the one
/// this supervisor lives in, not for a name - and they can carry the same version string. Sharing
/// one claim across them would let a supervisor of the installed app take the claim and leave a
/// supervisor of the other copy silent about an app that really did not come back.
///
/// The claims of other versions are removed once a newer one is taken: they are debris from updates
/// already dealt with, and leaving them would grow one file per release forever. Only this bundle's
/// own claims, for the same reason they are separate at all.
func claimAppRelaunch(_ version: String, bundle: String,
                      dir: URL = appRelaunchClaimDir) -> Bool {
    guard !version.isEmpty, !bundle.isEmpty,
          version.allSatisfy({ $0.isNumber || $0.isLetter || $0 == "." || $0 == "-" }),
          version != ".", version != ".." else { return false }
    let home = dir.appendingPathComponent(appRelaunchBundleKey(bundle))
    try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let fd = open(home.appendingPathComponent(version).path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
    guard fd >= 0 else { return false }
    close(fd)
    let stale = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
    for name in stale where name != version {
        try? FileManager.default.removeItem(at: home.appendingPathComponent(name))
    }
    return true
}

/// The app bundle this `tally` binary is embedded in: the bundle to open, and the executable a live
/// app process would be running. nil when the binary is not inside a bundle at all (a dev or
/// standalone build), which is the same answer `supervisorBuildVersion` gives about the same layout.
struct AppBundlePaths: Equatable {
    var bundle: String
    var executable: String
}

/// The CLI lives at `<App>.app/Contents/Helpers/tally` (the Swift CLI behind the Rust entry at
/// `<App>.app/Contents/Helpers/swift/tally`), so `cliBundleContents` is `Contents` and its parent
/// is the bundle. The path is resolved first for the reason `supervisorBuildVersion` resolves
/// it: the installed command is a symlink from /usr/local/bin and walking up from there lands
/// nowhere. The executable's NAME comes from the same Info.plist rather than from the bundle's
/// directory name, so the Debug build ("Tally Dev") is matched as itself and a bundle somebody
/// renamed on disk is still matched correctly.
func bundledAppPaths(_ executable: URL? = supervisorExecutable) -> AppBundlePaths? {
    guard let exe = executable?.resolvingSymlinksInPath() else { return nil }
    let contents = cliBundleContents(exe)
    guard contents.lastPathComponent == "Contents" else { return nil }
    let plistURL = contents.appendingPathComponent("Info.plist")
    guard let data = try? Data(contentsOf: plistURL),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
              as? [String: Any],
          let name = plist["CFBundleExecutable"] as? String, !name.isEmpty else { return nil }
    return AppBundlePaths(
        bundle: contents.deletingLastPathComponent().path,
        executable: contents.appendingPathComponent("MacOS").appendingPathComponent(name).path)
}

/// Whether any process on this machine is running the executable at `path`. One walk of the process
/// table with one `proc_pidpath` per pid, rather than a `pgrep` spawned on every tick of every
/// supervisor. How far the buffer may be read comes from `scannedPidCount` (ReloadRequest.swift),
/// which documents why the second `proc_listallpids` return must not be divided by the pid size.
/// Processes we cannot inspect simply drop out, which reads as "not this one" - the safe direction
/// (see the header: a false "dead" costs an `open` macOS ignores).
func appProcessAlive(_ path: String) -> Bool {
    let capacity = proc_listallpids(nil, 0)
    guard capacity > 0 else { return false }
    var pids = [pid_t](repeating: 0, count: Int(capacity))
    let returned = proc_listallpids(&pids, Int32(Int(capacity) * MemoryLayout<pid_t>.size))
    // PROC_PIDPATHINFO_MAXSIZE (4 * MAXPATHLEN) is not imported into Swift; use its literal value.
    var buffer = [CChar](repeating: 0, count: 4 * 1024)
    for pid in pids.prefix(scannedPidCount(returned, capacity: pids.count)) where pid > 0 {
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { continue }
        let running = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        if running == path { return true }
    }
    return false
}

/// Whether the app this CLI ships inside is running right now. A CLI outside a bundle answers
/// false, which keeps the old "is Tally.app running?" wording: the safe direction.
func bundledAppRunning() -> Bool {
    guard let paths = bundledAppPaths() else { return false }
    return appProcessAlive(paths.executable)
}

/// Start the app again, in the background: `-g` so a session the user is typing into does not have
/// the app steal the foreground, and the bundle path rather than the bundle id so the copy that is
/// opened is the one this supervisor lives in. Announced first, because an app appearing on its own
/// deserves the same one line an update restarting a session gets.
///
/// A failure is reported and dropped. There is no retry by design: the caller has already recorded
/// the version as settled, so a bundle that will not open is one line on the terminal rather than
/// one line every fifteen seconds for the rest of the session.
func openAppBundle(_ path: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = ["-g", path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        warn("could not open the app (\(error.localizedDescription))")
        return
    }
    process.waitUntilExit()
    if process.terminationStatus != 0 {
        warn("could not open the app (open exited \(process.terminationStatus))")
    }
}

/// One poll tick of this station: take the reading, ask the decision, and act on it. The whole
/// station is this one call so the supervisor loop keeps its headroom, and every input is injectable
/// so the tick can be driven from a harness.
///
/// The announcement is injectable for a reason of the harness's own: `warn` writes to the terminal
/// the assertions are printed on, and a line arriving mid-print splits one of them, which is the
/// same interleaving `run-supervisor-tests.sh` warns about where it counts them.
func applyAppRelaunch(_ state: inout AppRelaunchState, now: Date = Date(),
                      installed: String? = supervisorBuildVersion(),
                      bundle: AppBundlePaths? = bundledAppPaths(),
                      probe: (String) -> Bool = appProcessAlive,
                      runnable: (String) -> Bool = {
                          FileManager.default.isExecutableFile(atPath: $0)
                      },
                      claim: (String, String) -> Bool = { claimAppRelaunch($0, bundle: $1) },
                      announce: (String) -> Void = { warn($0) },
                      record: (AppRelaunchEvent, String) -> Void = {
                          appendAppRelaunchLine($0, bundle: $1)
                      },
                      launch: (String) -> Void = openAppBundle) {
    // A swap in progress takes the app's executable away for a moment, and this tick has nothing
    // true to say while it is gone: the version it would read is the same nil, and the bundle it
    // would open is half installed. The next tick asks again (SelfUpdate.swift, `selfUpdateBinary`).
    guard let bundle, runnable(bundle.executable) else { return }
    let alive = state.scan.alive(now: now) { probe(bundle.executable) }
    let seen = AppPresence(installedVersion: installed, appAlive: alive, at: now)
    let target = appRelaunchDue(&state, observation: seen, claim: { claim($0, bundle.bundle) })
    // Drained whatever the answer was: the decisions worth reading back are mostly the ones that
    // opened nothing.
    for event in state.events { record(event, bundle.bundle) }
    state.events.removeAll()
    guard let target else { return }
    announce("tally updated to \(target) but the app did not come back, opening it")
    launch(bundle.bundle)
}
