#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
login_health_build=$(mktemp -d)
trap 'rm -rf "$login_health_build"' EXIT
# ClaudeUsageCLI.swift asks the Rust core whether an account has no plan (accounts/claude_usage.rs).
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$login_health_build/run" \
  rust/generated/swift/tally_ffi.swift tests/loginhealth/main.swift Tally/Core/LoginHealthAlerts.swift Tally/Core/LoginUsageHealth.swift \
  Tally/Core/Keychain/ClaudeKeychainService.swift Tally/Core/Keychain/KeychainReader.swift \
  Tally/Providers/Claude/ClaudeUsageCLI.swift Tally/Core/AccountOperationTiming.swift Tally/Core/ClaudeStatePath.swift Tally/Core/CLIRunner.swift Tally/Core/CLISearchPath.swift Tally/Core/ClaudeStableExecutable.swift \
  Tally/Core/LoginStatusCommand.swift Tally/Core/RenewLoginCommand.swift Tally/Core/LoginProbeGate.swift \
  Tally/Providers/ProviderModels.swift
"$login_health_build/run"
swiftc -warnings-as-errors -target "$(uname -m)-apple-macos14.0" -o "$login_health_build/store" \
  -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi rust/generated/swift/tally_ffi.swift \
  Tally/Providers/Claude/ClaudeAccounts.swift Tally/Core/RemovedHomes.swift Tally/Core/RemovedHomesRoster.swift Tally/Core/ClaudeStatePath.swift Tally/Core/AccountHomeListing.swift \
  Tally/Core/Keychain/ClaudeKeychainService.swift Tally/Core/Keychain/KeychainReader.swift \
  tests/loginhealth/storechecks.swift tests/loginhealth/storestubs.swift tests/loginhealth/storerounds.swift \
  Tally/Stores/LoginStatusStore.swift Tally/Core/LoginUsageHealth.swift \
  Tally/Core/LoginStatusCommand.swift Tally/Core/LoginProbeGate.swift Tally/Core/AccountIdentity.swift \
  Tally/Core/RenewLoginCommand.swift Tally/Core/CLIRunner.swift Tally/Core/AccountOperationTiming.swift Tally/Core/CLISearchPath.swift Tally/Core/ClaudeStableExecutable.swift Tally/Providers/ProviderModels.swift
"$login_health_build/store"
