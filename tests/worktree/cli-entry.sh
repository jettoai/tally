#!/bin/bash
# Drives the built `tally` binary (TALLY_BIN, or the first argument) through `worktree create`,
# `worktree open` and `claude -w` against a scratch repository, with a stub `claude` that records its
# cwd and the hook's environment. HOME is a scratch directory, so nothing here touches ~/.tally or
# ~/.claude, and no real Claude or Codex window is involved. Needs a built binary, so it is not part
# of run-worktree-tests.sh; run it after `xcodebuild build -scheme TallyCLI`.
set -u
BIN=${1:-${TALLY_BIN:-}}
[ -x "$BIN" ] || { echo "usage: $0 <tally binary>" >&2; exit 2; }
T=$(mktemp -d /private/tmp/tally-wtcli.XXXXXX) && T=$(cd "$T" && pwd -P) || { echo "cli-entry: scratch dir mktemp or cd failed, refusing to run (nothing removed)" >&2; exit 1; }
# Foundation reads the home from CFFIXED_USER_HOME, not HOME; the config homes and the host-load
# directory are pointed at the scratch area too, so no state file of the real account is written.
export HOME=$T/home CFFIXED_USER_HOME=$T/home CLAUDE_CONFIG_DIR=$T/home/.claude CODEX_HOME=$T/home/.codex
export TALLY_HOST_LOAD_DIR=$T/hostload PATH=$T/bin:/usr/bin:/bin:/usr/sbin:/sbin
mkdir -p "$HOME" "$T/bin" "$T/repo"
pass=0; fail=0
ok() { if [ "$2" = 1 ]; then pass=$((pass + 1)); echo "PASS $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }
eq() { [ "$2" = "$3" ] && ok "$1" 1 || { ok "$1" 0; echo "   got:      $2" >&2; echo "   expected: $3" >&2; }; }

cat > "$T/bin/claude" <<EOF
#!/bin/bash
pwd -P > "$T/stub.cwd"
exit 0
EOF
chmod +x "$T/bin/claude"
cd "$T/repo" && git init -q && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
MAIN=$(git rev-parse --abbrev-ref HEAD)
mkdir -p .tally
cat > .tally/worktree-setup.sh <<EOF
#!/bin/bash
echo "\$TALLY_WORKTREE_CREATED:\$TALLY_WORKTREE_NAME" >> "$T/hook.log"
# Moves the worktree away while it is being opened, when asked to.
if [ -f "$T/move-me" ]; then mv "\$TALLY_WORKTREE_PATH" "\$TALLY_WORKTREE_PATH.gone"; fi
EOF
rows() { git -C "$T/repo" worktree list --porcelain | grep -c '^worktree '; }
run() { "$BIN" "$@" > "$T/out" 2> "$T/err"; echo $? > "$T/rc"; }
rc() { cat "$T/rc"; }

run worktree create feat/x
eq "create prints exactly the path" "$(cat "$T/out")" "$T/repo-feat-x"
eq "create rc 0" "$(rc)" 0
eq "create made a worktree" "$(rows)" 2
eq "create ran no hook, no agent, no memory link" "$(ls "$T/hook.log" "$T/stub.cwd" "$HOME/.claude" 2>&1 | grep -vc 'No such file')" 0

run worktree create feat/x
eq "create again: rc 1" "$(rc)" 1
eq "create again: stdout empty" "$(wc -c < "$T/out" | tr -d ' ')" 0
grep -q "$T/repo-feat-x" "$T/err" && grep -q "tally worktree open feat/x" "$T/err"; eq "create again: stderr names the path and open" "$?" 0

mkdir "$T/repo-blocked"
run worktree create blocked
eq "unregistered directory in the way: rc 1" "$(rc)" 1
eq "...and no branch was made" "$(git -C "$T/repo" branch --list blocked | wc -l | tr -d ' ')" 0
eq "...and no worktree was added" "$(rows)" 2

run worktree create feat-x
eq "feat-x vs feat/x: refused, rc 1" "$(rc)" 1
eq "...nothing added" "$(rows)" 2

run worktree create 'a..b'; eq "git-invalid name: rc 1" "$(rc)" 1
run worktree create -x; eq "flag-shaped name: usage rc 2" "$(rc)" 2
run worktree create; eq "no argument: rc 2" "$(rc)" 2
run worktree create a b; eq "two arguments: rc 2" "$(rc)" 2
run worktree open --x; eq "open with a flag: rc 2" "$(rc)" 2
run worktree open; eq "open with no argument: rc 2" "$(rc)" 2
eq "none of those created anything" "$(rows)" 2

run worktree open feat/x
eq "open rc 0" "$(rc)" 0
eq "open: the agent ran in the worktree" "$(cat "$T/stub.cwd")" "$T/repo-feat-x"
eq "open: the hook ran with CREATED=0" "$(tail -1 "$T/hook.log")" "0:feat/x"
eq "open made no second worktree" "$(rows)" 2

: > "$T/stub.cwd"
run worktree open nope
eq "open of a missing branch: rc 1" "$(rc)" 1
grep -q "tally worktree create nope" "$T/err"; eq "...stderr points at create" "$?" 0
eq "...created nothing" "$(rows)$(ls -d "$T"/repo-nope 2>/dev/null | wc -l | tr -d ' ')" 20
eq "...and ran no agent" "$(wc -c < "$T/stub.cwd" | tr -d ' ')" 0
run worktree open "$MAIN"; eq "open of the main checkout's branch: rc 1" "$(rc)" 1

# The shortcut check: the worktree is moved away after the lookup, during the setup hook.
touch "$T/move-me"
run worktree open feat/x
rm -f "$T/move-me"
eq "worktree moved mid-open: rc 1" "$(rc)" 1
eq "...nothing was recreated at the old path" "$(ls -d "$T/repo-feat-x" 2>/dev/null | wc -l | tr -d ' ')" 0
eq "...the registry gained no row" "$(rows)" 2
eq "...and no agent ran there" "$(wc -c < "$T/stub.cwd" | tr -d ' ')" 0
mv "$T/repo-feat-x.gone" "$T/repo-feat-x"

# `-w` is unchanged: creates (CREATED=1), then reuses (CREATED=0).
run claude -w viaw
eq "-w creates and launches: rc 0" "$(rc)" 0
eq "-w: cwd is the new worktree" "$(cat "$T/stub.cwd")" "$T/repo-viaw"
eq "-w: the hook ran with CREATED=1" "$(tail -1 "$T/hook.log")" "1:viaw"
run claude -w viaw
eq "-w again reuses: the hook ran with CREATED=0" "$(tail -1 "$T/hook.log")" "0:viaw"
run claude -w "$MAIN"
eq "-w on the main branch is refused: rc 1" "$(rc)" 1
grep -q "is the main checkout, not a worktree" "$T/err"; eq "...with the same sentence as before" "$?" 0

# Two creates of one branch at once: exactly one wins, the registry gains exactly one row.
before=$(rows)
printf '1\n2\n' | xargs -P2 -I{} sh -c "'$BIN' worktree create racey > '$T/o{}' 2> '$T/e{}'; echo \$? > '$T/r{}'"
eq "racing creates: one rc 0, one rc 1" "$(sort "$T/r1" "$T/r2" | tr '\n' ' ')" "0 1 "
eq "...and one new row" "$(rows)" $((before + 1))
eq "...and only the winner printed a path" "$(cat "$T/o1" "$T/o2" | wc -l | tr -d ' ')" 1

# A worktree made by hand at a path that does not follow the <repo>-<branch> naming is still found.
git -C "$T/repo" worktree add -q -b handmade "$T/elsewhere/odd place"
run worktree open handmade
eq "open finds a hand-made worktree at its recorded path (space in it)" "$(cat "$T/stub.cwd")" "$T/elsewhere/odd place"

rm -rf "$T"
echo "cli-entry: $pass passed, $fail failed"
[ "$fail" = 0 ]
