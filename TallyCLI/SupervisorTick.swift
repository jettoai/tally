import Darwin
import Foundation

// One poll tick, in five stations that each take over where the one before left off. What a station
// declares and a later one reads is stored on the session at the station's end (the `self.x = x`
// lines); the order the stations run in is the order the tick has always had.

extension SupervisorSession {
    /// ONE POLL TICK, and a function rather than the loop's own body so that the loop can run it
    /// inside an `autoreleasepool`: neither `continue` nor `break` crosses a closure boundary, so
    /// the two escapes it used to spell are `TickOutcome` values now (SupervisorRuntime.swift).
    ///
    /// WHY THE POOL. Swift wraps only `main`, and that pool drains when the process exits - which
    /// for a supervisor is days later, or never. Every Foundation temporary a tick made therefore
    /// stood for the life of the session: above all the `NSURL`s and the prefetched `_FileCache`
    /// behind each one from the transcript-directory passes the idle gates run
    /// (TranscriptFork.swift), 979 bytes per directory entry, about 3.3 passes per tick, 30 ticks
    /// a minute. Measured on a live supervisor 2026-08-19: 16.5 MB/min against a 169-file project
    /// directory, matched within 20% on five processes, and 47 GB on the one that had gone
    /// longest without a self-update exec - which was the only event that ever gave it back,
    /// because it replaces the process image. Six of those took the machine down.
    ///
    /// `leaks(1)` reports nothing here, and that is why it stood for 25 versions: every one of
    /// those objects is reachable from the pool's own pages, so none of them is leaked in the
    /// sense that tool means. The oracle is the slope of the footprint, not a leak report
    /// (tests/supervisor/footprintchecks.swift asserts the slope, and this pool with it).
    @inline(never)
    func tick() -> TickOutcome {
        tickReadings()                                    // here
        tickMoves()                                       // SupervisorPlanning.swift
        tickDecision()                                    // SupervisorDecision.swift
        if let outcome = tickInput() { return outcome }   // SupervisorInput.swift
        let outcome = tickExecution()
        if case .keepPolling = outcome { tryLiveUpgrade() }
        return outcome                            // SupervisorExecution.swift
    }

    func tickReadings() {
        syncSessionLaunchPin(sessionModelState.pin, recorded: &recordedPin, pid: supervisorPID)
        // WHICH BUILD IS INSTALLED, read ONCE for the three stations that compare against it:
        // the app-relaunch watch, the standalone self-update and the fold that rides on somebody
        // else's restart. All three used to take it from their own defaulted
        // `supervisorBuildVersion()`, which resolves the bundle's plist on every call - so a
        // Sparkle swap landing between two of those calls inside ONE tick had the three
        // stations deciding about different worlds: the arming station could see the app
        // present under the old version while the self-update beside it already read the new
        // one. One reading per tick makes that impossible rather than unlikely.
        //
        // NOT `supervisorVersion`, which is this process's own captured build and must stay
        // captured (SessionState.swift states why a fresh read there reports the build this
        // supervisor is about to become). This is the other side of the same comparison: what
        // is on disk right now.
        let (installedVersion, installedFloor) = installedBuild()
        // Before any relaunch decision reads it: every gate below asks the same tracker, and it
        // only learns anything by being given each tick's reading.
        // Focus changes the app recorded (FocusEvents.swift) keep a terminal's focus reports
        // from ending a burst; read only when a stamp is due to be classified.
        warnMuted = identityWaitLogged != nil
        let keyboardSeen = keyboard.observe(stamp: lastKeyboardInput(), now: Date(),
                                            focusEvents: { readFocusEvents() })
        // THREE READINGS OF ONE POLICY, and the difference between them is a pin. `fleetPolicy`
        // is what the app and this project declare; `moving` is that with a pin RELEASED when
        // the account it names has nothing left (DroughtWatch.swift), which is the reading
        // everything that moves this session is judged by; and `policy` is `moving` with this
        // SESSION's own pin over it - a pinned session is not rebalanced, not rescued, and not
        // re-picked (`sessionPolicy`, SessionSwitch.swift). The last is derived inside
        // `applySessionDirectives` below rather than here, because that call can create or
        // release the pin, and every mover after it must read the pin the session has once it
        // returns. The cap handoff is the one reader that gets `moving` rather than `policy`,
        // because it is the one move a session pin may not stop (`capReading`).
        // The APP's own document, read before either overlay: `effectivePolicy` turns a project
        // account into `manual` and `sessionPolicy` turns a session pin into `manual`, so a
        // policy read through either can no longer say `off` at all, and the observe-only gate
        // has to be asked of the file the user set (AutoSteering.swift; `runLaunchDir` asks it
        // the same way for the shim).
        let appPolicy = launchPolicy(provider.id)
        // A profile written since the last tick restates what this session should run, even to
        // the value it already has (FollowAdoption.swift, #623): read BEFORE the policy below.
        noteProjectReasserted(stamp: &projectStamp, project: &project, gap: &sessionModelState.gap,
                              providerID: provider.id, key: projectKey)
        let fleetPolicy = effectivePolicy(appPolicy, project: project)
        /// What each account's owner keeps for their own browser use, from the same document
        /// and on the same terms as the policy above: read once here and handed to every mover
        /// that picks an account, because a reserve read twice in one tick is two answers to
        /// one file (AccountReserve.swift). Nine readers, one reading - the same argument
        /// `steering` makes one line down.
        let reserves = accountReserves()
        /// Whether Tally may choose an account for this session at all, this tick. Read once,
        /// here, and handed to every mover that would pick one: nine of them, and a gate spelled
        /// nine times is nine gates that can come to disagree about one file.
        let steering = supervisorMaySteerAccounts(appMode: appPolicy.mode)
        // What THIS session is expected to run: its own pin first, then its command line, then
        // the configured default (`sessionPrimaryModel`, SessionModel.swift). Read by the drift
        // monitor and the degradation paths. Safe to take before the ACCOUNT pin is folded in
        // above: that one never touches the model, so both readings answer this identically.
        var effectivePrimary = sessionPrimaryModel(pin: sessionModelState.pin,
                                                   launchArgs: launchArgs,
                                                   providerID: provider.id,
                                                   policy: fleetPolicy)
        // WHAT THE ACCOUNT A PIN NAMES IS WORTH, and therefore what that pin is still worth
        // (DroughtWatch.swift owns the whole rule): naming an account says which one this
        // conversation belongs on, never that it should sit on an empty one. The reading is
        // taken at most every 30s because the movers below refuse a pinned session BEFORE they
        // read the snapshot, which is what keeps a 2s poll free.
        //
        // `pinned` IS THE ACCOUNT THE PIN NAMES, NOT THE ONE UNDER THE SESSION, which is the
        // difference between a release that lasts the drought and a restart loop: judged on the
        // account it moved TO, the release lapses on the first reading after the move and the
        // pin switch drags the session straight back (DroughtWatch.swift walks the four steps).
        // Asked THROUGH `sessionPolicy` rather than by spelling its precedence again here: it
        // is the one rule for how a session pin lies over the fleet's reading, and a second copy
        // of that rule is how this station and the movers would come to disagree about which
        // account a session is pinned to. A `tally switch` served later in THIS tick is read on
        // the next one, two seconds later.
        drought.observe(provider: provider.id, account: account, primaryModel: effectivePrimary,
                        pinned: sessionPolicy(fleetPolicy,
                                              sessionPin: manualMoves.sessionPin)
                            .pinnedAccountID,
                        quarantine: quarantine, reserves: reserves)
        /// WHICH SCOPE is holding this session on its account, for the two surfaces that show
        /// it (the status line inside Claude Code, the app's session board). Taken here, where
        /// the three pins are folded, because this is the only place the fold exists: `manual`
        /// on the policy below no longer says which of them said so, which is the same reason
        /// the release one line down is asked the app's own mode. `manualMoves.sessionPin` is
        /// this tick's pin only after `applySessionDirectives` has run; the publish that reads
        /// this happens after it, and the value is re-derived there.
        /// Whether the pins over this session yield this tick, whichever scope set them: the
        /// account they name is out of quota or under its owner's line (DroughtWatch.swift).
        let pinYields = pinYieldsToSpentAccount(pinnedSpent: drought.pinnedSpent,
            pinnedUnderReserve: drought.pinnedUnderReserve && !spendReserve)
        /// B-1213: under its owner's line with nowhere to go, the session is HELD - nothing
        /// Tally types reaches it - and the hold is written down once per hold.
        let reserveHeld = reserveHoldsSession(underReserve: drought.underReserve,
                                              hasTarget: drought.hasTarget,
                                              spendReserve: spendReserve)
        if reserveHeld, !reserveHoldLogged {
            appendHandoffLine(reserveHoldLine(pid: supervisorPID, account: account.label,
                                              cwd: cwd), to: handoffLog)
        }
        reserveHoldLogged = reserveHeld
        /// The fleet's policy as everything that MOVES this session judges it. The pin switch
        /// reads it too, which is the half that matters: released, it stands down instead of
        /// dragging the session straight back onto the account a mover just carried it off.
        let moving = pinReleasedPolicy(fleetPolicy, yielding: pinYields)
        var policy = moving
        // The single relaunch this tick will perform, if any. Reasons fire in priority order
        // (pin > cap > degradation > fallback) and the FIRST owns the account move; a follow
        // adoption only folds its model/effort onto that target. Executed once at the tick's
        // end, so a cap and a Settings Apply landing together kill the child exactly once.
        var plan: RelaunchPlan?
        // What the planners below may commit while they plan, read before the first of them
        // runs. A tick that ends up standing its relaunch down (the unresolved-fork hold at the
        // bottom) has to hand all of it back, or the work is not deferred but lost: the reload's
        // served epoch is the case that proved it (StandDown.swift).
        let committed = TickCommitments(reloadEpoch: reloadEpoch, reloadNotice: reloadNotice,
                                        followState: followState, fallbackApplied: fallbackApplied,
                                        restatedAt: sessionModelState.gap.restatedAt)
        // The safeguard restore's handled-record is a FILE, so no value snapshot can give it
        // back. It is carried from the decision to the execution point instead and written only
        // if the relaunch happens (SafeguardDrift.swift). Tick-local like the plan it belongs
        // to: a stand-down drops it by going out of scope, with nothing to undo.
        var safeguardRecord: PendingSafeguardRecord?
        /// A served `tally switch`, on the same terms: written only if the relaunch happens, so
        /// a stand-down leaves the request pending (SessionSwitch.swift).
        var switchRecord: PendingSwitchConsumption?
        /// A served `tally model`, on those same terms (SessionModel.swift).
        var modelRecord: PendingModelConsumption?

        // Where this conversation is, FIRST, so no gate below has to fall back on the mtime
        // guess to find out (TranscriptIdentity.swift owns the whole rule).
        // (Steps 1 to 4 of the tick: SupervisorIdentity.swift. The status line's own adoption stays
        // the whole answer for a window with no channel.)
        arbitrateIdentity(&watcher)
        // And the conversation a pending request names, for the same reason and in front of the same
        // scan: a cap in a file nobody vouched for is read only once somebody has (RequestTranscript.swift).
        let askedToMove = readSwitchRequest(sessionKey: supervisorPID)
        let askedForModel = readModelRequest(sessionKey: supervisorPID)
        adoptPendingRequestTranscripts(
            watcher: &watcher, sessionKey: supervisorPID,
            requests: [(askedToMove?.epoch ?? 0, askedToMove?.transcriptID, manualMoves.servedEpoch),
                       (askedForModel?.epoch ?? 0, askedForModel?.transcriptID, sessionModelState.servedEpoch)])
        // Cap recovery has top priority: the transcript is scanned BEFORE any relaunch path
        // (pin, switch, follow, rescue, fallback), because a relaunch resets the watcher's
        // `since` and would filter the cap event as old history and lose it (2026-07-24). The
        // whole rule lives in CapDetection.swift; the window that capped is the one this session
        // runs, which `effectivePrimary` above already answered.
        observeCapHit(pendingCap: &pendingCap, quarantine: &quarantine, watcher: &watcher,
                      account: account, primaryModel: effectivePrimary)
        // A wall left unread for want of a witness says so once, so "why did this window not react to
        // its cap" has an answer in the log (`grep cap=withheld`).
        if watcher.capWithheld, !watcher.capWithheldNoted {
            watcher.capWithheldNoted = true
            appendHandoffLine(capWithheldLine(pid: supervisorPID, account: account.label, cwd: cwd),
                              to: handoffLog)
        } else if !watcher.capWithheld {
            watcher.capWithheldNoted = false
        }
        // WHAT THIS CONVERSATION HAS BEEN TOLD ABOUT ITS ACCOUNT'S WEEKLY SESSION-LIMIT RESET,
        // folded into that account's shared record whoever typed the line: Tally's own station
        // below, the panel's button, or somebody's hands (CapLimitReset.swift). Beside the cap
        // scan because it reads the same tail, and before the handoff because the record it
        // writes is what the hold one line down consults.
        observeLimitReset(watcher.confirmedLimitReset, folded: &limitResetFolded,
                          accountID: account.id)
        // AND WHETHER THIS TICK'S HANDOFF MUST STAND DOWN while that reset answers the wall in
        // place. Here, where the handoff is decided, rather than beside the writers further
        // down: a hold asked after the handoff has planned its relaunch is a hold that arrives
        // too late to prevent one. It asks nothing about the composer, which is why it can be
        // this early; the typing happens beside the other composer writers, under their gates.
        let limitResetHolds = capLimitResetHold(
            &capLimitReset, pendingCap: &pendingCap, accountID: account.id,
            accountLabel: account.label, pid: supervisorPID, childPID: childPID,
            // Where a typed line would land on this login: no dialog, a reset dialog (stop
            // before typing), or no command at all (ClaudeResetFlags.swift).
            path: {
                claudeLimitResetPath(features: account.launchHome
                    .flatMap { try? Data(contentsOf: claudeStateFile(forConfigDir: URL(fileURLWithPath: $0))) }
                    .flatMap(claudeCachedFeatures(inState:)))
            },
            resetState: { limitResetEffective(readLimitReset(accountID: account.id)) },
            observed: watcher.confirmedLimitReset,
            // The whole snapshot pair, and the row's own freshness with it: a number held over
            // from a poll that failed, or from an app that stopped publishing, is not what the
            // weekly floor may spend a once-a-week credit against (`capLimitResetWeekly`).
            weeklyRemaining: { capLimitResetWeekly(loadSnapshot(), accountID: account.id) },
            // And what a landed reset falsifies besides the cap: the quarantine this session
            // wrote when the wall landed, session-local map and shared file both.
            clearQuarantine: { model in
                releaseQuarantine(account.id, model: model, sessionLocal: &quarantine)
            }, underReserve: drought.underReserve && !spendReserve)

        // Model-drift observation: surface a Fable safeguard fallback and gate the
        // quota-degradation paths below with `drift.isActive` (DriftMonitor.swift).
        observeDrift(&drift, watcher: &watcher, primary: effectivePrimary, pid: supervisorPID)

        // Our own `/model` is spent BEFORE the adoption below can read it as a person's choice:
        // a capacity fallback that answered the turn after it would otherwise be pinned. The
        // order is the rule; the claim itself is the ledger's (ModelGapAttribution.swift).
        sessionModelState.gap.settleOwnCommand(typedAt: overloadRevert.ownCommandSince,
                                               typedModel: overloadRevert.ownCommandModel,
                                               confirmedAt: overloadRevert.confirmedCommandAt,
                                               commandAt: watcher.lastModelCommandAt,
                                               args: watcher.lastModelCommandArgs, now: Date(),
                                               viaMenu: overloadRevert.ownCommandViaMenu)
        // WHY THE SESSION MAY BE RUNNING A MODEL OTHER THAN THE ONE IT WAS MEANT TO: attributed
        // once, here, before anything below acts on the gap, and logged when the cause changes
        // (ModelGapAttribution.swift). The degradation movers and the switch back read it.
        let gap = tickModelGap(state: &sessionModelState,
                               followLive: followBeyondPin(follow, sessionModelState.pin).any,
                               watcher: watcher,
                               driftActive: drift.isActive, typedModel: typedModel,
                               policyModel: fleetPolicy.model, projectDeclares: project.model != nil,
                               executing: launchPrimaryModel(launchArgs, providerID: provider.id),
                               spawnedAt: launchedAt,
                               quotaEvidence: { modelGapQuotaEvidence(accountID: account.id, loaded: loadSnapshot()) },
                               writeLog: provider.id == "claude")

        // Where this session runs and what it runs there: a `tally switch` or a panel pin, a
        // `tally model`, and the launch default it follows when told neither. All three
        // together because the ORDER between them is a rule, and it lives with them in
        // SessionDirectives.swift. Everything below yields to them by being gated on
        // `plan == nil`; the two records are committed at the execution point like the
        // safeguard's.
        applySessionDirectives(plan: &plan, moves: &manualMoves, switchRecord: &switchRecord,
                               model: &sessionModelState, modelRecord: &modelRecord,
                               follow: &followState, following: follow, policy: &policy,
                               steering: steering,
                               account: account, providerID: provider.id,
                               launchArgs: launchArgs, primaryModel: &effectivePrimary,
                               quarantine: quarantine, reserves: reserves,
                               fuseAllows: fuse.allows(),
                               watcher: &watcher, gap: gap,
                               childAge: Date().timeIntervalSince(launchedAt),
                               keyboardIdle: { keyboard.idle($0) },
                               heldElsewhere: { conversationHolders(in: cwd, excluding: supervisorPID)[$0] })
        // AND AGAIN, because the station above can have folded a SESSION pin in
        // (`sessionPolicy`), which lands as a fresh `manual` over the reading taken a moment
        // ago. The release is about the account being empty, which is as true of the session's
        // own pin as of the project's. Idempotent when nothing was pinned.
        policy = pinReleasedPolicy(policy, yielding: pinYields)

        // Cap handoff / wait: a pending cap outranks follow, rescue and fallback for the account
        // MOVE (the pin switch above still wins), and it is the only mover a session pin does
        // not stop - though a hand-pinned session is first offered the fallback pairing on the
        // account it is on. CapDetection.swift; rescue/fallback stay gated by `plan == nil`.
        // `moving` rather than `fleetPolicy`: a pin over an account that is out of quota reads
        // as `auto` here whichever scope set it, so a cap can carry the session off it
        // (2026-08-21 for project pins, B-1540 for the app's own). In every other respect it
        // is the fleet's own reading.
        applyCapHandoff(plan: &plan, pendingCap: &pendingCap, account: account,
                        providerID: provider.id, fleet: moving, steering: steering,
                        sessionPin: manualMoves.sessionPin,
                        modelPinned: sessionModelState.isPinned, quarantine: quarantine,
                        fuseAllows: fuse.allows(), reserves: reserves,
                        heldByLimitReset: limitResetHolds)

        // The session's ACTUAL model is no longer the one it was launched for (claude fell back
        // server-side - e.g. the flagship weekly ran dry). Two ordered answers, at most one per
        // tick: move to a sibling that can still serve the model, else accept the configured
        // fallback pairing here. Both rules, and why they skip a safeguard drift, live in
        // ModelDegradation.swift.
        // Whether anything but quota explains the gap is `gap`'s answer (a safeguard drift, a
        // capacity fallback of any trigger, a person's or our own `/model`): the movers act only
        // when it says nobody else owns it (ModelGapAttribution.swift).
        applyDegradationRescue(plan: &plan, watcher: &watcher, gap: gap, policy: policy,
                               account: account, providerID: provider.id,
                               primaryModel: gap.declared ?? effectivePrimary, quarantine: quarantine,
                               steering: steering, fuseAllows: fuse.allows(),
                               reserves: reserves)
        applyFallbackProfile(plan: &plan, applied: &fallbackApplied, watcher: &watcher,
                             gap: gap, policy: policy, account: account,
                             primaryModel: gap.declared ?? effectivePrimary)

        // Safeguard-fallback restore: the API fell this session onto a fallback model and left
        // it at its own default depth, so put the declared depth back at an idle moment - on
        // the fallback model, never back on the one that tripped it (SafeguardDrift.swift).
        applySafeguardRestore(plan: &plan, drift: &drift, record: &safeguardRecord,
                              watcher: &watcher, account: account,
                              policy: policy, launchArgs: launchArgs,
                              fuseAllows: fuse.allows(), pid: supervisorPID,
                              keyboardIdle: { keyboard.idle($0) })

        self.installedVersion = installedVersion; self.installedFloor = installedFloor
        self.keyboardSeen = keyboardSeen; self.appPolicy = appPolicy; self.fleetPolicy = fleetPolicy
        self.reserves = reserves; self.steering = steering; self.effectivePrimary = effectivePrimary
        self.reserveHeld = reserveHeld; self.policy = policy; self.plan = plan
        self.committed = committed; self.safeguardRecord = safeguardRecord
        self.switchRecord = switchRecord; self.modelRecord = modelRecord
        self.limitResetHolds = limitResetHolds; self.gap = gap
    }
}
