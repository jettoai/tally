#!/bin/bash
# Both local and handoff builds finish here. Expose the DMG to Sparkle only after
# verification of the exact bytes that will be published.
set -euo pipefail
[ "$#" -ge 4 ] || { echo "usage: $0 <app> <output.dmg> <identity> <notary options...>" >&2; exit 2; }
app=$1
out=$2
identity=$3
shift 3
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$(dirname "$out")"
stage=$(mktemp -d "$(dirname "$out")/.package.XXXXXXXX")
image="$stage/$(basename "$out")"
trap 'rm -f "$image"; rmdir "$stage"' EXIT

"$here/make-dmg.sh" "$app" "$image"
codesign --sign "$identity" --identifier ai.jetto.tally.dmg --timestamp "$image"
codesign --verify --strict "$image"
xcrun notarytool submit "$image" "$@" --wait
xcrun stapler staple "$image"
"$here/verify-dmg.sh" "$image" "$app"
mv "$image" "$out"
