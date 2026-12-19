#!/bin/bash
# Compiles the shared-login rule (Tally/Core/SharedLogin.swift, jettoai/tally#6) with a small
# assertion harness and runs it: which of two config homes signed into one Claude account keeps it,
# and the app wiring around it, read as text. Exits non-zero on failure.
set -euo pipefail
cd "$(dirname "$0")/.."
# The rule that picks the kept home is Rust's (accounts/launch_homes.rs), so this links the library.
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
out=$(mktemp -d)/run
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" rust/generated/swift/tally_ffi.swift tests/sharedlogin/main.swift Tally/Core/SharedLogin.swift Tally/Core/LaunchHomes.swift Tally/Core/AccountIdentity.swift
"$out"
