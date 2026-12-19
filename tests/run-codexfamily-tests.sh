#!/bin/bash
# Compiles the Codex model-family resolver (Tally/Core/CodexModelFamily.swift, which BOTH targets
# build) with a small assertion harness and runs it. The file is Foundation-only on purpose, so
# nothing else comes along; the list is injected as JSON, so no real Codex install is read.
# No Xcode test target needed; exits non-zero on failure.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)/run
swiftc -o "$out" tests/codexfamily/main.swift tests/codexfamily/codexfamilychecks.swift \
  Tally/Core/CodexModelFamily.swift
"$out"
