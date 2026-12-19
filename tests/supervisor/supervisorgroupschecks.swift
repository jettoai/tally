import Foundation
// The supervisor suite's group registry; main.swift runs it (kept apart so main.swift stays short).

// TALLY_SUPERVISOR_ONLY=Name[,Name] runs only those groups (names below, original function name minus
// run/Checks), in this order; unset or empty runs all of them. A partial run ends with `PARTIAL RUN`.
// Groups that read state an earlier group leaves behind and so fail alone (each group run alone, 2026-12-12): AuditSink.
let supervisorGroups: [(name: String, run: () -> Void)] = [
    ("SupervisorMain", { runSupervisorMainChecks() }),
    ("NativeModel", { runNativeModelChecks() }),
    ("NativeModelEffort", { runNativeModelEffortChecks() }),
    ("MenuClaim", { runMenuClaimChecks() }),
    ("OverloadRevert", { runOverloadRevertChecks() }),
    ("OverloadReplay", { runOverloadReplayChecks() }),
    ("ModelGap", { runModelGapChecks() }),
    ("DeclaredModel", { runDeclaredModelChecks() }),
    ("MCPPicker", { runMCPPickerChecks() }),
    ("AccountWindow", { runAccountWindowChecks() }),
    ("Picker", { runPickerChecks() }),
    ("PickGrace", { runPickGraceChecks() }),
    ("PickClaim", { runPickClaimChecks() }),
    ("PickHeight", { runPickHeightChecks() }),
    ("PickPalette", { runPickPaletteChecks() }),
    ("PickRow", { runPickRowChecks() }),
    ("PickCircle", { runPickCircleChecks() }),
    ("PickSurface", { runPickSurfaceChecks() }),
    ("PickModifier", { runPickModifierChecks() }),
    ("TallyPrompt", { runTallyPromptChecks() }),
    ("Backstop", { runBackstopChecks() }),
    ("Language", { runLanguageChecks() }),
    ("AuditSink", { runAuditSinkChecks() }),
    ("SessionState", { runSessionStateChecks() }),
    ("IdleSleepC", { runIdleSleepCChecks() }),
    ("LaunchRecord", { runLaunchRecordChecks() }),
    ("Reassert", { runReassertChecks() }),
    ("PinHeldValue", { runPinHeldValueChecks() }),
    ("PinConverge", { runPinConvergeChecks() }),
    ("PinTerminal", { runPinTerminalChecks() }),
    ("LoginSignal", { runLoginSignalChecks() }),
    ("LoginRenewal", { runLoginRenewalChecks() }),
    ("SupervisorFreshness", { runSupervisorFreshnessChecks() }),
    ("TerminalJump", { runTerminalJumpChecks() }),
    ("SessionBoardOrder", { runSessionBoardOrderChecks() }),
    ("ProcessTree", { runProcessTreeChecks() }),
    ("ProcessTreeLine", { runProcessTreeLineChecks() }),
    ("ProcessTreeCensus", { runProcessTreeCensusChecks() }),
    ("SessionGroup", { runSessionGroupChecks() }),
    ("MachineLoad", { runMachineLoadChecks() }),
    // The same rollup as the board now draws it: cards rather than a section above them
    // (ghostboardchecks.swift).
    ("GhostBoard", { runGhostBoardChecks() }),
    // The one suite here that drives a @MainActor store rather than a pure rule: the project rollup's
    // state BETWEEN two ticks is the half no pure function can hold (projectloadchecks.swift).
    ("ProjectLoad", { MainActor.assumeIsolated { runProjectLoadChecks() } }),
    // The same, one question further on: what the rollup finds, and whether it should still be running
    // (orphanchecks.swift). Drives a store too, for the same reason - a kill is a thing that happens
    // BETWEEN two rounds - and nothing in it touches a real process.
    ("Orphan", { MainActor.assumeIsolated { runOrphanChecks() } }),
    ("Footprint", { runFootprintChecks() }),
    ("FootprintPaint", { MainActor.assumeIsolated { runFootprintPaintChecks() } }),
    ("FootprintAlert", { runFootprintAlertChecks() }),
    ("FootprintTrend", { runFootprintTrendChecks() }),
    ("SessionCardEdge", { runSessionCardEdgeChecks() }),
    ("SessionTable", { runSessionTableChecks() }),
    ("AgentRoster", { runAgentRosterChecks() }),
    ("TurnEnd", { runTurnEndChecks() }),
    ("SteeringOff", { runSteeringOffChecks() }),
    ("TurnBoundary", { runTurnBoundaryChecks() }),
    ("WallForecast", { runWallForecastChecks() }),
    ("AutomaticInput", { runAutomaticInputChecks() }),
    ("Drought", { runDroughtChecks() }),
    ("PinPriority", { runPinPriorityChecks() }),
    ("CapResume", { runCapResumeChecks() }),
    ("CapReady", { runCapReadyChecks() }),
    ("CapResumeCarry", { runCapResumeCarryChecks() }),
    ("SelfSwitchResume", { runSelfSwitchResumeChecks() }),
    ("RestartWake", { runRestartWakeChecks() }),
    ("CapHandoffRunway", { runCapHandoffRunwayChecks() }),
    ("SelfUpdateBackground", { runSelfUpdateBackgroundChecks() }),
    ("SelfUpdatePacing", { runSelfUpdatePacingChecks() }),
    ("CapLimitReset", { runCapLimitResetChecks() }),
    ("SessionInput", { runSessionInputChecks() }),
    ("SessionSend", { runSessionSendChecks() }),
    ("SessionSendWait", { autoreleasepool { runSessionSendWaitChecks() } }),   // the Codex lookup spawns helpers whose pipes only a pool frees (fdleakchecks.swift counts pipes)
    ("SessionSendPhase", { autoreleasepool { runSessionSendPhaseChecks() } }),
    ("SessionProject", { runSessionProjectChecks() }),
    ("SendAddress", { runSendAddressChecks() }),
    ("TargetRefusal", { runTargetRefusalChecks() }),
    ("ControlRefusal", { runControlRefusalChecks() }),
    ("LineVerdict", { runLineVerdictChecks() }),
    ("ExactSend", { runExactSendChecks() }),
    ("ExactSendRace", { runExactSendRaceChecks() }),
    ("WritePermit", { runWritePermitChecks() }),
    ("InterruptServe", { runInterruptServeChecks() }),
    ("CodexInterruptServe", { runCodexInterruptServeChecks() }),
    ("TerminalHost", { runTerminalHostChecks() }),
    ("SessionSendVerb", { runSessionSendVerbChecks() }),
    ("SessionList", { runSessionListChecks() }),
    ("SessionStartRoster", { runSessionStartRosterChecks() }),
    ("SessionClear", { runSessionClearChecks() }),
    ("SessionModel", { runSessionModelChecks() }),
    ("SessionModelTmux", { runSessionModelTmuxChecks() }),
    ("SessionModelWait", { runSessionModelWaitChecks() }),
    ("SessionModelReceipt", { runSessionModelReceiptChecks() }),
    ("SessionModelRecord", { runSessionModelRecordChecks() }),
    ("ProviderReopen", { runProviderReopenChecks() }),
    ("CodexHandoff", { runCodexHandoffChecks() }),
    ("CodexSelfUpdate", { runCodexSelfUpdateChecks() }),
    ("CodexSelfUpdateEvidence", { runCodexSelfUpdateEvidenceChecks() }),
    ("SelfUpdateRoutine", { runSelfUpdateRoutineChecks() }),
    ("CodexWall", { runCodexWallChecks() }),
    ("DraftStash", { runDraftStashChecks() }),
    ("QuotaKnock", { runQuotaKnockChecks() }),
    ("DialogGate", { runDialogGateChecks() }),
    ("DialogGateReading", { runDialogGateReadingChecks() }),
    ("ScreenMenu", { runScreenMenuChecks() }),
    ("OwnerDialog", { runOwnerDialogChecks() }),
    ("OwnerCopy", {
#if TALLY_OWNER_DIFF
        OwnerDiff.scope = "other"
#endif
        runOwnerCopyChecks()
    }),
    ("OwnerProof", {
#if TALLY_OWNER_DIFF
        OwnerDiff.scope = "proof.static"
#endif
        runOwnerProofChecks()
    }),
    ("OwnerCopyReplay", {
#if TALLY_OWNER_DIFF
        OwnerDiff.scope = "other"
#endif
        runOwnerCopyReplayChecks()
    }),
    ("OwnerCopyAddress", { runOwnerCopyAddressChecks() }),
    ("OwnerFirstLaunch", { runOwnerFirstLaunchChecks() }),
    ("OwnerCopyDefault", { runOwnerCopyDefaultChecks() }),
    ("ReserveMover", { runReserveMoverChecks() }),
    ("KnockChannel", { runKnockChannelChecks() }),
    ("KnockHook", { runKnockHookChecks() }),
    ("WaitTracker", { runWaitTrackerChecks() }),
    ("WaitAnswer", { runWaitAnswerChecks() }),
    ("WaitSpool", { runWaitSpoolChecks() }),
    ("CoalescingGate", { runCoalescingGateChecks() }),
    ("TaskListPin", { runTaskListPinChecks() }),
    ("FDLeak", { runFDLeakChecks() }),
    ("CodexPump", { runCodexPumpChecks() }),
    ("SupervisorDeathReport", { runSupervisorDeathReportChecks() }),
    // Every notification opens with the event's clock time (Tally/Core/SystemAlert.swift).
    ("SystemAlertStamp", {
        let alertAt = Date(timeIntervalSince1970: 23 * 3_600 + 59 * 60)
        check("an alert body opens with the event's clock time",
              SystemAlert.stampedBody("CPU 100%", at: alertAt).hasPrefix(AppLocale.shortTime(alertAt))
                  && SystemAlert.stampedBody("CPU 100%", at: alertAt).hasSuffix("CPU 100%"))
        check("and the one delivery path stamps every body before asking for authorization",
              ((try? String(contentsOfFile: "Tally/Core/SystemAlert.swift", encoding: .utf8)) ?? "")
                  .components(separatedBy: "requestAuthorization").first?
                  .contains("let body = stampedBody(body, at: at)") == true)
    }),
    ("WindowStatus", { runWindowStatusChecks() }),
    ("IdleSleep", { runIdleSleepChecks() }),
    // LAST, because it registers the capture flag in this process's defaults and everything after it
    // would then be running in demo mode (`demoboardchecks.swift` says so at its own head).
    ("CodexTerminalReply", { runCodexTerminalReplyChecks() }),
    ("CodexInput", { runCodexInputChecks() }),
    ("CodexWindowState", { runCodexWindowStateChecks() }),
    ("SessionPanel", { MainActor.assumeIsolated { runSessionPanelChecks() } }),
    ("DemoSessionBoard", { runDemoSessionBoardChecks() }),
    ("OwnerParity", { runOwnerParityChecks() }),
]
