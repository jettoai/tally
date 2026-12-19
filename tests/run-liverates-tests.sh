#!/bin/bash
# Compiles the status line's rate-limit facts (TallyCLI/LiveRates.swift) and the cadence and overlay
# that read them (Tally/Core/ProbeCadence.swift) with a small assertion harness and runs it. No Xcode
# test target needed; exits non-zero on failure.
#
# The status line and the project file cannot be compiled in here, so the harness reads them as
# text to assert the wiring, the same arrangement the probe-cadence suite uses for the store.
set -euo pipefail
cd "$(dirname "$0")/.."
# SessionMonitoring.swift asks the Rust core (session-send/monitoring.rs) what a registration can be
# sent, so this closure links the same library and generated bindings the supervisor suite does.
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
out=$(mktemp -d)/run
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" rust/generated/swift/tally_ffi.swift tests/liverates/main.swift \
  TallyCLI/LiveRates.swift Tally/Core/ProbeCadence.swift Tally/Core/AccountOperationTiming.swift Tally/Core/ClaudeProbeGate.swift Tally/Providers/ProviderModels.swift \
  TallyCLI/ReloadRequest.swift Tally/Core/SessionMonitoring.swift
"$out"
