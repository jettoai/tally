import Foundation

// `tally session list` (SessionListCommand.swift): which rows the Swift side asks the send path's
// refusal for, and the argument gate. Order and formatting are the Rust crate's and are locked in
// rust/crates/session-send/tests/listing.rs. Pure: rosters are written by hand.

func runSessionListChecks() {
    let why = "codex-refusal-text"
    var asked: [String] = []
    let refusal: (String) -> String? = { pid in asked.append(pid); return why }
    let rows = sessionListRows([
        StatusReport.Session(pid: 11, supervisorPid: 10, directory: "/x/crm", state: "idle",
                             provider: "codex", address: "te", sendCapabilities: []),
        StatusReport.Session(pid: 21, supervisorPid: 20, directory: "/x/crm", state: "idle",
                             provider: "claude", address: "td", sendCapabilities: []),
        StatusReport.Session(supervisorPid: 30, directory: "/x/kooai", state: "sleeping",
                             provider: "codex", address: "tk", sendCapabilities: []),
        StatusReport.Session(pid: 41, supervisorPid: 40, directory: "/x/tally", worktree: "tally-line",
                             state: "idle", provider: "codex", address: "tg", sendCapabilities: ["type"]),
    ], refusal: refusal)
    check("session list: an awake Codex row with no way in carries the send path's refusal",
          rows[0].refusal == why && rows[0].sendCapabilities.isEmpty)
    check("session list: a Claude row is never given the Codex refusal", rows[1].refusal == nil)
    check("session list: a sleeping Codex row is not asked for a refusal", rows[2].refusal == nil)
    check("session list: a Codex row that can be typed into has no refusal", rows[3].refusal == nil)
    check("session list: the refusal is asked of exactly the one supervisor that needs it", asked == ["10"])
    check("session list: the roster facts cross unchanged",
          rows[3].candidate.address == "tg" && rows[3].candidate.supervisorPid == 40
              && rows[3].candidate.pid == 41 && rows[3].worktree == "tally-line"
              && rows[3].sendCapabilities == ["type"])
    let text = sessionListRender(rows: rows, selfSupervisorPid: 20, stateDir: "/nonexistent-tally-state", format: .text, census: nil)
    check("session list: the rendered table puts the caller first and notes the refusal",
          text.split(separator: "\n").dropFirst().first?.hasPrefix("you  crm/claude") == true
              && text.contains("note 1  crm/codex: \(why)"))
    check("session list: an unknown argument is a usage error", runSessionList(args: ["--bogus"]) == 2)
    check("session list: --json takes no value", runSessionList(args: ["--json", "x"]) == 2)
    check("session list: the namespace usage names the verb", sessionUsage.contains("usage: tally session list"))

    let ok: [([String], FfiListFormat, Bool)] = [([], .text, false), (["--json"], .json, false), (["--all"], .text, true),
                                                 (["--all", "--json"], .json, true), (["--json", "--all"], .json, true)]
    check("session list: --all and --json come in either order and each alone",
          ok.allSatisfy { args, format, all in sessionListArgs(args).map { $0.format == format && $0.all == all } == true })
    check("session list: a repeated or unknown argument is refused",
          [["--all", "--all"], ["--all", "x"], ["--json", "x"]].allSatisfy { sessionListArgs($0) == nil })
    check("session list: --all with an unknown argument is a usage error", runSessionList(args: ["--all", "--bogus"]) == 2)
    check("session list: the usage names --all", sessionListUsage.contains("[--all]") && tallyUsage.contains("tally session list [--all] [--json]"))

    // Supervisors for the census: the supervisor's identity is required, the child's is all or nothing.
    let gen: (Int32) -> Int64? = { $0 == 99 ? nil : Int64($0) * 1000 }
    let sups = sessionListSupervisors([
        StatusReport.Session(pid: 11, supervisorPid: 10, state: "idle", provider: "claude", address: nil, sendCapabilities: ["type"]),
        StatusReport.Session(supervisorPid: 30, state: "sleeping", provider: "codex", address: "tk", sendCapabilities: nil),
        StatusReport.Session(pid: 41, supervisorPid: 99, state: "idle", provider: "codex", address: "tg", sendCapabilities: []),
        StatusReport.Session(pid: 99, supervisorPid: 50, state: "idle", provider: "codex", address: "tm", sendCapabilities: []),
    ], generation: gen)
    check("session list: a supervisor whose start cannot be read is left out", sups.map(\.pid) == [10, 30, 50])
    check("session list: no address crosses as nil and the send ways as given",
          sups[0].address == nil && sups[0].sendCapabilities == ["type"] && sups[1].address == "tk" && sups[1].sendCapabilities.isEmpty)
    check("session list: a child crosses with its start, a sleeping row has neither, an unreadable child neither",
          sups[0].childPid == 11 && sups[0].childStartUs == 11_000 && sups[1].childPid == nil && sups[1].childStartUs == nil
              && sups[2].childPid == nil && sups[2].childStartUs == nil)

    let agent = FfiAgent(pid: 46278, processStartUs: 1_796_732_837_816_000, provider: "claude", kind: "interactive",
                         launcher: "external", launcherEvidence: "no_supervisor", parent: nil, address: nil,
                         directory: "/Users/u/.claude", cwdMismatch: false, terminal: "/dev/ttys007", terminalHost: "unknown",
                         state: "idle", stateSource: "claude_native", detailCode: nil, stale: false, background: false,
                         ruleId: nil, ruleVersion: nil, sendCapabilities: [], sendRefusal: "not_tally_held")
    let withCensus = sessionListRender(rows: rows, selfSupervisorPid: nil, stateDir: "/nonexistent-tally-state", format: .json,
                                       census: FfiCensus(agents: [agent], internal: []))
    let without = sessionListRender(rows: rows, selfSupervisorPid: nil, stateDir: "/nonexistent-tally-state", format: .json, census: nil)
    check("session list: a census adds the external array with the start in UTC",
          withCensus.contains("\"external\":[") && withCensus.contains("\"processStart\":\"2026-12-08T12:27:17Z\""))
    check("session list: no census, no external key", !without.contains("\"external\""))

    // JSON v1 only grew keys: the old ones keep their values, the new ones are null while nothing is published.
    let parsed = (try? JSONSerialization.jsonObject(with: Data(without.utf8))) as? [String: Any]
    let codex = (parsed?["windows"] as? [[String: Any]])?.first { $0["address"] as? String == "te" }
    check("session list --json: the old keys keep their values",
          codex?["provider"] as? String == "codex" && codex?["state"] as? String == "idle" && codex?["supervisorPid"] as? Int == 10)
    check("session list --json: parent and the background list are present and null with no state file",
          codex?.keys.contains("parent") == true && codex?["parent"] is NSNull
              && codex?["backgroundTasks"] is NSNull && codex?["backgroundTasksTotal"] is NSNull)
}
