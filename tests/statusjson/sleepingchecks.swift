import Foundation

// A sleeping window in `tally status --json` (idle sleep): the row stays, with its supervisor
// identity and the word `sleeping`, and carries nothing that would point at the Claude Code that was
// ended. Asserted on the encoded JSON, which is what a script reads.
func sleepingStatusChecks() {
    let since = Date(timeIntervalSince1970: 1_800_000_000)
    let live = StatusReport.Session(
        accountID: "claude:.claude", pid: 4_100, supervisorPid: 4_000, directory: "/x/repo",
        messagingSocket: "/tmp/s/4100.sock", transcriptSessionID: "00000000-0000-0000-0000-0000000000a1",
        state: "idle", stateSince: since, provider: "claude",
        supportedActions: ["account", "model", "send", "clear", "reload"], supervised: true,
        address: "t7", sendCapabilities: ["type", "native_message"])
    let asleep = StatusReport.Session(
        accountID: "claude:.claude", supervisorPid: 4_200, directory: "/x/repo-cart",
        state: "sleeping", stateSince: since, sleepingSince: since, provider: "claude",
        supportedActions: [], supervised: true, address: "t8", sendCapabilities: [])
    let json = parse(encodeStatusReport(statusReport(snapshot, policies: [:], sessions: [live, asleep], now: now)))
    let rows = json["sessions"] as? [[String: Any]] ?? []
    check("sleeping: the sleeping window is listed beside the live one, not dropped",
          rows.count == 2 && rows.contains { $0["supervisorPid"] as? Int == 4_200 })
    let sleeper = rows.first { $0["supervisorPid"] as? Int == 4_200 } ?? [:]
    check("sleeping: it says sleeping, and since when",
          sleeper["state"] as? String == "sleeping"
              && sleeper["sleepingSince"] as? String == "2027-01-15T08:00:00Z")
    check("sleeping: it has no child pid, socket or conversation address",
          sleeper["pid"] == nil && sleeper["messagingSocket"] == nil
              && sleeper["transcriptSessionID"] == nil)
    check("sleeping: it offers no action, and keeps its supervisor identity and project",
          (sleeper["supportedActions"] as? [String])?.isEmpty == true
              && sleeper["supervisorPid"] as? Int == 4_200 && sleeper["directory"] as? String == "/x/repo-cart")
    check("sleeping: it keeps its short address and lists no way to send",
          sleeper["address"] as? String == "t8" && (sleeper["sendCapabilities"] as? [String])?.isEmpty == true)
    let other = rows.first { $0["supervisorPid"] as? Int == 4_000 } ?? [:]
    check("address: the live window lists its address and the ways a send reaches it",
          other["address"] as? String == "t7"
              && other["sendCapabilities"] as? [String] == ["type", "native_message"])
    check("sleeping: the live window beside it is unchanged, and has no sleepingSince",
          other["pid"] as? Int == 4_100 && other["messagingSocket"] as? String == "/tmp/s/4100.sock"
              && other["sleepingSince"] == nil && other["state"] as? String == "idle")
    // Where the window's terminal is held (a --keep-running window outlives its terminal).
    let kept = StatusReport.Session(
        accountID: "claude:.claude", supervisorPid: 4_300, state: "idle", provider: "claude", supervised: true,
        address: "t9", terminalHost: "tally_tmux", capabilities: .init(attach: true))
    let plain = StatusReport.Session(
        accountID: "claude:.claude", supervisorPid: 4_400, state: "idle", provider: "claude", supervised: true,
        address: "t10", terminalHost: "tty", capabilities: .init(attach: false))
    let held = (parse(encodeStatusReport(statusReport(snapshot, policies: [:], sessions: [kept, plain, live], now: now)))["sessions"]
        as? [[String: Any]]) ?? []
    let keptRow = held.first { $0["supervisorPid"] as? Int == 4_300 } ?? [:]
    let plainRow = held.first { $0["supervisorPid"] as? Int == 4_400 } ?? [:]
    let unreadRow = held.first { $0["supervisorPid"] as? Int == 4_000 } ?? [:]
    check("terminalHost: a kept-running window says tally_tmux and that attach works",
          keptRow["terminalHost"] as? String == "tally_tmux"
              && (keptRow["capabilities"] as? [String: Any])?["attach"] as? Bool == true)
    check("terminalHost: an ordinary terminal says tty and that attach does not; a row that never read it has neither key",
          plainRow["terminalHost"] as? String == "tty"
              && (plainRow["capabilities"] as? [String: Any])?["attach"] as? Bool == false
              && unreadRow["terminalHost"] == nil && unreadRow["capabilities"] == nil)

    // Hosts and state observation are ADDED to a row; every key a row had keeps its name and value.
    let mine = StatusReport.Session(
        accountID: "claude:.claude", pid: 4_500, supervisorPid: 4_500, state: "idle", provider: "claude",
        supervised: true, address: "t11", terminalHost: "tmux", capabilities: .init(attach: true, readScreen: false),
        stateObservation: .init(source: "claude_native", stale: false, detailCode: "idleReady"))
    let codex = StatusReport.Session(
        accountID: "codex:work", pid: 4_600, supervisorPid: 4_600, state: "working", provider: "codex",
        supervised: true, address: "t12", terminalHost: "herdr_core", capabilities: .init(attach: false),
        stateObservation: .init(source: "codex_native", stale: false))
    let silent = StatusReport.Session(
        accountID: "claude:.claude", supervisorPid: 4_700, provider: "claude", supervised: true, address: "t13",
        terminalHost: "tty", capabilities: .init(attach: false),
        stateObservation: .init(source: "none", stale: true))
    let observed = (parse(encodeStatusReport(statusReport(snapshot, policies: [:], sessions: [mine, codex, silent], now: now)))["sessions"]
        as? [[String: Any]]) ?? []
    func observedRow(_ pid: Int) -> [String: Any] { observed.first { $0["supervisorPid"] as? Int == pid } ?? [:] }
    let oldKeys: Set<String> = ["accountID", "supervisorPid", "provider", "supervised", "address", "terminalHost", "capabilities"]
    check("status rows: Claude and Codex rows keep every key they had and gain only stateObservation",
          Set(observedRow(4_500).keys) == oldKeys.union(["pid", "state", "stateObservation"])
              && Set(observedRow(4_600).keys) == oldKeys.union(["pid", "state", "stateObservation"])
              && Set(observedRow(4_700).keys) == oldKeys.union(["stateObservation"])
              && observedRow(4_500)["address"] as? String == "t11" && observedRow(4_500)["state"] as? String == "idle")
    let capabilityKeys: Set<String> = ["attach", "read_screen", "read_history", "wait_text", "native_state", "screen_state"]
    check("status rows: capabilities lists attach, the three screen readers and the two state sources, snake_case",
          [4_500, 4_600, 4_700].allSatisfy { Set((observedRow($0)["capabilities"] as? [String: Any] ?? [:]).keys) == capabilityKeys }
              && (observedRow(4_500)["capabilities"] as? [String: Any])?["read_screen"] as? Bool == false
              && (observedRow(4_500)["capabilities"] as? [String: Any])?["attach"] as? Bool == true)
    func observation(_ pid: Int) -> [String: Any] { observedRow(pid)["stateObservation"] as? [String: Any] ?? [:] }
    let joined = [(true, false), (true, true), (false, false), (false, true)].map {
        StatusReport.Session.StateObservation(recorded: $0.0, codex: $0.1, detailCode: nil)
    }
    check("the join names claude_native, codex_native, and none for a window with no state record in either provider",
          joined.map(\.source) == ["claude_native", "codex_native", "none", "none"]
              && joined.map(\.stale) == [false, false, true, true])
    check("stateObservation names its source, and a row with no state record is stale",
          observation(4_500)["source"] as? String == "claude_native" && observation(4_500)["stale"] as? Bool == false
              && observation(4_500)["detailCode"] as? String == "idleReady"
              && observation(4_600)["source"] as? String == "codex_native" && observation(4_600)["detailCode"] == nil
              && observation(4_700)["source"] as? String == "none" && observation(4_700)["stale"] as? Bool == true
              && observation(4_500)["observedAt"] == nil)
    let withReason = StatusReport.Session.StateObservation(recorded: true, codex: false, detailCode: "permission",
                                                           reasonCode: "registry_permission_confirmed")
    let noReason = [StatusReport.Session.StateObservation(recorded: true, codex: true, detailCode: nil),
                    StatusReport.Session.StateObservation(recorded: false, codex: false, detailCode: nil)]
    check("stateObservation carries the judge's reasonCode; a record or row without one reads evidence_unavailable",
          withReason.reasonCode == "registry_permission_confirmed"
              && noReason.map(\.reasonCode) == ["evidence_unavailable", "evidence_unavailable"]
              && observation(4_500)["reasonCode"] as? String == "evidence_unavailable"
              && observation(4_700)["reasonCode"] as? String == "evidence_unavailable")
}
