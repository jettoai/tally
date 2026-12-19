#!/bin/bash
# Compiles the Claude usage-text mapper (reset-time year inference) with a small assertion
# harness and runs it. No Xcode test target needed; exits non-zero on failure.
set -euo pipefail
cd "$(dirname "$0")/.."
# ClaudeUsageCLI.swift asks the Rust core whether an account has no plan (accounts/claude_usage.rs).
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
out=$(mktemp -d)/run
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" \
  rust/generated/swift/tally_ffi.swift tests/claudereset/main.swift \
  Tally/Providers/Claude/ClaudeUsageCLI.swift Tally/Core/AccountOperationTiming.swift Tally/Core/ClaudeStatePath.swift Tally/Core/CLIRunner.swift Tally/Core/CLISearchPath.swift Tally/Core/ClaudeStableExecutable.swift \
  Tally/Providers/ProviderModels.swift
"$out"
