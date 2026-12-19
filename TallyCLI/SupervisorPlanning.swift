import Darwin
import Foundation

extension SupervisorSession {
    func tickMoves() {
        // WHAT THIS SESSION IS DOING, decided before the preventive movers rather than after
        // them, which is a move this package made (2026-08-20) and the reason is one word:
        // `blocked`. Both preventive movers and the turn-boundary one below refuse to restart a
        // session that is waiting on a person, and only this reading can tell them - it is the
        // notice hook, the open `AskUserQuestion` and the quiet reading folded together
        // (SessionStateSync.swift), and no cheaper second opinion may stand in for it.
        //
        // NOTHING IT READS MOVES BETWEEN HERE AND WHERE IT USED TO STAND: the axes come from a
        // pin and a command line the directives station has already settled, and the account
        // and the args are only rewritten at the execution point at the bottom of the tick.
        //
        // IT IS NOT A PUBLISHER, which is what the first version of this note called it and was
        // wrong about (review of e52a436, B2). It takes the watcher `inout` and runs
        // `quietness`, so it LOCATES - rebinding `file` and `hasUnresolvedFork` - it fills the
        // open-call scan cache, it unlinks an answered notice, and it posts a state-change
        // knock. Three things make moving it safe anyway, and they are worth naming because
        // "publisher" was doing that work by assertion:
        //
        //   - THE LOCATE IS NOT THE FIRST OF THE TICK. `observeCapHit` runs `sawCapHit`, whose
        //     first act is `locateFile()`, above every station here; the directives station and
        //     the degradation rescue both locate again through `isQuiet`. One more between them
        //     changes no invariant any of them holds.
        //   - THE ONE ORDERING RULE IN THIS AREA IS INTERNAL TO THE STATION IT PRECEDES. The
        //     window repick requires its id and its window reading to be taken as a pair BEFORE
        //     the `isQuiet` inside `applyProactiveMoves` can relocate under them
        //     (WindowRepick.swift); that pair is still read first inside that function, and a
        //     locate before the station leaves both halves describing the same file.
        //   - THE OTHER TWO EFFECTS ARE POSITION-FREE. Clearing an answered notice is
        //     idempotent and narrowed to the event it judged, and the knock is an invitation to
        //     read a file this call has already written.
        //
        // WHAT DID CHANGE is the distance to `applySessionInput`, whose whole reason for taking
        // this value rather than the file is that it wants the state as of THIS tick: there are
        // now three stations and their file I/O between the reading and that consumer. Same
        // tick, further apart.
        //
        // The model published is the one that ANSWERED the last turn where there is one,
        // falling back to what the child was launched with (SessionContext.swift states why
        // those differ); `axes` also feeds the context publish further down.
        let axes = publishedSessionAxes(pin: sessionModelState.pin, launchArgs: launchArgs,
                                        observed: watcher.lastModel)
        let board = syncSessionState(
            &sessionState, pid: supervisorPID, project: boardProject,
            accountID: account.id, childPid: Int(childPID),
            model: (axes.observedModel ?? axes.runningModel ?? axes.pinnedModel)
                .map(shortModelName),
            // The stamp this process was LAUNCHED with, the same `let` the self-update fold
            // compares against; a fresh read would report the build installed under this
            // supervisor rather than the one it runs (SessionState.swift states the rule).
            supervisorVersion: supervisorVersion,
            watcher: &watcher, keyboardBurstAt: keyboard.lastBurstAt, tracker: &sessionWaits)

        // The two PREVENTIVE movers, lowest priority of the account moves because every block
        // above is repairing something and neither of these repairs anything: the window repick
        // (a session that has just cleared its context is empty, so the restart off a dying
        // account is free) and the idle rebalance (the standing offer for a session nobody
        // clears). Both gated on the recovery fuse; the order between them is a rule, and it
        // lives with them in WindowRepick.swift.
        // WHETHER THIS SESSION'S COMPOSER ALREADY HOLDS SOMETHING, taken ONCE for the three
        // readers below it, from the two facts this process has: a run of keystrokes since the
        // last prompt, and nothing typed by this supervisor since (SessionInputDraft.swift). It
        // is read here, ahead of the preventive movers, because those movers are relaunches and
        // a relaunch ends the composer and the kill buffer of the child it replaces - the same
        // invariant the input station holds when a clear lands, at the other end of the same
        // minute. The transcript was scanned at the top of this tick, so this reading is as
        // fresh here as it was where it used to be taken, and one reading is what stops the two
        // ends of the invariant from ever disagreeing about the same instant.
        // ONE CLOCK FOR EVERY STATEMENT THIS TICK MAKES ABOUT THAT KEYBOARD STAMP (2026-09-02).
        // The draft question here and the drought audit's `session-busy` and `burst-age` fields
        // are three readings of one `lastBurstAt`, and the incident that bounded the first of
        // them is one audit line saying the terminal had been still for two minutes AND that
        // somebody was typing in it. Defaulted clocks leave that contradiction to luck.
        let tickNow = Date()
        let draftSuspected = sessionInputDraftSuspected(burstAt: keyboard.lastBurstAt,
                                                        userTurnAt: watcher.lastUserTurnAt,
                                                        injectedAt: lastComposerWrite,
                                                        childStartedAt: launchedAt,
                                                        now: tickNow)
        // THE BOUNDARY THIS SESSION'S CLAUDE CODE LAST REPORTED, read ONCE for the two stations
        // that consult it: the rebalance below stands down while one is undecided, and the
        // station further down rules on it (TurnBoundaryMove.swift states why the order between
        // them has to be bought this way). One read, so the two cannot disagree about which
        // boundary they are talking about.
        let boundary = readSessionTurnEnd(pid: supervisorPID)
        // AND THIS CHILD'S OWN AGENT ROLL CALL, read ONCE for the two movers that consult it and
        // dropped here if it belongs to the child before this one (AgentRoster.swift: the file
        // is named for the supervisor, which outlives its children, so a relaunch that ended a
        // fan-out leaves ids nothing will ever strike off). The rebalance treats a named worker
        // as a session that has NOT been left alone; the turn-boundary station waits for it.
        // One read, so the two cannot come to disagree about who is working.
        let roster = currentGenerationRoster(pid: supervisorPID, childStartedAt: launchedAt)
        let agentsWorking = rosterReportsWorking(roster)
        let backgroundWorking = rosterReportsBackgroundWork(roster)
        applyProactiveMoves(plan: &plan, repick: &windowRepick, watcher: &watcher,
                            keyboardIdle: { keyboard.idle($0) },
                            draftSuspected: draftSuspected, provider: provider.id,
                            account: account, primaryModel: effectivePrimary,
                            mode: policy.mode, steering: steering,
                            blocked: board.holdsRestart, agentsWorking: agentsWorking,
                            launchArgs: launchArgs,
                            fuseAllows: fuse.allows(),
                            turnBoundaryPending: turnBoundaryPending(turnBoundary,
                                                                    event: boundary),
                            quarantine: quarantine, reserves: reserves)

        // The app updated and Sparkle did not start it again (AppRelaunch.swift). Handed the
        // tick's ONE reading of the installed build rather than taking its own, which is what
        // keeps this station and the two self-update ones below deciding about the same world.
        applyAppRelaunch(&appRelaunch, installed: installedVersion)
        // The app updated under this supervisor and the release raised its floor past this build:
        // replace THIS process with the new one. A routine update is deferred (SelfUpdate.swift).
        // An upgrade on its own is a restart the session was not otherwise paying for, so it
        // waits for a real idle moment; it plans that restart like any other reason and the
        // block below performs the exec, so there is exactly one place the process is replaced.
        // Ahead of the reload check because an upgrade restarts the child too, so a pending
        // reload request is satisfied by the same act instead of costing a second restart.
        // A pending cap does NOT hold it back: that wait lasts as long as the sibling accounts
        // stay dry, so deferring to it never ended, and the capped session was the one session
        // on the machine that could not take a fix (2026-08-06, SelfUpdate.swift). The state
        // rides across the exec instead - `carriedCap` below is what the argv carries. It does
        // wait for background work the restart would kill, even on long runs.
        let childAge = Date().timeIntervalSince(launchedAt)
        if selfUpdateRequired(captured: supervisorVersion, floor: installedFloor),
           allowsFloorRestart(),
           selfUpdateDue(
               captured: supervisorVersion, attempted: selfUpdateAttempted,
               isQuiet: selfUpdateFloorIdle(
                   reloadIdle: reloadQuiet(transcriptQuiet: watcher.isQuiet(followIdleSeconds),
                                           hasTranscript: watcher.hasOwnTranscript, childAge: childAge,
                                           bar: followIdleSeconds,
                                           keyboardQuiet: keyboard.idle(followIdleSeconds)),
                   dialogHeld: board.holdsIdleRestart, draftSuspected: draftSuspected),
               relaunchPlanned: plan != nil || appRelaunch.isArmed,
               uptime: childAge, home: account.launchHome,
               installed: installedVersion) != nil {
            let now = Date()
            let heldBefore = selfUpdateHeldSince
            selfUpdateHeldSince = nextSelfUpdateHeldSince(current: heldBefore,
                                                          working: backgroundWorking, now: now)
            // The raw roster is read only on the ticks that write a line, not on every held one.
            func logHold(_ event: String, heldSince: Date?) {
                let rawRoster = readSessionAgents(pid: supervisorPID)
                appendHandoffLine(selfUpdateHoldLine(
                    pid: supervisorPID, event: event, background: rosterBackgroundCount(roster),
                    heldSince: heldSince,
                    roster: selfUpdateRosterState(rawRoster, childStartedAt: launchedAt),
                    rosterAt: rawRoster?.updatedAt), to: handoffLog)
            }
            if heldBefore == nil, let held = selfUpdateHeldSince { logHold("held", heldSince: held) }
            if selfUpdateHeldSince == nil, board.state == .idle,
               watcher.caughtUp, watcher.liveWork.tasks.isEmpty, !watcher.liveWork.liveCron(now: now),
               watcher.hasOpenToolCall() == false, floorInputClear(now: now),
               selfUpdatePacer.admits(target: installedVersion, pid: supervisorPID, now: now) {
                plan = RelaunchPlan(target: account, reason: "self-update", countsFuse: false)
                logHold("released",
                        heldSince: selfUpdateHeldSince ?? heldBefore)
            }
        }
        if let line = selfUpdateDeferredLine(
               pid: supervisorPID, captured: supervisorVersion, installed: installedVersion,
               floor: installedFloor, logged: &selfUpdateDeferredLogged) {
            appendHandoffLine(line, to: handoffLog)
        }
        // A ROUTINE update, behind the floor one: only for a window the floor does not already
        // require, and only when nobody is in it and nothing the restart would end is running
        // (SelfUpdateRoutine.swift). It plans its restart like any other reason, so the exec is still
        // the one block in SupervisorExecution.swift.
        if plan == nil, !selfUpdateRequired(captured: supervisorVersion, floor: installedFloor) {
            plan = routineSelfUpdatePlan(working: board.state != .idle,
                                         dialogHeld: board.holdsIdleRestart, roster: roster,
                                         relaunchPlanned: appRelaunch.isArmed, childAge: childAge,
                                         installed: installedVersion)
        }

        // `tally reload`: adopt a pending request, or note that it is waiting for this session
        // to go idle. The whole rule, and why it comes last, lives in Reload.swift.
        // `repick`: a reload restart is a free ride off a nearly-dry account, so it offers the
        // same move the block above would make later. Asked lazily, inside the branch that
        // actually restarts, because answering takes this account's one claim for the drought.
        // UNLESS THE ACCOUNT IS SPENT, where the rebalance asks for no claim at all and this
        // ride inherits that for free, through the shared `rebalanceMove` rather than through a
        // path of its own (Rebalance.swift). That is the 2026-08-20 incident's own shape: a
        // reload restarted nine sessions while another session held the drought's claim, so
        // three of them were re-placed onto the very account they were leaving.
        // `isQuiet: true` is not a bypass: the only caller of this closure is the branch reload
        // reaches when its OWN idle gate has already said yes.
        //
        // `carryable` is read HERE and captured, never inside the closure. `watcher` is passed
        // inout to the call the closure belongs to, so `watcher.file` read from within it is a
        // simultaneous access: measured 2026-08-02, that compiles without a word and traps at
        // runtime ("Simultaneous accesses ... modification requires exclusive access"). The
        // locate this reads is the tick's own, run unconditionally by `watcher.sawCapHit()` at
        // the top; reload can locate again inside, so the two can only disagree in the safe
        // direction (this says no, the session stays, the rebalance moves it later).
        let carryable = carryableSession(launchArgs: launchArgs,
                                         sessionLocated: watcher.hasOwnTranscript)
        // The fleet-wide request and this session's own `tally reload --self`, folded into the
        // one request the decision below acts on (ReloadSelf.swift). The own one promises the
        // same account, so while it is pending the restart is not offered to the rebalance.
        let reload = effectiveReloadRequest(
            fleet: readReloadRequest(),
            own: readReloadRequest(from: reloadSelfFile(sessionKey: supervisorPID)),
            served: reloadEpoch)
        applyReloadRequest(plan: &plan, epoch: &reloadEpoch, notice: &reloadNotice,
                           account: account, watcher: &watcher,
                           childAge: Date().timeIntervalSince(launchedAt),
                           keyboardIdle: { keyboard.idle($0) },
                           keyboardBurstAt: keyboard.lastBurstAt,
                           keyboardStampAt: keyboard.lastStamp,
                           carryable: reload.carryable(carryable), request: reload.request,
                           repick: {
                               rebalanceMove(provider: provider.id, account: account,
                                             primaryModel: effectivePrimary, mode: policy.mode,
                                             steering: steering,
                                             // NOT THIS CALLER'S GATE TO HOLD, on the same
                                             // terms as `isQuiet: true` beside it: the child is
                                             // being restarted by the reload whatever this
                                             // answers, so the prompt a blocked session is
                                             // holding is lost either way. All this closure
                                             // decides is WHICH ACCOUNT that restart lands on.
                                             blocked: false,
                                             // NOR THIS ONE, for the same reason: the restart
                                             // is the reload's and it ends whatever is running
                                             // whichever account it lands on.
                                             agentsWorking: false,
                                             isQuiet: true, carryable: carryable,
                                             fuseAllows: fuse.allows(),
                                             quarantine: quarantine, reserves: reserves)
                           })
        plan = plan ?? herdrRecheckPlan(
            &herdrRecheck, account: account, pid: supervisorPID, childAge: childAge,
            transcriptQuiet: watcher.isQuiet(followIdleSeconds), hasTranscript: watcher.hasOwnTranscript,
            keyboardQuiet: keyboard.idle(followIdleSeconds), backgroundWorking: backgroundWorking,
            dialogHeld: board.holdsIdleRestart,
            log: { appendHandoffLine($0, to: handoffLog) })
        // While a reload waits, every stamp the tracker classified and why (KeyboardTrace.swift).
        if keyboardTrace.record(keyboardSeen, queuedEpoch: reloadNotice.epoch) {
            keyboardTrace.write(pid: supervisorPID)
        }
        self.axes = axes; self.board = board; self.tickNow = tickNow
        self.draftSuspected = draftSuspected; self.boundary = boundary; self.roster = roster
        self.agentsWorking = agentsWorking; self.childAge = childAge; self.carryable = carryable
    }
}
