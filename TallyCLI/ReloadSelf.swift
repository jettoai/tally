import Foundation

// Explicit external controls share the same window resolver and identity pin as session send.
struct ExternalControlTarget {
    let key: String
    let pin: SessionInputPin
}

func externalControlTarget(session: String?, project: String?,
                           candidates: () -> [SessionProjectCandidate] = liveSessionProjectCandidates,
                           dir: URL = supervisorStateDir) -> Result<ExternalControlTarget, ExternalControlError> {
    guard (session == nil) != (project == nil) else {
        return .failure(ExternalControlError("Specify exactly one of --session or --project."))
    }
    var intent = SessionSendIntent(text: "", session: session, project: project)
    if let session, pid_t(session) == nil {
        intent.session = nil
        intent.target = session
    }
    let rows = candidates()
    let resolved: SessionTargetResolution
    if intent.project != nil || intent.target != nil {
        resolved = resolveSessionTarget(intent, sessions: rows, dir: dir)
    } else {
        resolved = resolveSessionWindow(intent, marker: .trusted(nil), sessions: rows, dir: dir)
    }
    switch resolved {
    case .refused(let refusal): return .failure(ExternalControlError(refusal.message))
    case .addressed(let addressed, _):
        guard let key = addressed.session, let pin = addressed.pin else {
            return .failure(ExternalControlError("The session cannot be safely identified."))
        }
        if let why = exactPinStale(pin, dir: dir) { return .failure(ExternalControlError(why)) }
        return .success(ExternalControlTarget(key: key, pin: pin))
    }
}

struct ExternalControlError: Error { let message: String; init(_ message: String) { self.message = message } }

func externalControlReceipt(state: String, message: String, requestID: String,
                            pin: SessionInputPin?) -> [String: Any] {
    var receipt: [String: Any] = ["requestId": requestID, "result": state,
                                  "reason": message, "confirmed": false, "session": NSNull()]
    if let pin {
        let session: [String: Any] = ["address": pin.address, "provider": pin.provider,
                                      "supervisorPid": pin.supervisorPid, "childPid": pin.childPid as Any]
        receipt["session"] = session
    }
    return receipt
}

func printExternalControl(state: String, message: String, json: Bool, requestID: String,
                          pin: SessionInputPin? = nil) {
    if json {
        let object = externalControlReceipt(state: state, message: message, requestID: requestID, pin: pin)
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
           let line = String(data: data, encoding: .utf8) { print(line) }
    } else if state == "refused" { warn(message) } else { print(message) }
}

func runTargetedReload(session: String?, project: String?, immediate: Bool, json: Bool) -> Int32 {
    let id = UUID().uuidString
    func refuse(_ message: String) -> Int32 {
        printExternalControl(state: "refused", message: message, json: json, requestID: id); return 1
    }
    let target: ExternalControlTarget
    switch externalControlTarget(session: session, project: project) {
    case .success(let found): target = found
    case .failure(let error): return refuse(error.message)
    }
    if SessionMonitoring.isMarked(pid: target.key, dir: supervisorStateDir) {
        return refuse("Targeted reload supports supervised Claude sessions only.")
    }
    if let why = sleepingSessionRefusal(pid: target.key) ?? sessionControlRefusal(pid: target.key, dir: supervisorStateDir) {
        return refuse(why)
    }
    let installed = installedBuild()
    if requestHonourability(supervisorVersion: readSessionState(pid: target.key)?.supervisorVersion,
                            installedVersion: installed.version, floor: installed.floor) == .tooOld {
        return refuse("The target supervisor is too old to read a targeted reload.")
    }
    if let why = exactPinStale(target.pin) { return refuse(why) }
    do { try writeReloadRequest(immediate: immediate, to: reloadSelfFile(sessionKey: target.key)) }
    catch { return refuse("Cannot queue reload: \(error.localizedDescription)") }
    printExternalControl(state: "queued", message: "Reload queued; completion is unconfirmed.",
                         json: json, requestID: target.pin.requestId, pin: target.pin)
    return 0
}

// `tally reload --self`: restart ONLY the session this command runs in, on the same model and the
// same account, once the current turn ends. The fleet-wide `tally reload` (Reload.swift) is one
// file every supervisor reads; this is the same request, in the same format, addressed to one
// supervisor the way `tally model` addresses one (ModelRequest.swift): a file per supervisor pid.
//
// NOTHING ABOUT THE DECISION IS NEW. The supervisor folds this file and the fleet-wide one into the
// one request a tick acts on (`effectiveReloadRequest`), and `applyReloadRequest` decides about
// that exactly as it always has: the same served stamp, the same fold into a relaunch already
// planned, the same stand-down restore, and the same "reload" tag that the restart wake and the cap
// carry read. What this file adds is the address and two rules about the fold.

/// One request file per supervised session, named for the supervisor pid that reads it. A directory
/// of its own rather than a line in the fleet-wide file: that file holds one stamp for every
/// session, so a stamp addressed to one session there would restart all of them.
let reloadSelfDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/reload-self")

func reloadSelfFile(sessionKey: String, dir: URL = reloadSelfDir) -> URL {
    dir.appendingPathComponent(sessionKey)
}

/// The one request a tick acts on, folded from the fleet-wide file and this session's own.
struct EffectiveReload: Equatable {
    /// What `applyReloadRequest` is handed: nil only when neither file exists.
    let request: ReloadRequest?
    /// This session's own request is among the pending ones.
    let ownPending: Bool

    /// Whether the restart may carry the session to another account. Never while this session's
    /// own request is pending: `--self` promises the same account, and a restart that moved would
    /// be tagged a rebalance, which the restart wake and the cap carry read as something else.
    func carryable(_ base: Bool) -> Bool { base && !ownPending }
}

/// Pure. Both stamps are seconds and share ONE served stamp (`reloadEpoch`, Supervisor.swift), so a
/// restart for either satisfies every request older than it: the child that comes back already runs
/// whatever configuration the older request was about.
///
/// Nothing pending: whichever file exists is handed back unchanged, so the decision reads it as
/// already served and clears the badge, exactly as it did with one file. Something pending: the
/// newest stamp, the short bar if any pending request asked for it (the own request always does),
/// and `ownPending` when this session's own request is one of them.
func effectiveReloadRequest(fleet: ReloadRequest?, own: ReloadRequest?,
                            served: Int) -> EffectiveReload {
    let pending = [fleet, own].compactMap { $0 }.filter { $0.epoch > served }
    guard let newest = pending.map(\.epoch).max() else {
        return EffectiveReload(request: fleet ?? own, ownPending: false)
    }
    return EffectiveReload(
        request: ReloadRequest(epoch: newest, immediate: pending.contains { $0.immediate }),
        ownPending: own.map { $0.epoch > served } ?? false)
}

// MARK: - CLI

/// What asking for it came to: one sentence that stands alone, and anything worth adding to it.
struct ReloadSelfAttempt: Equatable {
    let queued: Bool
    let message: String
    var notes: [String] = []

    var exitCode: Int32 { queued ? 0 : 1 }

    static func refusal(_ message: String) -> ReloadSelfAttempt {
        ReloadSelfAttempt(queued: false, message: message)
    }
}

/// Find this session, check that its supervisor can read the request, and write it. Everything the
/// command does except print, with every reading of the live machine injectable for the tests.
///
/// ONLY THE SESSION MARKER ADDRESSES IT, unlike `tally model`, which falls back to the one supervisor
/// in the working directory. "--self" means the session this command runs in; a shell outside every
/// session that happens to sit in a project directory would otherwise restart a session it is not
/// part of.
func attemptReloadSelf(marker: String? = liveSessionMarker(),
                       stateDir: URL = supervisorStateDir,
                       dir: URL = reloadSelfDir,
                       honourability: (String) -> RequestHonourability = {
                           liveRequestHonourability(marker: $0)
                       },
                       now: Date = Date()) -> ReloadSelfAttempt {
    guard let sessionKey = marker else {
        return .refusal("this is not running inside a supervised session, so there is no session "
            + "here to restart: it was launched bare, with --no-handoff, or with an --account pin. "
            + "Nothing was queued. `tally reload` restarts every supervised session instead.")
    }
    if let refusal = sessionControlRefusal(pid: sessionKey, dir: stateDir) {
        return .refusal(refusal)
    }
    let honour = honourability(sessionKey)
    if honour == .tooOld {
        return .refusal("this session's supervisor predates `tally reload --self` and would never "
            + "read the request, so nothing was queued. Restart this session once (exit, then "
            + "launch again with `tally claude`) and it works from then on.")
    }
    sweepDeadSessionRequests(dir: dir)
    let file = reloadSelfFile(sessionKey: sessionKey, dir: dir)
    do {
        // Always the short bar, the 5s quiet gap `tally model` waits for, so the restart lands as
        // soon as the turn that ran this has ended.
        try writeReloadRequest(now, immediate: true, to: file)
    } catch {
        return .refusal("cannot write \(file.path): \(error.localizedDescription)")
    }
    var attempt = ReloadSelfAttempt(
        queued: true,
        message: "this session restarts once the current turn ends and it has been quiet for 5s: "
            + "same conversation, same model, same account. Other sessions are left alone")
    if honour == .afterSelfUpdate {
        attempt.notes.append("this session runs a supervisor from another build: it replaces "
            + "itself with the installed one at its next idle moment, and that replacement is "
            + "the restart")
    }
    return attempt
}

/// `tally reload --self [--now]`. `--now` is accepted and changes nothing: this request always uses
/// the short bar.
func runReloadSelf(args: [String]) -> Int32 {
    if let stray = args.first(where: { $0 != "--self" && $0 != "--now" }) {
        warn("unknown argument \(stray) - usage: tally reload [--now] | tally reload --self")
        return 2
    }
    let attempt = attemptReloadSelf()
    if attempt.queued { print(attempt.message) } else { warn(attempt.message) }
    for note in attempt.notes { warn(note) }
    return attempt.exitCode
}

func runExternalSwitch(args: [String]) -> Int32? {
    let oldCodexRoute: Bool = {
        guard !args.contains("--project"), !args.contains("--json"),
              let index = args.firstIndex(of: "--session"), index + 1 < args.count else { return false }
        switch namedSession(args[index + 1]) {
        case .session(let key), .monitoringOnly(let key):
            return SessionMonitoring.isMarked(pid: key, dir: supervisorStateDir)
        case .notRunning, .notSupervised: return false
        }
    }()
    if !oldCodexRoute && (args.contains("--project") || args.contains("--json") || args.contains("--session")) {
        var session: String?, project: String?, json = false, rest: [String] = []
        var remaining = ArraySlice(args)
        var valid = true
        while let arg = remaining.popFirst() {
            switch arg {
            case "--session" where session == nil:
                if let value = remaining.popFirst(), !value.hasPrefix("-"), !value.isEmpty { session = value }
                else { valid = false }
            case "--project" where project == nil:
                if let value = remaining.popFirst(), !value.hasPrefix("-"), !value.isEmpty { project = value }
                else { valid = false }
            case "--json" where !json: json = true
            case "--session", "--project", "--json": valid = false
            default: rest.append(arg)
            }
        }
        let id = UUID().uuidString
        func refuse(_ message: String) -> Int32 {
            printExternalControl(state: "refused", message: message, json: args.contains("--json"), requestID: id); return 1
        }
        guard valid, let intent = switchIntent(rest) else { return refuse("Invalid account arguments.") }
        if case .handoff = intent { return refuse("External account control requires a name or --auto.") }
        let target: ExternalControlTarget
        switch externalControlTarget(session: session, project: project) {
        case .success(let found): target = found
        case .failure(let error): return refuse(error.message)
        }
        guard let cwd = readSupervisorCwd(pid: target.key) else {
            return refuse("The target session has no verified working directory.")
        }
        if let why = exactPinStale(target.pin) { return refuse(why) }
        let codex = SessionMonitoring.isMarked(pid: target.key, dir: supervisorStateDir)
        let installed = installedBuild()
        if !codex && requestHonourability(supervisorVersion: readSessionState(pid: target.key)?.supervisorVersion,
                                         installedVersion: installed.version, floor: installed.floor) == .tooOld {
            return refuse("The target supervisor is too old to read an account request.")
        }
        let attempt = attemptSwitch(intent, cwd: cwd, marker: .trusted(nil), surface: .shell,
                                    reserveGate: true, sessionPID: codex ? target.key : nil,
                                    externalClaude: codex ? nil : target,
                                    here: { _ in [target.key] })
        let state = attempt.result == .refused ? "refused" : (attempt.result == .alreadyThere ? "unchanged" : "queued")
        printExternalControl(state: state, message: attempt.message, json: json,
                             requestID: target.pin.requestId, pin: target.pin)
        for note in attempt.notes { warn(note) }
        return attempt.exitCode
    }
    return nil
}

func runExternalReload(args: [String]) -> Int32 {
    do {
        var session: String?, project: String?, immediate = false, json = false
        var remaining = ArraySlice(args)
        while let arg = remaining.popFirst() {
            switch arg {
            case "--session" where session == nil:
                guard let value = remaining.popFirst(), !value.hasPrefix("-"), !value.isEmpty else {
                    printExternalControl(state: "refused", message: "--session requires a value.", json: args.contains("--json"), requestID: UUID().uuidString)
                    return 2
                }
                session = value
            case "--project" where project == nil:
                guard let value = remaining.popFirst(), !value.hasPrefix("-"), !value.isEmpty else {
                    printExternalControl(state: "refused", message: "--project requires a value.", json: args.contains("--json"), requestID: UUID().uuidString)
                    return 2
                }
                project = value
            case "--now" where !immediate: immediate = true
            case "--json" where !json: json = true
            default:
                printExternalControl(state: "refused", message: "Invalid reload arguments.", json: args.contains("--json"), requestID: UUID().uuidString)
                return 2
            }
        }
        return runTargetedReload(session: session, project: project, immediate: immediate, json: json)
    }
}
