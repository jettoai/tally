#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# The generated UniFFI bindings link the Rust core, built the way the supervisor suite builds it. The pin
# symbols ClaudeNativeMessage.swift names come from pinstubs.swift: the real files pull in the whole
# session-input layer, and no check here reaches the pinned path.
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
(cd rust && cargo build --quiet --locked -p tally_ffi)
link=(-import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi)
sources=(TallyCLI/ClaudeNativeMessage.swift TallyCLI/NativeMessage.swift TallyCLI/CodexReceipt.swift TallyCLI/ProviderExecutable.swift rust/generated/swift/tally_ffi.swift tests/native-message/pinstubs.swift)
swiftc "${link[@]}" "${sources[@]}" tests/native-message/main.swift -o "$work/checks"
"$work/checks"
printf '%s\n' 'import Foundation' 'exit(runNativeMessage(args: Array(CommandLine.arguments.dropFirst())))' > "$work/main.swift"
swiftc "${link[@]}" "${sources[@]}" "$work/main.swift" -o "$work/message"
python3 tests/native-message/integration.py "$work/message"
# A2b: a peer that accepts the connection and never reads (Rust, against the same binary).
(cd rust && TALLY_NATIVE_MESSAGE_BIN="$work/message" cargo test --quiet --locked -p tally_session_send --test native_stall -- --ignored)
