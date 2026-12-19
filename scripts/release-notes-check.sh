#!/bin/bash
# Release notes v2 check for the repo in the current directory. The global release gate
# (release-notes/config.json "check"), release.sh and the overlay's wrapper all run this one file.
#   gate:     RELEASE_NOTES_TARGET=<full HEAD sha> release-notes-check.sh
#   preview:  release-notes-check.sh --preview <next version>   (release-dry.sh; advisory, HEAD need not be prepared)
# rc 0 pass, 1 content or coverage failure, 2 prerequisite failure. Only the CLI and the Rust gate
# (rust/crates/stackgate, notes-*) judge; this file feeds them the candidate, the previous ledger and the base.
set -uo pipefail

die() { echo "release-notes-check: $*" >&2; exit 2; }
. "$(dirname "$0")/release-notes-lib.sh"

ROOT=$(git rev-parse --show-toplevel 2> /dev/null) || die "not inside a git repo"
cd "$ROOT" || die "cannot enter $ROOT"
MODE=gate
if [ "${1:-}" = "--preview" ]; then MODE=preview; PVER="${2:?usage: release-notes-check.sh --preview <version>}"; fi
if [ "$MODE" = gate ]; then
  TARGET="${RELEASE_NOTES_TARGET:-}"
  rn_gate notes-target "$PWD" "$TARGET" || exit 2   # the gate says why on stderr
else
  TARGET=$(git rev-parse HEAD) || die "cannot read HEAD"
fi
[ -d "$FRAG" ] || die "no fragment directory $FRAG"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/rn-check-XXXXXX") || die "cannot create a temp dir"
trap 'rm -rf "$TMP"' EXIT
rn_resolve_uk "$TMP"
rn_base_prior "$TMP/prior.json"
echo "release-notes-check: base $BASE_TAG (${BASE:0:7}) -> target ${TARGET:0:7} ($MODE)" >&2

if [ "$MODE" = gate ]; then
  git show "${TARGET}:${LEDGER}" > "$TMP/candidate.json" 2> /dev/null || die "the candidate tree has no $LEDGER"
  VER=$(rn_gate notes-ledger "$PWD" "$TARGET") || exit 2
else
  # Preview: assemble the next version from the fragments now. The gate needs no such step: coverage
  # re-derives the committed ledger from the fragments itself (mutation-checked: a hand-edited title or
  # timestamp still fails it).
  VER="$PVER"
  uk assemble --fragments "$FRAG" --releases "$TMP/prior.json" --out "$TMP/candidate.json" \
    --version "$VER" --at "$(TZ=Asia/Taipei date '+%Y-%m-%dT%H:%M:%S+08:00')" >&2 || exit $?
fi

rc=0
uk coverage --base "$BASE" --target "$TARGET" --config release-notes/config.json --fragments "$FRAG" \
  --prior "$TMP/prior.json" --releases "$TMP/candidate.json" --latest "$VER" > "$TMP/coverage.out" || rc=$?
if [ "$rc" -ne 0 ]; then cat "$TMP/coverage.out"; exit "$rc"; fi
[ -s "$TMP/coverage.out" ] || die "coverage printed nothing; not treating that as a pass"
cat "$TMP/coverage.out"
if [ "$MODE" = preview ]; then
  rn_render "$FRAG" "$TMP/candidate.json" "$TMP/prior.json" "$VER" "$TMP/notes.html"
  echo "release-notes-check: preview notes: $RN_RESULT"
  [ -z "${RN_PREVIEW_HTML:-}" ] || cp "$TMP/notes.html" "$RN_PREVIEW_HTML"
fi
