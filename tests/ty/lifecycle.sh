#!/bin/bash
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" RECORD="$work/record"
helpers="$work/Tally.app/Contents/Helpers"
mkdir -p "$HOME/.local/bin" "$helpers"
cp rust/target/debug/ty "$helpers/ty"
cat > "$helpers/tally" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" > "$RECORD"
case "${MODE:-ok}" in
  fail) exit 7;;
  invalid) echo 'usage: tally';;
  incomplete) echo '{"state":"incomplete"}';;
  *) case "$*" in
    *-install|*-repair) echo '{"state":"installed","changes":[],"retainedAdaptations":2}';;
    *) echo '{"state":"not-installed","changes":[],"retainedAdaptations":2}';;
  esac;;
esac
FAKE
chmod +x "$helpers/tally"
export PATH="$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
expect() { local rc=0; "$@" >"$work/out" 2>"$work/err" || rc=$?; [[ $rc == "$want" ]] || { cat "$work/err" >&2; echo "unexpected rc $rc" >&2; exit 1; }; }
want=7 MODE=fail expect "$helpers/ty" install --json
[[ ! -L "$HOME/.local/bin/ty" ]]
want=1 MODE=incomplete expect "$helpers/ty" install --json
[[ ! -L "$HOME/.local/bin/ty" ]]
want=1 MODE=invalid expect "$helpers/ty" install --json
[[ ! -L "$HOME/.local/bin/ty" ]]
want=0 expect "$helpers/ty" install --dry-run --json
grep -qx 'harness tools lifecycle-doctor' "$RECORD"
[[ ! -L "$HOME/.local/bin/ty" ]]
want=0 expect "$helpers/ty" install --json
grep -q '"shortcut":"managed"' "$work/out"
grep -q '"alias":"managed"' "$work/out"
want=0 expect "$helpers/ty" repair --json
want=2 expect "$helpers/ty" uninstall --json extra
want=2 expect "$helpers/ty" install --all
want=0 expect "$helpers/ty" uninstall --all --dry-run --json
grep -qx 'harness tools lifecycle-doctor' "$RECORD"
want=1 expect "$helpers/ty" uninstall --all --json
grep -qx 'harness tools lifecycle-uninstall-all' "$RECORD"
[[ -L "$HOME/.local/bin/ty" ]]
want=2 expect "$helpers/ty" uninstall --include-adaptations --json
want=0 expect "$helpers/ty" uninstall --json
grep -qx 'harness tools lifecycle-uninstall' "$RECORD"
[[ ! -L "$HOME/.local/bin/ty" && ! -L "$HOME/.local/bin/tally" ]]
PATH=/usr/bin:/bin want=0 expect "$helpers/ty" install --json
grep -q '"binOnPath":false' "$work/out"
[[ -L "$HOME/.local/bin/ty" && -L "$HOME/.local/bin/tally" ]]
rm "$HOME/.local/bin/ty"
want=0 expect "$helpers/ty" uninstall --json
[[ ! -L "$HOME/.local/bin/tally" ]]
ln -s "$helpers/ty" "$work/indirect"
ln -s "$work/indirect" "$HOME/.local/bin/ty"
want=0 expect "$helpers/ty" uninstall --json
[[ -L "$HOME/.local/bin/ty" ]]
rm "$HOME/.local/bin/ty"
echo foreign > "$HOME/.local/bin/ty"
want=0 expect "$helpers/ty" install --json
grep -q '"shortcut":"conflict"' "$work/out"
grep -qx foreign "$HOME/.local/bin/ty"
rm "$HOME/.local/bin/ty"
mkdir -p "$work/other"
printf '#!/bin/sh\n' > "$work/other/ty"
chmod +x "$work/other/ty"
PATH="$work/other:$PATH" want=0 expect "$helpers/ty" install --json
grep -q '"shortcut":"conflict"' "$work/out"
[[ ! -e "$HOME/.local/bin/ty" ]]
mkdir -p "$HOME/.local/share/tally/ty-cli"
cp "$helpers/ty" "$HOME/.local/share/tally/ty-cli/ty"
ln -s "$HOME/.local/share/tally/ty-cli/ty" "$HOME/.local/bin/ty"
ln -s ty "$HOME/.local/bin/tally"
want=0 expect "$helpers/ty" uninstall --json
[[ -L "$HOME/.local/bin/ty" && -L "$HOME/.local/bin/tally" ]]
grep -q '"shortcut":"legacy"' "$work/out"
echo 'PASS: lifecycle isolation, failures, dry-run, ownership and idempotence'
