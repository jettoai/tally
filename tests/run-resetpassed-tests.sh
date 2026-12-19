#!/bin/bash
# Compiles the held-over reset judge (Tally/Core/HeldOverReset.swift) and its app wrapper with a
# small assertion harness and runs it. No Xcode test target needed; exits non-zero on failure.
#
# LastGoodFold.swift comes along for the replay: the state under test is exactly what that fold
# publishes after failed polls. Run from the repo root, which the cd below guarantees.
set -euo pipefail
cd "$(dirname "$0")/.."
# AccountRevision.swift starts its number through the Rust core (eligibility::revision_seed), so the
# harness links it the way the CLI does.
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
out=$(mktemp -d)/run
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" rust/generated/swift/tally_ffi.swift tests/resetpassed/main.swift Tally/Core/HeldOverReset.swift \
  Tally/Core/HeldOverResetUsage.swift Tally/Providers/ProviderModels.swift \
  Tally/Core/LastGoodFold.swift Tally/Core/AccountRevision.swift Tally/Core/UsageSnapshot.swift
"$out"
