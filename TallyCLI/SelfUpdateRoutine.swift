import Foundation

// ROUTINE SELF-UPDATE: a window whose supervisor is older than the installed build, but not below its
// floor, replaces itself when nobody is in it and nothing the restart would end is running.
//
// A floor release must land and takes the next quiet minute (SelfUpdate.swift). A routine release
// used to wait for a restart something else was making anyway (`selfUpdateFold`), which left every
// window on the old build for days (2026-12-19: 31 windows on 0.85.150 after 0.85.151 was installed).
// This is the stricter path that fills that gap. The rule is Rust (claude-state `self_update`); what
// is here is the settings file, the readings that go into it, the log, and the plan it raises.
//
// `~/.tally/self-update.json`: `{"routine": true, "shadow": true, "excludePM": true}`. A missing
// file is the default (on, in shadow). A file that exists and cannot be read or parsed turns routine OFF: a
// window that cannot read its own policy does not guess. A key of the wrong type reads as the
// cautious value of that key (`routine` off, `shadow` on, `excludePM` on). With `shadow` on the
// window logs what it would do and does nothing.
//
// handoff.log (grep `self-update-routine=`): `hold` once per change of the refusing gate,
// `would-restart` (shadow) or `restart` once per target.

// MARK: - The readings

extension TranscriptWatcher {
    /// Whether the last turn is inside a tool call that has not come back, whatever its age: `nil`
    /// when the transcript cannot be read. No file at all is a child that has run nothing.
    mutating func hasOpenToolCall() -> Bool? {
        guard let file else { return false }
        guard let modified = transcriptModified(file) else { return nil }
        return openTurn(of: file, modified: modified) != nil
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

extension SupervisorSession {
    /// The restart a routine update plans this tick, or nil. Everything but the log is a reading
    /// handed to Rust; a `nil` here is the answer to anything unclear.
    func routineSelfUpdatePlan(dialogHeld: Bool, roster: SessionAgentsRecord?, relaunchPlanned: Bool,
                               childAge: TimeInterval, installed: String?, now: Date = Date()) -> RelaunchPlan? {
        guard routineStation.due(now: now) else { return nil }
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
        func verdict(_ composer: FfiRoutineComposer) -> FfiRoutineVerdict {
            selfUpdateRoutine(input: FfiRoutineInput(
                enabled: settings.routine, excludePm: settings.excludePM,
                pmWindow: idleSleepIsPMWindow(cwd: cwd),
                transcriptQuiet: watcher.quietness(bar) == .quiet && (watcher.hasOwnTranscript || childAge >= bar),
                openToolCall: watcher.hasOpenToolCall(),
                keyboardIdleSecs: controllingTTYPath == nil ? nil : (keyboard.idle(bar, now: now) ? bar : 0),
                draftSinceSend: sessionInputDraftSuspected(
                    burstAt: keyboard.lastBurstAt, userTurnAt: watcher.lastUserTurnAt,
                    injectedAt: lastComposerWrite, childStartedAt: launchedAt, life: .infinity, now: now),
                composer: composer, dialogHeld: dialogHeld,
                rosterRunning: roster.map { UInt32(rosterBackgroundCount($0)) },
                ranTurn: watcher.lastMainChainEventAt != nil, caughtUp: watcher.caughtUp,
                liveTasks: !watcher.liveWork.tasks.isEmpty, liveCron: watcher.liveWork.liveCron(now: now)))
        }
        var answer = verdict(.noScreen)
        // The screen is read only when everything else already says go: it forks a process.
        if answer.allowed { answer = verdict(routineComposer(tmuxPaneCapture())) }
        guard answer.allowed else { log("hold", answer.reason); return nil }
        if settings.shadow { log("would-restart", answer.reason); return nil }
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
