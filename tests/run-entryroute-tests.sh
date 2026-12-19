#!/bin/bash
# Lock for the root route (rust/crates/sys/src/route.rs, wired in TallyCLI/main.swift): `tally help`,
# `--help`, `-h` and `--skill` are answered by the BUILT binary before any setup, with exit 0 and
# nothing written under an isolated home. The expected manual is the file the Rust crate embeds,
# read from the source tree, not from the binary under test.
# TALLY_CLI_BIN=<path> tests that binary instead of building this tree's TallyCLI.
# Count assertions with `command grep -c '^PASS:'`.
set -uo pipefail
cd "$(dirname "$0")/.."
if [ -n "${TALLY_CLI_BIN:-}" ]; then
    bin="$TALLY_CLI_BIN"
else
    [ -d Tally.xcodeproj ] || xcodegen generate --spec project.yml
    xcodebuild build -project Tally.xcodeproj -scheme TallyCLI -configuration Debug \
        -destination 'platform=macOS' -derivedDataPath build/cli-dd-entryroute -quiet \
        CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=""
    bin=build/cli-dd-entryroute/Build/Products/Debug/tally
fi
[ -x "$bin" ] || { echo "FAIL: no binary at $bin"; exit 1; }
bin=$(cd "$(dirname "$bin")" && pwd)/$(basename "$bin")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# The isolated home must be a fresh mktemp directory, never the real one: a launch-capable case below
# writes under it (the receipt, `~/.tally/unmanaged-sessions`), so anything else is refused outright.
case "$work" in
    /var/folders/*|/private/var/folders/*|"${TMPDIR%/}"/*) ;;
    *) echo "FAIL: isolated home $work is not under /var/folders or this run's mktemp area"; exit 1 ;;
esac
[ "$work" != "$HOME" ] && [ -n "$work" ] || { echo "FAIL: isolated home is the real home"; exit 1; }
real_unmanaged="$HOME/.tally/unmanaged-sessions"
ls -A "$real_unmanaged" 2> /dev/null | sort > "$work/real-unmanaged-before.txt"
mkdir -p "$work/home/.tally"
echo seed > "$work/home/.tally/seed.txt"
failed=0
check() { if [ "$2" = 0 ]; then echo "PASS: $1"; else echo "FAIL: $1"; failed=1; fi; }
tree() { (cd "$work/home" && find . -type f -exec shasum {} + | sort -k2); }
run() { HOME="$work/home" "$bin" "$@"; }

tree > "$work/before.txt"
for word in help --help -h; do
    run $word > "$work/out-$word" 2> "$work/err-$word"; rc=$?
    check "R1 \`tally $word\` exits 0 with the usage on stdout and nothing on stderr" \
        $(( rc != 0 || ! $(head -c 6 "$work/out-$word" | command grep -c '^usage') || $(wc -c < "$work/err-$word") ))
done
cmp -s "$work/out-help" "$work/out---help" && cmp -s "$work/out---help" "$work/out--h"
check "R2 the three spellings print the same bytes" $?
check "compact help is at most 30 lines" $(( $(wc -l < "$work/out-help") > 30 ))
run help --all > "$work/all.out" 2> "$work/all.err"; rc=$?
check "full reference is available" $(( rc != 0 || $(wc -l < "$work/all.out") <= 30 || $(wc -c < "$work/all.err") ))
for topic in claude codex start resume; do
    run help "$topic" > "$work/topic.out" 2> "$work/topic.err"; rc=$?
    check "help $topic answers without launching" $(( rc != 0 || ! $(command grep -c "tally $topic" "$work/topic.out") || $(wc -c < "$work/topic.err") ))
done
for query in "harness status" "message claude" "message codex" "session machine list"; do
    run help $query > "$work/topic.out" 2> "$work/topic.err"; rc=$?
    check "help $query finds the parent guide" $(( rc != 0 || ! $(wc -c < "$work/topic.out") || $(wc -c < "$work/topic.err") ))
    run $query --help > "$work/flag.out" 2> "$work/flag.err"; rc=$?
    check "$query --help exits cleanly" $(( rc != 0 || $(wc -c < "$work/flag.err") ))
    cmp -s "$work/topic.out" "$work/flag.out"
    check "both spellings of $query show the same help" $?
done
for query in "nonesuch" "help nonesuch" "help worktree nonesuch"; do
    # Deliberate splitting supplies each word as a separate argument.
    run $query > "$work/unknown.out" 2> "$work/unknown.err"; rc=$?
    check "unknown $query is a short error" $(( rc != 2 || $(wc -c < "$work/unknown.out") || $(wc -l < "$work/unknown.err") != 1 ))
done
run --skill > "$work/skill.out" 2> "$work/skill.err"; rc=$?
check "R3 \`tally --skill\` exits 0, nothing on stderr" $(( rc != 0 || $(wc -c < "$work/skill.err") ))
cmp -s "$work/skill.out" rust/crates/sys/src/skill.md
check "R4 it prints exactly the manual the Rust crate embeds" $?
check "R5 the manual is at most 60 lines" $(( $(wc -l < "$work/skill.out") > 60 ))
tree > "$work/after.txt"
cmp -s "$work/before.txt" "$work/after.txt"
check "R6 the isolated ~/.tally tree is byte for byte the same after all four" $?
run status --skill > "$work/other.out" 2>&1
! cmp -s "$work/other.out" rust/crates/sys/src/skill.md
check "R7 \`--skill\` after another word is not the manual (the first word decides)" $?
route=$(command grep -n 'switch entryRootRoute' TallyCLI/main.swift | head -1 | cut -d: -f1)
setup=$(command grep -n '^wireClearanceSessionCounter()' TallyCLI/main.swift | head -1 | cut -d: -f1)
[ -n "$route" ] && [ -n "$setup" ] && [ "$route" -lt "$setup" ]
check "R8 the route runs before the first setup call in main.swift" $?

# ---- Withdrawn accounts (app -> CLI, B-4724 pack 2): the BUILT binary against an isolated ~/.tally ----
# The snapshot and state.json are written the way the app writes them; a fake provider CLI in PATH
# records a receipt if anything ever execs it. No launch that survives the checks is run: every case
# either refuses before the exec or only prints the home (`best-dir`).
h="$work/home"; mkdir -p "$work/bin" "$h/.tally"
printf '#!/bin/sh\necho launched > "%s/receipt"\n' "$work" > "$work/bin/claude"; chmod +x "$work/bin/claude"
stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
row() { printf '{"id":"claude:%s","provider":"claude","label":"%s","launchHome":%s,"weeklyRemaining":80,"sessionRemaining":80,"isStale":false}' "$1" "$2" "${3:-null}"; }
write_files() { # <accounts json> <withdrawn json> <pin id or empty> <snapshot rev> <state rev>
    printf '{"version":2,"generatedAt":"%s","accounts":[%s],"withdrawn":[%s],"revision":%s}\n' "$stamp" "$1" "$2" "$4" > "$h/.tally/snapshot.json"
    if [ -n "$3" ]; then
        printf '{"version":2,"launch":{"claude":{"mode":"manual","pinnedAccountID":"claude:%s","pinnedHome":"%s/%s"}},"revision":%s}\n' "$3" "$h" "$3" "$5" > "$h/.tally/state.json"
    else
        printf '{"version":2,"launch":{},"revision":%s}\n' "$5" > "$h/.tally/state.json"
    fi
}
gone() { printf '{"id":"claude:%s","provider":"claude","label":"%s","home":"%s/%s","reason":"%s"}' "$1" "$2" "$h" "$1" "$3"; }
# env -i: the session running this test has CLAUDE_CONFIG_DIR and a child-session marker set, which would make every launch a "real child" and exempt it.
isolated() { env -i HOME="$h" CFFIXED_USER_HOME="$h" PATH="$work/bin:/usr/bin:/bin" "$@"; }
cli() { isolated "$bin" "$@"; }
main=$(row .claude7 Claude7 "\"$h/.claude7\"")
rm -f "$work/receipt"

# E0 the binary reads THIS fixture, not the real ~/.tally (`homeDirectoryForCurrentUser` ignores HOME, so
# CFFIXED_USER_HOME is set too). Read-only command; nothing below runs unless it names the fixture's home.
write_files "$main" "" "" 5 5
cli best-dir claude 2> /dev/null | command grep -q "'$h/.claude7'"
check "E0 the built CLI answers from the isolated home" $?
[ "$failed" = 0 ] || { echo "isolation failed: not running any launch-capable case"; exit 1; }

# E1 disabled pin, snapshot row absent, state.json keeps the pinned home: best-dir must not hand it out.
write_files "$main" "$(gone .claude2 Claude2 disabled)" .claude2 5 5
cli best-dir claude > "$work/e1.out" 2> "$work/e1.err"; rc=$?
command grep -q "$h/.claude2" "$work/e1.out"; leak=$?
check "E1 a pin on a DISABLED account (row absent, pinnedHome still in state.json): best-dir lands on the other account" \
    $(( rc != 0 || ! $(command grep -c "$h/.claude7'" "$work/e1.out") || leak == 0 ))
# E1b the same files with the withdrawal gone (what an app that does not publish one wrote): the old fallback leaks the home.
write_files "$main" "" .claude2 5 5
cli best-dir claude > "$work/e1b.out" 2> /dev/null
check "E1b control: with no withdrawal published the pinned home is still the answer (the premise of E1)" \
    $(( ! $(command grep -c "$h/.claude2" "$work/e1b.out") ))

# E2 explicit name of the disabled account: the reason, no launch.
write_files "$main" "$(gone .claude2 Claude2 disabled)" .claude2 5 5
cli claude --account .claude2 > "$work/e2.out" 2> "$work/e2.err"; rc=$?
check "E2 \`tally claude --account <disabled>\` exits 1 and says it is switched off" \
    $(( rc != 1 || ! $(command grep -c "switched off" "$work/e2.err") ))

# E3 no subscription: its own reason, not 'signed out'.
write_files "$main,$(row .claude3 Claude3)" "$(gone .claude3 Claude3 noSubscription)" .claude3 5 5
cli claude --account .claude3 > /dev/null 2> "$work/e3.err"; rc=$?
check "E3 \`--account <no plan>\` says no subscription, not signed out" \
    $(( rc != 1 || ! $(command grep -c "no subscription" "$work/e3.err") || $(command grep -c "signed out" "$work/e3.err") ))

# E4 the last account is being removed: nothing listed, and neither the name, nor a bare launch, nor an exported path gets through.
write_files "" "$(gone .claude Claude removing)" "" 6 6
cli claude --account .claude > /dev/null 2> "$work/e4a.err"; rca=$?
cli claude > /dev/null 2> "$work/e4b.err"; rcb=$?
isolated CLAUDE_CONFIG_DIR="$h/.claude" "$bin" claude > /dev/null 2> "$work/e4c.err"; rcc=$?
check "E4 last account removing: the name, the bare launch (default home) and an exported path are each refused as removing" \
    $(( rca != 1 || rcb != 1 || rcc != 1 || ! $(command grep -c "being removed" "$work/e4a.err") \
        || ! $(command grep -c "being removed" "$work/e4b.err") || ! $(command grep -c "being removed" "$work/e4c.err") ))
cli best-dir claude > /dev/null 2>&1; rc=$?
check "E4 …and best-dir has nothing to print (exit 1)" $(( rc != 1 ))

# E5 a nickname equal to another account's folder: both are listed and the launch is refused.
write_files "$main,$(row .claude3 Work "\"$h/.claude3\"")" "$(gone .claude2 .claude3 disabled)" "" 5 5
cli claude --account .claude3 > /dev/null 2> "$work/e5.err"; rc=$?
check "E5 a disabled nickname that equals another folder: exit 1, two candidates, no guess" \
    $(( rc != 1 || ! $(command grep -c "matches 2" "$work/e5.err") ))

[ ! -e "$work/receipt" ]
check "E6 nothing above reached the fake provider CLI (no launch receipt)" $?

# E7 a SIGNED-OUT default home is where the person signs in again: the bare launch (and an exported
# config dir) go on to the provider CLI, so the login prompt is still reachable. Only a removal or a
# switch-off closes a path. The fake `claude` leaves a receipt; its launch bookkeeping lands in the fixture.
write_files "$(row .claude Claude)" "$(gone .claude Claude signedOut)" "" 7 7
cli claude > /dev/null 2> "$work/e7a.err"; rca=$?
[ -e "$work/receipt" ]; ra=$?
rm -f "$work/receipt"
isolated CLAUDE_CONFIG_DIR="$h/.claude" "$bin" claude > /dev/null 2> "$work/e7b.err"; rcb=$?
[ -e "$work/receipt" ]; rb=$?
rm -f "$work/receipt"
check "E7 signed-out default home, no other account: the bare launch reaches the provider CLI (receipt)" $(( rca != 0 || ra != 0 ))
check "E7 …and so does an exported config dir naming that home" $(( rcb != 0 || rb != 0 ))
write_files "$(row .claude Claude)" "$(gone .claude Claude noSubscription)" "" 7 7
cli claude > /dev/null 2> "$work/e7c.err"; rcc=$?
[ -e "$work/receipt" ]; rc_=$?
rm -f "$work/receipt"
check "E7 …a plan-less default home too" $(( rcc != 0 || rc_ != 0 ))

# E8 the same default home switched OFF is refused, and nothing is launched.
write_files "" "$(gone .claude Claude disabled)" "" 8 8
cli claude > /dev/null 2> "$work/e8.err"; rc=$?
[ ! -e "$work/receipt" ]; rr=$?
check "E8 disabled default home: the bare launch exits 1 saying switched off, no receipt" \
    $(( rc != 1 || rr != 0 || ! $(command grep -c "switched off" "$work/e8.err") ))

# E9 whatever E7 launched wrote inside the fixture, never into the real ~/.tally/unmanaged-sessions.
ls -A "$real_unmanaged" 2> /dev/null | sort > "$work/real-unmanaged-after.txt"
comm -13 "$work/real-unmanaged-before.txt" "$work/real-unmanaged-after.txt" > "$work/real-unmanaged-new.txt"
[ ! -s "$work/real-unmanaged-new.txt" ]
check "E9 no new file appeared in the real ~/.tally/unmanaged-sessions during this run $(tr '\n' ' ' < "$work/real-unmanaged-new.txt")" $?
[ -n "$(ls -A "$h/.tally/unmanaged-sessions" 2> /dev/null)" ]
check "E9 the launch bookkeeping of E7 is in the isolated home's own unmanaged-sessions" $?
[ "$failed" = 0 ] && echo "ALL PASS"
exit "$failed"
