import Foundation

// THE WINDOW'S SEND ADDRESS, from the supervisor's side and the roster's: publishing it each tick
// and reading it back. The Rust crate (rust/crates/session-send) allocates, stores and validates it;
// this file only hands it what the supervisor sees. Kept apart from SessionSendBridge.swift (the
// resolution every send verb shares) because the supervisor and the status report need these three
// functions and nothing of that file's CLI weight.
//
// WHAT AN ADDRESS IS. Each supervised window (Claude or Codex) gets a short address such as `t7`
// from one counter, published by its supervisor in `<pid>.send-address-v1.json` beside its other
// state. It survives a self-update, an account handoff and an Enter after sleep, and a window that
// is closed, a reused pid or a reboot gets a new one. `tally status --json` lists it as
// `sessions[].address`, and `--target <address>` on every send verb names exactly that window.

/// The sidecar a supervisor publishes beside its other state: `<pid>` plus this.
let sendAddressSidecarSuffix = ".send-address-v1.json"

/// Where the one counter both providers draw from lives: `~/.tally/session-send` for the real state
/// directory (`~/.tally/supervisor-state`), and beside whatever directory a test stands in for it.
func sendAddressCounterDir(stateDir: URL) -> URL {
    stateDir.deletingLastPathComponent().appendingPathComponent("session-send")
}

/// An address and the binding it was published with (which changes when the window's child or
/// conversation does).
struct SendAddressBinding: Equatable {
    var address: String
    var bindingID: String
}

extension SendAddressBinding {
    init(_ published: FfiSendAddress) {
        self.init(address: published.address, bindingID: published.bindingId)
    }
}

/// The supervisor's kernel start time in the text the sidecar compares, so a reused pid is a
/// different window.
func sendAddressStart(_ pid: pid_t) -> String? {
    processIdentity(pid).map { String($0.startedAt) }
}

/// Keep this supervisor's sidecar in step with what it sees. Cheap to call every tick: the crate
/// writes only when something changed. Best-effort, because a window without an address is a window
/// that can still be reached the old way.
@discardableResult
func publishSendAddress(pid: String, provider: String, checkout: String?, phase: String,
                        childPid: Int?, conversationID: String?, addressConversationID: String? = nil, addressOnly: Bool = false,
                        accountID: String? = nil,
                        dir: URL = supervisorStateDir,
                        start: (pid_t) -> String? = sendAddressStart,
                        tty: () -> String? = supervisorTTY) -> SendAddressBinding? {
    guard let supervisor = pid_t(pid), let supervisorStart = start(supervisor) else { return nil }
    let child = childPid.flatMap { pid_t(exactly: $0) }
    let reading = FfiSendReading(
        supervisorPid: UInt32(supervisor), supervisorStart: supervisorStart, provider: provider,
        checkout: checkout, phase: phase, childPid: child.map { UInt32($0) },
        childStart: child.flatMap { start($0) }, conversationId: addressOnly ? addressConversationID : addressConversationID ?? conversationID)
    let published = sendAddressPublish(stateDir: dir.path, counterDir: sendAddressCounterDir(stateDir: dir).path,
                                       reading: reading)
    if published != nil { publishTerminalHost(supervisor: supervisor, start: supervisorStart, dir: dir, tty: tty()) }
    // A kept Claude window leaves what `tally attach --recover` needs; Rust decides whether this one
    // is eligible and writes only on a change.
    _ = terminalHostRecoveryRecordIfEligible(
        recoveryDir: recoveryDir(stateDir: dir).path, stateDir: dir.path, provider: provider,
        address: published?.address, account: accountID, conversation: conversationID,
        supervisorPid: UInt32(supervisor), supervisorStart: supervisorStart, childPid: reading.childPid,
        childStart: reading.childStart)
    // The provider this supervisor spawned, for the lock of the conversation it holds: a launcher that
    // dies after the spawn is not retried until that provider is gone (resume_claim.rs).
    if published != nil, let conversationID, let childPid = reading.childPid, let childStart = reading.childStart {
        terminalHostClaimNoteChild(claimsDir: claimsDir(stateDir: dir).path, provider: provider,
                                   conversation: conversationID, pid: UInt32(supervisor), start: supervisorStart,
                                   childPid: childPid, childStart: childStart)
    }
    // A herdr Core pane remembers which conversation it runs, so a reboot gives it back that one
    // (restore_store.rs); Rust writes only on a change and only for a pane bound to this supervisor.
    if published != nil, let conversationID {
        _ = terminalHostRestoreRecord(
            restoreDir: restoreDir(stateDir: dir).path, stateDir: dir.path, provider: provider,
            conversation: conversationID, account: accountID ?? "", supervisorPid: UInt32(supervisor),
            supervisorStart: supervisorStart)
    }
    return published.map(SendAddressBinding.init)
}

/// Where each herdr Core pane's conversation record lives: beside the state directory, outside what
/// the sweep of a dead pid's files deletes.
func restoreDir(stateDir: URL) -> URL {
    stateDir.deletingLastPathComponent().appendingPathComponent("restore")
}

/// Where a kept window's recovery record lives: beside the state directory, outside what the sweep of
/// a dead pid's files deletes.
func recoveryDir(stateDir: URL) -> URL {
    stateDir.deletingLastPathComponent().appendingPathComponent("recovery")
}

/// This window ended on its own (not because its terminal host died): nothing is left to reopen.
func retireRecoveryRecord(pid: String, dir: URL = supervisorStateDir) {
    guard let address = readSendAddress(pid: pid, dir: dir)?.address else { return }
    terminalHostRecoveryRetire(recoveryDir: recoveryDir(stateDir: dir).path, address: address)
}

/// The child ended and the supervisor was not signalled (so not a host going away at a shutdown or
/// restart, which is the very case a pane's record is kept for): the pane has nothing to come back to.
func retireRestoreRecord(pid: String, dir: URL = supervisorStateDir) {
    guard let supervisor = pid_t(pid), let start = sendAddressStart(supervisor) else { return }
    terminalHostRestoreRetire(restoreDir: restoreDir(stateDir: dir).path, stateDir: dir.path,
                              supervisorPid: UInt32(supervisor), supervisorStart: start)
}

/// A window ended: which of its two records go is Rust's call (`retire_on_end`, signal 0 = none).
func retireRecordsOnEnd(pid: String, signal: Int32, reopen: Bool) {
    let retire = terminalHostRetireOnEnd(signal: signal, reopen: reopen)
    if retire.recovery { retireRecoveryRecord(pid: pid) }
    if retire.restore { retireRestoreRecord(pid: pid) }
}

/// Where the one-writer locks of conversations live: beside the state directory.
func claimsDir(stateDir: URL) -> URL {
    stateDir.deletingLastPathComponent().appendingPathComponent("claims")
}

/// The conversation the herdr Core pane this process runs in gets back (restore_store.rs), found by
/// the pane's own key off the core's socket within a bound. Rust's answer comes back whole: `unbound`
/// when it is no such pane or has nothing recorded (the only kind the directory's pointer may fill in),
/// `declined` for a record that cannot be shown to be this pane's (resumes nothing, says why), `held`
/// for a conversation a live window writes (starts nothing).
/// nil when this is not a herdr Core pane. `live` is what the caller read; `handoff` and `args` are
/// what Rust's resume rule reads: whether this launch writes the pane's conversation and whether the
/// one-writer lock follows, which names or joins a live holder itself.
func paneChoice(cwd: String, resumable: [String], live: Set<String>, handoff: Bool, args: [String], dir: URL = supervisorStateDir,
                env: [String: String] = ProcessInfo.processInfo.environment,
                tty: () -> String? = supervisorTTY) -> FfiPaneStart? {
    guard let terminal = env["HC_TERMINAL_ID"], let socket = env["HC_TERMINAL_SOCKET"], let tty = tty() else { return nil }
    let start = terminalHostPaneStart(restoreDir: restoreDir(stateDir: dir).path, stateDir: dir.path, terminal: terminal,
                                      socket: socket, pid: UInt32(getpid()), tty: tty, cwd: cwd, resumable: resumable,
                                      live: Array(live), handoff: handoff, args: args)
    if start.kind == "declined" { warn(start.reason) }
    return start
}

/// Where each `--keep-running` window's private tmux socket lives: `~/.tally/hosts`, beside the
/// state directory the way the address counter is.
func terminalHostsDir(stateDir: URL) -> URL {
    stateDir.deletingLastPathComponent().appendingPathComponent("hosts")
}

/// The terminal device this process runs on, which a tmux pane must have for its `$TMUX` to count.
func supervisorTTY() -> String? {
    ttyname(STDIN_FILENO).map { String(cString: $0) }
}

/// Record which terminal this supervisor runs in (TerminalHostCommand.swift): the binding `tally
/// attach` verifies for a tmux pane, or the native identity of a herdr one. Cheap when there is
/// nothing new to record, and nothing is run but one tmux query. Best-effort, like the address it
/// sits beside.
private func publishTerminalHost(supervisor: pid_t, start: String, dir: URL, tty: String?) {
    func env(_ key: String) -> String? { getenv(key).map { String(cString: $0) } }
    _ = terminalHostPublish(
        stateDir: dir.path, hostsDir: terminalHostsDir(stateDir: dir).path,
        supervisorPid: UInt32(supervisor), supervisorStart: start,
        env: FfiHostEnv(tmux: env("TMUX"), tmuxPane: env("TMUX_PANE"), hcTerminalId: env("HC_TERMINAL_ID"),
                        hcTerminalSocket: env("HC_TERMINAL_SOCKET"), herdrEnv: env("HERDR_ENV"),
                        herdrSocketPath: env("HERDR_SOCKET_PATH"), herdrPaneId: env("HERDR_PANE_ID"),
                        herdrWorkspaceId: env("HERDR_WORKSPACE_ID"), supervisorTty: tty))
}

/// What `tally status --json` lists as `sessions[].terminalHost` and `capabilities`. The host is one
/// of our tmux servers (`tally_tmux`), the user's own tmux (`tmux`), herdr (`herdr_core`,
/// `herdr_tui`), an ordinary terminal (`tty`), or `unknown` when it could not be identified or the
/// supervisor's own start time cannot be read. `attach` is true only for a tmux
/// pane whose socket is still there, or a herdr Core terminal bound to this window whose core socket is.
func readTerminalHost(pid: String, dir: URL = supervisorStateDir,
                      start: (pid_t) -> String? = sendAddressStart) -> FfiHostDescription {
    guard let supervisor = pid_t(pid), let supervisorStart = start(supervisor) else {
        return FfiHostDescription(host: "unknown", attach: false, readScreen: false, nativeState: false,
                                  screenState: false)
    }
    return terminalHostDescribe(stateDir: dir.path, supervisorPid: UInt32(supervisor),
                                supervisorStart: supervisorStart)
}

/// The address a running supervisor published, nil when there is none (or it is a leftover from a
/// process that has since been replaced).
func readSendAddress(pid: String, dir: URL = supervisorStateDir,
                     start: (pid_t) -> String? = sendAddressStart) -> SendAddressBinding? {
    guard let supervisor = pid_t(pid), let supervisorStart = start(supervisor) else { return nil }
    return sendAddressRead(stateDir: dir.path, supervisorPid: UInt32(supervisor),
                           supervisorStart: supervisorStart).map(SendAddressBinding.init)
}

extension ProcessStamp {
    var ffi: FfiProcessStamp { FfiProcessStamp(pid: UInt32(clamping: pid), startedAt: startedAt) }
}

extension TranscriptIdentity {
    var ffi: FfiReportedConversation { FfiReportedConversation(id: id, claudeCode: claudeCode.ffi) }
}

/// The conversation a Claude window can be reached natively in, or nil (the Rust crate decides, from the
/// socket, the account sidecar, the child's own status-line report and the usage reading when there is one).
func claudeRouteConversation(socket: Bool, account: String?, context: SupervisedSession?,
                             reported: TranscriptIdentity?, child: ProcessStamp?) -> String? {
    let usage = context.map { FfiUsageReading(account: $0.accountID, conversation: $0.transcriptSessionID) }
    let route = sendNativeClaudeRoute(facts: FfiRouteFacts(socket: socket, account: account, usage: usage,
                                                           reported: reported?.ffi, child: child?.ffi))
    if case .ready(let conversation) = route { return conversation }
    return nil
}

/// What `tally status --json` lists under `sessions[].sendCapabilities`: the ways a send can reach
/// this window right now. Empty for a sleeping window, which has nothing to type into or write to.
func sendCapabilities(asleep: Bool, supportedActions: [String], hasNativeRoute: Bool) -> [String] {
    guard !asleep else { return [] }
    return (supportedActions.contains("send") ? ["type"] : []) + (supportedActions.contains("first_prompt") ? ["type_first_prompt"] : [])
        + (hasNativeRoute ? ["native_message"] : [])
}
