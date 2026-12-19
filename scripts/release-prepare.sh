#!/bin/bash
# Prepares a public release as ONE commit, before scripts/release.sh runs: bumps the version and build
# number in project.yml, registers the bump as an internal release-notes item, assembles
# release-notes/releases.json for this version, and commits all of it with the Release-Note-Items trailer.
# The global release gate and release.sh then check exactly this HEAD.
# Usage: scripts/release-prepare.sh <version>
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${1:?usage: release-prepare.sh <version, e.g. 0.2.0>}"
shift
if [ "$#" -ne 0 ]; then
  echo "Unexpected option: $1. Releases preserve running sessions and cannot force a restart." >&2
  exit 1
fi
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "version must be X.Y.Z (got '$VERSION')" >&2; exit 1; }
[ -z "$(git status --porcelain=v1 --untracked-files=no)" ] || { echo "tracked files have uncommitted changes; commit them first" >&2; exit 1; }

ID="rn-release-${VERSION//./-}"
FRAGMENT="release-notes/fragments/$ID.json"
[ ! -e "$FRAGMENT" ] || { echo "$FRAGMENT already exists: $VERSION is already prepared" >&2; exit 1; }

echo "==> bump project.yml to $VERSION"
sed -i '' "s/MARKETING_VERSION: \"[^\"]*\"/MARKETING_VERSION: \"$VERSION\"/" project.yml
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
