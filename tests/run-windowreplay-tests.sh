#!/bin/bash
# Replays captured window states (tests/windowreplay/fixtures/*.json, de-identified real windows from
# this machine's supervisor files) through the current tick (TallyCLI/SessionStateSync.swift) and
# prints the current-vs-design-sheet table. Foundation-only; no Xcode target; exits non-zero on failure.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PWD/tests/bin:$PATH" # the swiftc shim: rebuilds only the sources that changed
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
(cd rust && cargo build --quiet --locked -p tally_ffi)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
out="$work/run"
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" tests/windowreplay/main.swift tests/windowreplay/replay.swift tests/windowreplay/support.swift tests/windowreplay/idlesleep.swift tests/windowreplay/subagentlines.swift TallyCLI/IdleSleepEvidence.swift \
  TallyCLI/SessionStateSync.swift TallyCLI/SendAddressPublish.swift TallyCLI/ClaudeWindowState.swift TallyCLI/ClaudeSubagentLines.swift TallyCLI/WindowLineage.swift TallyCLI/HookEventLog.swift TallyCLI/AgentRoster.swift rust/generated/swift/tally_ffi.swift TallyCLI/SessionState.swift TallyCLI/CodexStartupScreenRecord.swift \
  TallyCLI/UserNotice.swift TallyCLI/SessionWaitTracker.swift TallyCLI/SessionWaitEvent.swift \
  TallyCLI/SessionWaitLogic.swift TallyCLI/SessionWaitSpool.swift TallyCLI/AutomationEvent.swift TallyCLI/ReloadRequest.swift \
  Tally/Core/SessionMonitoring.swift TallyCLI/OpenTurn.swift TallyCLI/TranscriptWatcher.swift TallyCLI/TranscriptLocation.swift \
  TallyCLI/SessionQuiet.swift TallyCLI/SessionTurnEnd.swift Tally/Core/PickContract.swift \
  TallyCLI/DriftMonitor.swift TallyCLI/TranscriptSignals.swift TallyCLI/TranscriptWatcherScan.swift \
  TallyCLI/OverloadFallback.swift Tally/Core/LimitResetPhrases.swift TallyCLI/LimitResetSignals.swift \
  TallyCLI/TranscriptLoginSignals.swift TallyCLI/RestartLiveWork.swift TallyCLI/LoginRenewal.swift \
  Tally/Core/LaunchAxisNames.swift TallyCLI/NativeModelCommand.swift Tally/Core/SessionPinScope.swift TallyCLI/SessionContext.swift TallyCLI/TranscriptFork.swift TallyCLI/TranscriptLineView.swift TallyCLI/TranscriptLineBytes.swift TallyCLI/TranscriptLineRust.swift
"$out" "${1:-tests/windowreplay/fixtures}"
