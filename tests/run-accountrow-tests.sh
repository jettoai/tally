#!/bin/bash
# Compiles the rules the Settings account list runs on - a row's login state
# (Tally/Core/AccountSignIn.swift), a row's identity (Tally/Core/AccountIdentity.swift), and what
# the list itself says when it holds no rows (Tally/Core/AccountListState.swift) - with a small
# assertion harness and runs it. All three are Foundation-only, so nothing else comes along; no
# Xcode test target needed. Exits non-zero on failure.
#
# The last suite also reads two sources as text (the store that reports the discovery pass, the
# pane that asks about it): neither end can be compiled in here, and the rule is only worth having
# if both are really wired to it. Run from the repo root, which the cd below guarantees.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)/run
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" rust/generated/swift/tally_ffi.swift tests/accountrow/launchhomechecks.swift Tally/Core/LaunchHomes.swift Tally/Core/RenewalIdentity.swift tests/accountrow/main.swift tests/accountrow/accountrowchecks.swift tests/accountrow/renewcooldownchecks.swift \
  tests/accountrow/identityholdchecks.swift tests/accountrow/rowflowchecks.swift tests/accountrow/pendingremovalchecks.swift tests/accountrow/adoptionchecks.swift tests/accountrow/operationtimingchecks.swift \
  Tally/Core/AccountSignIn.swift Tally/Core/AccountIdentity.swift \
  Tally/Core/AccountListState.swift Tally/Core/ReorderGeometry.swift \
  Tally/Core/AccountReserve.swift Tally/Core/ReserveStrip.swift \
  Tally/Core/HarnessSharing.swift Tally/Core/PathIdentity.swift \
  Tally/Providers/ProviderModels.swift Tally/Core/AccountOperationTiming.swift Tally/Core/CLIRunner.swift Tally/Core/CLISearchPath.swift Tally/Core/ClaudeStableExecutable.swift
"$out"
