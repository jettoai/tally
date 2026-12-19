import Darwin
import Foundation

extension SupervisorSession {
    func tickExecution() -> TickOutcome {
        if let plan {
            if !replacingChild {
                // Hand back what planning committed, so the next tick plans it again rather
                // than believing it is already done (StandDown.swift).
                committed.restore(reloadEpoch: &reloadEpoch, reloadNotice: &reloadNotice,
                                  followState: &followState, fallbackApplied: &fallbackApplied,
                                  gap: &sessionModelState.gap)
                if !unresolvedHoldWarned {
                    // To the log, never the terminal: this tick relaunches NOTHING (it
                    // `continue`s), so the child is drawing over whatever is written here
                    // (PendingNotice.swift states the rule).
                    appendHandoffLine(unresolvedForkHoldLine(pid: supervisorPID, cwd: cwd),
                                      to: handoffLog)
                    unresolvedHoldWarned = true
                }
                return .keepPolling   // the child keeps running; the next tick decides afresh
            }
            // STEP 9: nothing is written for a plan made against a conversation the window has since
            // left, or at an identity revision it no longer has. Asked again here, past every other
            // gate, so what the pin below records is what the window is in at this moment.
            if !identityMayProceed(plan, &watcher, final: true) {
                committed.restore(reloadEpoch: &reloadEpoch, reloadNotice: &reloadNotice,
                                  followState: &followState, fallbackApplied: &fallbackApplied,
                                  gap: &sessionModelState.gap)
                return .keepPolling
            }
            // THE PIN IS DURABLE BEFORE THE OLD CHILD GOES, so a failure to write it leaves the
            // conversation where it is, with the request pending (ConversationPin.swift). The
            // request itself is consumed below, after the move has settled the conversation id.
            switchRecord?.keeping?.conversation = watcher.sessionID(for: "pin")
            let pinSaved = switchRecord?.persistPinForHandoff()
            if let why = pinSaved?.error {
                committed.restore(reloadEpoch: &reloadEpoch, reloadNotice: &reloadNotice,
                                  followState: &followState, fallbackApplied: &fallbackApplied,
                                  gap: &sessionModelState.gap)
                manualMoves.waiting = pinNotSavedBadge(why)
                return .keepPolling
            }
            // Past the hold, so this relaunch is happening: the safeguard restore's record can
            // be written now, before the child goes, which is what the supervisor behind the
            // relaunch reads to know the event was corrected (SafeguardDrift.swift).
            safeguardRecord?.commit()
            // A move off this account answers a waiting `--handoff` before the exec, so a
            // self-update image (which starts with nothing bound) cannot serve it again.
            if switchRecord == nil {
                handoffAnsweredByRelaunch(&manualMoves,
                                          request: readSwitchRequest(sessionKey: supervisorPID),
                                          leaving: account.id, target: plan.target.id)
            }
            modelRecord?.commit(&sessionModelState)
            carriedCap = capCarriedAcrossRelaunch(pendingCap, reason: plan.reason)
            let upgrade = appRelaunch.isArmed ? nil : selfUpdateFold(
                captured: supervisorVersion, attempted: selfUpdateAttempted,
                home: plan.target.launchHome, installed: installedVersion)
            // Read before the move, because the sentence one line down names it: which account
            // this conversation is LEAVING is the half of that news that explains why its turn
            // died, and after the handoff there is nothing left holding it.
            let leaving = account
            // An empty window in place of this one: what was asked in this window goes with it, so the new
            // child (whose first conversation is not the one those requests were about) never carries it out.
            if plan.fresh { identityLeaving() }
            performHandoff(to: plan.target, reason: plan.reason, countingFuse: plan.countsFuse,
                           fresh: plan.fresh)
            // The pin is kept for the conversation the move really carried (a fork or an empty
            // window is a different conversation and inherits nothing), then the request is consumed.
            switchRecord?.keeping?.conversation = plan.fresh || secondHead ? nil : watcher.sessionID(for: "pin")
            withdrawUncarriedPin(switchRecord?.keeping, write: pinSaved?.write,
                                 after: watcher.transcriptSessionID, openedOther: plan.fresh || secondHead)
            switchRecord?.commit(&manualMoves)
            // Whether the child just ended had work this restart took (RestartWake.swift), read
            // once for both the cap resume below and the restart note.
            let owedReading = restartOwed(roster: roster,
                                          ranTurn: watcher.lastMainChainEventAt != nil,
                                          caughtUp: watcher.caughtUp,
                                          live: watcher.liveWork, now: Date())
            appendHandoffLine(restartOwedLine(pid: supervisorPID, reason: plan.reason,
                                              reading: owedReading), to: handoffLog)
            // AND WHETHER THE NEXT CHILD IS OWED A LINE ASKING IT TO CARRY ON (CapResume.swift
            // owns every gate): a cap handoff whose wall cut a turn short leaves work sitting in
            // a conversation nobody is going to resume by itself. Raised HERE rather than at the
            // plan, because `performHandoff` has just relocated the transcript with a forced
            // fork check, so this is the first point in the tick where the id being resumed is
            // the one the conversation is really in. It only ever RAISES an arm; whether that
            // line is ever typed is decided tick by tick against the child that follows.
            // `plan.fresh || secondHead`, on the same terms the publish below reads them: an
            // empty window or a fork is a different conversation, and an offer to carry on
            // with work the wall interrupted belongs to the one that holds it.
            let personTurn = lastPersonTurn(watcher.recentUserTurns,
                                            automatic: automaticInputLedger)
            armCapResume(&capResume, pid: supervisorPID, reason: plan.reason,
                         fresh: plan.fresh || secondHead,
                         cappedAt: pendingCap?.cappedAt,
                         answeredAt: watcher.lastMainChainEventAt,
                         conversation: watcher.sessionID(for: "send"),
                         from: leaving, to: plan.target,
                         personTurnAt: personTurn,
                         // The old child's reading covers its whole transcript, or no arm.
                         caughtUp: watcher.caughtUp, owed: owedReading.owed)
            // AND THE SAME OFFER FOR A MOVE THIS CONVERSATION ASKED FOR ITSELF: a `tally
            // account` its own agent ran mid-work leaves that work sitting in the resumed window
            // exactly as a wall does (SelfSwitchResume.swift decides which moves those are).
            armSwitchResume(&capResume, pid: supervisorPID, reason: plan.reason,
                            fresh: plan.fresh || secondHead, served: switchRecord,
                            tail: { watcher.file.flatMap {
                                transcriptTail(of: $0, bytes: selfSwitchTailBytes)
                            } },
                            conversation: watcher.sessionID(for: "send"),
                            from: leaving, to: plan.target,
                            userTurnAt: watcher.lastUserTurnAt, personTurnAt: personTurn,
                            caughtUp: watcher.caughtUp)
            // AND WHAT THE NEXT CHILD NEEDS TO WAKE ITSELF IF THIS KILLED BACKGROUND WORK
            // (RestartWake.swift): the reason, the roster's count, and whether it is owed.
            restartNote = restartNoteForHandoff(reason: plan.reason,
                                                fresh: plan.fresh || secondHead, roster: roster,
                                                owed: owedReading.owed)
            // B-1091: a relaunch naming no pair of its own runs what this directory and the
            // app declare NOW (FollowAdoption.swift), so it is the only restart that lands it.
            var plan = plan
            launchArgs = effectiveRelaunchArgs(launchArgs, plan: &plan, state: &followState,
                                               gap: &sessionModelState.gap, project: &project,
                                               follow: follow, providerID: provider.id,
                                               pin: sessionModelState.pin)
            sessionModelState.gap.noteRelaunch(reason: plan.reason, model: plan.model, at: Date(), typed: typedModel)
            // Republish the account this conversation now runs on, and the pair the next child
            // will run, rather than leaving either to a later tick that reads a token figure: a
            // `tally switch` or a `tally model` from a shell outside this session has only that
            // file to go on (SessionContext.swift). AFTER the args are rewritten above, because
            // what it publishes is what the child about to be spawned actually runs - before
            // it, this would republish the pair the session is leaving.
            // No observation to carry across: the child that produced the old one is gone, and
            // the one about to start has served nothing. Publishing the dead child's reading
            // here would name a model this session is provably no longer on - the same mistake
            // one restart later.
            //
            // A FRESH RELAUNCH HAS NOTHING TO REPUBLISH, because what it starts is a different
            // conversation: the reading is retired here rather than moved. The watcher standing
            // beside this line still holds the id and the size of the window that was just
            // closed, so republishing them under the new account attributes a dead conversation
            // to it - a context the panel paints for a window nobody is in, and an id every hook
            // matches its events against, dropping the new conversation's notifications, its
            // agent roll call and its turn-end fact for as long as it stands (HookNotify.swift,
            // HookAgents.swift). Nothing corrects it soon either: the next child's watcher starts
            // with no token reading at all, and `sync` publishes nothing until that conversation
            // writes its first turn with usage in it (codex review of a599a06).
            // A FORK IS A FRESH WINDOW BY EVERY MEASURE THIS PUBLISH TAKES (a new id), which is
            // why it is read here rather than only where it was decided: what the watcher still
            // holds is the id and the size of a conversation this session is no longer in, and
            // republishing them under the new account is what makes every hook match its events
            // against a window nobody is in (the paragraph below states the whole cost).
            if plan.fresh || secondHead {
                sessionContext.conversationEnded(pid: supervisorPID)
            } else {
                let nextAxes = publishedSessionAxes(pin: sessionModelState.pin,
                                                    launchArgs: launchArgs, observed: nil)
                sessionContext.accountChanged(to: account.id, pin: manualMoves.sessionPin,
                                              pinScope: sessionPinScope(
                                                  appMode: appPolicy.mode,
                                                  appPinnedAccountID: appPolicy.pinnedAccountID,
                                                  projectAccountID: project.accountID,
                                                  sessionPin: manualMoves.sessionPin),
                                              pinAway: pinAwayAccount(fleetPolicy, sessionPin: manualMoves.sessionPin, on: account.id),
                                              axes: nextAxes,
                                              transcript: watcher.sessionID(for: "publish"),
                                              pid: supervisorPID)
            }
            // THE ACCOUNT SIDECAR MOVES IN THE SAME BREATH, so the two documents naming this
            // session's account can never describe different moments. Left to the spawn below,
            // it would name the account the session has just left for the whole tear-down; and
            // the reading beside it cannot be relied on to lead instead, because a publish that
            // fails is silent while the writer's in-memory copy moves on regardless - after
            // which the delta suppresses the retry and the file keeps the old account for as
            // long as the session idles (codex review of ff5b2a0). Written here rather than
            // only at the spawn, so neither document has to be the fresher one.
            writeSupervisorAccount(account.id, pid: supervisorPID)
            // Last, so an exec that fails falls through to the respawn below with this plan
            // fully applied: a failed upgrade can cost the new build, never the account switch.
            launchIdentity?.close()   // an exec keeps no listener; a failed one respawns and opens a new channel
            execPlannedSelfUpdate(upgrade, attempted: &selfUpdateAttempted, target: plan.target,
                                  follow: follow, recoveries: fuse.carried(),
                                  sessionPin: manualMoves.sessionPin,
                                  pinOverride: manualMoves.overriddenPin,
                                  pendingCap: carriedCap,
                                  sessionModel: sessionModelState.pin,
                                  lastConversation: lastConversation.published,
                                  capResume: capResume, taskList: taskList,
                                  restartNote: restartNote, spendReserve: spendReserve,
                                  movedToken: crossAccountFromID.map {
                                      terminalHostHandoffCarry(from: $0, to: plan.target.id,
                                                               resume: resumedConversationID(launchArgs) ?? "", cwd: cwd)
                                  },
                                  modelRewrite: sessionModelState.gap.rewrite, args: launchArgs)
            return .childReplaced
        }
        maybeSpawnEventDeliverer(now: Date(), last: &lastDeliverySpawn)
        return .keepPolling
    }
}
