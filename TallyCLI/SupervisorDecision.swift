import Darwin
import Foundation

extension SupervisorSession {
    func tickDecision() {
        // How much context a resume of this conversation would reload, and which conversation
        // it is, for the surfaces outside this terminal (SessionContext.swift). `axes` is the
        // reading taken above, beside the board it also feeds.
        // The conversation this supervisor is watching, from the file the tick just tailed:
        // the witness that lets a prompt hook tell this session from another one running in
        // the same directory (SessionContext.swift). Read here rather than remembered, so a
        // `/clear` or a fork republishes the new transcript with everything else.
        sessionContext.sync(tokens: watcher.lastContextTokens, accountID: account.id,
                            pin: manualMoves.sessionPin,
                            pinScope: sessionPinScope(
                                appMode: appPolicy.mode,
                                appPinnedAccountID: appPolicy.pinnedAccountID,
                                projectAccountID: project.accountID,
                                sessionPin: manualMoves.sessionPin),
                            pinAway: pinAwayAccount(fleetPolicy, sessionPin: manualMoves.sessionPin, on: account.id),
                            axes: axes,
                            transcript: watcher.sessionID(for: "publish"), pid: supervisorPID)
        // AND THE SAME ANSWER FILED BY DIRECTORY, which is what the NEXT launch here reads
        // instead of guessing which account's private pointer to believe (LaunchResume.swift).
        // Fed from the same value on the same tick rather than from a reading of its own, so the
        // record and the publish above cannot come to name different conversations.
        lastConversation.sync(watcher.sessionID(for: "publish"), cwd: cwd, account: account.id)
        // Only a conversation THIS child reported, checked against its pid and start time: that
        // is the vouch `adoptReportedTranscript` just refreshed (ConversationPin.swift).
        lastRan.sync(provider: provider.id, conversation: watcher.vouchedAt == nil ? nil : watcher.transcriptSessionID,
                     account: account, child: processStamp(childPID), cwd: cwd)
        // Which list this conversation writes, for a supervisor that resumes it after this one
        // is gone (TaskListPin.swift).
        taskListRecord.sync(watcher.sessionID(for: "publish"), pin: taskList)
        // The one thing this session is WAITING to do, for the status line: a deferral must
        // not be printed onto the terminal the child draws into (PendingNotice.swift).
        syncPendingNotice(&pendingNotice, pid: supervisorPID,
                          manualMove: manualMoves.badge, sessionModel: sessionModelState.badge,
                          reload: reloadNotice.pending,
                          followDeadEnd: followState.deadEnd, followQueued: followState.queuedNotice,
                          policy: policy, capReason: pendingCap?.reason)
        // THE TWO QUESTIONS ASKED BY EVERYTHING THAT WRITES INTO THIS COMPOSER OR RESTARTS THE
        // CHILD UNDER IT, taken once: two spellings of the same gate are two gates that can
        // come to disagree about the same instant. `turnOver` is a closure rather than a value
        // because it reads a file and a transcript tail, and only a tick that has something to
        // do with the answer has any use for it.
        let composerIdle = keyboard.idle(sessionInputKeyboardQuietSeconds)
        let turnOver = { [self] in sessionTurnEnded(pid: supervisorPID, watcher: watcher) }
        // A `/model` pick waits for the turn-close records too (SessionTurnEnd.swift, B-5943).
        let turnSettled = { [self] in sessionTurnSettled(pid: supervisorPID, watcher: watcher) }
        // THE THIRD PREVENTIVE MOVER, and the only one that reaches a session which never goes
        // idle: the turn Claude Code has just reported over is the gap a cross-account move
        // fits into without cutting anything, which is what the 120s rebalance and the `/clear`
        // repick can never offer a busy conversation (TurnBoundaryMove.swift owns every gate,
        // the subagent roster among them). HERE rather than beside the other two because it
        // needs the blocked reading the board decided one line above; the claim all three share
        // is kept in the intended order by the one-tick stand-down `turnBoundaryPending` gives
        // the rebalance up there.
        applyTurnBoundaryMove(plan: &plan, state: &turnBoundary, event: boundary,
                              steering: steering, provider: provider.id, account: account,
                              primaryModel: effectivePrimary, mode: policy.mode,
                              blocked: board.holdsRestart, keyboardIdle: composerIdle,
                              draftSuspected: draftSuspected, carryable: carryable,
                              fuseAllows: fuse.allows(),
                              agents: { turnBoundaryAgents(roster, boundary: $0, now: $1) },
                              turnEnded: turnOver(),
                              toolCallOpen: turnBoundaryToolCallOpen(watcher.file),
                              forecast: {
                                  burnCache.forecast($0, primaryModel: effectivePrimary,
                                                     reserves: reserves, now: tickNow)
                              },
                              sessionsOnCurrent: { liveSessionCount(onAccount: account.id) },
                              log: handoffLog,
                              quarantine: quarantine, reserves: reserves)
        // AND THE ONE LINE A DROUGHT NOBODY COULD MOVE THIS SESSION OUT OF LEAVES BEHIND
        // (DroughtWatch.swift): once per window cycle, naming the gates that refused. HERE
        // because this is the first point in the tick where every gate all three movers hold
        // has been decided, and it stands down when a relaunch IS planned - that tick moved the
        // session, and the handoff log records the move itself.
        applyDroughtAudit(&drought, relaunchPlanned: plan != nil, account: account.label,
                          sessionID: watcher.transcriptSessionID, pid: supervisorPID, cwd: cwd,
                          steering: steering, mode: policy.mode,
                          blocked: board.holdsRestart, agentsWorking: agentsWorking,
                          isQuiet: watcher.isQuiet(followIdleSeconds)
                              && keyboard.idle(followIdleSeconds, now: tickNow),
                          draftSuspected: draftSuspected,
                          burstAt: keyboard.lastBurstAt, carryable: carryable,
                          fuseAllows: fuse.allows(), now: tickNow, log: handoffLog)
        // `tally session send`: type a pending request into this terminal, if the reading just
        // taken allows it. THE READING RATHER THAN THE WORD, because this is the one consumer
        // for which "working" is two different answers: a conversation mid-turn is not typed
        // into, one whose dispatched agents are writing is (SessionQuiet.swift argues it).
        // NOT a relaunch reason - it plans nothing, terminates nothing, and
        // is gated on this tick's own reading rather than on the published file
        // (SessionInput.swift owns every rule, the stall it costs included). It is told whether
        // this tick is ABOUT to terminate the child, which is a fact only the loop holds and the
        // state cannot show: an idle session with a plan against it is the very case where
        // typing would be lost and reported as delivered.
        // The tick's last look, and the one answer both readers below need: a PLANNED relaunch
        // is not a relaunch, because the fork hold can stand it down and leave this child
        // running (StandDown.swift carries the whole reasoning, the regression included).
        var replacingChild = relaunchIsHappening(plan: plan, watcher: &watcher) { [self] in
            // The picker's last look: the status line's own report, or what Rust's arbiter has by now.
            arbitrateIdentity(&$0)
        }
        // STEP 7: THE LAST LOOK AT THE DIRECT EVIDENCE before the answer below. A conversation that was
        // cleared, resumed or replaced since this tick's plans were made ends the plan here, with
        // nothing consumed, and the next tick plans again against what the window is in now.
        if replacingChild, let planned = plan, !identityMayProceed(planned, &watcher) {
            committed.restore(reloadEpoch: &reloadEpoch, reloadNotice: &reloadNotice,
                              followState: &followState, fallbackApplied: &fallbackApplied,
                              gap: &sessionModelState.gap)
            plan = nil
            replacingChild = false
        }
        // THE USER'S PRE-SPAWN CHECK belongs to that same answer (StandDown.swift,
        // `preSpawnAdmits`), against the home the plan moves TO and before anything reads it: a
        // rejection hands the plan back now and the tick goes on as one with nothing planned,
        // so the child keeps the session and its readers keep typing into it.
        if replacingChild, let planned = plan,
           !preSpawnAdmits(planned, provider: provider, from: account, hold: &preSpawnHold,
                           pid: supervisorPID) {
            committed.restore(reloadEpoch: &reloadEpoch, reloadNotice: &reloadNotice,
                              followState: &followState, fallbackApplied: &fallbackApplied,
                              gap: &sessionModelState.gap)
            plan = nil
            replacingChild = false
        }
        // C11: WITHOUT A TRUSTED CONVERSATION NOTHING ENDS THE CHILD. Asked after every other hold,
        // before anything is consumed: the child, the pin, the request and a cap's event all stay
        // where they are and the next tick asks again, so a status line report, a verified request
        // or a fork arriving later releases it (StandDown.swift, `resumeDecision`). No timeout turns
        // the wait into a blank window.
        warnMuted = false   // the planners above have spoken (or been muted); what follows speaks as ever
        if replacingChild, let planned = plan {
            // A terminal stamps its own node at start-up (queries, focus reports), so only a burst of
            // keys, or any read after the start-up chatter (`keyboardStartupChatter`), counts as somebody
            // using the menu. Blind spot, named: one lone key inside the first seconds reads as untouched.
            let typed = keyboard.lastBurstAt.map { $0 > launchedAt } == true
                || (keyboard.lastStamp ?? .distantPast) > launchedAt.addingTimeInterval(keyboardStartupChatter)
            let answer = resumeDecision(plan: planned, watcher: watcher, from: account,
                                        launchArgs: launchArgs, typedSinceLaunch: typed,
                                        identityBlocked: identityBlocked)
            if answer == "wait" {
                committed.restore(reloadEpoch: &reloadEpoch, reloadNotice: &reloadNotice,
                                  followState: &followState, fallbackApplied: &fallbackApplied,
                                  gap: &sessionModelState.gap)
                let held = "\(planned.reason)>\(planned.target.id)"
                identityWaitChecks += 1
                writeIdentityWait(pid: supervisorPID, reason: planned.reason, to: planned.target.label,
                                  checks: identityWaitChecks)
                if identityWaitLogged != held {
                    identityWaitLogged = held
                    emitAutomationEvent("session.relaunch-refused", fields: relaunchRefusedFields(
                        provider: provider.id, session: supervisorPID, kind: "identity",
                        planReason: planned.reason, from: account.id, to: planned.target.id))
                    appendHandoffLine(identityWaitLine(pid: supervisorPID, reason: planned.reason,
                                                       from: account.label, to: planned.target.label,
                                                       cwd: cwd), to: handoffLog)
                    manualMoves.waiting = identityWaitBadge(to: planned.target.label)
                }
                plan = nil
                replacingChild = false
            } else if identityWaitLogged != nil {
                clearIdentityWait(pid: supervisorPID)
                identityWaitChecks = 0
                identityWaitLogged = nil
            }
        } else if identityWaitLogged != nil {
            // The held move is gone (withdrawn, superseded, or stood down for another hold).
            clearIdentityWait(pid: supervisorPID)
            identityWaitChecks = 0
            identityWaitLogged = nil
            if manualMoves.waiting?.badge == identityWaitBadge(to: "").badge { manualMoves.waiting = nil }
        }
        self.composerIdle = composerIdle; self.turnOver = turnOver; self.turnSettled = turnSettled
        self.replacingChild = replacingChild
    }
}
