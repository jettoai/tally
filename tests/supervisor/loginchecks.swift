import Foundation

func runLoginSignalChecks() {
    let error = #"{"type":"assistant","isSidechain":false,"isApiErrorMessage":true,"error":"authentication_failed","timestamp":"\#(stamp(60))","message":{"model":"<synthetic>","content":[{"type":"text","text":"Not logged in · Please run /login"}]}}"#
    var watcher = watcherAfterScanning([error])
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tally-login-state-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    var writer = SessionStateWriter()
    let tick = syncSessionState(&writer, pid: "9219", project: PickProject(name: "test", path: "/test"),
                                accountID: "claude:test", childPid: nil, model: nil,
                                supervisorVersion: "test", watcher: &watcher,
                                keyboardBurstAt: nil, dir: dir)
    check("authentication_failed blocks the live session without inventing a dialog",
          tick.state == .blocked && !tick.waitingOnPerson)
    let authDraft = sessionInputDraftGuard(dialog: tick.waitingOnPerson, suspected: true)
    check("an authentication failure still stashes the exposed composer draft",
          authDraft.touching && authDraft.stash)

    // The producer, tick and input guard must agree when a real dialog coexists with auth failure.
    writeUserNotice(UserNotice(message: "Allow this tool?", at: Date().addingTimeInterval(1),
                                type: "permission_prompt"), pid: "auth-permission", dir: dir)
    var permissionWriter = SessionStateWriter()
    let permissionTick = syncSessionState(&permissionWriter, pid: "auth-permission",
        project: PickProject(name: "test", path: "/test"), accountID: "claude:test",
        childPid: 70001, model: nil, supervisorVersion: "test", watcher: &watcher,
        keyboardBurstAt: nil, dir: dir,
        configHome: testRegistryHome("waiting", waitingFor: "permission prompt"))
    check("authentication failure does not erase a real permission dialog",
          watcher.loginRequiredAt != nil && permissionTick.state == .blocked && permissionTick.waitingOnPerson
            && !sessionInputDraftGuard(dialog: permissionTick.waitingOnPerson, suspected: true).stash)

    let question = #"{"type":"assistant","isSidechain":false,"timestamp":"\#(stamp(30))","message":{"model":"claude-opus-5","role":"assistant","content":[{"type":"tool_use","id":"login-question","name":"AskUserQuestion","input":{}}],"stop_reason":"tool_use"}}"#
    var asking = watcherAfterScanning([question])
    try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)],
                                           ofItemAtPath: asking.file!.path)
    var questionWriter = SessionStateWriter()
    let questionTick = syncSessionState(&questionWriter, pid: "auth-question",
        project: PickProject(name: "test", path: "/test"), accountID: "claude:test",
        childPid: nil, model: nil, supervisorVersion: "test", watcher: &asking,
        keyboardBurstAt: nil, dir: dir)
    check("an actual open question retains its dialog input guard",
          questionTick.state == .blocked && questionTick.waitingOnPerson
            && !sessionInputDraftGuard(dialog: questionTick.waitingOnPerson, suspected: true).stash)
    check("authentication_failed publishes the session login instruction",
          readSessionState(pid: "9219", dir: dir)?.reason == "Sign in again in this session (/login).")
    check("authentication_failed exposes its timestamp", watcher.loginRequiredAt == launch.addingTimeInterval(60))
    check("authentication_failed is not a cap", !watcher.sawCapHit() && watcher.capHitAt == nil)
    check("login state round-trips through the sidecar",
          readSessionState(pid: "9219", dir: dir)?.loginRequiredAt == watcher.loginRequiredAt)

    func event(_ fields: [String: Any], at offset: TimeInterval = 90) -> String {
        var object = fields
        object["timestamp"] = stamp(offset)
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
    let service: [String: Any] = ["type": "assistant", "isSidechain": false,
                                  "message": ["model": "claude-fable-5", "content": []]]
    let authFields = try! JSONSerialization.jsonObject(with: Data(error.utf8)) as! [String: Any]
    check("a real main-chain assistant response clears login",
          watcherAfterScanning([error, event(service)]).loginRequiredAt == nil)
    let rejected: [[String: Any]] = [
        ["type": "user", "message": ["content": "Not logged in · Please run /login"]],
        ["type": "user", "message": ["model": "claude-fable-5", "content": "quoted response"]],
        ["type": "assistant", "isSidechain": true, "message": ["model": "claude-fable-5"]],
        ["type": "assistant", "message": ["model": "<synthetic>"]],
        ["type": "assistant", "isApiErrorMessage": true, "message": ["model": "claude-fable-5"]],
        ["type": "assistant", "error": "server_error", "message": ["model": "claude-fable-5"]],
        ["type": "system", "subtype": "model_refusal_fallback", "message": ["model": "claude-fable-5"]],
        ["type": "assistant", "sessionId": "another-session", "message": ["model": "claude-fable-5"]],
        ["type": "user", "message": ["content": [["type": "tool_result", "content": "Login successful"]]]]
    ]
    for (index, fields) in rejected.enumerated() {
        check("non-service event \(index) preserves login failure",
              watcherAfterScanning([error, event(fields)]).loginRequiredAt != nil)
    }
    var auth = authFields
    let repeated = watcherAfterScanning([error, event(auth, at: 120)])
    check("repeated authentication errors preserve the unresolved episode timestamp",
          repeated.loginRequiredAt == launch.addingTimeInterval(60))
    check("lastFailedAt follows the newest failure while loginRequiredAt keeps the first",
          repeated.loginLastFailedAt == launch.addingTimeInterval(120))
    for (name, extra) in [("a sidechain", ["isSidechain": true]), ("another session's", ["sessionId": "another-session"])] as [(String, [String: Any])] {
        check("\(name) later authentication error does not advance lastFailedAt",
              watcherAfterScanning([error, event(authFields.merging(extra) { $1 }, at: 120)]).loginLastFailedAt == launch.addingTimeInterval(60))
    }
    check("a pre-launch authentication error does not advance lastFailedAt",
          watcherAfterScanning([error, event(authFields, at: -60)]).loginLastFailedAt == launch.addingTimeInterval(60))
    check("a real response clears lastFailedAt with the failure",
          watcherAfterScanning([error, event(service)]).loginLastFailedAt == nil)
    auth["isSidechain"] = true
    check("a sidechain authentication error does not block the session",
          watcherAfterScanning([event(auth)]).loginRequiredAt == nil)
    auth["isSidechain"] = false
    check("a pre-launch authentication error does not block the session",
          watcherAfterScanning([event(auth, at: -60)]).loginRequiredAt == nil)
    auth["sessionId"] = "another-session"
    check("another explicit session id cannot set login failure",
          watcherAfterScanning([event(auth)]).loginRequiredAt == nil)
    auth.removeValue(forKey: "sessionId")
    auth["error"] = "api_error"
    auth["message"] = ["model": "<synthetic>", "content": "API Error: 401 MCP unauthorized"]
    check("a generic 401 does not imply session login failure",
          watcherAfterScanning([event(auth)]).loginRequiredAt == nil)
    check("quoting the structured error in a user prompt does not set login failure",
          watcherAfterScanning([event(["type": "user", "message": ["content": error]])]).loginRequiredAt == nil)
    check("a historical assistant success cannot clear a live failure",
          watcherAfterScanning([error, event(service, at: -20)]).loginRequiredAt != nil)

    let command = event(["type": "user", "message": ["content":
        "<command-message>login</command-message><command-name>/login</command-name>"]])
    let success = event(["type": "user", "message": ["content":
        "<local-command-stdout>Login successful</local-command-stdout>"]], at: 100)
    check("unverified native login output does not clear the failure",
          watcherAfterScanning([error, command, success]).loginRequiredAt != nil)
    check("native login invocation alone does not clear the failure",
          watcherAfterScanning([error, command]).loginRequiredAt != nil)
    check("a success stdout without a login invocation cannot clear the failure",
          watcherAfterScanning([error, success]).loginRequiredAt != nil)

    let cap = #"{"isApiErrorMessage":true,"timestamp":"\#(stamp(30))","message":{"content":"You've hit your session limit"}}"#
    let capThenLogin = watcherAfterScanning([cap, error], witnessed: true)
    check("a cap earlier in the same chunk does not swallow the login error",
          capThenLogin.capHitAt != nil && capThenLogin.loginRequiredAt != nil)

    let chunkDir = dir.appendingPathComponent("chunks")
    try! FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
    let chunkFile = chunkDir.appendingPathComponent("chunks.jsonl")
    let bytes = Data(error.utf8)
    let cut = bytes.count / 2
    try! bytes.prefix(cut).write(to: chunkFile)
    var partial = TranscriptWatcher(projectDir: chunkDir, file: chunkFile, since: launch)
    check("partial JSON neither signals nor consumes the record", !partial.sawCapHit()
          && partial.loginRequiredAt == nil && partial.offset == 0)
    let handle = try! FileHandle(forWritingTo: chunkFile)
    try! handle.seekToEnd()
    try! handle.write(contentsOf: bytes.suffix(bytes.count - cut))
    check("the completed partial record reports login without a cap", !partial.sawCapHit()
          && partial.loginRequiredAt != nil)
    try! handle.write(contentsOf: Data(("\n" + event(service) + "\n").utf8))
    try! handle.close()
    _ = partial.sawCapHit()
    check("an appended service record clears the same watcher", partial.loginRequiredAt == nil)

    var moved = watcherAfterScanning([error])
    let other = moved.projectDir.appendingPathComponent("next.jsonl")
    try! "{}".write(to: other, atomically: true, encoding: .utf8)
    moved.moveTo(other, evidence: "fork")
    check("adopting another transcript drops the old login failure", moved.loginRequiredAt == nil)
    var truncated = watcherAfterScanning([error])
    try! "{}".write(to: truncated.file!, atomically: true, encoding: .utf8)
    _ = truncated.sawCapHit()
    check("a truncated transcript drops its previous login failure", truncated.loginRequiredAt == nil)
    var restarted = TranscriptWatcher(projectDir: watcher.projectDir, file: watcher.file,
                                       since: launch.addingTimeInterval(120))
    _ = restarted.sawCapHit()
    check("a relaunched child cannot inherit the earlier login failure", restarted.loginRequiredAt == nil)

    var notifications: [String] = []
    var notificationWriter = SessionStateWriter()
    func publish(_ at: Date?, now: Date) {
        notificationWriter.sync(.blocked, reason: "waiting", loginRequiredAt: at,
                                identity: SessionIdentity(accountID: "claude:test"),
                                pid: "notification", dir: dir, now: now,
                                notify: { notifications.append($0) })
    }
    publish(nil, now: launch)
    publish(launch, now: launch.addingTimeInterval(1))
    publish(launch, now: launch.addingTimeInterval(2))
    publish(nil, now: launch.addingTimeInterval(3))
    check("auth changes notify while the state stays blocked and identical ticks do not",
          notifications == ["notification", "notification", "notification"])
    check("auth changes preserve the blocked state's since",
          readSessionState(pid: "notification", dir: dir)?.since == launch)
    let older = #"{"state":"idle","since":"2026-08-13T10:00:00Z","updatedAt":"2026-08-13T10:00:00Z"}"#
    try! Data(older.utf8).write(to: dir.appendingPathComponent("older.state"))
    check("older records decode with no login signal", readSessionState(pid: "older", dir: dir) != nil
          && readSessionState(pid: "older", dir: dir)?.loginRequiredAt == nil
          && readSessionState(pid: "older", dir: dir)?.loginLastFailedAt == nil)

    // B-4530: failure, renewal, then the same session fails again. Real parser, real transcript file,
    // real sidecar; the app-side session is built from what the record says, as refreshSessions does.
    var renewWatcher = watcherAfterScanning([error])
    var renewWriter = SessionStateWriter()
    func renewTick() {
        _ = renewWatcher.sawCapHit()
        syncSessionState(&renewWriter, pid: "renewal", project: PickProject(name: "test", path: "/test"),
                         accountID: "claude:test", childPid: nil, model: nil, supervisorVersion: "test",
                         watcher: &renewWatcher, keyboardBurstAt: nil, dir: dir)
    }
    func appendToRenewTranscript(_ line: String) {
        let handle = try! FileHandle(forWritingTo: renewWatcher.file!)
        try! handle.seekToEnd()
        try! handle.write(contentsOf: Data(("\n" + line + "\n").utf8))
        try! handle.close()
    }
    func renewSession() -> LoginHealthSession? {
        guard let record = readSessionState(pid: "renewal", dir: dir), let at = record.loginRequiredAt else { return nil }
        return LoginHealthSession(id: "renewal", accountID: "claude:test", childPid: nil, directory: nil,
                                  failedAt: at, lastFailedAt: record.loginLastFailedAt)
    }
    var healthAlerts = LoginHealthAlerts()
    renewTick()
    let firstSession = renewSession()!
    check("the first failure raises one session alert",
          healthAlerts.advance(sessions: [firstSession]).count == 1)
    appendToRenewTranscript(event(authFields, at: 80))
    renewTick()
    healthAlerts.retire("claude:test", at: launch.addingTimeInterval(90))
    check("a failure repeated before the renewal stays retired",
          healthAlerts.isRetired(renewSession()!))
    check("retiring clears the old episode key so the next failure can alert",
          healthAlerts.advance(sessions: []).isEmpty)
    appendToRenewTranscript(event(authFields, at: 120))
    renewTick()
    let again = renewSession()!
    let retiredAt = healthAlerts.retiredAt["claude:test"]!
    print("login-renewal: isRetired=\(healthAlerts.isRetired(again)) retiredAt=+\(Int(retiredAt.timeIntervalSince(launch))) loginRequiredAt=+\(Int(again.failedAt.timeIntervalSince(launch))) lastFailedAt=\(again.lastFailedAt.map { "+\(Int($0.timeIntervalSince(launch)))" } ?? "nil")")
    check("a failure after the renewal in the same session is not retired",
          !healthAlerts.isRetired(again) && again.failedAt == launch.addingTimeInterval(60)
            && again.lastFailedAt == launch.addingTimeInterval(120) && again.episode == firstSession.episode)
    check("that failure raises exactly one new alert",
          healthAlerts.advance(sessions: [again]).count == 1)
    appendToRenewTranscript(event(authFields, at: 150))
    renewTick()
    check("further failures in the same episode raise no more alerts",
          healthAlerts.advance(sessions: [renewSession()!]).isEmpty)
    appendToRenewTranscript(event(service, at: 160))
    renewTick()
    check("a response after the failures leaves nothing for the app to show",
          renewSession() == nil && readSessionState(pid: "renewal", dir: dir)?.loginLastFailedAt == nil)

    // P2-1874: the same flow with no empty refresh between the renewal and the next failure.
    func episodeSession(lastFailed: TimeInterval) -> LoginHealthSession {
        LoginHealthSession(id: "direct", accountID: "claude:test", childPid: nil, directory: nil,
                           failedAt: launch.addingTimeInterval(60), lastFailedAt: launch.addingTimeInterval(lastFailed))
    }
    var direct = LoginHealthAlerts()
    check("direct: the first failure raises one alert",
          direct.advance(sessions: [episodeSession(lastFailed: 60)]).count == 1)
    direct.retire("claude:test", at: launch.addingTimeInterval(90), live: [episodeSession(lastFailed: 60)])
    check("direct: a new failure of the same episode alerts at the very next advance, exactly once",
          direct.advance(sessions: [episodeSession(lastFailed: 120)]).count == 1
            && direct.advance(sessions: [episodeSession(lastFailed: 130)]).isEmpty)
    var unretired = LoginHealthAlerts()
    _ = unretired.advance(sessions: [episodeSession(lastFailed: 120)])
    unretired.retire("claude:test", at: launch.addingTimeInterval(90), live: [episodeSession(lastFailed: 120)])
    check("direct: a failure newer than the renewal keeps its key and does not alert twice",
          unretired.advance(sessions: [episodeSession(lastFailed: 120)]).isEmpty)

    let healthStore = (try? String(contentsOfFile: "Tally/Stores/LoginHealthStore.swift", encoding: .utf8)) ?? ""
    check("direct: the store hands its live sessions to the renewal",
          healthStore.contains("alerts.retire(accountID, at: at, live: sessions)"))

    // A repeat failure moves lastFailedAt only; the app must hear about it at once.
    var repeatNotes: [String] = []
    var repeatWriter = SessionStateWriter()
    func publishFailure(_ lastAt: TimeInterval) {
        repeatWriter.sync(.blocked, reason: "waiting", loginRequiredAt: launch,
                          loginLastFailedAt: launch.addingTimeInterval(lastAt),
                          identity: SessionIdentity(accountID: "claude:test"), pid: "repeat", dir: dir,
                          notify: { repeatNotes.append($0) })
    }
    publishFailure(0)
    publishFailure(0)
    publishFailure(30)
    check("a repeated failure notifies the app and an identical tick does not", repeatNotes == ["repeat", "repeat"])
}

// B-4530: a renewed login closes the failure episode in the supervisor, for the session's own
// `/login` (its `auth_success` hook) and for Tally's renewal of the account.
func runLoginRenewalChecks() {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("tally-login-renewal-\(UUID().uuidString)")
    let accounts = dir.appendingPathComponent("accounts")
    defer { try? FileManager.default.removeItem(at: dir) }
    func failure(_ offset: TimeInterval) -> String {
        #"{"type":"assistant","isSidechain":false,"isApiErrorMessage":true,"error":"authentication_failed","timestamp":"\#(stamp(offset))","message":{"model":"<synthetic>","content":[{"type":"text","text":"Not logged in"}]}}"#
    }
    func tick(_ pid: String, _ watcher: inout TranscriptWatcher, account: String = "claude:renew") -> SessionTick {
        _ = watcher.sawCapHit()
        var writer = SessionStateWriter()
        return syncSessionState(&writer, pid: pid, project: PickProject(name: "test", path: "/test"),
                                accountID: account, childPid: nil, model: nil, supervisorVersion: "test",
                                watcher: &watcher, keyboardBurstAt: nil, dir: dir, loginRenewedRoot: accounts)
    }
    func reason(_ pid: String) -> String? { readSessionState(pid: pid, dir: dir)?.reason }
    let signIn = "Sign in again in this session (/login)."

    // (a) the stamp is later than the failure: the card is not blocked and no longer says sign in.
    var a = watcherAfterScanning([failure(60)])
    let blockedFirst = tick("rn-a", &a)
    check("before any renewal the failure blocks with the sign-in reason",
          blockedFirst.state == .blocked && reason("rn-a") == signIn)
    writeLoginRenewed(pid: "rn-a", at: launch.addingTimeInterval(70), dir: dir)
    let afterA = tick("rn-a", &a)
    check("a later session stamp clears the login mark, the state and the reason",
          a.loginRequiredAt == nil && afterA.state != .blocked && reason("rn-a") != signIn
            && readSessionState(pid: "rn-a", dir: dir)?.loginRequiredAt == nil)

    // (b) failure, renewal, failure again: the second failure is a new episode.
    var b = watcherAfterScanning([failure(60)])
    writeLoginRenewed(pid: "rn-b", at: launch.addingTimeInterval(70), dir: dir)
    _ = tick("rn-b", &b)
    let handle = try! FileHandle(forWritingTo: b.file!)
    try! handle.seekToEnd()
    try! handle.write(contentsOf: Data(("\n" + failure(100) + "\n").utf8))
    try! handle.close()
    let afterB = tick("rn-b", &b)
    check("a failure after the renewal opens a new episode from its own time",
          b.loginRequiredAt == launch.addingTimeInterval(100) && afterB.state == .blocked
            && readSessionState(pid: "rn-b", dir: dir)?.loginRequiredAt == launch.addingTimeInterval(100))
    // The same two failures read in one scan (a restarted supervisor) land on the same answer.
    var b2 = watcherAfterScanning([failure(60), failure(100)])
    writeLoginRenewed(pid: "rn-b2", at: launch.addingTimeInterval(70), dir: dir)
    check("…also when the renewal falls between two failures read in one scan",
          tick("rn-b2", &b2).state == .blocked && b2.loginRequiredAt == launch.addingTimeInterval(100))

    // (c) the boundary: strictly earlier does nothing, strictly later clears, equal still fails.
    func after(stamp at: TimeInterval, failures: [TimeInterval], pid: String) -> (SessionTick, TranscriptWatcher) {
        var watcher = watcherAfterScanning(failures.map(failure))
        writeLoginRenewed(pid: pid, at: launch.addingTimeInterval(at), dir: dir)
        let result = tick(pid, &watcher)
        return (result, watcher)
    }
    let c1 = after(stamp: 50, failures: [60], pid: "rn-c1")
    check("a stamp earlier than the failure leaves it blocked", c1.0.state == .blocked && c1.1.loginRequiredAt != nil)
    let c2 = after(stamp: 70, failures: [60], pid: "rn-c2")
    check("a stamp later than the failure clears it", c2.0.state != .blocked && c2.1.loginRequiredAt == nil)
    let c3 = after(stamp: 70, failures: [60, 80], pid: "rn-c3")
    check("a stamp inside one episode leaves the later failure standing",
          c3.0.state == .blocked && c3.1.loginLastFailedAt == launch.addingTimeInterval(80))
    let c4 = after(stamp: 60, failures: [60], pid: "rn-c4")
    check("a stamp in the same instant as the failure still counts as failing",
          c4.0.state == .blocked && c4.1.loginRequiredAt == launch.addingTimeInterval(60))

    // (d) the account stamp clears this account's sessions and nobody else's.
    writeAccountLoginRenewed(accountID: "claude:acct-a", at: launch.addingTimeInterval(70), root: accounts)
    var own = watcherAfterScanning([failure(60)])
    check("the account's own renewal clears its session",
          tick("rn-d1", &own, account: "claude:acct-a").state != .blocked && own.loginRequiredAt == nil)
    var foreign = watcherAfterScanning([failure(60)])
    check("another account's renewal does not clear it",
          tick("rn-d2", &foreign, account: "claude:acct-b").state == .blocked && foreign.loginRequiredAt != nil)
    check("accounts whose ids differ only by punctuation never share a stamp file",
          accountLoginRenewedFile("claude:.a", root: accounts) != accountLoginRenewedFile("claude_.a", root: accounts)
            && accountLoginRenewedFile("claude:.a", root: accounts) != accountLoginRenewedFile("claude:_a", root: accounts))
    check("an account stamp reads back to the instant it was written",
          readAccountLoginRenewed(accountID: "claude:acct-a", root: accounts) == launch.addingTimeInterval(70)
            && readAccountLoginRenewed(accountID: "claude:none", root: accounts) == nil)

    // (e) a restarted supervisor rescans the old failure from the start; the stamp file clears it again.
    let projectDir = a.projectDir
    var restarted = TranscriptWatcher(projectDir: projectDir, file: a.file, since: launch)
    let afterRestart = tick("rn-a", &restarted)
    check("a rebuilt watcher that rescans the failure is cleared by the stamp still on disk",
          afterRestart.state != .blocked && restarted.loginRequiredAt == nil)

    // (f) the hook: auth_success writes the stamp, and only for this session's own conversation.
    let conversation = "11111111-2222-3333-4444-555555555555"
    var context = SupervisedSession(accountID: "claude:renew", contextTokens: 1, updatedAt: launch)
    context.transcriptSessionID = conversation
    writeSessionContext(context, pid: "rn-f", dir: dir)
    let now = launch.addingTimeInterval(500)
    check("the hook answers 0 for auth_success",
          recordNotificationEvent(["notification_type": "auth_success", "session_id": conversation],
                                  supervisor: "rn-f", now: now, dir: dir) == 0)
    check("auth_success writes the login-renewed stamp and no wait notice",
          readLoginRenewed(pid: "rn-f", dir: dir) == now && readUserNotice(pid: "rn-f", dir: dir) == nil)
    context.transcriptSessionID = conversation
    writeSessionContext(context, pid: "rn-g", dir: dir)
    _ = recordNotificationEvent(["notification_type": "auth_success",
                                 "session_id": "99999999-2222-3333-4444-555555555555"],
                                supervisor: "rn-g", now: now, dir: dir)
    check("a nested session's auth_success writes nothing for its parent",
          readLoginRenewed(pid: "rn-g", dir: dir) == nil && readUserNotice(pid: "rn-g", dir: dir) == nil)
    _ = recordNotificationEvent(["notification_type": "permission_prompt", "message": "ok?"],
                                supervisor: "rn-h", now: now, dir: dir)
    check("a real wait still records its notice and no stamp",
          readUserNotice(pid: "rn-h", dir: dir)?.type == "permission_prompt"
            && readLoginRenewed(pid: "rn-h", dir: dir) == nil)
    _ = recordNotificationEvent(["notification_type": "agent_completed"], supervisor: "rn-i", now: now, dir: dir)
    check("other settled types still write nothing",
          readUserNotice(pid: "rn-i", dir: dir) == nil && readLoginRenewed(pid: "rn-i", dir: dir) == nil)

    // The existing guarantee stays: words in the transcript are not a renewal (loginchecks above).
}
