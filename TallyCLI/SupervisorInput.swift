import Darwin
import Foundation

extension SupervisorSession {
    func tickInput() -> TickOutcome? {
        // What it TYPED arms the window repick above: a `/clear` that reached the composer is
        // this session's window closing, and the next tick asks Claude Code itself whether it
        // really did (WindowRepick.swift).
        // And whether Claude Code has SAID this turn is over, which is the difference between
        // typing at the end of a turn and typing 30 seconds after it (SessionTurnEnd.swift):
        // both readings are `composerIdle` and `turnOver`, taken above the mover that needs
        // them first.
        // And, for a `tally session clear` only, the account question a window about to be
        // emptied makes free: the repick's own decision, asked at the landing rather than after
        // it (SessionClear.swift). A plain send never reaches it.
        // WHAT EVERY AUTOMATIC WRITER BELOW TREATS AS AN OPEN DIALOG: the board's own reading,
        // or a `/limit-reset` Tally typed that went unanswered in this child, which is how a
        // 2.1.332 reset dialog looks from here (nothing in the transcript, no screen to read).
        // Taken before any writer runs rather than inside the property below: the reset writer
        // holds `capLimitReset` inout while it asks.
        let dialogKnown = board.dialogPossible
            || capLimitResetMenuSuspected(capLimitReset, childPID: childPID,
                                          observed: watcher.confirmedLimitReset)
        // OR A MENU ON THE SCREEN (SessionScreenMenu.swift), which the history search shows to
        // nothing else, or a screen in tmux that cannot say there is none. Read only when a
        // writer asks, and at most once a tick.
        let screenMenu = ScreenMenuProbe(capture: { tmuxPaneCapture() }) { [self] in
            settleScreenReading($0, elapsed: $1, episode: &screenEpisode, pid: supervisorPID)
        }
        var dialogHeld: Bool { dialogKnown || screenMenu.holds }
        // `tally interrupt`: one Esc, when the gates every writer holds say it is safe. Before the
        // text slot, so a line waiting to be typed never lands in the middle of the stop.
        if serveSessionInterrupt(supervisorKey: supervisorPID, relaunchPlanned: replacingChild,
                                 dialog: dialogHeld, draftSuspected: draftSuspected,
                                 composerIdle: composerIdle, working: board.state == .working,
                                 transcript: watcher.file?.path,
                                 transcriptSession: watcher.sessionID(for: "send")) {
            lastComposerWrite = Date()
        }
        let action = applySessionInput(
            &sessionInput, session: board.state, quiet: board.quiet, turnEnded: turnOver,
            turnSettled: turnSettled,
            keyboardIdle: composerIdle, relaunchPlanned: replacingChild,
            // A dialog KNOWN open (the registry included) is typed into key by key, never stashed;
            // this line may answer it, so it is not handed the automatic writers' hold.
            draftSuspected: draftSuspected, waitingOnPerson: board.dialogOpen, seen: board.seen,
            // …and a line sent `--composer-only` is refused on a dialog that MAY be open, an
            // unreadable registry included: its caller asked never to answer one.
            composerOnlyDialog: dialogHeld,
            // A line waits out a menu on screen; a prompt it may be answering it still types into.
            menuOpen: { sessionInputMenuOpen(answerableDialog: board.answerableDialog,
                                             localDialog: board.localDialog, probe: screenMenu) },
            // A line addressed with `--target` is checked against its window before the first byte and before Return.
            exact: { exactPinStale($0) },
            injectExact: { [self] in
                guard let permit = sessionWriteGate.permit else { return .held }
                return injectSessionInput($0, draft: $1, pinCurrent: $2, permit: permit)
            },
            gate: sessionWriteGate,
            // The deadline of the write is judged on the clock at the write, not the tick's start.
            clock: Date.init,
            clearBoundary: {
                guard let target = windowRepickMove(provider: provider.id, account: account,
                                                    primaryModel: effectivePrimary,
                                                    mode: policy.mode, steering: steering,
                                                    // a clear carries nothing: only a print run is unmovable
                                                    carryable: carryableSession(launchArgs: launchArgs,
                                                                                sessionLocated: true),
                                                    fuseAllows: fuse.allows(),
                                                    quarantine: quarantine, reserves: reserves)
                else { return nil }
                // Asked BEFORE the caller is told its window moved: a move the pre-spawn check
                // refuses clears on this account instead (StandDown.swift, `preSpawnAdmits`).
                let move = RelaunchPlan(target: target, reason: clearBoundaryReason,
                                        countsFuse: true, fresh: true)
                return preSpawnAdmits(move, provider: provider, from: account,
                                      hold: &preSpawnHold, pid: supervisorPID) ? target : nil
            },
            reopen: { clearReopenTarget(current: provider.id, cwd: cwd, spendReserve: spendReserve) },
            // The settings guard reads the SUPERVISED child's account home, which only `environment` holds.
            pickModel: {
                // A pick drives a menu of its own: the writers below read the screen again.
                defer { screenMenu.forget() }
                return runSessionModelPick($0, draft: $1, environment: environment, transcript: watcher.file)
            })
        // A reopen as the project's default provider ends this supervisor: the child goes now,
        // the shared teardown below runs, and then this process execs `tally <provider>`.
        if let next = action.reopenAs {
            endChildTree(&child, sweepDetached: false)   // a clear keeps detached jobs
            reopenAs = next
            return .childReplaced
        }
        // `action.repick` RATHER THAN `action.typed`, which is not a rename: the repick is a
        // relaunch, and a session that may be holding an unsent draft is not restarted away from
        // it - the rule `sessionClearMovesAccounts` states about the synchronous move, applied
        // to the one that happens a minute later. Its three answers include CANCELLING an arm an
        // earlier clear left, which is the half that "do not arm" could not say
        // (SessionInputTick.swift, `SessionInputRepick`).
        windowRepick.apply(action.repick, transcript: watcher.transcriptSessionID)
        // What this tick typed is also what the NEXT tick's draft reading has to discount: the
        // child reads those bytes off the terminal and stamps it doing so, and a supervisor that
        // read its own footprints as somebody's draft would paste a stale kill buffer into their
        // composer (SessionInputDraft.swift states the case).
        if action.typed != nil { lastComposerWrite = Date() }
        // A move decided at the landing becomes THIS tick's relaunch, built next door so the
        // rule and its sentence live with the verb (SessionClear.swift). `plan` is nil by
        // construction here: the gate that answered the request refuses every tick that has one
        // (`relaunchPlanned`).
        if let moved = clearBoundaryPlan(action.moveTo, from: account,
                                         primaryModel: effectivePrimary) {
            plan = moved
            // AND THE TICK'S OWN ANSWER MOVES WITH IT. `replacingChild` was taken before this
            // decision existed, when nothing was planned, and both the execution block below
            // and the knock beside it branch on it: left at false, the block would read this
            // plan as one an unresolved fork had stood down, restore, log a hold that is not
            // there and `continue` - having already told the caller its window was moved.
            // A stand-down cannot apply to this plan in any case: what stands one down is an
            // unresolved fork, and a session with one never reaches this landing (that reading
            // is `busy`, so the gate holds the line as the session's own turn).
            replacingChild = true
        }
        // AND THE LINE THAT ANSWERS A 5-HOUR WALL WITHOUT LEAVING THE ACCOUNT
        // (CapLimitReset.swift): the hold decided up beside the handoff kept this tick's move
        // standing down for it, and this is where the command is actually typed - beside the
        // other writers, under the gates they all hold. FIRST of the four that nobody asked
        // for, which is the priority it earns: the other three tell the conversation something,
        // this one stops it being restarted onto another account.
        let resetTyped = applyCapLimitReset(
            &capLimitReset, pendingCap: pendingCap, pid: supervisorPID, childPID: childPID,
            accountLabel: account.label, holding: limitResetHolds,
            // A reserve hold spends this composer's turn for every writer below: nothing Tally
            // types may land on an account under its owner's line with nowhere to go.
            typedAlready: action.typed != nil || reserveHeld, session: board.state,
            quiet: board.quiet,
            turnEnded: turnOver, keyboardIdle: composerIdle,
            relaunchPlanned: replacingChild, draftSuspected: draftSuspected,
            waitingOnPerson: dialogHeld, seen: board.seen)
        // On the same terms as the writers around it: what this tick typed is what the next
        // tick's draft reading has to discount.
        if resetTyped != nil { lastComposerWrite = Date() }
        // AND THE LINE THAT PICKS UP WHERE A WALL CUT THIS CONVERSATION OFF (CapResume.swift):
        // a cap handoff has moved it and the work that 429 interrupted is sitting in the
        // resumed window with nobody to ask for it. Same door and the same gates as the two
        // writers either side of it, plus one of its own - a session waiting on a person is not
        // typed at.
        // BETWEEN THE TWO, which is the priority these three composer writers have: a line
        // somebody ASKED for outranks it, and it outranks news about an account, because work
        // this session lost is the more urgent of the two things nobody asked for.
        // A window whose conversation was copied to this account keeps its offer (B-5936).
        followOwnerCopy(&capResume, conversation: watcher.sessionID(for: "send"),
                        copiedFrom: { watcher.file.flatMap(transcriptCopiedFrom) },
                        pid: supervisorPID, outcome: capResumeOutcome)
        let resumed = applyCapResume(&capResume, pid: supervisorPID,
                                     typedAlready: action.typed != nil || resetTyped != nil
                                         || reserveHeld,
                                     session: board.state,
                                     quiet: board.quiet, turnEnded: turnOver,
                                     keyboardIdle: composerIdle,
                                     relaunchPlanned: replacingChild,
                                     draftSuspected: draftSuspected,
                                     waitingOnPerson: dialogHeld, seen: board.seen,
                                     // Whether that reading covers the whole file yet: a
                                     // prompt past a bounded catch-up is not in it.
                                     caughtUp: watcher.caughtUp,
                                     userTurnAt: watcher.lastUserTurnAt,
                                     // WHICH conversation is in this window right now, which is
                                     // what says the offer still belongs to it: a relaunch that
                                     // started a different one leaves the offer standing, and
                                     // only this reading can tell (CapResume.swift).
                                     conversation: watcher.sessionID(for: "send"),
                                     // The offer's life does not run while that dialog stands, and
                                     // each wait is one line in input.log (B-5936).
                                     ownerDialogStanding: ownerDialog.seenAt != nil,
                                     // A wall's offer under the readiness rules (CapResumeReady.swift):
                                     // a whole empty-composer screen lifts `notReporting`, and an
                                     // offer past its life is kept for this child.
                                     wallRules: true,
                                     blind: capResumeBlind(
                                         pane: paneSource(ProcessInfo.processInfo.environment) != nil,
                                         childAge: Date().timeIntervalSince(launchedAt)),
                                     child: Int32(childPID), childAge: Date().timeIntervalSince(launchedAt),
                                     answeredAt: watcher.lastMainChainEventAt,
                                     composerScreen: {
                                         if case .clear = screenMenu.verdict { return screenMenu.text }
                                         return nil
                                     },
                                     held: { noteCapResumeHold($0, last: &capHoldLogged, pid: supervisorPID) })
        // On the same terms as the two beside it: what this tick typed is what the next tick's
        // draft reading has to discount.
        if resumed != nil { lastComposerWrite = Date() }
        // AND THE LINE THAT WAKES A SESSION WHOSE BACKGROUND WORK A RESTART KILLED
        // (RestartWake.swift): after the cap resume, which already wakes a child it owns.
        let stopped = watcher.lastStoppedTasks
        let woke = applyRestartWake(
            &restartWake, pid: supervisorPID,
            candidate: restartWakeOffer(
                state: restartWake, spawnedByTally: spawnedByTally,
                resumesConversation: resumesConversation, note: childNote,
                launchedAt: launchedAt, notice: stopped,
                answeredAt: watcher.lastMainChainEventAt, userTurnAt: watcher.lastUserTurnAt,
                conversation: watcher.sessionID(for: "send"), caughtUp: watcher.caughtUp,
                capOwnsChild: capResume.isArmed
                    || capResume.nudgedAt.map { $0 >= launchedAt } == true,
                now: tickNow),
            source: stopped == nil ? "roster" : "notice", launchedAt: launchedAt,
            noticeUUID: stopped?.uuid, answeredAt: watcher.lastMainChainEventAt,
            typedAlready: action.typed != nil || resetTyped != nil || resumed != nil
                || reserveHeld,
            session: board.state, quiet: board.quiet, turnEnded: turnOver,
            keyboardIdle: composerIdle, relaunchPlanned: replacingChild,
            draftSuspected: draftSuspected, waitingOnPerson: dialogHeld,
            seen: board.seen, caughtUp: watcher.caughtUp,
            userTurnAt: watcher.lastUserTurnAt, conversation: watcher.sessionID(for: "send"),
            copiedFrom: { watcher.file.flatMap(transcriptCopiedFrom) })
        if woke != nil { lastComposerWrite = Date() }
        // THE SAFETY NET FOR A WINDOW STUCK ON A CAPACITY FALLBACK (OverloadFallback.swift):
        // after the restart wake, before the advisory knocks, the same door and the same gates.
        let reverted = applyOverloadRevert(
            &overloadRevert, ledger: &sessionModelState.gap, pid: supervisorPID, gap: gap,
            providerID: provider.id, mode: overloadRevertMode, hookInstalled: preModelSwitchHook,
            typedAlready: action.typed != nil || resetTyped != nil || resumed != nil
                || woke != nil || reserveHeld,
            session: board.state, quiet: board.quiet, turnEnded: turnSettled,
            keyboardIdle: composerIdle, relaunchPlanned: replacingChild,
            draftSuspected: draftSuspected, waitingOnPerson: dialogHeld,
            seen: board.seen,
            // The settings guard reads the SUPERVISED child's account home, as the request station's does.
            pickModel: { runSessionModelPick($0, draft: $1, environment: environment) })
        if reverted != nil { lastComposerWrite = Date() }
        // AND THE ONE LINE NOBODY ASKED FOR: the account under this session is running out, and
        // the movers above cannot help a session that is busy (QuotaKnock.swift). Same door and
        // the same gates, after the request station rather than beside it - a tick that has just
        // typed somebody's line has spent this composer's turn, and so has one that has just
        // typed the resume above.
        let knocked = applyQuotaKnock(&quotaKnock, pid: supervisorPID, provider: provider.id,
                                      account: account, primaryModel: effectivePrimary,
                                      typedAlready: action.typed != nil || resumed != nil
                                          || resetTyped != nil || woke != nil
                                          || reverted != nil || reserveHeld,
                                      session: board.state,
                                      quiet: board.quiet,
                                      turnEnded: turnOver, keyboardIdle: composerIdle,
                                      relaunchPlanned: replacingChild,
                                      draftSuspected: draftSuspected,
                                      waitingOnPerson: dialogHeld, seen: board.seen,
                                      quarantine: quarantine,
                                      reserves: reserves, steering: steering,
                                      // The reading taken when THIS child was launched, not one
                                      // taken now: a settings.json edited since says nothing
                                      // about the hooks the running process holds.
                                      filing: { quotaKnockFiling })
        // The third writer into this composer, recorded on the same terms as the two above it:
        // what makes the next tick's draft reading right is that EVERY one of them says when it
        // typed, since a supervisor that read its own footprints as somebody's draft would
        // decline the preventive move for the rest of that session's life.
        if knocked != nil { lastComposerWrite = Date() }
        // AND THE ONE LINE THAT IS NOT ABOUT THIS SESSION AT ALL: the machine underneath it is
        // out of memory or out of cores, which the app sampled and published and nothing else
        // here can see (HostHealthKnock.swift). Last of the four writers into this composer,
        // which is the priority it earns: it is the least urgent thing nobody asked for, and a
        // tick that has already typed has spent this terminal's turn, so it waits for the next
        // one. Against a one-minute sample that delay is nothing.
        let hostKnocked = applyHostHealthKnock(
            &hostHealthKnock, pid: supervisorPID,
            typedAlready: action.typed != nil || resumed != nil || knocked != nil
                || reverted != nil
                || resetTyped != nil || woke != nil || reserveHeld,
            session: board.state, quiet: board.quiet, turnEnded: turnOver,
            keyboardIdle: composerIdle, relaunchPlanned: replacingChild,
            draftSuspected: draftSuspected, waitingOnPerson: dialogHeld,
            seen: board.seen,
            // The reading taken when THIS child was launched, for the reason the knock beside
            // it states: a settings.json edited since says nothing about the hooks the running
            // process holds.
            filing: { quotaKnockFiling })
        // Recorded on the same terms as the three above it: every writer into this composer has
        // to say when it typed, or the next tick's draft reading treats its own footprints as
        // somebody's half-written prompt.
        if hostKnocked != nil { lastComposerWrite = Date() }
        // Claude Code's ownership dialog after a move onto another account: put on the record
        // when it stands a minute (SessionOwnerDialogWatch.swift). Every writer above held on it.
        applyOwnerDialogWatch(&ownerDialog, waiting: board.waitingOnPerson || dialogKnown,
                              pane: paneSource(ProcessInfo.processInfo.environment) != nil,
                              probe: screenMenu, pid: supervisorPID, now: tickNow,
                              handoffLog: handoffLog)
        // …and, with the user's switch on, pressed Copy then Continue once (SessionOwnerDialogDrive.swift).
        if applyOwnerCopy(tried: &ownerCopyTried, watch: ownerDialog,
                          enabled: { readOwnerCopySettings().mayPress }, now: tickNow,
                          keyboardIdle: composerIdle, pid: supervisorPID,
                          handoffLog: handoffLog, drive: runOwnerCopy) != nil {
            lastComposerWrite = Date()
        }

        // Execute the tick's one relaunch: terminate the child once, then apply any
        // model/effort/extra flags this plan carries on top of the resumed args. A pending app
        // update rides along on THIS restart instead of waiting for an idle moment that only
        // starts counting again after it (a cap handoff at 06:34 and the self-update it
        // deferred at 06:36, session c80ebeb2, 2026-07-26). Decided before anything is
        // terminated, and against the account the plan moves TO, so the new build resumes the
        // conversation where this handoff is about to put it rather than on the old account.
        // IDLE SLEEP comes last and yields to anything this tick has pending (SupervisorIdleSleep.swift).
        let sleepBusy = plan != nil || replacingChild || appRelaunch.isArmed || pendingCap != nil
            || [action.typed, resetTyped, resumed, woke, reverted, knocked, hostKnocked].contains { $0 != nil }
            || reloadNotice.pending != nil || manualMoves.badge != nil || sessionModelState.badge != nil
            || readSessionInputRequest(sessionKey: supervisorPID).map { $0.epoch > sessionInput.servedBar(for: $0) } == true
        idleSleep.tick(now: tickNow, busy: sleepBusy) {
            IdleSleepSample(sessionID: watcher.transcriptSessionID, transcript: watcher.file,
                            quiet: watcher.isQuiet(followIdleSeconds), keyboardIdle: composerIdle,
                            draftSuspected: draftSuspected)
        }
        return nil
    }
}
