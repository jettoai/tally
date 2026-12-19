#!/bin/bash
# Compiles the CLI's burn-rate account pick (TallyCLI/AccountPick.swift) together with a small
# assertion harness and runs it. No Xcode test target needed; exits non-zero on failure.
#
# Three harness files: main.swift is the scoring and the picks built on it, launchchecks.swift is the
# plumbing a launch runs through once an account is chosen (start-mode injection, resolving a manual
# pin), reservechecks.swift the personal account's reserve - the state file it is read from and the
# one subtraction it becomes. Split for file size, and the seams are "which account" versus
# "launched how" versus "how much of it is Tally's to spend". loadchecks.swift is the load gate
# (jettoai/tally#4): a thin account already carrying two live sessions takes no new one, nor a moved
# one, while a sibling can. sharedloginchecks.swift is two config homes on one Claude login
# (jettoai/tally#6): the duplicate is never a target, and its sessions count on the kept account.
#
# ResumePrompt is in the source list because the unsupervised launcher in Snapshot.swift asks it
# what to hand the exec'd child (`resumePromptSuppression`).
#
# LaunchResume/LastConversation are which CONVERSATION a launch picks up, which is the other half of
# the start mode: the injection in Snapshot.swift is now `--resume <id>` and those two decide the id.
# OpenTurn comes with them for `transcriptTail` (the half of a transcript read they share with the
# supervisor) and TranscriptSignals for the two smallest readings on that track, a line's timestamp
# and whether a string can name a transcript at all. None of them reaches the supervisor, which is
# what keeps this suite compiling a launch rather than a fleet.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PWD/tests/bin:$PATH" # the swiftc shim: rebuilds only the sources that changed
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
# CodexLaunchArgs.swift reads a launch through the Rust core (claude-state codex::launch_args), so the
# harness links it the way the CLI does.
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
out=$(mktemp -d)/run
swiftc -I rust/include -L rust/target/debug -o "$out" rust/generated/swift/tally_ffi.swift tests/smartpick/main.swift tests/smartpick/launchchecks.swift \
  tests/smartpick/conversationchecks.swift tests/smartpick/reservechecks.swift \
  tests/smartpick/codexstartchecks.swift tests/smartpick/comfortchecks.swift tests/smartpick/clearancechecks.swift \
  tests/smartpick/loadchecks.swift tests/smartpick/sharedloginchecks.swift tests/smartpick/launchhomechecks.swift tests/smartpick/withdrawalchecks.swift tests/smartpick/removedrefusalchecks.swift Tally/Core/RemovedHomes.swift TallyCLI/RemovedHomesCheck.swift Tally/Core/AccountRevision.swift Tally/Core/LaunchHomes.swift Tally/Core/AccountIdentity.swift Tally/Core/UsageSnapshot.swift Tally/Core/RenewalIdentity.swift TallyCLI/LoginClaimCheck.swift Tally/Providers/ProviderModels.swift tests/smartpick/tiebreakchecks.swift \
  TallyCLI/CodexStartMode.swift TallyCLI/CodexInitializationToken.swift \
  TallyCLI/Snapshot.swift TallyCLI/AccountRevocation.swift Tally/Core/ClaudeStatePath.swift Tally/Core/ClaudeStableExecutable.swift TallyCLI/CodexLaunchArgs.swift Tally/Core/CodexModelFamily.swift TallyCLI/AccountPick.swift TallyCLI/AccountPick+Handoff.swift \
  TallyCLI/LaunchResume.swift TallyCLI/LastConversation.swift \
  TallyCLI/OpenTurn.swift TallyCLI/TranscriptSignals.swift \
  TallyCLI/AccountBinding.swift TallyCLI/AccountReserveReader.swift Tally/Core/AccountReserve.swift \
  TallyCLI/ResumePrompt.swift \
  TallyCLI/ProviderExecutable.swift TallyCLI/AccountComfort.swift
"$out"
