#!/bin/bash
# Offline control-flow tests. No signing identity, network, or real mount.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/source.app/Contents/MacOS" "$work/source.app/Contents/_CodeSignature"
for file in Info.plist MacOS/Tally _CodeSignature/CodeResources; do echo original > "$work/source.app/Contents/$file"; done
export work
export TMPDIR="$work"
export PATH="$work/bin:$PATH"
cp scripts/dmg/{package-release,verify-dmg}.sh "$work/bin/"
cat > "$work/bin/stub" <<'STUB'
#!/bin/bash
set -eu
case "$(basename "$0") $1" in
  make-dmg.sh*) step=build; echo candidate > "$2" ;;
  'codesign --sign') step=sign ;;
  'codesign --verify')
    case "$*" in
      *--deep*) step=app-strict ;;
      *ai.jetto.tally.dmg*) step=image-strict ;;
      *) step=before-notary ;;
    esac
    [[ "$*" = *--strict* ]] || exit 2 ;;
  'xcrun notarytool') step=submit; [[ "$2" = submit && "$*" = *--wait* ]] || exit 2 ;;
  'xcrun stapler') step=$2 ;;
  'spctl --assess') step="assess-$3" ;;
  'hdiutil attach')
    step=attach
    [[ "$*" = *-readonly* ]] || exit 2
    while [ "$1" != -mountpoint ]; do shift; done
    cp -R "$work/source.app" "$2/Tally.app"
    if [ "$fail" = mismatch ]; then echo other > "$2/Tally.app/Contents/Info.plist"; fi ;;
  'hdiutil detach') step=detach; mv "$2/Tally.app" "$work/detached-$fail.app" ;;
  *) exit 2 ;;
esac
echo "$step" >> "$work/events"
[ "$step" != "$fail" ]
STUB
chmod +x "$work/bin/stub"
for cmd in make-dmg.sh codesign xcrun spctl hdiutil; do ln -s stub "$work/bin/$cmd"; done
order="build sign before-notary submit staple image-strict validate assess-open attach app-strict assess-execute detach"
export fail
for fail in none $order mismatch; do
  : > "$work/events"
  echo previous > "$work/out.dmg"
  rc=0
  "$work/bin/package-release.sh" "$work/source.app" "$work/out.dmg" identity --keychain-profile fixture > "$work/log" 2>&1 || rc=$?
  if [ "$fail" = none ]; then
    [ "$rc" = 0 ] && [ "$(cat "$work/out.dmg")" = candidate ] && [ "$(paste -sd ' ' "$work/events")" = "$order" ] || {
      cat "$work/events" "$work/log"; exit 1;
    }
  else
    [ "$rc" != 0 ]
    [ "$(cat "$work/out.dmg")" = previous ]
    if [ "$fail" != mismatch ]; then grep -qx "$fail" "$work/events"; fi
    case "$fail" in app-strict|assess-execute|mismatch) grep -qx detach "$work/events" ;; esac
  fi
  echo "PASS: packaging, failure point $fail"
done
python3 -I - <<'PY'
import runpy
settings = runpy.run_path("scripts/dmg/settings.py", init_globals={"defines": {"app":"Tally.app", "background":"bg"}})
assert "Tally.app" not in settings.get("hide_extensions", [])
PY
for script in scripts/build-release.sh scripts/sign-and-notarize.sh; do
  grep -q '^scripts/dmg/package-release.sh ' "$script"
done
