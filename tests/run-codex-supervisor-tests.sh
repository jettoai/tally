#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PWD/tests/bin:$PATH" # the swiftc shim: rebuilds only the sources that changed
# SessionMonitoring.swift asks the Rust core (session-send/monitoring.rs) what a registration can be
# sent, so this closure links the same library and generated bindings the supervisor suite does.
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# CodexWaitEvents.swift is the Codex wait-event adapter under test; SessionWaitEvent.swift and
# SessionWaitLogic.swift are the shared contract it builds on, and UserNotice.swift and
# OpenTurn.swift are what SessionWaitLogic.swift needs to compile (support.swift stands in for
# the one Snapshot.swift symbol OpenTurn.swift would otherwise drag in).
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out/run" rust/generated/swift/tally_ffi.swift tests/codex-supervisor/main.swift tests/codex-supervisor/waitchecks.swift tests/codex-supervisor/waitquestionchecks.swift \
  tests/codex-supervisor/updatechecks.swift tests/codex-supervisor/startupchecks.swift \
  tests/codex-supervisor/startupchoicechecks.swift tests/codex-supervisor/startuptrustchecks.swift \
  tests/codex-supervisor/updatecommandchecks.swift tests/codex-supervisor/handoffchecks.swift tests/codex-supervisor/wallchecks.swift \
  tests/codex-supervisor/support.swift \
  Tally/Core/SessionMonitoring.swift Tally/Core/CodexSessionHooks.swift \
  TallyCLI/CodexSessionEvents.swift TallyCLI/CodexSessionContext.swift \
  TallyCLI/SessionState.swift TallyCLI/CodexStartupScreenRecord.swift TallyCLI/ReloadRequest.swift \
  TallyCLI/CodexWaitEvents.swift TallyCLI/SessionWaitEvent.swift TallyCLI/SessionWaitLogic.swift \
  TallyCLI/UserNotice.swift TallyCLI/OpenTurn.swift \
  TallyCLI/CodexUpdateDecision.swift TallyCLI/CodexStartupScreen.swift TallyCLI/CodexStartupChoice.swift \
  TallyCLI/CodexHandoff.swift
"$out/run"
