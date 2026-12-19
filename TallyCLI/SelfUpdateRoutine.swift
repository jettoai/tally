import Foundation

// Updates keep the running agent and its jobs in place. By default this station only
// reports when a replacement would be possible. Only an explicit live setting can
// request an idle restart. Another independently requested restart may adopt the build.
//
// handoff.log (grep `self-update-routine=`): `hold` once per change of the refusing gate,
// `would-restart` (shadow) or `restart` once per target.

// MARK: - The readings

extension TranscriptWatcher {
    /// Whether the last turn is inside a tool call that has not come back, whatever its age: `nil`
    /// when the transcript cannot be read. No file at all is a child that has run nothing.
    mutating func hasOpenToolCall() -> Bool? {
        guard let file else { return false }
        return routineOpenToolCall(of: file)
    }
}

/// What the window's screen says of its composer: where there is no screen to read the answer is
/// `noScreen` (not a refusal), and a screen that should have been readable and was not is one.
func routineComposer(_ reading: PaneReading) -> FfiRoutineComposer {
    switch reading {
    case .outsideTmux: return .noScreen
    case .text(let screen): return claudeComposerRead(text: screen) == .empty ? .empty : .notEmpty
    case .unreadable, .partial: return .unreadable
    }
}

/// Even a single paste can outlive the idle timer. With no visible composer, only a
/// later user turn can account for input after launch.
func updateComposerClear(_ composer: FfiRoutineComposer, stamp: Date?, launchedAt: Date,
                         userTurnAt: Date?) -> Bool {
    guard let stamp else { return false }
    switch composer {
    case .empty: return true
    case .noScreen: return stamp <= max(launchedAt, userTurnAt ?? launchedAt)
    case .unreadable, .notEmpty: return false
    }
}

extension SupervisorSession {
    /// An older release channel may still advertise a nonzero floor.
    func allowsFloorRestart() -> Bool {
        guard residentUpgradeProtocol == nil else { return false }
        let policy = readSelfUpdateRoutineSettings(file: routineStation.settingsFile)
        return policy.allowsRestart && (!policy.excludePM || idleSleepIsPMWindow(cwd: cwd) == .clear)
    }

    /// A required update can shorten the idle interval, but it cannot discard an edit.
    func floorInputClear(now: Date) -> Bool {
        guard let stamp = lastKeyboardInput(), now.timeIntervalSince(stamp) >= followIdleSeconds else { return false }
        return updateComposerClear(routineComposer(tmuxPaneCapture()), stamp: stamp,
                                   launchedAt: launchedAt, userTurnAt: watcher.lastUserTurnAt)
            && stamp == lastKeyboardInput()
    }

    /// The restart a routine update plans this tick, or nil. Everything but the log is a reading
    /// handed to Rust; a `nil` here is the answer to anything unclear.
    func routineSelfUpdatePlan(working: Bool, dialogHeld: Bool, roster: SessionAgentsRecord?, relaunchPlanned: Bool,
                               childAge: TimeInterval, installed: String?, now: Date = Date()) -> RelaunchPlan? {
        guard residentUpgradeProtocol == nil, routineStation.due(now: now) else { return nil }
        let settings = routineStation.current(now: now)
        guard let due = selfUpdateDue(captured: supervisorVersion, attempted: selfUpdateAttempted,
                                      isQuiet: true, relaunchPlanned: relaunchPlanned, uptime: childAge,
                                      home: account.launchHome, installed: installed) else { return nil }
        func log(_ event: String, _ reason: String) {
            if routineStation.isNew("\(event)|\(due.target)|\(reason)") {
                appendHandoffLine(selfUpdateRoutineLine(pid: supervisorPID, event: event, target: due.target,
                                                        reason: reason, now: now), to: handoffLog)
            }
        }
        let bar = selfUpdateRoutineIdleSeconds()
        // Even a single paste is input. A fresh TTY read also catches a key since the tick began.
        let stamp = lastKeyboardInput()
        let quiet = watcher.quietness(bar) == .quiet && (watcher.hasOwnTranscript || childAge >= bar)
        let lastAnswer = watcher.lastMainChainEventAt
        let running = routineRosterRunning(roster, launchedAt: launchedAt, lastAssistantAt: lastAnswer)
        // Only read the bounded transcript tail once per candidate, never on an active turn.
        let open = quiet && !working ? watcher.hasOpenToolCall() : nil
        func verdict(_ composer: FfiRoutineComposer) -> FfiRoutineVerdict {
            selfUpdateRoutine(input: FfiRoutineInput(
                enabled: settings.routine, excludePm: settings.excludePM,
                pmWindow: idleSleepIsPMWindow(cwd: cwd),
                transcriptQuiet: quiet, working: working, openToolCall: open,
                keyboardIdleSecs: stamp.map { now.timeIntervalSince($0) },
                draftSinceSend: (composer == .noScreen && !updateComposerClear(
                    composer, stamp: stamp, launchedAt: launchedAt, userTurnAt: watcher.lastUserTurnAt))
                    || sessionInputDraftSuspected(
                        burstAt: keyboard.lastBurstAt, userTurnAt: watcher.lastUserTurnAt,
                        injectedAt: lastComposerWrite, childStartedAt: launchedAt, life: .infinity, now: now),
                composer: composer, dialogHeld: dialogHeld,
                rosterRunning: running,
                ranTurn: lastAnswer != nil || roster != nil, caughtUp: watcher.caughtUp,
                liveTasks: !watcher.liveWork.tasks.isEmpty, liveCron: watcher.liveWork.liveCron(now: now)))
        }
        var answer = verdict(.empty)
        // The screen is read only when everything else already says go: it forks a process.
        if answer.allowed { answer = verdict(routineComposer(tmuxPaneCapture())) }
        guard answer.allowed else { log("hold", answer.reason); return nil }
        guard stamp == lastKeyboardInput() else { log("hold", "keyboard"); return nil }
        if settings.shadow { log("would-restart", answer.reason); return nil }
        // An opt-out must take effect even if the cached setting is still live.
        guard readSelfUpdateRoutineSettings(file: routineStation.settingsFile) == settings else { return nil }
        // Asked last, once nothing else holds it, so a slot is only claimed to be used; and never
        // forced (SelfUpdatePacer.admit): a routine update waits for its slot as long as it takes.
        guard selfUpdatePacer.admits(target: due.target, pid: supervisorPID, now: now, allowForce: false) else {
            log("hold", "slot")
            return nil
        }
        log("restart", answer.reason)
        return RelaunchPlan(target: account, reason: selfUpdateRoutineReason, countsFuse: false)
    }
}
