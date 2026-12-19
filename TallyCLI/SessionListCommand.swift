import Foundation

// `tally session list [--all] [--json]`: gathers the roster `tally status --json` is folded from and hands it
// to the Rust crate (rust/crates/session-send/src/listing.rs), which orders, names and renders it.
// Nothing here sorts or formats: this file only moves facts across and prints the answer.

let sessionListUsage = """
usage: tally session list [--all] [--json]

Lists every window Tally supervises on this machine: its name (<checkout>/<provider>, with
#<address> while two windows share one), short address, state, the ways a send can reach it and
the selector to send with. Your own window comes first. A window that cannot be sent to now says
why in a note under the table. --all adds the coding agents Tally does not supervise (started
elsewhere, or by a command inside a Tally window); they are listed, not sendable. --json prints the
same as one JSON object (version 1).
"""

/// The roster as the list reads it. `refusal` is the send path's own reason (SessionMonitoring.swift),
/// asked only of an awake Codex window that offers no way in; a parameter so a check can supply it.
func sessionListRows(_ readings: [StatusReport.Session], dir: URL = supervisorStateDir,
                     refusal: (String) -> String? = { codexListRefusal(pid: $0, dir: supervisorStateDir) })
    -> [FfiListRow] {
    readings.map { r in
        let caps = r.sendCapabilities ?? []
        let why = r.provider == "codex" && caps.isEmpty && r.state != "sleeping"
            ? r.supervisorPid.flatMap { refusal(String($0)) } : nil
        return FfiListRow(candidate: sessionProjectCandidate(r, dir: dir).ffi, worktree: r.worktree, sendCapabilities: caps, refusal: why)
    }
}

/// The supervisors the census matches agents against: a row with no live supervisor has no identity to
/// compare, and a child is given only when both its pid and its start could be read.
func sessionListSupervisors(_ readings: [StatusReport.Session],
                            generation: (Int32) -> Int64? = SessionMonitoring.generation) -> [FfiCensusSupervisor] {
    readings.compactMap { r in
        guard let sup = r.supervisorPid, let start = generation(Int32(sup)) else { return nil }
        let child = r.pid.flatMap { pid in generation(Int32(pid)).map { (UInt32(pid), $0) } }
        return FfiCensusSupervisor(pid: UInt32(sup), startUs: start, address: r.address, childPid: child?.0,
                                   childStartUs: child?.1, sendCapabilities: r.sendCapabilities ?? [])
    }
}

func sessionListArgs(_ args: [String]) -> (format: FfiListFormat, all: Bool)? {
    guard Set(args).count == args.count, Set(args).isSubset(of: ["--json", "--all"]) else { return nil }
    return (args.contains("--json") ? .json : .text, args.contains("--all"))
}

/// The window `marker` names, a lookup only: whether the caller IS that window is `sessionSelf`.
func markedWindow(_ sessions: [StatusReport.Session], marker: String?) -> StatusReport.Session? {
    marker.flatMap { m in sessions.first { $0.supervisorPid.map(String.init) == m } }
}

/// The supervisor pid to mark as "you", or nil: the Rust crate decides from the process tree.
func sessionSelf(_ me: StatusReport.Session?, caller: pid_t, provider: String) -> UInt32? {
    sessionDirectSelf(callerPid: UInt32(caller), provider: provider, supervisorPid: me?.supervisorPid.map(UInt32.init),
                      childPid: me?.pid.map(UInt32.init), home: NSHomeDirectory())
}

/// `sessionSelf` for the window the live marker names: the caller's own window in `sessions`, or nil.
func liveSessionSelf(_ sessions: [StatusReport.Session]) -> UInt32? {
    let me = markedWindow(sessions, marker: liveSessionMarker())
    return sessionSelf(me, caller: getpid(), provider: me?.provider ?? "")
}

func sessionListText(format: FfiListFormat, all: Bool = false) -> String {
    let sessions = sessionReadings().sessions
    let census = all
        ? agentCensusRun(supervisors: sessionListSupervisors(sessions),
                         accountIds: loadSnapshot().0?.accounts.map(\.id) ?? [], home: NSHomeDirectory())
        : nil
    return sessionListRender(rows: sessionListRows(sessions), selfSupervisorPid: liveSessionSelf(sessions),
                             stateDir: supervisorStateDir.path, format: format, census: census)
}

func runSessionList(args: [String]) -> Int32 {
    guard let parsed = sessionListArgs(args) else {
        warn(sessionListUsage)
        return 2
    }
    let out = sessionListText(format: parsed.format, all: parsed.all)
    print(out, terminator: out.hasSuffix("\n") ? "" : "\n")
    return 0
}

let sessionMachineUsage = """
usage: tally session machine list --json
       tally session machine send --json            (one JSON request on stdin)
       tally session machine launch --json          (one JSON request on stdin)
       tally session machine attach --node <node-id> --address <address> --supervisor-pid <pid> --supervisor-start <start>
       tally session machine result --request <id> --json [--node <node-id>]

list prints this Mac's window roster for another Mac to read (version 1 of the machine protocol): the
protocol, the CLI version and build, this Mac user's node id (made on first use, then read back),
what the CLI serves, and every window `tally session list --json` shows, each with its supervisor
start time, binding id and what its supervisor serves.

send types one line into the window a request names (node id, address, supervisor pid and start,
binding id, request id, line). The request is recorded before anything is queued: the same request
sent again types nothing and answers what the first did; the same id for another line or window is
`request_conflict`. result reads that record back by request id for 24 hours. Both print one JSON
document with `requestId`, `written` (nothing, partial, whole or unknown) and `receipt`.

launch opens one supervised Claude window for a request (node id, request id, provider `claude`, an
absolute cwd inside a Git checkout) in a private tmux server, with no terminal needed: the window
outlives the connection that asked. It prints one JSON document with `state`: `started` (with the
window's address, supervisorPid, supervisorStart and bindingId), `pending` (the window has not published
its address yet; ask again with `result`), `not_started` (with `error.kind`) or `outcome_unknown`. The
same request sent again opens nothing and answers the first window with `duplicate: true`.

attach puts this terminal on one window, as `tally attach` does, once every value read off `list`
(node id, address, supervisor pid and supervisor start) still names one window of this Mac. Any of them
differing is a refusal that opens no screen: `node_mismatch` (exit 5), `window_not_found` (3),
`stale_target` (4), or `unsupported_host` (7) for a window in an ordinary terminal.
"""

/// `tally session machine <op>`: the operations another Mac asks of this one. Rust decides and renders
/// (rust/crates/session-send/src/machine.rs, machine_send.rs); this hands over what it read and prints
/// the answer.
func runSessionMachine(args: [String]) -> Int32 {
    switch args.first {
    case "list" where args == ["list", "--json"]:
        let sessions = sessionReadings().sessions
        return printMachineReply(ffiSessionMachine(op: .list(
            rows: sessionListRows(sessions), selfSupervisorPid: liveSessionSelf(sessions),
            stateDir: supervisorStateDir.path, counterDir: machineCounterDir,
            cliVersion: installedBuild().version, cliBuild: installedInfoPlist()?["CFBundleVersion"] as? String)))
    case "send" where args == ["send", "--json"]:
        return runSessionMachineSend()
    case "launch" where args == ["launch", "--json"]:
        return runSessionMachineLaunch()
    case "attach":
        return runSessionMachineAttach(Array(args.dropFirst()))
    case "result":
        guard let result = machineResultArguments(Array(args.dropFirst())) else {
            warn(sessionMachineUsage)
            return 2
        }
        return printMachineReply(ffiSessionMachine(op: .result(requestId: result.request, nodeId: result.node,
                                                               stateDir: supervisorStateDir.path,
                                                               counterDir: machineCounterDir)))
    default:
        warn(sessionMachineUsage)
        return 2
    }
}

private var machineCounterDir: String { sendAddressCounterDir(stateDir: supervisorStateDir).path }

private func printMachineReply(_ reply: FfiMachineReply) -> Int32 {
    if let error = reply.error {
        warn(error)
        return 1
    }
    print(reply.body)
    return 0
}

/// `--request <id> --json [--node <id>]` in any order, nothing else.
private func machineResultArguments(_ args: [String]) -> (request: String, node: String?)? {
    var request: String?, node: String?, json = false
    var rest = args[...]
    while let word = rest.popFirst() {
        switch word {
        case "--json" where !json: json = true
        case "--request" where request == nil: request = rest.popFirst()
        case "--node" where node == nil: node = rest.popFirst()
        default: return nil
        }
    }
    guard json, let request, !request.isEmpty, node?.isEmpty != true else { return nil }
    return (request, node)
}

/// `send --json`: Rust registers the request, this types the line through the exact send it hands back
/// (the same `--no-queue --composer-only` path `tally type` uses, pinned by Rust), and Rust stores and
/// prints what that send reported. Nothing here reads the document.
private func runSessionMachineSend() -> Int32 {
    let payload = String(decoding: FileHandle.standardInput.readData(ofLength: 65_536), as: UTF8.self)
    func call(_ delivered: String?) -> FfiMachineReply {
        ffiSessionMachine(op: .send(payload: payload, stateDir: supervisorStateDir.path, counterDir: machineCounterDir,
                                    maxLineBytes: UInt32(sessionInputMaxBytes), delivered: delivered))
    }
    var reply = call(nil)
    if let delivery = reply.deliver {
        var intent = SessionSendIntent(text: delivery.line, session: String(delivery.pin.supervisorPid),
                                       noQueue: true, composerOnly: true, json: true)
        intent.pin = SessionInputPin(delivery.pin)
        let sent = typedSendDocument(intent, target: nil, requiredProvider: delivery.pin.provider)
        reply = call(sent.document + "\n")
    }
    return printMachineReply(reply)
}

/// `launch --json`: Rust validates and registers the request, this runs the launch preflight in the
/// directory it names (the same one `--keep-running` asks, with the pane's own arguments), and Rust
/// plans, starts and waits for the window. Nothing here reads or builds the document.
private func runSessionMachineLaunch() -> Int32 {
    let payload = String(decoding: FileHandle.standardInput.readData(ofLength: 65_536), as: UTF8.self)
    guard let executable = windowHostExecutable() else { return 1 }
    let begin = ffiSessionMachine(op: .launchBegin(payload: payload, stateDir: supervisorStateDir.path,
                                                   counterDir: machineCounterDir))
    guard let cwd = begin.preflightCwd else { return printMachineReply(begin) }
    // The preflight reads the project's policy from the process cwd: a cwd it cannot enter is a refusal.
    let refusal = FileManager.default.changeCurrentDirectoryPath(cwd)
        ? keepRunningPreflight(inner: ["claude", "--new"])?.text
        : "This Mac could not enter the project folder, so nothing was started."
    return printMachineReply(ffiSessionMachine(op: .launchRun(
        payload: payload, stateDir: supervisorStateDir.path, counterDir: machineCounterDir,
        home: FileManager.default.homeDirectoryForCurrentUser.path, exe: executable, refusal: refusal)))
}

/// The four `--flag value` pairs of `attach`, each exactly once and nothing else.
func machineAttachArguments(_ args: [String]) -> (node: String, address: String, pid: UInt32, start: String)? {
    var seen: [String: String] = [:]
    var rest = args[...]
    while let flag = rest.popFirst() {
        guard ["--node", "--address", "--supervisor-pid", "--supervisor-start"].contains(flag), seen[flag] == nil,
              let value = rest.popFirst(), !value.isEmpty else { return nil }
        seen[flag] = value
    }
    guard let node = seen["--node"], let address = seen["--address"], sendAddressValid(text: address),
          let pid = seen["--supervisor-pid"].flatMap({ UInt32($0) }), let start = seen["--supervisor-start"] else { return nil }
    return (node, address, pid, start)
}

/// `attach`: Rust says whether the four values still name one window (`ffiMachineAttachPick`); the rest is
/// `tally attach` itself (`attachWindow`), so the host guards are the ones a local attach meets.
func runSessionMachineAttach(_ args: [String], sessions: () -> [SessionProjectCandidate] = liveSessionProjectCandidates,
                             environment: [String: String] = ProcessInfo.processInfo.environment,
                             dir: URL = supervisorStateDir, exec: ([String]) -> Int32 = { execArgv($0) },
                             herdrViewer: (String, UInt32, String, String?) -> FfiViewerEnd = terminalHostAttachHerdrCore) -> Int32 {
    guard let want = machineAttachArguments(args) else {
        warn(sessionMachineUsage)
        return 2
    }
    let pick = ffiMachineAttachPick(candidates: sessions().map(\.ffi), counterDir: sendAddressCounterDir(stateDir: dir).path,
                                    nodeId: want.node, address: want.address, supervisorPid: want.pid,
                                    supervisorStart: want.start)
    if pick.kind != nil {
        warn(pick.message)
        return pick.exitCode
    }
    return attachWindow(address: want.address, supervisor: pick.supervisorPid, start: pick.supervisorStart,
                        environment: environment, dir: dir, exec: exec, herdrViewer: herdrViewer)
}
