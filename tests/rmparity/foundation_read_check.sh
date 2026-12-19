#!/bin/bash
# The verdicts that rust/crates/integrations/tests/foundation_input.rs pins (columns 1 to 3 of
# fixtures/foundation_read/native.tsv) must still be what the real JSONSerialization says. Run it
# next to tests/run-rmparity-tests.sh; macOS only (it compiles the probe with swiftc).
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
rows=tests/rmparity/fixtures/foundation_read/native.tsv
swiftc -O -o "$work/probe" tests/rmparity/foundation_read_probe.swift
cut -f1,2 "$rows" | "$work/probe" > "$work/out"
if cmp -s "$work/out" <(cut -f1-3 "$rows"); then
  echo "PASS: foundation_read $(wc -l < "$rows" | tr -d ' ') native verdicts unchanged"
else
  echo "FAIL: foundation_read native verdicts changed:"; diff "$work/out" <(cut -f1-3 "$rows") | head -5; exit 1
fi
