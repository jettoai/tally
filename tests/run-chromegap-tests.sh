#!/bin/bash
# Compiles the Chrome-gap notice (TallyCLI/ChromeReach.swift, the branch in TallyCLI/HookKnock.swift)
# with its assertion harness and runs it. No Xcode target is needed;
# exits non-zero on failure. Every collaborator is injected, so nothing here touches a real ~/.tally,
# supervisor, snapshot, Claude session or browser.
#
# The source list is the closure of `runHookKnock` and the live defaults it names (the supervisor's
# account and child readers, the snapshot), found by compiling and adding each file a missing symbol
# lives in. It is about a third of the supervisor suite's list and compiles in about a third of the
# time. Count assertions with `command grep -c '^PASS:'`.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PWD/tests/bin:$PATH" # the swiftc shim: rebuilds only the sources that changed
out=$(mktemp -d)/run
# The send address and its resolver are Rust behind UniFFI (TallyCLI/SessionSendBridge.swift), so this
# closure links the same library the supervisor suite does.
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
(cd rust && cargo build --quiet --locked -p tally_ffi)
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" tests/chromegap/main.swift tests/chromegap/routingchecks.swift \
  tests/chromegap/preflightchecks.swift tests/chromegap/runnerchecks.swift tests/chromegap/delegatechecks.swift TallyCLI/ChromePreflight.swift TallyCLI/ChromeRun.swift TallyCLI/ChromeRunStream.swift TallyCLI/SwitchCommand.swift TallyCLI/CodexHandoff.swift TallyCLI/CodexHandoffCommand.swift \
  TallyCLI/TranscriptLineBytes.swift \
  TallyCLI/QuotaKnock.swift TallyCLI/AutomationEvent.swift \
  TallyCLI/CapResume.swift TallyCLI/CapResumeReady.swift TallyCLI/CapResumeLog.swift TallyCLI/RestartWake.swift TallyCLI/SessionOwnerDialogWatch.swift TallyCLI/NativeModelCommand.swift TallyCLI/QuotaKnockLogic.swift Tally/Core/QuotaWarningSettings.swift \
  TallyCLI/SelfSwitchResume.swift TallyCLI/TranscriptWatcherScan.swift TallyCLI/RestartLiveWork.swift TallyCLI/TranscriptLineView.swift TallyCLI/TranscriptLineRust.swift \
  TallyCLI/ModelMenu.swift \
  TallyCLI/MCPAccountOffer.swift TallyCLI/MCPPickOffer.swift TallyCLI/ModelCommand.swift TallyCLI/ModelHook.swift TallyCLI/PickRows.swift TallyCLI/TallyPrompt.swift \
  Tally/Core/PromptHookInput.swift TallyCLI/MCPPicker.swift \
  TallyCLI/PromptHookBackstop.swift \
  TallyCLI/SwitchHook.swift TallyCLI/WorktreeMenu.swift \
  TallyCLI/SwitchMenu.swift \
   \
   \
   \
   \
   \
   \
   \
   \
  Tally/Core/AccountReserve.swift \
  Tally/Core/ChromeSettingSignal.swift \
  Tally/Core/LaunchAxisNames.swift \
  Tally/Core/LimitReset.swift Tally/Core/LimitResetPhrases.swift \
  Tally/Core/PickContract.swift \
  Tally/Core/SessionMonitoring.swift \
  Tally/Core/SessionPinScope.swift \
  TallyCLI/AccountBinding.swift \
  TallyCLI/AccountComfort.swift \
  TallyCLI/AccountHome.swift \
  TallyCLI/AccountPick.swift TallyCLI/AccountPick+Handoff.swift \
  TallyCLI/AccountReserveReader.swift \
  TallyCLI/AgentRoster.swift \
  TallyCLI/ChromeReach.swift \
  TallyCLI/CodexLaunchArgs.swift Tally/Core/CodexModelFamily.swift \
  TallyCLI/CodexSessionEvents.swift \
  TallyCLI/CodexSessionInput.swift \
  TallyCLI/DriftMonitor.swift \
  TallyCLI/FollowAdoption.swift \
  TallyCLI/GitRepoRoot.swift \
  TallyCLI/HookKnock.swift TallyCLI/HostHealthKnockLogic.swift \
  Tally/Core/HostHealthLogic.swift Tally/Core/HostHealthCPU.swift Tally/Core/HostQueue.swift Tally/Core/KeystrokeText.swift \
  TallyCLI/KeyboardIdle.swift \
  TallyCLI/LaunchFlags.swift TallyCLI/LaunchDecision.swift TallyCLI/LaunchPin.swift \
  TallyCLI/LimitResetSignals.swift \
  TallyCLI/ManualMoveState.swift TallyCLI/ConversationPin.swift \
  TallyCLI/MessagingSocket.swift \
  TallyCLI/ModelRequest.swift TallyCLI/ModelGapAttribution.swift TallyCLI/ModelGapMenuClaim.swift \
  TallyCLI/MoveField.swift \
  TallyCLI/OpenTurn.swift \
  TallyCLI/PendingNotice.swift TallyCLI/LoginRenewal.swift \
  TallyCLI/ProjectPolicy.swift \
  TallyCLI/ProviderExecutable.swift \
  TallyCLI/ProviderReopen.swift \
  TallyCLI/LaunchDir.swift tests/shared/selfupdatebinary.swift \
  TallyCLI/Quarantine.swift \
  TallyCLI/QuotaKnockHookContract.swift \
  TallyCLI/QuotaKnockNotice.swift \
  TallyCLI/Rebalance.swift \
  TallyCLI/RelaunchPlan.swift \
  TallyCLI/Reload.swift TallyCLI/ReloadSelf.swift \
  TallyCLI/ReloadRequest.swift \
  TallyCLI/RequestTranscript.swift \
  TallyCLI/ResumePrompt.swift \
  TallyCLI/SafeguardDrift.swift TallyCLI/OverloadFallback.swift \
  TallyCLI/SessionAddressing.swift \
  TallyCLI/SessionAddressLookup.swift \
  TallyCLI/SessionClear.swift Tally/Core/SendExitLegend.swift \
  TallyCLI/SessionModelPick.swift TallyCLI/SessionModelRecord.swift \
  TallyCLI/SessionModelScreen.swift \
  TallyCLI/SessionScreenMenu.swift TallyCLI/SessionOwnerDialog.swift \
  TallyCLI/SessionLaunchRecord.swift \
  TallyCLI/SessionModelCommand.swift \
  TallyCLI/SessionModelReport.swift \
  TallyCLI/SessionContext.swift \
  TallyCLI/SessionInput.swift TallyCLI/AutomaticInput.swift \
  TallyCLI/SessionInputAutomatic.swift \
  TallyCLI/SessionInputCommand.swift TallyCLI/SelfUpdateRoutineSettings.swift TallyCLI/SelfUpdateRoutineCommand.swift TallyCLI/SessionListCommand.swift TallyCLI/SessionSendTurnWait.swift TallyCLI/SessionSendUsage.swift \
  TallyCLI/CodexStartupChoice.swift TallyCLI/CodexStartupChoiceCommand.swift TallyCLI/CodexStartupScreen.swift \
  TallyCLI/SessionInputDraft.swift \
  TallyCLI/SessionInputLanding.swift \
  TallyCLI/SessionInputLog.swift \
  TallyCLI/SessionInputOccupant.swift \
  TallyCLI/SessionInputRequest.swift TallyCLI/SessionInputPin.swift \
  TallyCLI/SessionInputTick.swift \
  Tally/Core/ProjectStatusLine.swift TallyCLI/SessionInventory.swift TallyCLI/CodexRoute.swift TallyCLI/CodexReceipt.swift \
  TallyCLI/SessionWindowStatus.swift TallyCLI/CodexWindowRecord.swift TallyCLI/CodexSessionHook.swift \
  TallyCLI/SessionModel.swift \
  TallyCLI/SessionProjectAddress.swift TallyCLI/SessionSendBridge.swift TallyCLI/SendAddressPublish.swift TallyCLI/TerminalHostCommand.swift rust/generated/swift/tally_ffi.swift \
  TallyCLI/SessionQuiet.swift \
  TallyCLI/SessionSendVerb.swift TallyCLI/GeminiSendVerb.swift \
  TallyCLI/SessionSendWait.swift TallyCLI/SessionLineVerdict.swift \
  TallyCLI/SessionState.swift TallyCLI/CodexStartupScreenRecord.swift \
  TallyCLI/SessionSwitch.swift TallyCLI/AccountHandoff.swift TallyCLI/AccountHandoffCommand.swift TallyCLI/AutoSteering.swift \
  TallyCLI/SessionTurnEnd.swift \
  TallyCLI/Snapshot.swift TallyCLI/AccountRevocation.swift Tally/Core/ClaudeStatePath.swift Tally/Core/ClaudeStableExecutable.swift \
  TallyCLI/StatusReport.swift TallyCLI/StatusReportSession.swift Tally/Core/HeldOverReset.swift \
  TallyCLI/SupervisorRuntime.swift TallyCLI/TaskListPin.swift \
  TallyCLI/SwitchBadges.swift TallyCLI/HandoffResume.swift \
  TallyCLI/SwitchDecision.swift \
  TallyCLI/SwitchRequest.swift \
  TallyCLI/TranscriptFork.swift \
  TallyCLI/TranscriptIdentity.swift TallyCLI/TranscriptIdentityPath.swift TallyCLI/StatuslineModel.swift \
  TallyCLI/TranscriptLoginSignals.swift \
  TallyCLI/TranscriptSignals.swift \
  TallyCLI/TranscriptWatcher.swift TallyCLI/TranscriptLocation.swift \
  TallyCLI/UnmanagedLaunch.swift \
  TallyCLI/UsageAdvisor.swift \
  TallyCLI/UsageAdvisorMath.swift \
  TallyCLI/UserNotice.swift \
  TallyCLI/WindowRepick.swift \
  TallyCLI/WindowRepickWindow.swift
"$out"
