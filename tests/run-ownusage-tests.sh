#!/bin/bash
# A verb that has its own full usage string answers `--help` with THAT string, not with the excerpt
# of the root usage (TallyCLI/CLIHelp.swift). The expected text is what the verb itself prints on a
# bad argument (stderr, first line prefixed "[tally] " by warn), a different path in the product than
# the one under test. Exit 0, stdout only, and only that verb's text.
# TALLY_CLI_BIN=<path> tests that binary instead of building this tree's TallyCLI.
# Count assertions with `command grep -c '^PASS:'`.
set -uo pipefail
cd "$(dirname "$0")/.."
if [ -n "${TALLY_CLI_BIN:-}" ]; then
    bin="$TALLY_CLI_BIN"
else
    [ -d Tally.xcodeproj ] || xcodegen generate --spec project.yml
    xcodebuild build -project Tally.xcodeproj -scheme TallyCLI -configuration Debug \
        -destination 'platform=macOS' -derivedDataPath build/cli-dd-ownusage -quiet \
        CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=""
    bin=build/cli-dd-ownusage/Build/Products/Debug/tally
fi
[ -x "$bin" ] || { echo "FAIL: no binary at $bin"; exit 1; }
bin=$(cd "$(dirname "$bin")" && pwd)/$(basename "$bin")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home"
failed=0
check() { if [ "$2" = 0 ]; then echo "PASS: $1"; else echo "FAIL: $1"; failed=1; fi; }
run() { HOME="$work/home" "$bin" "$@"; }

# verb words | arguments that make the verb print its own usage and exit 2
while IFS='|' read -r verb bad; do
    run $verb --help > "$work/help.out" 2> "$work/help.err"; rc=$?
    run $verb $bad > "$work/bad.out" 2> "$work/bad.err"
    # window-status prints its usage on stderr without the prefix; the others prefix the first line.
    sed '1s/^\[tally\] //' "$work/bad.err" > "$work/want.txt"
    check "O1 \`tally $verb --help\` exits 0, prints on stdout only" $(( rc != 0 || $(wc -c < "$work/help.err") != 0 ))
    [ "$(cat "$work/help.out")" = "$(cat "$work/want.txt")" ]
    check "O2 \`tally $verb --help\` is the verb's own usage string, not the root excerpt" $?
done <<'EOF'
session send|--bogus
type claude|--bogus
send claude|--bogus
message claude|--bogus
session list|--bogus
session clear|--bogus
session model|
session skip-update|--bogus
session window-status|--bogus
share|
prespawn|bogus
EOF

run session list --help > "$work/list.out" 2>/dev/null
! command grep -q "tally session send" "$work/list.out"
check "O3 \`session list --help\` prints that verb only, not the whole session group" $?
run session send --help > "$work/send.out" 2>/dev/null
command grep -q -- "--result-text" "$work/send.out" && command grep -q -- "--timeout" "$work/send.out" && command grep -q "timed_out" "$work/send.out"
check "O4 \`session send --help\` carries the wait flags and the completion states" $?
run type claude --help > "$work/type.out" 2>/dev/null
command grep -q -- "--wait" "$work/type.out" && command grep -q -- "--result-text" "$work/type.out"
check "O5 \`type claude --help\` carries --wait and --result-text" $?
command grep -q -- "--no-queue cannot be combined with --wait" "$work/send.out"
check "O6 \`session send --help\` says --no-queue cannot be combined with --wait" $?
run events --help > "$work/events.out" 2>/dev/null
command grep -q -- "--follow" "$work/events.out"
check "O7 \`events --help\` lists --follow" $?
run inbox --help > "$work/inbox.out" 2>/dev/null
command grep -q -- "needs --provider and an absolute --project" "$work/inbox.out" && command grep -q -- "needs --provider and --id" "$work/inbox.out"
check "O8 \`inbox --help\` names the arguments list and status need" $?
[ "$failed" = 0 ] && echo "ALL PASS"
exit "$failed"
