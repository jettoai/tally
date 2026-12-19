#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# HarnessExecutable.swift asks the Rust core (sys/src/hook_entry.rs) what a registration can run, so
# this closure links the library and generated bindings the supervisor suite does.
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
swiftc -swift-version 6 -strict-concurrency=complete -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi rust/generated/swift/tally_ffi.swift \
    Tally/Core/Harness/*.swift TallyCLI/HarnessCommand.swift TallyCLI/HarnessToolsCommand.swift TallyCLI/CodexHookCommand.swift \
    TallyCLI/InboxCommand.swift TallyCLI/CodexInitializationToken.swift tests/harness/main.swift -o "$work/tally"
# Rust checks first (no --quiet: the per-binary "test result" lines are the count). The python ones that remain follow.
TALLY_HARNESS_TEST_BINARY="$work/tally" cargo test --locked --manifest-path rust/crates/harness-checks/Cargo.toml 2>&1 | tee "$work/cargo.out"
# pipefail keeps cargo's rc. The checks compile only when the env var reaches build.rs, so a stale cfg would
# otherwise print "0 passed" and stay green: the sum of every binary's count must still be the expected 65.
expected=65
ran=$(awk '/^test result: ok\. [0-9]+ passed/ { n += $4 } END { print n + 0 }' "$work/cargo.out")
if [ "$ran" -lt "$expected" ]; then
    echo "FAIL: harness-checks ran $ran tests, expected $expected" >&2
    exit 1
fi
TALLY_HARNESS_TEST_BINARY="$work/tally" python3 -m unittest discover -s tests/harness -p '*checks.py' -v
