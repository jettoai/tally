#!/bin/bash
# Prepares a public release as ONE commit, before scripts/release.sh runs: bumps the version and build
# number in project.yml, registers the bump as an internal release-notes item, assembles
# release-notes/releases.json for this version, and commits all of it with the Release-Note-Items trailer.
# The global release gate and release.sh then check exactly this HEAD.
# Usage: scripts/release-prepare.sh <version> [--require-supervisor-restart]
#   --require-supervisor-restart raises TallySupervisorFloor to this version (see release.sh).
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${1:?usage: release-prepare.sh <version, e.g. 0.2.0> [--require-supervisor-restart]}"
shift
RAISE_FLOOR=0
for arg in "$@"; do
  case "$arg" in
    --require-supervisor-restart) RAISE_FLOOR=1 ;;
    *) echo "unknown option: $arg" >&2; exit 1 ;;
  esac
done
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "version must be X.Y.Z (got '$VERSION')" >&2; exit 1; }
[ -z "$(git status --porcelain=v1 --untracked-files=no)" ] || { echo "tracked files have uncommitted changes; commit them first" >&2; exit 1; }

ID="rn-release-${VERSION//./-}"
FRAGMENT="release-notes/fragments/$ID.json"
[ ! -e "$FRAGMENT" ] || { echo "$FRAGMENT already exists: $VERSION is already prepared" >&2; exit 1; }

echo "==> bump project.yml to $VERSION"
sed -i '' "s/MARKETING_VERSION: \"[^\"]*\"/MARKETING_VERSION: \"$VERSION\"/" project.yml
if [ "$RAISE_FLOOR" = 1 ]; then
  sed -i '' "s/TallySupervisorFloor: \"[^\"]*\"/TallySupervisorFloor: \"$VERSION\"/" project.yml
  grep -qF "TallySupervisorFloor: \"$VERSION\"" project.yml \
    || { echo "TallySupervisorFloor not found in project.yml" >&2; exit 1; }
fi
# History was rewritten on 2026-10-03, so the commit count alone can fall below a shipped build
# and Sparkle would offer nothing.
PREV_BUILD=$(sed -n 's/.*CURRENT_PROJECT_VERSION: "\([0-9]*\)".*/\1/p' project.yml)
COUNT=$(git rev-list --count HEAD)
BUILD_NUM=$(( COUNT > PREV_BUILD ? COUNT : PREV_BUILD + 1 ))
sed -i '' "s/CURRENT_PROJECT_VERSION: \"[^\"]*\"/CURRENT_PROJECT_VERSION: \"$BUILD_NUM\"/" project.yml

echo "==> release notes: register the bump, assemble the ledger"
printf '{\n  "schemaVersion": 2,\n  "releaseNoteId": "%s",\n  "items": [\n    { "id": "%s", "decision": "收進內部", "impact": "純內部", "reason": "Version and build number bump for this release." }\n  ]\n}\n' \
  "$ID" "$ID" > "$FRAGMENT"
scripts/release-notes-prepare.sh "$VERSION"

echo "==> commit"
git add project.yml release-notes
git commit -q -m "release: v$VERSION" -m "Release-Note-Items: $ID"
echo "    prepared $(git rev-parse --short HEAD); next: scripts/release.sh $VERSION"
