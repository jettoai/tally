import Foundation

// THE SUPERVISOR'S SIDE OF THE PER-WINDOW CODEX STATE JUDGE (rust/crates/claude-state, `codex`).
//
// What a Codex window is doing is judged in Rust from what Codex itself reports: the lifecycle
// reports on its terminal output (OSC 7501) and the turn records of its bound rollout. This file
// only hands those bytes over and projects the verdict into the words the board already speaks.
// It decides nothing, and it never writes to the child: the relay's `onOutput` is a read-only tap.

/// One Codex window's judge, bound to the child process whose output it hears.
final class CodexWindowJudge: @unchecked Sendable {
    private let window: CodexWindow
    private let childPid: UInt32
    private let childStart: String?
    private let freshLaunch: Bool

    /// `initialization`: the prompt Tally typed into this resumed window at launch, nil when it typed none.
    init(childPid: Int32, childStart: Int64?, launchedAt: Date, args: [String], initialization: String? = nil) {
        window = CodexWindow(launchedAt: launchedAt.timeIntervalSince1970)
        window.setInitialization(prompt: initialization)
        self.childPid = UInt32(truncatingIfNeeded: childPid)
        self.childStart = childStart.map(String.init)
        freshLaunch = codexLaunchStartsNewConversation(args)
    }

    /// The Rust snapshot contains the incremental OSC and rollout parsers and their queued approvals.
    func liveSnapshot() -> Data? { window.liveSnapshot() }

    init?(liveSnapshot: Data, childPid: Int32, childStart: Int64?, args: [String]) {
        guard let restored = codexWindowRestoreLive(data: liveSnapshot) else { return nil }
        window = restored
        self.childPid = UInt32(truncatingIfNeeded: childPid)
        self.childStart = childStart.map(String.init)
        freshLaunch = codexLaunchStartsNewConversation(args)
    }

    /// Hand the rollout's newly ended root turns to the window's ledger (`<pid>.turn-progress-v1`,
    /// read by `tally session list --json`). Every judgement is Rust's; this passes the observer's facts.
    func commitTurnEnds(observer: CodexSessionObserver?, supervisor: pid_t, stateDir: URL) {
        guard let observer, let start = sendAddressStart(supervisor) else { return }
        _ = window.commitTurnEnds(input: FfiCodexTurnCommit(
            childPid: childPid, childStart: childStart, stateDir: stateDir.path, supervisorPid: UInt32(supervisor),
            supervisorStart: start, conversationId: observer.binding.sessionID,
            verified: observer.verifiedRollout != nil, caughtUp: observer.rolloutCaughtUp))
    }

    /// Codex's first idle report of a launch that never started a turn, and the output ends on a boundary.
    var freshIdle: Bool { window.freshIdle(freshLaunch: freshLaunch) }
    var oscAtBoundary: Bool { window.oscAtBoundary() }

    func feedOutput(_ bytes: [UInt8]) {
        window.feedOutput(childPid: childPid, childStart: childStart, bytes: Data(bytes), observedMs: Int64(Date().timeIntervalSince1970 * 1000))
    }
    /// The approval dialogs Codex opened and closed since the last call, in order (wait events, CodexWaitEvents.swift).
    func takeApprovals() -> FfiCodexApprovals { window.takeApprovals() }
    func feedRollout(_ bytes: Data) { window.feedRollout(childPid: childPid, childStart: childStart, bytes: bytes) }
    func resetRollout() { window.resetRollout(childPid: childPid, childStart: childStart) }

    /// `rolloutCaughtUp` is the observer's own reading (bound, valid, read to the file's end);
    /// `permissionHookPending` is only a hint that a tool is in flight.
    func observe(rolloutCaughtUp: Bool, permissionHookPending: Bool) -> FfiCodexVerdict {
        window.observe(input: FfiCodexObservation(
            childPid: childPid, childStart: childStart, freshLaunch: freshLaunch,
            rolloutCaughtUp: rolloutCaughtUp, permissionHookPending: permissionHookPending))
    }
}

/// The window's ledger of ended turns (rust/crates/session-send/src/progress.rs).
let codexProgressSuffix = ".turn-progress-v1"

extension CodexSessionObserver {
    /// Route this observer's rollout bytes into `judge`.
    mutating func feed(_ judge: CodexWindowJudge) {
        onRead = { judge.feedRollout($0) }
        onReset = { judge.resetRollout() }
    }

    /// The rollout is bound, valid and read to the end of the file as of the last poll.
    var rolloutCaughtUp: Bool { !invalidated && inputCaughtUp }
}

// The same projection the Claude snapshot uses (ClaudeWindowState.swift).
extension FfiCodexVerdict {
    var supervisedState: SupervisedState { card.supervisedState }
    var cardKey: String { card.key }
    var backgroundKey: String { background.key }
}

/// A hand-off exit keeps its receipt: the asker polls for it after this window is gone and removes it
/// itself once read (a later orphan sweep still clears one nobody read).
///
/// THE SEND ADDRESS FOLLOWS THE WINDOW, NOT THE IMAGE: both the cleanup before an exec that continues
/// the window and the one at the start of the new image keep it (`keepSendAddress`), so `t3` is still
/// `t3` after an account change. Only a real exit removes it. The turn ledger and what a person has seen of
/// it follow the same window, when Rust says so (`keepProgress`, `codexProgressRetained`); Rust also
/// removes both files (progress.rs `clear_on_exit`), so a window reopened as Claude starts from an empty
/// look-at ledger.
func clearCodexSupervisorState(pid: String, dir: URL, keepHandoffReceipt: Bool = false,
                               keepSendAddress: Bool = false, keepProgress: Bool = false) {
    for suffix in [""] + supervisorStateSuffixes
    where !(keepHandoffReceipt && suffix == codexHandoffReceiptSuffix)
        && !(keepSendAddress && suffix == sendAddressSidecarSuffix) && suffix != codexProgressSuffix {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(pid + suffix))
    }
    // keepProgress false means Rust's retain rule said no for this clear, so this is its removal path.
    if !keepProgress, let n = UInt32(pid) {
        progressClearOnExit(stateDir: dir.path, supervisorPid: n, reopen: nil, provider: "codex")
    }
}
