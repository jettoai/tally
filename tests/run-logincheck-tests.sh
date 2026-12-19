#!/bin/bash
# Compiles the login-expiry alert's decision layer (Tally/Core/LoginStatusCommand.swift) together
# with the spawn it runs on (Tally/Core/CLIRunner.swift), the renewal knowledge it borrows its
# environment and its ANSI stripping from (Tally/Core/RenewLoginCommand.swift), and the memory that
# keeps a signed-out account visible at all (Tally/Core/KnownAccounts.swift), then runs it. All four
# are Foundation-only, so nothing else comes along; no Xcode test target needed. Exits non-zero on
# failure.
#
# The probe is driven against stub CLIs the harness writes itself, never this machine's real
# accounts: `claude auth status` and `codex login status` are read-only, but a test whose answer
# depends on who happens to be signed in right now passes for reasons unrelated to the code.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)/run
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
# KnownAccounts.swift asks the Rust roster, so the UniFFI library comes along.
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" rust/generated/swift/tally_ffi.swift Tally/Core/RemovedHomes.swift tests/logincheck/main.swift \
  Tally/Core/LoginStatusCommand.swift Tally/Core/RenewLoginCommand.swift Tally/Core/CLIRunner.swift Tally/Core/AccountOperationTiming.swift Tally/Core/CLISearchPath.swift Tally/Core/ClaudeStableExecutable.swift \
  Tally/Core/LoginProbeGate.swift \
  Tally/Core/KnownAccounts.swift Tally/Providers/ProviderModels.swift \
  Tally/Core/AccountRowCarry.swift
"$out"
