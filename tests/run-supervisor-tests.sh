#!/bin/bash
# Compiles the supervisor's transcript watcher (model tracking guards) with a small assertion
# harness and runs it. No Xcode test target needed; exits non-zero on failure.
#
# COUNTING THE ASSERTIONS: `command grep -c '^PASS:'`, anchored, and never a bare `grep PASS`. This
# harness prints to the terminal a supervised session is already using, so Tally's own runtime log
# lands in the same stream: a line like `PASS[tally] cap hit -> handing off to B` is not an
# assertion and an unanchored count adds it. The number in a commit message is only as good as the
# command that produced it, and a bare count is off by however many of those the run happened to
# catch (05cde88 published one such number, and the commit after it copied it).
#
# ProcessFootprintStore/ProcessFootprintTiming are COMPILED here rather than only read as strings
# (2026-09-02). The sampling pass itself still cannot be driven from a harness - it walks the real
# process table and reads a real roster - so what the two files were asserted with was source-string
# locks, and those say a line is present rather than what it computes. One step of the pass IS
# reachable on its own, being handed everything it needs: what every card says once every card has
# been read (`painted`, footprintpaintchecks.swift). Measured before it was written: with that step
# gutted to `return ([:], [:])` this whole suite stayed green.
#
# SessionProcessGroups/MachineLoadRollup are the two halves of machine-load attribution: which
# session a re-parented job belongs to, and which project everything else is working in. The second
# is in the list for SessionSidecar.swift as well as for its own checks - the sidecar reads a
# conversation id off `<pid>.transcript` and asks that file whether it IS one.
#
# ProjectPolicy.swift is in the list because a tick lays this project's launch profile over the
# app policy it re-reads (TallyCLI/ProjectPolicy.swift); GitRepoRoot.swift is the repo identity
# that profile is keyed by, and StatusReport/UsageAdvisor come along because the profile also
# publishes itself into `tally status --json`.
#
# PickClaimGate is which build may answer the machine's picks (app-side, so the CLI target does not
# compile it the way it compiles the contract beside it); CaptureLaunch comes with it because that
# gate asks it two things: which flag hands the capability back to a build nobody installed, and how
# long that lasts (`pickClaimOverrideLifetime`).
#
# The Model*/SessionModel/SessionDirectives files are `tally model`, which is the same shape one
# axis over: a request file, a tick decision, and the CLI surfaces that write one. LaunchAxisNames
# is the shared effort enumeration both targets compile, and ResuperviseContract is the exec
# contract the self-update tests already assert (it was split out of SelfUpdate.swift).
#
# SessionRosterFreshness is the board's "which supervisor build is watching this" reading, split off
# the store on size; BuildVariant comes with it, being where the installed version it compares
# against is read from (and where the demo fixtures' lagging version is derived from), and
# SupervisorVersionStamp is where that reading comes FROM on a live machine: the build stamped into
# the supervisor's child at spawn, which is the half that reaches supervisors older than the state
# record's own field.
#
# DemoSessions.swift is the session board's capture fixtures (demoboardchecks.swift); DemoUsage and
# the five files after it are what IT needs to compile: the enum those fixtures extend, the usage
# model its account fixtures are built from, the fleet rate and the token sample it fabricates, and
# the localisation the token names go through. That is a bigger dependency than a fixture file
# suggests, and it buys the fixtures being EXERCISED rather than read: what a card would be handed
# is asserted directly, which is the only way to state that no field of a real session survives
# onto a screenshot. The two other suites that compile DemoUsage.swift need none of this, which is
# why the session fixtures are a file of their own.
#
# The HostHealth* files are the machine-health watch, and they are here for two different reasons.
# The supervisor's own tick runs its knock station (HostHealthKnock.swift), and the footprint timer
# this suite already compiles is what drives the app-side sampler, so ProcessFootprintTiming.swift
# will not build without the monitor behind it. SystemAlert.swift comes with the monitor, being the
# one notification call it makes.
# The tmux priority guard (TmuxPriority*.swift) is compiled here for the same reason: the footprint timer ticks it.
#
# Usage.swift is compiled for two string constants rather than for any behaviour: `tally help` is
# the surface `tally send` had to be added to, and the assertion that it WAS is a string check
# (sessionsendverbchecks.swift). The statusline suite owns the other half of that contract - that
# every command the text documents is a command the dispatch answers.
#
# TrustSeed.swift and TrustSeedRelaunch.swift are here because the spawn loop now seeds this
# folder's trust into the home it is launching onto (2026-09-03): the act itself is asserted next
# to its neighbours in tests/addshare, and what this suite compiles them for is the audit line and
# the fact that Supervisor.swift will not build without them.
#
# OverloadFallback.swift/OverloadRevert.swift are the capacity-fallback reading (`model_fallback`) the transcript watcher
# parses and the two degradation movers consult (overloadrevertchecks.swift, overloadreplaychecks.swift).
#
# PreSpawnHook.swift is here for the same reason: both spawn gates call it (issue #7). Its own
# behaviour is asserted in tests/prespawn against a real /bin/sh.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PWD/tests/bin:$PATH" # the swiftc shim: rebuilds only the sources that changed
# The window state judge (TallyCLI/ClaudeWindowState.swift) is the Rust crate claude-state behind UniFFI.
# The generated bindings see the core through a bridging header rather than the TallyRustCore module
# on purpose: with the module importable every other file in this suite would switch to the Rust
# transcript scan too, and this suite measures the Swift one.
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
# tests/ownerparity/run.sh sets these: the old reader compiled in, and optionally a mutated Rust build.
# shellcheck disable=SC2086
# The feature `test-clock` is on for this build only (a hand-driven clock for tests/supervisor/writepermitchecks.swift),
# in its own target dir so nothing that ships or generates bindings reads it.
(cd rust && CARGO_TARGET_DIR="${OWNER_PARITY_TARGET_DIR:-target/test-clock}" cargo build --quiet --locked -p tally_ffi --features "test-clock${OWNER_PARITY_CARGO_FEATURES:+,$OWNER_PARITY_CARGO_FEATURES}")
# Legacy presence fixtures use this process as a real tally owner.
out=$(mktemp -d)/tally
# shellcheck disable=SC2086
swiftc ${OWNER_PARITY_FLAGS:-} ${OWNER_PARITY_EXTRA:-} -import-objc-header rust/include/tally_uniffi.h -L "${OWNER_PARITY_TARGET_DIR:-rust/target/test-clock}/debug" -ltally_ffi -o "$out" tests/supervisor/main.swift tests/supervisor/supervisorgroupschecks.swift tests/supervisor/splitsource.swift tests/supervisor/registrysupport.swift tests/supervisor/supervisormainchecks.swift \
  tests/supervisor/reloadchecks.swift tests/supervisor/relaunchfoldchecks.swift tests/supervisor/pinheldvaluechecks.swift tests/supervisor/pinconvergechecks.swift tests/supervisor/pinterminalchecks.swift \
  tests/supervisor/capgatechecks.swift tests/supervisor/capresetchecks.swift \
  tests/supervisor/capselfupdatechecks.swift tests/supervisor/capresumecarrychecks.swift \
  tests/supervisor/caphandoffrunwaychecks.swift tests/supervisor/selfupdatebackgroundchecks.swift \
  tests/supervisor/selfupdatepacingchecks.swift \
  tests/supervisor/caplimitresetchecks.swift \
  tests/supervisor/forkchecks.swift tests/supervisor/requesttranscriptchecks.swift \
  tests/supervisor/requestforwardchecks.swift tests/supervisor/transcriptidentitychecks.swift tests/supervisor/pickerobservechecks.swift tests/supervisor/identitygatechecks.swift tests/supervisor/capidentitychecks.swift \
  tests/supervisor/dispatchlayoutchecks.swift tests/supervisor/unmanagedlaunchchecks.swift \
  tests/supervisor/keyboardchecks.swift tests/supervisor/keyboardfocuschecks.swift tests/supervisor/openturnchecks.swift \
  tests/supervisor/terminaldrainchecks.swift tests/supervisor/terminalhostchecks.swift \
  tests/supervisor/shimchecks.swift tests/supervisor/stableclaudechecks.swift tests/supervisor/fdleakchecks.swift tests/supervisor/selfupdatefoldchecks.swift tests/supervisor/selfupdateroutinechecks.swift \
  tests/supervisor/apprelaunchchecks.swift \
  tests/supervisor/herdrrecheckchecks.swift \
  tests/supervisor/rebalancechecks.swift tests/supervisor/rebalanceclaimchecks.swift \
  tests/supervisor/reservechecks.swift \
  tests/supervisor/windowrepickchecks.swift \
  tests/supervisor/clearancemovechecks.swift \
  tests/supervisor/reloadrepickchecks.swift tests/supervisor/relaunchchecks.swift tests/supervisor/positionalchecks.swift \
  tests/supervisor/safeguardchecks.swift \
  tests/supervisor/overloadrevertchecks.swift tests/supervisor/overloadreplaychecks.swift tests/supervisor/modelgapchecks.swift tests/supervisor/declaredmodelchecks.swift \
  tests/supervisor/followchecks.swift tests/supervisor/reassertchecks.swift tests/supervisor/pendingnoticechecks.swift \
  tests/supervisor/sessionstatechecks.swift tests/supervisor/idlesleepcchecks.swift Tally/Stores/SessionRosterCounts.swift tests/supervisor/loginchecks.swift tests/supervisor/sessionorderchecks.swift \
  tests/supervisor/supervisorfreshnesschecks.swift \
  tests/supervisor/launchrecordchecks.swift TallyCLI/SessionLaunchRecord.swift \
  tests/supervisor/demoboardchecks.swift tests/supervisor/coalescinggatechecks.swift \
  tests/supervisor/processtreechecks.swift tests/supervisor/processtreelinechecks.swift \
  tests/supervisor/processtreecensuschecks.swift \
  tests/supervisor/sessiongroupchecks.swift tests/supervisor/machineloadchecks.swift \
  tests/supervisor/projectloadchecks.swift \
  tests/supervisor/ghostboardchecks.swift \
  tests/supervisor/orphanchecks.swift \
  tests/supervisor/orphanstorechecks.swift tests/supervisor/orphanroundreadchecks.swift \
  tests/supervisor/orphanrecordexpirychecks.swift \
  tests/supervisor/orphanmemorychecks.swift \
  tests/supervisor/footprintchecks.swift \
  tests/supervisor/footprintpaintchecks.swift \
  tests/supervisor/footprintalertchecks.swift tests/supervisor/footprinttrendchecks.swift \
  tests/supervisor/footprinttrendsurfacechecks.swift \
  tests/supervisor/sessioncardedgechecks.swift \
  tests/supervisor/sessiontablechecks.swift \
  tests/supervisor/agentrosterchecks.swift \
  tests/supervisor/turnendchecks.swift \
  tests/supervisor/steeringoffchecks.swift tests/supervisor/turnboundarychecks.swift \
  tests/supervisor/wallforecastchecks.swift tests/supervisor/automaticinputchecks.swift \
  tests/supervisor/droughtchecks.swift tests/supervisor/pinprioritychecks.swift \
  tests/supervisor/capresumechecks.swift tests/supervisor/capreadychecks.swift tests/supervisor/selfswitchresumechecks.swift tests/supervisor/restartwakechecks.swift tests/supervisor/restartowedchecks.swift \
  tests/supervisor/terminaljumpchecks.swift \
  tests/supervisor/sessioninputchecks.swift tests/supervisor/sessionsendchecks.swift \
  tests/supervisor/sessionprojectchecks.swift tests/supervisor/sendaddresschecks.swift tests/supervisor/targetrefusalchecks.swift tests/supervisor/controlrefusalchecks.swift TallyCLI/SessionInterruptCommand.swift TallyCLI/CLIHelp.swift tests/supervisor/exactsendchecks.swift tests/supervisor/exactsendracechecks.swift tests/supervisor/writepermitchecks.swift tests/supervisor/interruptservechecks.swift tests/supervisor/codexinterruptservechecks.swift \
  tests/supervisor/sessionsendverbchecks.swift tests/supervisor/sessionlistchecks.swift tests/supervisor/sessionpanelchecks.swift tests/supervisor/sessionstartrosterchecks.swift tests/supervisor/sessionsendwaitchecks.swift tests/supervisor/sessionsendphasechecks.swift tests/supervisor/linewritechecks.swift tests/supervisor/sendcapture.swift tests/supervisor/resolvedwindowsupport.swift \
  tests/supervisor/sessionclearchecks.swift tests/supervisor/sessionmodelchecks.swift tests/supervisor/sessionmodeltmuxchecks.swift tests/supervisor/sessionmodelwaitchecks.swift tests/supervisor/sessionmodelreceiptchecks.swift tests/supervisor/sessionmodelrecordchecks.swift tests/supervisor/sessionmodelfakemenu.swift tests/supervisor/providerreopenchecks.swift tests/supervisor/codexhandoffchecks.swift tests/supervisor/codexselfupdatechecks.swift tests/supervisor/codexselfupdateevidencechecks.swift tests/supervisor/codexwallchecks.swift TallyCLI/CodexWall.swift TallyCLI/ProviderReopen.swift tests/supervisor/draftstashchecks.swift \
  tests/supervisor/quotaknockchecks.swift \
  tests/supervisor/dialoggatechecks.swift tests/supervisor/dialoggatereadingchecks.swift tests/supervisor/screenmenuchecks.swift tests/supervisor/ownerdialogchecks.swift tests/supervisor/ownercopychecks.swift tests/supervisor/ownerproofchecks.swift tests/supervisor/ownerparitychecks.swift \
  tests/supervisor/knockchannelchecks.swift tests/supervisor/knockhookchecks.swift \
  tests/supervisor/waittrackerchecks.swift tests/supervisor/waitanswerchecks.swift \
  tests/supervisor/waitspoolchecks.swift \
  tests/supervisor/contextchecks.swift tests/supervisor/inventorychecks.swift \
  tests/supervisor/resumepromptchecks.swift \
  tests/supervisor/standdownchecks.swift tests/supervisor/switchchecks.swift tests/supervisor/accounthandoffchecks.swift \
  tests/supervisor/switchrequestchecks.swift tests/supervisor/switchsessionchecks.swift \
  tests/supervisor/switchhookchecks.swift tests/supervisor/sessionpinchecks.swift \
  tests/supervisor/capsessionpinchecks.swift \
  tests/supervisor/doubleheadchecks.swift tests/supervisor/secondheadswitchchecks.swift tests/supervisor/tasklistpinchecks.swift \
  tests/supervisor/modelrequestchecks.swift tests/supervisor/modeltickchecks.swift \
  tests/supervisor/modelsurfacechecks.swift tests/supervisor/nativemodelchecks.swift tests/supervisor/nativemodeleffortchecks.swift tests/supervisor/menuclaimchecks.swift \
  tests/supervisor/mcppickerchecks.swift tests/supervisor/accountwindowchecks.swift tests/supervisor/pickerchecks.swift tests/supervisor/pickgracechecks.swift \
  tests/supervisor/pickclaimchecks.swift tests/supervisor/pickheightchecks.swift \
  tests/supervisor/pickpalettechecks.swift tests/supervisor/pickrowchecks.swift \
  tests/supervisor/pickcirclechecks.swift \
  tests/supervisor/picksurfacechecks.swift tests/supervisor/pickmodifierchecks.swift \
  tests/supervisor/tallypromptchecks.swift \
  tests/supervisor/transcriptcatchupchecks.swift \
  tests/supervisor/backstopchecks.swift \
  tests/supervisor/codexwindowstatechecks.swift TallyCLI/CodexWindowState.swift \
  tests/supervisor/codexpumpchecks.swift TallyCLI/CodexSupervisorPump.swift tests/supervisor/deathreportchecks.swift TallyCLI/SupervisorDeathReport.swift tests/supervisor/codexmonitoringchecks.swift tests/supervisor/codexinputchecks.swift tests/supervisor/codexresumechecks.swift \
  tests/supervisor/windowstatuschecks.swift tests/supervisor/windowstatusptyfixture.swift \
  tests/supervisor/idlesleepchecks.swift TallyCLI/IdleSleepEvidence.swift TallyCLI/IdleSleepSettings.swift TallyCLI/SupervisorIdleSleep.swift \
  tests/supervisor/inventorycodexaddresschecks.swift tests/supervisor/codexroutechecks.swift \
  TallyCLI/SessionWindowStatus.swift TallyCLI/CodexWindowRecord.swift \
  tests/supervisor/codexstartupptychecks.swift tests/supervisor/codeximageptychecks.swift tests/supervisor/codeximagereplaceptychecks.swift TallyCLI/CodexStartupChoice.swift TallyCLI/CodexStartupChoiceCommand.swift \
  Tally/Core/CodexSessionHooks.swift TallyCLI/CodexStartMode.swift TallyCLI/CodexInitializationToken.swift TallyCLI/CodexInputRelay.swift TallyCLI/CodexTerminalInputClassifier.swift TallyCLI/CodexFirstPrompt.swift TallyCLI/CodexSubmitWrites.swift TallyCLI/CodexStartupScreen.swift TallyCLI/CodexSessionInput.swift TallyCLI/CodexSupervisor.swift TallyCLI/CodexSelfUpdate.swift TallyCLI/CodexSessionEvents.swift TallyCLI/CodexSessionContext.swift TallyCLI/CodexSessionHook.swift \
  TallyCLI/LiveUpgrade.swift TallyCLI/ClaudeLiveUpgrade.swift TallyCLI/CodexLiveUpgrade.swift TallyCLI/Supervisor.swift TallyCLI/SupervisorChildState.swift TallyCLI/SupervisorChild.swift TallyCLI/SupervisorIdentity.swift TallyCLI/SupervisorHandoff.swift TallyCLI/SupervisorTick.swift TallyCLI/SupervisorPlanning.swift TallyCLI/SupervisorDecision.swift TallyCLI/SupervisorInput.swift TallyCLI/SupervisorExecution.swift TallyCLI/SupervisorPump.swift TallyCLI/TaskListPin.swift TallyCLI/SupervisorTermination.swift TallyCLI/SupervisorRuntime.swift Tally/Core/ClaudeStableExecutable.swift TallyCLI/CapRecovery.swift TallyCLI/RelaunchPlan.swift TallyCLI/LaunchFlags.swift TallyCLI/LaunchDecision.swift TallyCLI/LaunchPin.swift TallyCLI/Quarantine.swift TallyCLI/LaunchDir.swift TallyCLI/CapDetection.swift TallyCLI/DriftMonitor.swift \
  TallyCLI/TranscriptWatcher.swift TallyCLI/TranscriptLocation.swift TallyCLI/TranscriptWatcherScan.swift TallyCLI/RestartLiveWork.swift TallyCLI/TranscriptLineView.swift TallyCLI/TranscriptLineRust.swift TallyCLI/TranscriptLineBytes.swift TallyCLI/TranscriptLoginSignals.swift Tally/Core/LimitReset.swift Tally/Core/LimitResetPhrases.swift Tally/Core/ClaudeResetFlags.swift TallyCLI/LimitResetSignals.swift TallyCLI/CapLimitReset.swift TallyCLI/SessionQuiet.swift TallyCLI/TranscriptSignals.swift TallyCLI/NativeModelCommand.swift TallyCLI/TranscriptFork.swift TallyCLI/RequestTranscript.swift TallyCLI/TranscriptIdentity.swift TallyCLI/TranscriptIdentityPath.swift TallyCLI/StatuslineModel.swift TallyCLI/Snapshot.swift TallyCLI/AccountRevocation.swift TallyCLI/CodexLaunchArgs.swift Tally/Core/CodexModelFamily.swift TallyCLI/AccountPick.swift TallyCLI/AccountPick+Handoff.swift \
  TallyCLI/AccountBinding.swift TallyCLI/AccountReserveReader.swift Tally/Core/AccountReserve.swift \
  TallyCLI/Reload.swift TallyCLI/ReloadSelf.swift \
  Tally/Core/ChromeSettingSignal.swift \
  Tally/Core/SessionMonitoring.swift TallyCLI/ReloadRequest.swift TallyCLI/SelfUpdate.swift TallyCLI/SelfUpdateRoutine.swift TallyCLI/SelfUpdateRoutineSettings.swift TallyCLI/SelfUpdateRoutineCommand.swift TallyCLI/SelfUpdatePacing.swift TallyCLI/AppRelaunch.swift TallyCLI/AppRelaunchLog.swift TallyCLI/HerdrStatusRecheck.swift \
  TallyCLI/AccountComfort.swift \
  TallyCLI/Rebalance.swift TallyCLI/MoveField.swift TallyCLI/WindowRepick.swift TallyCLI/WindowRepickWindow.swift TallyCLI/SafeguardDrift.swift TallyCLI/ModelDegradation.swift TallyCLI/OverloadFallback.swift TallyCLI/OverloadRevert.swift TallyCLI/ModelGapAttribution.swift TallyCLI/ModelGapMenuClaim.swift \
  TallyCLI/AutoSteering.swift TallyCLI/TurnBoundaryMove.swift TallyCLI/WallForecast.swift TallyCLI/LiveSessionCount.swift TallyCLI/DroughtWatch.swift \
  TallyCLI/CapResume.swift TallyCLI/CapResumeReady.swift TallyCLI/CapResumeLog.swift TallyCLI/SelfSwitchResume.swift TallyCLI/RestartWake.swift \
  TallyCLI/KeyboardIdle.swift TallyCLI/FocusEvents.swift TallyCLI/KeyboardTrace.swift TallyCLI/OpenTurn.swift TallyCLI/ProviderExecutable.swift \
  TallyCLI/LaunchResume.swift TallyCLI/LastConversation.swift TallyCLI/UnmanagedLaunch.swift \
  TallyCLI/TerminalHandover.swift \
  TallyCLI/PendingNotice.swift TallyCLI/LoginRenewal.swift TallyCLI/SessionState.swift TallyCLI/CodexStartupScreenRecord.swift TallyCLI/UserNotice.swift TallyCLI/SessionTurnEnd.swift TallyCLI/HookNotify.swift TallyCLI/AgentRoster.swift TallyCLI/HookAgents.swift TallyCLI/HookEventLog.swift TallyCLI/ClaudeWindowState.swift TallyCLI/ClaudeSubagentLines.swift TallyCLI/WindowLineage.swift rust/generated/swift/tally_ffi.swift TallyCLI/SessionStateSync.swift TallyCLI/SessionWaitTracker.swift TallyCLI/FollowAdoption.swift TallyCLI/StandDown.swift \
  TallyCLI/SessionWaitEvent.swift TallyCLI/SessionWaitLogic.swift TallyCLI/SessionWaitSpool.swift TallyCLI/EventDeliverySpawn.swift TallyCLI/CodexWaitEvents.swift \
  Tally/Core/ProjectStatusLine.swift TallyCLI/SessionContext.swift TallyCLI/SessionInventory.swift TallyCLI/CodexRoute.swift TallyCLI/CodexReceipt.swift TallyCLI/MessagingSocket.swift \
  TallyCLI/SessionInput.swift TallyCLI/AutomaticInput.swift TallyCLI/SessionInputAutomatic.swift TallyCLI/SessionInputTick.swift TallyCLI/SessionInputLanding.swift \
  TallyCLI/SessionInputDraft.swift \
  TallyCLI/SessionClear.swift Tally/Core/SendExitLegend.swift TallyCLI/SessionModelPick.swift TallyCLI/SessionModelRecord.swift TallyCLI/SessionModelScreen.swift TallyCLI/SessionScreenMenu.swift TallyCLI/SessionOwnerDialog.swift TallyCLI/SessionOwnerDialogProof.swift TallyCLI/SessionOwnerDialogWatch.swift TallyCLI/SessionOwnerDialogDrive.swift TallyCLI/SessionOwnerCopy.swift Tally/Core/OwnerCopySettings.swift TallyCLI/SessionModelCommand.swift TallyCLI/SessionModelReport.swift TallyCLI/SessionInputLog.swift \
  TallyCLI/SessionInputRequest.swift TallyCLI/SessionInputPin.swift TallyCLI/SessionInterruptServe.swift TallyCLI/CodexInterruptServe.swift TallyCLI/CodexImageVersion.swift \
  TallyCLI/SessionInputCommand.swift TallyCLI/SessionListCommand.swift TallyCLI/SessionStartRoster.swift TallyCLI/SessionSendTurnWait.swift TallyCLI/SessionSendUsage.swift TallyCLI/SessionInputOccupant.swift \
  TallyCLI/SessionProjectAddress.swift TallyCLI/SessionSendBridge.swift TallyCLI/SendAddressPublish.swift TallyCLI/TerminalHostCommand.swift TallyCLI/TerminalObservationCommand.swift \
  TallyCLI/SessionSendVerb.swift TallyCLI/GeminiSendVerb.swift TallyCLI/Usage.swift TallyCLI/OverlayCLI.swift TallyCLI/CLIHelpEntry.swift TallyCLI/ShareUsage.swift TallyCLI/PreSpawnCommand.swift \
  TallyCLI/MessageVerb.swift TallyCLI/NativeMessage.swift \
  TallyCLI/SessionAddressLookup.swift \
  TallyCLI/ClaudeNativeMessage.swift \
  TallyCLI/SessionSendWait.swift TallyCLI/SessionLineVerdict.swift \
  TallyCLI/QuotaKnock.swift TallyCLI/AutomationEvent.swift TallyCLI/QuotaKnockLogic.swift Tally/Core/QuotaWarningSettings.swift \
  TallyCLI/QuotaKnockNotice.swift TallyCLI/QuotaKnockHookContract.swift TallyCLI/HookKnock.swift \
  TallyCLI/ChromeReach.swift TallyCLI/ChromePreflight.swift \
  TallyCLI/HostHealthKnock.swift TallyCLI/HostHealthKnockLogic.swift \
  Tally/Core/HostHealthLogic.swift Tally/Core/HostHealthCPU.swift Tally/Core/HostQueue.swift Tally/Core/HostHealthReaders.swift \
  Tally/Core/HostHealthSessions.swift \
  Tally/Core/KeystrokeText.swift \
  Tally/Core/HostHealthNaming.swift Tally/Core/HostHealthMonitor.swift Tally/Core/HostLoadGate.swift Tally/Core/HostAlertCommand.swift Tally/Core/HostLoadHistory.swift Tally/Core/HostLoadHistoryWriter.swift Tally/Core/HostAlarmMirror.swift Tally/Core/SystemAlert.swift \
  Tally/Core/CPUAlertLogic.swift Tally/Core/CPUAlertBreakdown.swift Tally/Core/CPUAlertReaders.swift Tally/Core/CPUAlertCommandLog.swift Tally/Core/CPUAlertCommandReaders.swift Tally/Core/CPUAlertMonitor.swift \
  Tally/Core/TmuxPriorityLogic.swift Tally/Core/TmuxPriorityReaders.swift Tally/Core/TmuxPriorityMonitor.swift \
  Tally/Core/ProcessCPUWatchLogic.swift Tally/Core/ProcessCPUWatchReaders.swift Tally/Core/ProcessCPUWatchMonitor.swift \
  Tally/Core/ProcessForensicsLogic.swift Tally/Core/ProcessForensicsReaders.swift Tally/Core/ProcessForensicsPrivilege.swift \
  TallyCLI/ResumePrompt.swift TallyCLI/SessionSwitch.swift TallyCLI/AccountHandoff.swift TallyCLI/AccountHandoffCommand.swift TallyCLI/SwitchBadges.swift TallyCLI/ManualMoveState.swift TallyCLI/ConversationPin.swift TallyCLI/SwitchDecision.swift TallyCLI/SwitchRequest.swift TallyCLI/SessionAddressing.swift TallyCLI/AccountHome.swift TallyCLI/SwitchCommand.swift TallyCLI/CodexHandoff.swift TallyCLI/CodexHandoffCommand.swift TallyCLI/SwitchHook.swift TallyCLI/SwitchMenu.swift TallyCLI/WorktreeMenu.swift \
  TallyCLI/ProjectPolicy.swift TallyCLI/GitRepoRoot.swift \
  TallyCLI/ResuperviseContract.swift TallyCLI/SessionModelPinContract.swift TallyCLI/ModelRequest.swift TallyCLI/SessionModel.swift \
  TallyCLI/ChildReaper.swift TallyCLI/HandoffKill.swift TallyCLI/HandoffResume.swift TallyCLI/HandoffExit.swift TallyCLI/CodexHandoffExit.swift \
  TallyCLI/SessionDirectives.swift TallyCLI/ModelCommand.swift TallyCLI/ModelHook.swift \
  TallyCLI/ModelMenu.swift Tally/Core/LaunchAxisNames.swift \
  TallyCLI/MCPServe.swift TallyCLI/MCPPicker.swift TallyCLI/MCPAccountOffer.swift TallyCLI/MCPPickOffer.swift TallyCLI/TallyPrompt.swift TallyCLI/NativePick.swift TallyCLI/PickRows.swift Tally/Core/PickContract.swift \
  Tally/Core/PickPanelMetrics.swift Tally/Core/PickPalette.swift Tally/Core/PickKeyboard.swift Tally/Core/PanelGeometry.swift TallyCLI/PromptHookBackstop.swift \
  Tally/Core/PickClaimGate.swift Tally/Core/CaptureLaunch.swift \
  Tally/Core/PromptHookInput.swift \
  TallyCLI/MCPAuthSync.swift TallyCLI/MCPAuthMerge.swift TallyCLI/MCPSeedGate.swift TallyCLI/KeychainSecret.swift \
  TallyCLI/KeychainPartitionRepair.swift \
  Tally/Core/Keychain/KeychainReader.swift Tally/Core/Keychain/ClaudeKeychainService.swift \
  Tally/Core/ClaudeStatePath.swift Tally/Core/PathIdentity.swift \
  Tally/Core/TrustSeed.swift TallyCLI/TrustSeedRelaunch.swift TallyCLI/PreSpawnHook.swift \
  TallyCLI/StatusReport.swift TallyCLI/StatusReportSession.swift Tally/Core/HeldOverReset.swift TallyCLI/UsageAdvisor.swift TallyCLI/UsageAdvisorMath.swift \
  Tally/Core/TerminalJump.swift Tally/Stores/TerminalJumpNotice.swift Tally/Core/TerminalJumpScript.swift Tally/Core/CLIRunner.swift Tally/Core/AccountOperationTiming.swift Tally/Core/CLISearchPath.swift Tally/Stores/SessionRosterStore.swift Tally/Stores/SessionRosterStore+Background.swift \
  Tally/Stores/SessionRosterScan.swift Tally/Stores/SessionRosterArrangement.swift Tally/Stores/SessionPanelModel.swift Tally/Stores/SessionSeenMark.swift Tally/Stores/ReloadReadinessStore.swift Tally/Core/CoalescingGate.swift \
  Tally/Stores/SessionRosterFreshness.swift Tally/Core/BuildVariant.swift Tally/Core/TerminalPreference.swift \
  Tally/Core/SupervisorVersionStamp.swift \
  Tally/Core/SessionSidecar.swift Tally/Core/SessionPinScope.swift \
  Tally/Core/SessionBoardOrder.swift Tally/Core/ProcessTreeStats.swift Tally/Core/ProcessTreePool.swift Tally/Core/ProcessTreeRates.swift \
  Tally/Core/ProcessTreeLine.swift Tally/Core/ProcessTreeCensus.swift \
  Tally/Core/SessionProcessGroups.swift Tally/Core/SessionProcessGroupsFile.swift Tally/Core/MachineLoadRollup.swift \
  Tally/Core/MachineLoadReaders.swift \
  Tally/Core/SessionBoardGhosts.swift \
  Tally/Stores/ProjectLoadAccounting.swift \
  Tally/Stores/ProcessFootprintStore.swift Tally/Stores/ProcessFootprintTiming.swift \
  Tally/Stores/ProcessFootprintPass.swift Tally/Core/FootprintMachineRead.swift \
  Tally/Core/OrphanReclaim.swift Tally/Core/OrphanVerdict.swift \
  Tally/Core/OrphanLease.swift Tally/Core/OrphanKill.swift \
  Tally/Core/OrphanReaders.swift Tally/Core/OrphanNotice.swift \
  Tally/Stores/OrphanReclaimStore.swift Tally/Stores/OrphanReclaimStoreSweep.swift \
  Tally/Stores/OrphanReclaimRoundReads.swift \
  Tally/Stores/OrphanReclaimStoreEntries.swift \
  Tally/Core/ProcessTreeReaders.swift Tally/Core/FootprintAlerts.swift \
  Tally/Core/FootprintTrend.swift Tally/Core/FootprintPeak.swift Tally/Core/MotionStyle.swift \
  Tally/Core/DemoSessions.swift Tally/Core/DemoUsage.swift Tally/Core/DemoManyAccounts.swift \
  Tally/Providers/ProviderModels.swift Tally/Core/FleetForecast.swift \
  Tally/Core/UsageHistory.swift Tally/Core/TokenStats/TokenTotals.swift \
  Tally/Core/AppLocale.swift \
  Tally/Core/LoginHealthAlerts.swift
"$out"

# The first prompt of a fresh Codex window (#33), through real supervisors and a built CLI:
# TALLY_CODEX_FIRST_PROMPT_CLI=<absolute path of a built tally>, TALLY_CODEX_FIRST_PROMPT_CASE=all|positive|unsupervised|dialog|human-input|ambiguous|pid-reused|bound|late-picker|late-draft.
# It runs before the partial-run exit below, so a selected run can carry it.
if [ -n "${TALLY_CODEX_FIRST_PROMPT_CLI:-}" ]; then
  cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ptycheck
  rust/target/debug/tally-ptycheck codex-first-prompt "$out" "$TALLY_CODEX_FIRST_PROMPT_CLI" "${TALLY_CODEX_FIRST_PROMPT_CASE:-all}"
fi

# TALLY_SUPERVISOR_ONLY=Name[,Name] (group names are in tests/supervisor/supervisorgroupschecks.swift) runs just those groups; the
# pty drivers below are separate processes with no group names, so a partial run stops here. Blank or only commas
# counts as unset, the same reading main.swift gives it.
only="${TALLY_SUPERVISOR_ONLY//[[:space:],]/}"
if [ -n "$only" ]; then
  echo "PARTIAL RUN: the pty and soak drivers after the binary were skipped"
  exit 0
fi

python3 tests/supervisor/codexinputpty.py "$out"
python3 tests/supervisor/codexresumepty.py "$out"
python3 tests/supervisor/codexstartuppty.py "$out"
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ptycheck
rust/target/debug/tally-ptycheck codex-selfupdate "$out"
# A Codex upgraded under a running window reopens it (#34): a real relay and the real gate over a cask layout in a scratch prefix.
rust/target/debug/tally-ptycheck codex-selfupdate "$out" image-replacement
# The three CLI drivers below (cap-resume, login-claim, prompt-cwd) need a built `tally` CLI and always run.
# TALLY_CAPRESUME_BIN=<path> tests that binary; otherwise this tree's TallyCLI is built here (the recipe of
# run-entryroute-tests.sh, which only generates a missing project). A build that fails, or leaves no binary, is a FAIL: never a silent skip.
if [ -z "${TALLY_CAPRESUME_BIN:-}" ]; then
  # Always regenerated: the project is not tracked, and one left from before a source file was added fails to build.
  xcodegen generate --spec project.yml > /dev/null
  xcodebuild build -project Tally.xcodeproj -scheme TallyCLI -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath build/cli-dd-supervisor -quiet \
    CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" \
    || { echo "FAIL: the TallyCLI build for the cap-resume, login-claim and prompt-cwd drivers failed"; exit 1; }
  TALLY_CAPRESUME_BIN=build/cli-dd-supervisor/Build/Products/Debug/tally
fi
[ -x "$TALLY_CAPRESUME_BIN" ] || { echo "FAIL: no tally binary at $TALLY_CAPRESUME_BIN for the cap-resume, login-claim and prompt-cwd drivers"; exit 1; }
TALLY_CAPRESUME_BIN=$(cd "$(dirname "$TALLY_CAPRESUME_BIN")" && pwd)/$(basename "$TALLY_CAPRESUME_BIN")
# The cap resume end to end, offline (B-5936); about 70 s.
rust/target/debug/tally-ptycheck cap-resume "$TALLY_CAPRESUME_BIN"
rust/target/debug/tally-ptycheck live-upgrade "$TALLY_CAPRESUME_BIN"
# The window's conversation as the SessionStart hook reports it (package 1B, plan 9.4): 26 cases, each a real supervisor on a real pty; about 90 s.
rust/target/debug/tally-ptycheck claude-identity "$TALLY_CAPRESUME_BIN"
# A named move whose resumed child ends at once (jettoai/tally#29): pane notice, handoff.log line, reopen command; about 15 s.
[ -z "${TALLY_ISSUE29_BIN:-}" ] || rust/target/debug/tally-ptycheck handoff-exit "$TALLY_ISSUE29_BIN"
# A home that now names somebody else than its login claim is no launch target (the check wired at the binary entry): same built CLI, about 15 s.
rust/target/debug/tally-ptycheck login-claim "$TALLY_CAPRESUME_BIN"
# A prompt typed from a subdirectory (jettoai/tally#27), through the real `hook-tally`: same built CLI, about 10 s.
rust/target/debug/tally-ptycheck prompt-cwd "$TALLY_CAPRESUME_BIN"
# The first prompt of a fresh Codex window (#33): seven cases, each a real supervisor around a fake Codex; with the CLI built above.
[ -n "${TALLY_CODEX_FIRST_PROMPT_CLI:-}" ] || rust/target/debug/tally-ptycheck codex-first-prompt "$out" "$TALLY_CAPRESUME_BIN"
python3 tests/supervisor/codeximagepty.py "$out"
# TALLY_WINDOWSTATUS_EVIDENCE=<dir> also writes the de-identified answers (windowstatus-evidence.sh).
rust/target/debug/tally-ptycheck window-status "$out" ${TALLY_WINDOWSTATUS_EVIDENCE:+--evidence "$TALLY_WINDOWSTATUS_EVIDENCE"}
# The shared v1 replay rows (tests/supervisor/fixtures/window-status-v1.jsonl) through the CLI entry.
python3 tests/supervisor/windowstatuscontract.py "$out"
# Idle sleep through the real supervisor on a private pty (stays in the pane, wakes on Enter, same session).
python3 tests/supervisor/idlesleeppty.py "$out"
# The soak harness's reader of the last-conversation record (the soak itself is not run here).
python3 -B -I tests/supervisor-soak/selftest.py
