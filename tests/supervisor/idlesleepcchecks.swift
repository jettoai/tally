import Foundation

// Idle sleep, the status and addressing half (pack C): what `tally status --json` says about a
// sleeping window, what every verb that addresses a window says to one, and how the board counts
// them. The sleeping state is WRITTEN BY THE SUPERVISOR (pack B); everything here starts from a
// state record saying `sleeping` and asserts what the readers do with it, against the same
// fixture with the word changed back to `idle` so one field is the only difference.

func runIdleSleepCChecks() {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tally-idlesleep-\(UUID().uuidString)")
    let socketDir = "/tmp/tally-sleep-\(UUID().uuidString.prefix(8))"
    try? FileManager.default.createDirectory(atPath: socketDir, withIntermediateDirectories: true)
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    let slept = at.addingTimeInterval(-5 * 3_600)
    let transcript = "00000000-0000-0000-0000-0000000000a1"

    let childProcess = legacySupervisorFixture()
    defer { childProcess.terminate(); childProcess.waitUntilExit() }
    let child = childProcess.processIdentifier
    guard let childStamp = processStamp(child) else {
        check("the idle sleep fixture can read its live child's process stamp", false)
        return
    }
    let supervisor = String(getpid())
    markSupervisorLive(pid: supervisor, dir: dir)
    writeSessionContext(SupervisedSession(accountID: "claude:.claude", contextTokens: 90_000,
                                          updatedAt: at, transcriptSessionID: transcript),
                        pid: supervisor, dir: dir)
    writeSupervisorChild(child, pid: supervisor, dir: dir)
    writeSupervisorCwd("/x/repo", pid: supervisor, dir: dir)
    writeSupervisorAccount("claude:.claude", pid: supervisor, dir: dir)
    writeTranscriptIdentity(TranscriptIdentity(id: transcript, claudeCode: childStamp),
                            pid: supervisor, dir: dir)
    check("the fixture bound a real socket for the child", bindTestSocket(at: "\(socketDir)/\(child).sock"))
    func publish(_ state: SupervisedState, since: Date) {
        writeSessionState(SessionStateRecord(state: state.rawValue, since: since, updatedAt: at,
                                             accountID: "claude:.claude", directory: "/x/repo",
                                             project: "repo", childPid: Int(child)),
                          pid: supervisor, dir: dir)
    }
    func row() -> StatusReport.Session? {
        sessionReadings(dir: dir, socketDir: socketDir,
                        identity: { _ in (mainRepo: "/x/repo", checkout: "/x/repo") }).sessions.first
    }

    // MARK: the control, and the one word that changes

    publish(.idle, since: at)
    let awake = row()
    check("the control: an idle window publishes its child pid, socket and conversation",
          awake?.pid == Int(child) && awake?.messagingSocket == "\(socketDir)/\(child).sock"
              && awake?.transcriptSessionID == transcript && awake?.sleepingSince == nil
              && awake?.supportedActions?.contains("send") == true)
    publish(.sleeping, since: slept)
    let asleep = row()
    check("a sleeping window keeps its row and its supervisor identity",
          asleep != nil && asleep?.supervisorPid == Int(getpid()) && asleep?.directory == "/x/repo"
              && asleep?.accountID == "claude:.claude" && asleep?.supervised == true)
    check("…says sleeping, and since when it went to sleep rather than since its last poll",
          asleep?.state == "sleeping" && asleep?.sleepingSince == slept && asleep?.stateSince == slept)
    check("…and publishes no child pid even though the child file still names a live process",
          asleep?.pid == nil)
    check("…no socket even though a real one is still bound for that pid, and no conversation address",
          asleep?.messagingSocket == nil && asleep?.transcriptSessionID == nil)
    check("…and no action a caller could aim at it",
          asleep?.supportedActions == [])
    let encoded = asleep.flatMap { try? JSONEncoder().encode($0) }
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    check("the JSON carries no pid, messagingSocket or transcriptSessionID key, and does carry sleepingSince",
          encoded["pid"] == nil && encoded["messagingSocket"] == nil
              && encoded["transcriptSessionID"] == nil && encoded["sleepingSince"] != nil
              && encoded["state"] as? String == "sleeping" && encoded["supervisorPid"] != nil)
    publish(.idle, since: at)
    check("woken, the same window is addressable again",
          row()?.pid == Int(child) && row()?.messagingSocket != nil && row()?.sleepingSince == nil)

    // MARK: when the supervisor last replaced its child (`relaunchedAt`, jettoai/tally#13)

    func relaunchedKey(_ session: StatusReport.Session?) -> String? {
        // The encoder `tally status --json` uses (`encodeStatusReport`): dates as ISO 8601 text.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let object = session.flatMap { try? encoder.encode($0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        return object["relaunchedAt"] as? String
    }
    check("a window that never replaced its child has no relaunchedAt, and its JSON has no such key",
          row()?.relaunchedAt == nil && relaunchedKey(row()) == nil)
    let relaunchedAt = Date(timeIntervalSince1970: 1_800_000_000)
    writeSupervisorRelaunchedAt(relaunchedAt, pid: supervisor, dir: dir)
    check("after a relaunch the row carries when, and the JSON spells it as an ISO 8601 time",
          row()?.relaunchedAt == relaunchedAt && relaunchedKey(row()) == "2027-01-15T08:00:00Z")
    writeSupervisorRelaunchedAt(relaunchedAt.addingTimeInterval(60), pid: supervisor, dir: dir)
    check("a later relaunch replaces the time rather than keeping the first",
          row()?.relaunchedAt == relaunchedAt.addingTimeInterval(60))
    try? "not a time".write(to: supervisorRelaunchedFile(pid: supervisor, dir: dir), atomically: true, encoding: .utf8)
    check("a file that is not a time says nothing, and the rest of the row is unharmed",
          row()?.relaunchedAt == nil && row()?.pid == Int(child))
    try? FileManager.default.removeItem(at: supervisorRelaunchedFile(pid: supervisor, dir: dir))
    check("a session that died is swept with its relaunch time",
          supervisorStateSuffixes.contains(supervisorRelaunchedSuffix))

    // MARK: records written before this state existed

    let old = #"{"state":"idle","since":"2026-12-07T10:00:00Z","updatedAt":"2026-12-07T10:00:01Z"}"#
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    check("a record from before idle sleep still reads, as idle",
          (try? decoder.decode(SessionStateRecord.self, from: Data(old.utf8)))?.supervised == .idle)
    let future = #"{"state":"hibernating","since":"2026-12-07T10:00:00Z","updatedAt":"2026-12-07T10:00:01Z"}"#
    check("…and a state word this build does not know is still read as unknown",
          (try? decoder.decode(SessionStateRecord.self, from: Data(future.utf8)))?.supervised == .unknown)

    // MARK: every verb that addresses a window refuses a sleeping one

    let named = SessionSendIntent(text: "hi", session: supervisor)
    publish(.sleeping, since: slept)
    check("an addressed send to a sleeping window is refused with the contract's sentence",
          addressedSessionKey(named, marker: .trusted(nil), stateDir: dir)
              == .asleep("This window is asleep. Press Enter in it to resume."))
    check("…the pure check says the same, and says nothing for a window that is awake or unreadable",
          sleepingSessionRefusal(pid: supervisor, dir: dir) == sleepingWindowRefusal
              && sleepingSessionRefusal(pid: "999999", dir: dir) == nil)
    publish(.idle, since: at)
    check("the same address, awake, is the session",
          addressedSessionKey(named, marker: .trusted(nil), stateDir: dir) == .session(supervisor)
              && sleepingSessionRefusal(pid: supervisor, dir: dir) == nil)

    // MARK: --project, with a sleeping window beside a live one

    func candidate(_ pid: Int?, _ state: String, provider: String = "claude")
        -> SessionProjectCandidate {
        SessionProjectCandidate(pid: pid, directory: "/x/repo", provider: provider, state: state)
    }
    check("one sleeping window alone is asleep, not 'no pid published'",
          sessionProjectMatch([candidate(nil, "sleeping")], directory: "/x/repo", provider: nil)
              == .asleep([candidate(nil, "sleeping")]))
    check("…and its refusal is the contract's sentence",
          sessionProjectRefusal(.asleep([candidate(nil, "sleeping")]), directory: "/x/repo", provider: nil)?
              .hasPrefix(sleepingWindowRefusal) == true)
    check("a live window beside a sleeping one is the one that is addressed",
          sessionProjectMatch([candidate(nil, "sleeping"), candidate(4_100, "idle")],
                              directory: "/x/repo", provider: nil) == .one("4100"))
    check("two live windows beside a sleeping one are still ambiguous between the live two",
          sessionProjectMatch([candidate(nil, "sleeping"), candidate(4_100, "idle"), candidate(4_200, "working")],
                              directory: "/x/repo", provider: nil)
              == .ambiguous([candidate(4_100, "idle"), candidate(4_200, "working")]))
    check("a sleeping Claude does not make a Codex request ambiguous or asleep",
          sessionProjectMatch([candidate(nil, "sleeping"), candidate(4_300, "idle", provider: "codex")],
                              directory: "/x/repo", provider: "codex") == .one("4300"))

    // MARK: the board counts, over the 31 windows of the survey

    let table = (try? String(contentsOfFile: "rust/crates/claude-state/tests/fixtures/idle_sleep/truth_table.tsv",
                             encoding: .utf8)) ?? ""
    var survey: [[String]] = []
    for line in table.split(separator: "\n") where !line.hasPrefix("#") {
        let fields: [String] = line.split(separator: "\t").map { String($0) }
        if fields.count == 3, fields[2] == "sleep" || fields[2] == "stay" { survey.append(fields) }
    }
    let sleepers: Set<String> = Set(survey.filter { $0[2] == "sleep" }.map { $0[0] })
    check("the survey fixture is the 20 sleeping and 11 staying windows",
          survey.count == 31 && sleepers.count == 20)
    func windows(sleeping: Set<String>) -> [SessionRosterStore.SessionRow] {
        survey.map { fields in
            let state: SupervisedState = sleeping.contains(fields[0]) ? .sleeping : .idle
            return SessionRosterStore.SessionRow(
                id: fields[0],
                record: SessionStateRecord(state: state.rawValue, since: at, updatedAt: at),
                session: nil, cwd: "/x/\(fields[0])")
        }
    }
    MainActor.assumeIsolated {
        let before = SessionRosterStore(rows: windows(sleeping: []))
        check("before anything is written, all 31 are idle and none is counted asleep",
              before.idleCount == 31 && before.sleepingCount == 0)
        let after = SessionRosterStore(rows: windows(sleeping: sleepers))
        check("once the 20 are written sleeping, Sleeping is 20 and the 11 stay idle",
              after.sleepingCount == 20 && after.idleCount == 11)
        check("…Idle does not contain Sleeping, and the two never double count a window",
              after.sleepingCount + after.idleCount == 31
                  && after.workingCount == 0 && after.blockedCount == 0 && after.notReporting == 0)
        let twice = SessionRosterStore(rows: windows(sleeping: sleepers) + windows(sleeping: sleepers))
        check("a window listed twice by one scan is counted asleep once",
              twice.sleepingCount == 20)
        check("a sleeping window sorts after the idle ones and before the unknown ones",
              SessionRosterStore.sorted(windows(sleeping: sleepers)).map(\.state)
                  == Array(repeating: .idle, count: 11) + Array(repeating: .sleeping, count: 20))
    }
    try? FileManager.default.removeItem(at: dir)
    try? FileManager.default.removeItem(atPath: socketDir)
}
