#!/bin/bash
# Compiles the "Renew login" background flow (Tally/Core/RenewLoginCommand.swift +
# Tally/Core/RenewLoginRunner.swift) with a small assertion harness and runs it. Both files are
# Foundation-only, so nothing else comes along; no Xcode test target needed. Exits non-zero on
# failure.
#
# The runner is driven against stub CLIs the harness writes itself, never a real provider login.
# Two of the pure checks shell out to /bin/sh and osascript, which is the point: the shell quoting
# and the AppleScript literal are only correct if the interpreters that unquote them say so.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)/run
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" \
  rust/generated/swift/tally_ffi.swift tests/renewlogin/main.swift tests/renewlogin/identitychecks.swift \
  Tally/Core/RenewalIdentity.swift Tally/Core/RenewLoginCommand.swift Tally/Core/RenewLoginRunner.swift Tally/Core/AccountOperationTiming.swift Tally/Core/CLISearchPath.swift Tally/Core/ClaudeStableExecutable.swift
"$out"
