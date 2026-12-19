#!/bin/bash
# Compiles the status line's own formats (TallyCLI/Statusline.swift) with a small assertion harness
# and runs it. No Xcode test target needed; exits non-zero on failure.
#
# Two harness files: main.swift is the row itself plus the surfaces that print what it used to
# (`tally status`, `tally help`), completionchecks.swift is what `tally completion zsh` offers at
# the cursor. Split for file size; both are surfaces presented to somebody typing.
#
# The source list is that file's transitive closure: the snapshot it reads, the account pick and
# comfort gate the snapshot types drag in, and the per-supervisor state the line renders (the drift
# badge, the pending notice, the session context, and the registry they all live in).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PWD/tests/bin:$PATH" # the swiftc shim: rebuilds only the sources that changed
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
# CodexLaunchArgs.swift reads a launch through the Rust core (claude-state codex::launch_args), so the
# harness links it the way the CLI does.
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
out=$(mktemp -d)/run
swiftc -I rust/include -L rust/target/debug -o "$out" rust/generated/swift/tally_ffi.swift tests/statusline/main.swift tests/statusline/completionchecks.swift \
  TallyCLI/Statusline.swift TallyCLI/Usage.swift TallyCLI/OverlayCLI.swift TallyCLI/CLIHelpEntry.swift TallyCLI/Completion.swift TallyCLI/HarnessCompletion.swift TallyCLI/RepoCompletion.swift TallyCLI/CompletionData.swift TallyCLI/Snapshot.swift TallyCLI/AccountRevocation.swift Tally/Core/ClaudeStatePath.swift Tally/Core/ClaudeStableExecutable.swift TallyCLI/CodexLaunchArgs.swift Tally/Core/CodexModelFamily.swift TallyCLI/AccountPick.swift TallyCLI/AccountPick+Handoff.swift \
  TallyCLI/AccountBinding.swift TallyCLI/AccountReserveReader.swift Tally/Core/AccountReserve.swift \
  TallyCLI/AccountComfort.swift TallyCLI/SupervisorRuntime.swift TallyCLI/TaskListPin.swift TallyCLI/RelaunchPlan.swift Tally/Core/SessionMonitoring.swift TallyCLI/ReloadRequest.swift TallyCLI/LiveRates.swift \
  TallyCLI/DriftMonitor.swift TallyCLI/PendingNotice.swift TallyCLI/LoginRenewal.swift TallyCLI/SessionState.swift TallyCLI/CodexStartupScreenRecord.swift TallyCLI/UserNotice.swift TallyCLI/SessionTurnEnd.swift TallyCLI/QuotaKnockNotice.swift TallyCLI/SessionContext.swift Tally/Core/SessionPinScope.swift TallyCLI/MoveField.swift TallyCLI/AgentRoster.swift \
  TallyCLI/SessionSwitch.swift TallyCLI/AccountHandoff.swift TallyCLI/SwitchBadges.swift TallyCLI/HandoffResume.swift TallyCLI/ManualMoveState.swift TallyCLI/ConversationPin.swift TallyCLI/SwitchDecision.swift TallyCLI/SwitchRequest.swift TallyCLI/SessionAddressing.swift TallyCLI/AccountHome.swift TallyCLI/GitRepoRoot.swift TallyCLI/Reload.swift \
  TallyCLI/LaunchFlags.swift TallyCLI/LaunchDecision.swift TallyCLI/LaunchPin.swift TallyCLI/ProviderExecutable.swift TallyCLI/ResumePrompt.swift \
  TallyCLI/TranscriptWatcher.swift TallyCLI/TranscriptLocation.swift TallyCLI/TranscriptWatcherScan.swift TallyCLI/RestartLiveWork.swift TallyCLI/TranscriptLineView.swift TallyCLI/TranscriptLineRust.swift TallyCLI/TranscriptLineBytes.swift TallyCLI/TranscriptLoginSignals.swift Tally/Core/LimitReset.swift Tally/Core/LimitResetPhrases.swift TallyCLI/LimitResetSignals.swift TallyCLI/SessionQuiet.swift TallyCLI/TranscriptSignals.swift TallyCLI/NativeModelCommand.swift Tally/Core/LaunchAxisNames.swift TallyCLI/TranscriptFork.swift TallyCLI/RequestTranscript.swift TallyCLI/TranscriptIdentity.swift TallyCLI/TranscriptIdentityPath.swift TallyCLI/StatuslineModel.swift TallyCLI/UnmanagedLaunch.swift TallyCLI/OpenTurn.swift \
  TallyCLI/KeyboardIdle.swift TallyCLI/Quarantine.swift TallyCLI/SafeguardDrift.swift TallyCLI/OverloadFallback.swift
"$out"
