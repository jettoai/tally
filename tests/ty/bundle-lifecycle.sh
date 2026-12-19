#!/bin/bash
# Exercise the public entry, ty and a real Swift backend. The proxy adds
# all four isolation arguments, including on the read-only doctor call.
set -euo pipefail
cd "$(dirname "$0")/../.."
command -v jq >/dev/null || { echo 'FAIL: jq is required' >&2; exit 1; }
backend=${1:?pass the compiled Swift CLI}
[[ "$backend" = /* && -x "$backend" ]]
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/clean home"
helpers="$work/Test Tally.app/Contents/Helpers"
mkdir -p "$helpers/swift" "$HOME/claude" "$HOME/codex"
cp rust/target/release/{ty,tally} "$helpers/"
cp "$backend" "$helpers/swift/test-cli"
cat > "$helpers/swift/tally" <<'PROXY'
#!/bin/bash
set -euo pipefail
[[ $# == 3 && "$1" == harness && "$2" == tools && "$3" == lifecycle-* ]]
exec "$(dirname "$0")/test-cli" "$@" --source-home "$HOME/claude" --target-home "$HOME/codex" \
  --skills-root "$HOME/skills" --state-root "$HOME/state/harness"
PROXY
chmod +x "$helpers/swift/tally"
export PATH="$HOME/.local/bin:/usr/bin:/bin"
expect_state() {
    local state=$1
    shift
    "$@" --json | jq -e --arg s "$state" '.state == $s and has("alias") and has("shortcut")' >/dev/null \
        || { echo "FAIL: $* expected state $state" >&2; exit 1; }
}
printf '{"userSetting":true}\n' > "$HOME/claude/settings.json"
cp "$HOME/claude/settings.json" "$work/original.json"
expect_state not-installed "$helpers/ty" install --dry-run
[[ ! -e "$HOME/state" && ! -e "$HOME/.local/bin/ty" ]]
expect_state installed "$helpers/ty" install
[[ -L "$HOME/.local/bin/ty" && -L "$HOME/.local/bin/tally" ]]
expect_state installed "$helpers/tally" doctor
expect_state installed tally install
cmp "$HOME/skills/tally-harness/SKILL.md" "$HOME/claude/skills/tally-harness/SKILL.md"
rm "$HOME/skills/tally-harness/SKILL.md"
expect_state incomplete ty doctor
expect_state installed ty repair
expect_state installed ty uninstall --dry-run
expect_state not-installed tally uninstall
expect_state not-installed "$helpers/ty" uninstall
expect_state installed "$helpers/ty" install
expect_state installed ty uninstall --all --dry-run
expect_state not-installed ty uninstall --all
cmp "$HOME/claude/settings.json" "$work/original.json"
[[ ! -e "$HOME/codex/hooks.json" && ! -e "$HOME/skills/tally-harness/SKILL.md" ]]
[[ ! -L "$HOME/.local/bin/ty" && ! -L "$HOME/.local/bin/tally" ]]
echo 'PASS: bundled ty and tally, isolated Swift lifecycle, repair, cleanup and preserved settings'
