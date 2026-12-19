#!/bin/bash
# Real processes racing the self-update slot ledger (TallyCLI/SelfUpdatePacing.swift, self-contained)
# in a temporary directory; ~/.tally is never touched. The claimer is a binary of its own, so nothing
# here starts a copy of itself, and the process limit is capped before any of them is started: 5
# first, then 40 only once the process count is back where it was. Count assertions with
# `command grep -c '^PASS:'` (see run-supervisor-tests.sh for why it is anchored).
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
swiftc -o "$out/claimer" tests/selfupdatepacing/claimer/main.swift TallyCLI/SelfUpdatePacing.swift
swiftc -o "$out/driver" tests/selfupdatepacing/main.swift TallyCLI/SelfUpdatePacing.swift
ulimit -u "$(($(ps -u "$(id -u)" | wc -l) + 150))"
"$out/driver" "$out/claimer" 5
left=$(pgrep -f "$out/claimer" | wc -l || true)
if [ "$left" -ne 0 ]; then
    echo "FAIL: $((left)) claimer(s) left running after the small batch"
    exit 1
fi
echo "PASS: no claimer left running after the small batch"
"$out/driver" "$out/claimer" 40
