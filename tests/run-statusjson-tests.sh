#!/bin/bash
# Compiles the CLI's `status --json` contract (TallyCLI/Snapshot.swift) together with a small
# assertion harness. ResumePrompt comes with Snapshot.swift, whose unsupervised launcher asks it
# what to hand the exec'd child (`resumePromptSuppression`).
# assertion harness and runs it. No Xcode test target needed; exits non-zero on failure.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PWD/tests/bin:$PATH" # the swiftc shim: rebuilds only the sources that changed
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
# CodexLaunchArgs.swift reads a launch through the Rust core (claude-state codex::launch_args), so the
# harness links it the way the CLI does.
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
out=$(mktemp -d)/run
swiftc -I rust/include -L rust/target/debug -o "$out" rust/generated/swift/tally_ffi.swift tests/statusjson/main.swift tests/statusjson/resetpassedchecks.swift tests/statusjson/capweightchecks.swift tests/statusjson/machinechecks.swift \
  tests/statusjson/clearancemarkerchecks.swift tests/statusjson/pinstepasidechecks.swift tests/statusjson/sharedloginchecks.swift tests/statusjson/sleepingchecks.swift TallyCLI/Snapshot.swift TallyCLI/AccountRevocation.swift Tally/Core/ClaudeStatePath.swift Tally/Core/ClaudeStableExecutable.swift \
  TallyCLI/CodexLaunchArgs.swift Tally/Core/CodexModelFamily.swift TallyCLI/AccountPick.swift TallyCLI/AccountPick+Handoff.swift \
  TallyCLI/AccountBinding.swift TallyCLI/AccountReserveReader.swift Tally/Core/AccountReserve.swift \
  TallyCLI/ProviderExecutable.swift TallyCLI/StatusReport.swift TallyCLI/StatusReportSession.swift TallyCLI/CodexStartupScreenRecord.swift TallyCLI/StatusResetText.swift Tally/Core/HeldOverReset.swift \
  TallyCLI/ResumePrompt.swift \
    TallyCLI/UsageAdvisor.swift TallyCLI/UsageAdvisorMath.swift TallyCLI/AccountComfort.swift
"$out"
