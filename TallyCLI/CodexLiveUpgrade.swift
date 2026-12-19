import Darwin
import Foundation

struct CodexUpgradeCheckpoint: Codable {
    var account: Snapshot.Account, args: [String], spendReserve: Bool
    var launchedAt: Date, autoFuse: RecoveryFuse, wall: CodexWallWatch
    var input: SessionInputState, keyboard: KeyboardActivity, metadata: SessionMonitoring
    var window: CodexWindowPublisher, cwd: String, movedFrom: String?, spawnedAtMs: UInt64
    var relay: CodexInputRelay.UpgradeCheckpoint, initializationDraft: CodexResumeDraftGuard?
    var childArgs: [String], judge: Data, writer: Data, contextWriter: CodexSessionContextWriter
    var observer: CodexSessionObserver?, waits: CodexWaitTracker, identity: SessionIdentity
    var lastDeliverySpawn: Date?, appRelaunch: AppRelaunchState, nextAppRelaunchTick: Date
    var update: CodexSelfUpdateState, lastCardIdle: Bool, firstPromptSpent: Bool
}

func restoreCodexLiveUpgrade(payload: Data, child: pid_t, start: Int64, keeping: [Int32], validateOnly: Bool) -> Bool {
    guard let state = try? JSONDecoder().decode(CodexUpgradeCheckpoint.self, from: payload),
          child > 1, state.metadata.provider == "codex", state.metadata.childPID == child,
          state.metadata.supervisorPID == getpid() || validateOnly,
          state.metadata.childStart == start, state.account.provider == "codex",
          state.account.launchHome == state.metadata.home,
          Set(keeping) == Set([state.relay.outer, state.relay.master]),
          state.relay.outer != state.relay.master,
          state.relay.outerMode.count == MemoryLayout<termios>.size,
          state.relay.windowSize.count == MemoryLayout<winsize>.size,
          !state.relay.submissionUncertain, state.relay.outputTail.count <= 16,
          CodexStartupScreen(live: state.relay.startupScreen) != nil,
          state.relay.imageWatch == nil || codexImageWatchRestore(data: state.relay.imageWatch!) != nil,
          CodexWindowJudge(liveSnapshot: state.judge, childPid: child,
                           childStart: state.metadata.childStart, args: state.args) != nil,
          SessionStateWriter.liveSnapshotValid(state.writer) else { return false }
    if validateOnly { return true }
    // Rust verified the live child or its pending exit. The latter no longer
    // has a readable process stamp but still needs PTY cleanup and waitpid.
    guard let provider = providers.first(where: { $0.id == "codex" }) else { return false }
    runCodexSupervised(provider, account: state.account, args: state.args,
                       spendReserve: state.spendReserve, live: state)
}

/// Serves one pending `tally session skip-update` request (CodexStartupChoice.swift): decided against
/// what this tick publishes, typed into this child's PTY only, receipted either way. `sent` is the
/// background update Tally runs once Skip is typed, injectable so a fixture types without spawning.
@discardableResult
func handleStartupChoice(pid: String, record: CodexStartupScreenRecord?, relay: CodexInputRelay?,
                         child: Int32, childStart: Int64?, dir: URL = supervisorStateDir, now: Date = Date(),
                         sent: () -> Void = { spawnDetachedTally(["codex-update", "--trigger", "skip"]) }) -> String? {
    let url = dir.appendingPathComponent(pid + startupChoiceSuffix)
    guard let data = try? Data(contentsOf: url) else { return nil }
    try? FileManager.default.removeItem(at: url)
    guard let request = try? startupChoiceDecoder().decode(StartupChoiceRequest.self, from: data) else { return nil }
    var decision = decideStartupChoice(request, record: record, humanInputAt: relay?.lastHumanInputAt, now: now)
    if let keys = decision.keys {
        if let relay, let childStart, relay.sendKeys(keys, child: child, startedAt: childStart) {
            if record?.title == CodexStartupScreen.updateMenuMarker { sent() }   // the announcement's answer updates nothing
        } else {
            decision.result = "write-failed"
        }
    }
    writeStartupChoiceReceipt(StartupChoiceReceipt(nonce: request.nonce, result: decision.result), pid: pid, dir: dir)
    return decision.result
}
