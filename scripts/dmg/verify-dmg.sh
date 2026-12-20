#!/bin/bash
# Use the same checks on a downloaded release. The ticket belongs to the outer
# distribution container. The signed app must still pass strict checks inside it.
set -euo pipefail
[ "$#" -ge 1 ] && [ "$#" -le 2 ] || { echo "usage: $0 <image.dmg> [source.app]" >&2; exit 2; }
image=$1
team='anchor apple generic and certificate leaf[subject.OU] = "87Z993GX39"'
codesign --verify --strict -R="$team and identifier \"ai.jetto.tally.dmg\"" "$image"
xcrun stapler validate "$image"
spctl --assess --type open --context context:primary-signature --verbose "$image"

mount=$(mktemp -d "${TMPDIR:-/tmp}/tally-verify.XXXXXXXX")
attached=0
cleanup() {
  if [ "$attached" = 1 ]; then hdiutil detach "$mount" -quiet; fi
  rmdir "$mount"
}
trap cleanup EXIT
hdiutil attach "$image" -readonly -nobrowse -noautoopen -mountpoint "$mount" -quiet
attached=1
app="$mount/Tally.app"
[ -d "$app" ] && [ ! -L "$app" ] || { echo "Missing Tally.app in disk image" >&2; exit 1; }
codesign --verify --strict --deep --all-architectures -R="$team and identifier \"ai.jetto.tally\"" "$app"
spctl --assess --type execute --verbose "$app"
if [ "$#" = 2 ]; then
  # Reject a valid, signed image from a different build or distribution channel.
  for file in Info.plist MacOS/Tally _CodeSignature/CodeResources; do
    cmp "$2/Contents/$file" "$app/Contents/$file"
  done
fi
