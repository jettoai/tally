#!/bin/bash
# Writes release-notes/releases.json for the repo in the current directory: the fragments assembled on
# top of the previous ledger (read from the base tag's tree) as release <version>. Does not commit;
# release-prepare.sh (public) and the overlay's release-prepare.sh commit the result.
# Usage: release-notes-prepare.sh <version>
set -euo pipefail

die() { echo "release-notes-prepare: $*" >&2; exit 2; }
. "$(dirname "$0")/release-notes-lib.sh"

VERSION="${1:?usage: release-notes-prepare.sh <version>}"
ROOT=$(git rev-parse --show-toplevel) || die "not inside a git repo"
cd "$ROOT"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/rn-prepare-XXXXXX")
trap 'rm -rf "$TMP"' EXIT
rn_resolve_uk "$TMP"
rn_base_prior "$TMP/prior.json"
echo "    base $BASE_TAG (${BASE:0:7})"
uk assemble --fragments "$FRAG" --releases "$TMP/prior.json" --out "$LEDGER" \
  --version "$VERSION" --at "$(TZ=Asia/Taipei date '+%Y-%m-%dT%H:%M:%S+08:00')"
