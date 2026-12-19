#!/bin/bash
# Compiles the app's half of ~/.tally/idle-sleep.json (Tally/Core/IdleSleepConfig.swift, the store
# in Tally/Stores/IdleSleepStore.swift with a DemoUsage stub) against the real Rust swap
# (rust/crates/core/src/shared_file.rs, through the UniFFI bindings and libtally_ffi) and runs a
# small assertion harness. Exits non-zero on failure. CONFIG and STORE name alternative sources
# (the mutation checks swap in a broken copy).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
(cd rust && cargo build --quiet --locked -p tally_ffi)
out=$(mktemp -d)/run
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" \
  tests/idlesleep/main.swift tests/idlesleep/DemoStub.swift Tally/Core/IdleSleepFile.swift \
  rust/generated/swift/tally_ffi.swift "${CONFIG:-Tally/Core/IdleSleepConfig.swift}" "${STORE:-Tally/Stores/IdleSleepStore.swift}"
"$out"
