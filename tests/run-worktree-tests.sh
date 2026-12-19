#!/bin/bash
# Compiles the CLI's worktree logic (TallyCLI/Worktree.swift) together with a small assertion
# harness and runs it. Worktree.swift depends only on Snapshot.swift and GitRepoRoot.swift (the repo
# identity it shares with the per-project launch profile), so no Xcode target is needed. The rest of
# the source list is what those two drag in: ReloadRequest.swift for `scannedPidCount`, which the
# teardown's process scan shares; ResumePrompt.swift for the child environment SupervisorRuntime
# assembles; SessionSwitch.swift for the documents that share PendingNotice's state-directory
# suffix list, and Reload.swift for the idle gate that switch borrows; and WorktreeActivity.swift
# for TranscriptWatcher.swift plus the files that one needs to compile, because the teardown's busy
# gate calls the supervisor's own quiet test rather than a copy of it.
# Exits non-zero on failure. Uses real git and a temp filesystem for the create/link scenarios
# (see the five groups in docs/specs/changes/worktree-launch/design.md).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PWD/tests/bin:$PATH" # the swiftc shim: rebuilds only the sources that changed
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
# The teardown's git steps (the local-changes check, the removal) are the Rust core's, so the
# harness links it like the CLI does instead of carrying a second implementation.
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
out=$(mktemp -d)/run
swiftc -I rust/include -L rust/target/debug -o "$out" rust/generated/swift/tally_ffi.swift \
  tests/worktree/main.swift \
  tests/worktree/teardownchecks.swift \
  tests/worktree/preflightchecks.swift \
  tests/worktree/teardownpurechecks.swift \
  tests/worktree/treechecks.swift \
  tests/worktree/killchecks.swift \
  tests/worktree/originschecks.swift \
  TallyCLI/Worktree.swift \
  TallyCLI/WorktreeCreate.swift \
  TallyCLI/GitRepoRoot.swift \
  TallyCLI/WorktreeTeardown.swift \
  TallyCLI/WorktreeRemoveGit.swift \
  TallyCLI/WorktreeKill.swift \
  TallyCLI/WorktreeProcessScan.swift \
  Tally/Core/WorktreeOrigins.swift \
  TallyCLI/WorktreeTree.swift \
  TallyCLI/WorktreeActivity.swift \
  TallyCLI/TranscriptWatcher.swift TallyCLI/TranscriptLocation.swift TallyCLI/TranscriptWatcherScan.swift TallyCLI/RestartLiveWork.swift TallyCLI/TranscriptLineView.swift TallyCLI/TranscriptLineRust.swift TallyCLI/TranscriptLineBytes.swift TallyCLI/TranscriptLoginSignals.swift Tally/Core/LimitReset.swift Tally/Core/LimitResetPhrases.swift TallyCLI/LimitResetSignals.swift TallyCLI/SessionQuiet.swift TallyCLI/TranscriptSignals.swift TallyCLI/NativeModelCommand.swift Tally/Core/LaunchAxisNames.swift \
  TallyCLI/TranscriptFork.swift TallyCLI/RequestTranscript.swift TallyCLI/TranscriptIdentity.swift TallyCLI/TranscriptIdentityPath.swift TallyCLI/StatuslineModel.swift \
  TallyCLI/UnmanagedLaunch.swift \
  TallyCLI/DriftMonitor.swift \
  TallyCLI/SafeguardDrift.swift TallyCLI/OverloadFallback.swift \
  TallyCLI/KeyboardIdle.swift \
  TallyCLI/OpenTurn.swift \
  TallyCLI/SupervisorRuntime.swift Tally/Core/ClaudeStableExecutable.swift TallyCLI/TaskListPin.swift TallyCLI/RelaunchPlan.swift \
  TallyCLI/ResumePrompt.swift \
  TallyCLI/LaunchFlags.swift TallyCLI/LaunchDecision.swift TallyCLI/LaunchPin.swift \
  TallyCLI/WorktreeMenu.swift \
  TallyCLI/Snapshot.swift TallyCLI/AccountRevocation.swift Tally/Core/ClaudeStatePath.swift TallyCLI/CodexLaunchArgs.swift Tally/Core/CodexModelFamily.swift \
  TallyCLI/AccountPick.swift TallyCLI/AccountPick+Handoff.swift \
  TallyCLI/AccountBinding.swift TallyCLI/AccountReserveReader.swift Tally/Core/AccountReserve.swift \
  TallyCLI/ProviderExecutable.swift \
  TallyCLI/AccountComfort.swift \
  Tally/Core/SessionMonitoring.swift TallyCLI/ReloadRequest.swift \
  TallyCLI/PendingNotice.swift TallyCLI/LoginRenewal.swift TallyCLI/SessionState.swift TallyCLI/CodexStartupScreenRecord.swift TallyCLI/UserNotice.swift TallyCLI/SessionTurnEnd.swift TallyCLI/QuotaKnockNotice.swift TallyCLI/AgentRoster.swift \
  TallyCLI/SessionContext.swift Tally/Core/SessionPinScope.swift TallyCLI/MoveField.swift TallyCLI/Quarantine.swift \
  TallyCLI/SessionSwitch.swift TallyCLI/AccountHandoff.swift TallyCLI/SwitchBadges.swift TallyCLI/HandoffResume.swift TallyCLI/ManualMoveState.swift TallyCLI/ConversationPin.swift TallyCLI/SwitchDecision.swift TallyCLI/SwitchRequest.swift TallyCLI/SessionAddressing.swift TallyCLI/AccountHome.swift \
  TallyCLI/Reload.swift
"$out"
