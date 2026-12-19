#!/bin/bash
# PinnedStyle.resolve (Tally/Stores/DisplaySettings.swift): the pin choice read from the current keys,
# the legacy single key migrated once; and the strips' hover-highlight and close-button geometry
# (Tally/Core/PinnedStripGeometry.swift, B-5341). Foundation only, no Xcode test target. Count assertions with
# `command grep -c '^PASS:'`; exits non-zero on failure.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)/run
swiftc -o "$out" Tally/Stores/DisplaySettings.swift Tally/Core/PinnedStripGeometry.swift \
  tests/pinnedstyle/main.swift tests/pinnedstyle/geometry_checks.swift
"$out"

# Source locks (B-5341): the strip views take their numbers from PinnedStripGeometry and keep none of
# their own, so the geometry the assertions above run on is the geometry on screen.
lock_fail=0
lock() { # lock <description> <pass|fail>
  if [ "$2" = pass ]; then echo "PASS: lock: $1"; else echo "FAIL: lock: $1"; lock_fail=$((lock_fail + 1)); fi
}
views="${PINNED_LOCK_DIR:-Tally/Views}"
for f in PinnedCompactView.swift PinnedRingStrip.swift; do
  if command grep -q 'PinnedStripGeometry.layout(' "$views/$f"; then lock "$f reads PinnedStripGeometry.layout" pass
  else lock "$f reads PinnedStripGeometry.layout" fail; fi
  for banned in '\bcellPad\b' '\binkInset\b' '\btrailingTrim\b' '\bendGap\b' '\bpitchPad\b' 'padding\(-2\)' '\bcalloutRadius\b' '\bcloseOrigin\b' '\bPinnedStripMetrics\b'; do
    if command grep -qE "$banned" "$views/$f"; then lock "$f has no private '$banned'" fail
    else lock "$f has no private '$banned'" pass; fi
  done
done
if command grep -q 'PinnedStripGeometry.closeHitRect' "$views/PinnedCompactView.swift"; then
  lock "PinnedCompactView sizes the close button from closeHitRect" pass
else lock "PinnedCompactView sizes the close button from closeHitRect" fail; fi
[ "$lock_fail" -eq 0 ] || { echo "$lock_fail source lock(s) failed"; exit 1; }
echo "ALL LOCKS PASS"
