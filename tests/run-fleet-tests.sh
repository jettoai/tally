#!/bin/bash
# Compiles the fleet aggregation math (Tally/Core/FleetMath.swift) together with a small
# assertion harness and runs it. No Xcode test target needed; exits non-zero on failure.
set -euo pipefail
cd "$(dirname "$0")/.."
# AccountRevision.swift starts its number through the Rust core (eligibility::revision_seed), so the
# harness links it the way the CLI does.
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
out=$(mktemp -d)/run
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" rust/generated/swift/tally_ffi.swift tests/fleet/main.swift tests/fleet/plansplit.swift tests/fleet/capweightchecks.swift tests/fleet/weightedpoolchecks.swift tests/fleet/poolweightingchecks.swift tests/fleet/edgestripchecks.swift Tally/Core/EdgeStripFacts.swift Tally/Core/PoolWeighting.swift Tally/Core/CodexPlan.swift Tally/Core/AccountRevision.swift Tally/Core/UsageSnapshot.swift Tally/Core/FleetMath.swift Tally/Core/FleetTooltip.swift Tally/Core/FleetForecast.swift \
    Tally/Core/UsageHistory.swift Tally/Providers/ProviderModels.swift Tally/Stores/DisplaySettings.swift
"$out"
