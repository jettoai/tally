#!/bin/bash
# Differential run for the ownership-dialog reader (B-5936): the supervisor suite is compiled with
# the OLD Swift reader (from git, tests/ownerparity/extract.py) beside the Rust one, and every call
# of the shell in TallyCLI/SessionOwnerDialog.swift is answered by both and compared, over every
# screen the whole suite reads plus the Unicode corpus in tests/supervisor/ownerparitychecks.swift.
#
#   OWNER_PARITY_REF=<git ref>        the commit the old reader is taken from (default 7c86d74d)
#   OWNER_PARITY_MUTANT=char|sigma|noedge  builds the Rust reader wrong on purpose (a unit is a `char`;
#                                     lower case by str::to_lowercase; rule R3 removed); the run must
#                                     then FAIL, which is how the corpus and the grid are shown to
#                                     tell the models apart. Own target dir, so the
#                                     normal build is not touched.
#
# Not part of run-all-tests.sh: it compiles the whole supervisor suite a second time, and the
# testrun collector takes only tests/run-*-tests.sh, which this name is not.
set -euo pipefail
cd "$(dirname "$0")/../.."
ref="${OWNER_PARITY_REF:-7c86d74d}"
git rev-parse --verify --quiet "$ref^{commit}" >/dev/null || { echo "FAIL: $ref is not a commit"; exit 1; }
work=$(mktemp -d)
python3 -I tests/ownerparity/extract.py "$ref" "$work"
export OWNER_PARITY_EXTRA="$work/legacyownerdialog.swift $work/legacyownerdialogproof.swift"
export OWNER_PARITY_FLAGS="-D TALLY_OWNER_DIFF"
if [ -n "${OWNER_PARITY_MUTANT:-}" ]; then
  export OWNER_PARITY_CARGO_FEATURES="owner-mutant-${OWNER_PARITY_MUTANT}"
  export OWNER_PARITY_TARGET_DIR="$work/target"
fi
exec ./tests/run-supervisor-tests.sh
