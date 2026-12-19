#!/bin/bash
# Full release: check the release notes → build/notarize DMG → merge appcast (append-only, signed,
# the update window's notes embedded) → tag → GitHub Release (DMG + appcast.xml as assets).
#
# Run scripts/release-prepare.sh <version> first. It commits the version bump together with the
# release notes ledger, so this script (and the global release gate) check exactly the HEAD that is
# compiled and tagged. scripts/release-notes-check.sh runs before anything is written; with a
# linked overlay its check runs too, so a failing overlay never leaves the public release out alone.
#
# The Sparkle feed URL baked into the app is
#   https://github.com/jettoai/tally/releases/latest/download/appcast.xml
# so every release MUST upload a MERGED appcast (full history) - that URL always resolves to the
# newest release's asset. The append-only and signature checks below guard exactly that.
# A version.json asset ({"id":"<the public snapshot commit sha>"}) is uploaded too, so Baton can read the live commit
# at releases/latest/download/version.json.
#
# The app is compiled on the MBP and signed, notarized and stapled here (scripts/build-on-mbp.sh).
# --local builds everything on this Mac instead (scripts/build-release.sh); a failed MBP build is
# never retried locally on its own.
#
# Running supervisors sit a routine update out until their window restarts. A release that fixes a
# supervisor crash or leak, or breaks what a running supervisor reads, passes
# --require-supervisor-restart to scripts/release-prepare.sh, which raises TallySupervisorFloor to
# this version. A release run from the overlay alone has no such flag: edit TallySupervisorFloor in
# project.yml and commit it first.
#
# Usage: scripts/release-prepare.sh <version> [--require-supervisor-restart]
#        scripts/release.sh <version> [--local]
#   e.g. scripts/release-prepare.sh 0.2.0 && scripts/release.sh 0.2.0
set -euo pipefail

cd "$(dirname "$0")/.."

VERSION="${1:?usage: release.sh <version, e.g. 0.2.0> [--local]  (run scripts/release-prepare.sh <version> first)}"
shift
LOCAL=0
for arg in "$@"; do
  case "$arg" in
    --local) LOCAL=1 ;;
    *) echo "unknown option: $arg (--require-supervisor-restart now belongs to scripts/release-prepare.sh)" >&2; exit 1 ;;
  esac
done
REPO="jettoai/tally"
TAG="v$VERSION"
DOWNLOAD_PREFIX="https://github.com/$REPO/releases/download/$TAG/"
die() { echo "release.sh: $*" >&2; exit 1; }
. "$(dirname "$0")/release-notes-lib.sh"

echo "==> release notes check (nothing is written before it passes)"
RELEASE_SHA=$(git rev-parse HEAD)
[ -z "$(git status --porcelain=v1 --untracked-files=no)" ] || die "tracked files have uncommitted changes; the build must be exactly HEAD"
command grep -qF "MARKETING_VERSION: \"$VERSION\"" project.yml || die "project.yml is not at $VERSION: run scripts/release-prepare.sh $VERSION first"
rn_gate notes-ledger "$PWD" HEAD "$VERSION" > /dev/null || die "run scripts/release-prepare.sh $VERSION first"
git rev-parse -q --verify "refs/tags/$TAG" > /dev/null && die "tag $TAG already exists"
# The public repo gets one snapshot commit of this release on top of what GitHub's main is now (rust/crates/stackgate/src/snapshot.rs);
# none of the private history is pushed. The pre-push leak gate reads origin/main as "already public", so origin must be the real
# remote and origin/main must be what it serves, or the gate would wave through paths and strings that are not public at all.
git remote get-url origin | command grep -Eq "^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)$REPO(\.git)?$" \
  || die "origin is not $REPO on GitHub; the snapshot is built on, and pushed to, the real public remote"
PUBLIC_BASE=$(git ls-remote --exit-code origin refs/heads/main | cut -f1) || die "cannot read origin's main"
git cat-file -e "$PUBLIC_BASE^{commit}" 2> /dev/null || die "origin's main $PUBLIC_BASE is not in this clone: git fetch origin"
[ "$(git rev-parse refs/remotes/origin/main)" = "$PUBLIC_BASE" ] || die "refs/remotes/origin/main is not origin's main ($PUBLIC_BASE): git fetch origin"
rn_rc=0
RN_OUT=$(RELEASE_NOTES_TARGET="$RELEASE_SHA" bash scripts/release-notes-check.sh 2>&1) || rn_rc=$?
[ "$rn_rc" -eq 0 ] || { printf '%s\n' "$RN_OUT"; die "release notes check failed (rc=$rn_rc; 1 = content or coverage, 2 = prerequisite)"; }
printf '%s\n' "$RN_OUT" | tail -1
if [ -x overlay/release.sh ]; then
  OVERLAY_SHA=$(git -C overlay rev-parse HEAD) || die "cannot read overlay HEAD"
  rn_gate notes-ledger "$PWD/overlay" "$OVERLAY_SHA" "$VERSION" > /dev/null \
    || die "overlay is not prepared for $VERSION: run overlay/release-prepare.sh $VERSION first"
  rn_rc=0
  RN_OUT=$(TALLY_TREE="${TALLY_TREE:-$PWD}" RELEASE_NOTES_TARGET="$OVERLAY_SHA" bash overlay/scripts/release-notes-check.sh 2>&1) || rn_rc=$?
  [ "$rn_rc" -eq 0 ] || { printf '%s\n' "$RN_OUT"; die "overlay release notes check failed (rc=$rn_rc); prepare it with overlay/release-prepare.sh"; }
  printf '%s\n' "$RN_OUT" | tail -1
fi

echo "==> build + notarize"
if [ "$LOCAL" = 1 ]; then scripts/build-release.sh; else scripts/build-on-mbp.sh; fi
DMG="dist/Tally-$VERSION.dmg"
[ -f "$DMG" ] || { echo "expected $DMG" >&2; exit 1; }

echo "==> verify the DMG that will be uploaded carries no overlay"
MNT=$(mktemp -d)
hdiutil attach "$DMG" -nobrowse -readonly -mountpoint "$MNT" -quiet
check_rc=0
scripts/check-overlay-bundle.sh --absent "$MNT/Tally.app" \
  "$MNT/Tally.app/Contents/Helpers/swift/tally" "$MNT/Tally.app/Contents/Helpers/tally" || check_rc=$?
hdiutil detach "$MNT" -quiet
[ "$check_rc" -eq 0 ] || exit 1

echo "==> merge appcast (append-only)"
FEED=build/feed
rm -rf "$FEED"; mkdir -p "$FEED"
BEFORE=0
if curl -fsSL "https://github.com/$REPO/releases/latest/download/appcast.xml" -o "$FEED/appcast.xml"; then
  BEFORE=$(grep -c '<item>' "$FEED/appcast.xml" || true)
  echo "    existing appcast: $BEFORE item(s)"
else
  echo "    no existing appcast (first release)"
fi
cp "$DMG" "$FEED/"

# The update window's notes ride inside the appcast item. generate_appcast embeds a same-named .html
# next to the DMG as the new item's <description>; an empty release has no .html and no description.
NOTES=build/notes
rm -rf "$NOTES"; mkdir -p "$NOTES"
rn_resolve_uk "$NOTES"
rn_render_repo "$PWD" "$VERSION" "$NOTES/Tally-$VERSION.html" "$NOTES"
echo "    update window notes: $RN_RESULT"
[ "$RN_RESULT" != rendered ] || cp "$NOTES/Tally-$VERSION.html" "$FEED/"

GA=$(find ~/Library/Developer/Xcode/DerivedData/Tally-*/SourcePackages/artifacts -name generate_appcast -type f | head -1)
[ -n "$GA" ] || { echo "generate_appcast not found - build once so SPM fetches Sparkle" >&2; exit 1; }
"$GA" --account ai.jetto.tally \
  --download-url-prefix "$DOWNLOAD_PREFIX" \
  --maximum-versions 0 \
  --embed-release-notes \
  "$FEED"
rm -f "$FEED/Tally-$VERSION.html"
rn_gate notes-appcast "$FEED/appcast.xml" "Tally-$VERSION.dmg" "$RN_RESULT" || die "the new appcast item does not carry its notes inline"

AFTER=$(grep -c '<item>' "$FEED/appcast.xml" || true)
grep -q "Tally-$VERSION.dmg" "$FEED/appcast.xml" || { echo "new item missing from appcast" >&2; exit 1; }
grep -Eq "Tally-$VERSION\.dmg.*sparkle:edSignature|sparkle:edSignature.*Tally-$VERSION\.dmg" "$FEED/appcast.xml" \
  || { echo "new item unsigned - SUPublicEDKey / Keychain key mismatch?" >&2; exit 1; }
[ "$AFTER" -ge "$BEFORE" ] || { echo "appcast shrank ($BEFORE -> $AFTER)" >&2; exit 1; }

echo "==> snapshot + tag"
[ "$(git rev-parse HEAD)" = "$RELEASE_SHA" ] || die "HEAD moved during the build; $RELEASE_SHA is what was checked and compiled"
[ "$(git ls-remote --exit-code origin refs/heads/main | cut -f1)" = "$PUBLIC_BASE" ] \
  || die "origin's main moved during the build; integrate it, then start over (the snapshot's parent is $PUBLIC_BASE)"
SNAP=$(rn_gate release-snapshot "$PWD" "$TAG" "$RELEASE_SHA" "$PUBLIC_BASE") || die "cannot make the snapshot of $RELEASE_SHA"
[[ "$SNAP" =~ ^[0-9a-f]{40}$ ]] || die "release-snapshot printed '$SNAP', not a commit sha"
echo "    snapshot $SNAP (source $RELEASE_SHA, parent $PUBLIC_BASE)"

echo "==> GitHub release"
# Fast-forward of main plus the tag in one atomic push; the local main is never pushed and never moves. After a refused push delete
# refs/tags/$TAG and refs/tally/source/$TAG, fix the cause, and rerun only this push and the gh release below (build/feed is kept).
git push --atomic --no-follow-tags origin "$SNAP:refs/heads/main" "refs/tags/$TAG:refs/tags/$TAG"
# A stable-named copy rides along so the README's download link
# (releases/latest/download/Tally.dmg) always fetches the newest version directly.
cp "$DMG" "$FEED/Tally.dmg"
# version.json: the release commit's full sha, so Baton can read which commit is live.
printf '{"id":"%s"}\n' "$SNAP" > "$FEED/version.json"
gh release create "$TAG" "$DMG" "$FEED/Tally.dmg" "$FEED/appcast.xml" "$FEED/version.json" \
  --repo "$REPO" --title "Tally $VERSION" --generate-notes --verify-tag

echo "==> done - verify: curl -sL https://github.com/$REPO/releases/latest/download/appcast.xml | grep $VERSION"

# A linked overlay may publish its own build of this version through its own feed.
if [ -x overlay/release.sh ]; then
  echo "==> overlay release"
  overlay/release.sh "$VERSION" $([ "$LOCAL" = 1 ] && echo --local) \
    || { echo "public release $TAG is out; the overlay release failed" >&2; exit 1; }
fi
