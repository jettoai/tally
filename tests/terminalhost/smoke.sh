#!/bin/bash
# Smoke run of the built CLI: `tally claude --keep-running` against a fake `claude` (a long sleep) in an
# isolated HOME, on a pty made by pty_client.py. Asserts what nothing below the CLI can: the refusals
# happen before any side effect, the provider runs inside a private tmux server under ~/.tally/hosts,
# the first launch says what keep-running means, and closing the terminal leaves the provider alive
# at the same pid. Reconnecting by address needs a supervised window and is covered by the supervisor
# suite (tests/supervisor/terminalhostchecks.swift) and the crate's tests.
# usage: smoke.sh <tally binary>
set -u
[ $# -eq 1 ] && [ -x "$1" ] || { echo "usage: smoke.sh <tally binary>" >&2; exit 2; }
bin="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
here="$(cd "$(dirname "$0")" && pwd)"
tmux_bin=$(command -v tmux) || { echo "FAIL: tmux is required" >&2; exit 1; }
H=$(mktemp -d /tmp/thsm.XXXXXX)
failures=0
check() { if [ "$2" = 0 ]; then echo "PASS: $1"; else echo "FAIL: $1"; failures=$((failures + 1)); fi; }
cleanup() {
    for s in "$H"/.tally/hosts/*.sock; do
        [ -S "$s" ] && case "$s" in "$H"/*) "$tmux_bin" -S "$s" kill-server 2>/dev/null ;; esac
    done
    [ -n "${client:-}" ] && kill "$client" 2>/dev/null
    rm -rf "$H"
}
trap cleanup EXIT

mkdir -p "$H/bin"
printf '#!/bin/sh\necho $$ > "$HOME/claude.pid"\nexec sleep 600\n' > "$H/bin/claude"
chmod +x "$H/bin/claude"
export HOME="$H" CFFIXED_USER_HOME="$H" PATH="$H/bin:$PATH" TERM=xterm-256color
unset TMUX TMUX_PANE

# No terminal: refused with exit 2, and nothing was created.
"$bin" claude --keep-running < /dev/null > "$H/out1.txt" 2> "$H/err1.txt"; rc=$?
check "no terminal: exit 2" $([ "$rc" = 2 ] && echo 0 || echo 1)
check "no terminal: says why" $(command grep -q "needs a terminal" "$H/err1.txt" && echo 0 || echo 1)
check "no terminal: no host directory was created" $([ ! -e "$H/.tally/hosts" ] && echo 0 || echo 1)

# The refusals come in a fixed order, Gemini first and then no terminal and then a one-shot run, and
# each says its own words (the order is decided in rust/crates/terminal-host/src/launch_args.rs).
"$bin" start --provider gemini --keep-running < /dev/null > "$H/out1g.txt" 2> "$H/err1g.txt"; rc=$?
check "Gemini outranks no terminal: exit 2 and its own words" $([ "$rc" = 2 ] && command grep -q "does not apply to Gemini" "$H/err1g.txt" && echo 0 || echo 1)
"$bin" claude --keep-running -p hi < /dev/null > "$H/out1p.txt" 2> "$H/err1p.txt"; rc=$?
check "no terminal outranks --print: exit 2 and its own words" $([ "$rc" = 2 ] && command grep -q "needs a terminal" "$H/err1p.txt" && echo 0 || echo 1)
"$bin" claude -p hi --keep-running -- --keep-running < /dev/null > "$H/out1q.txt" 2> "$H/err1q.txt"; rc=$?
check "the flag counts before a bare --: still refused for lack of a terminal" $([ "$rc" = 2 ] && command grep -q "needs a terminal" "$H/err1q.txt" && echo 0 || echo 1)
check "a refused launch left no host directory" $([ ! -e "$H/.tally/hosts" ] && echo 0 || echo 1)

# A home with no recovery folder has nothing to reopen: said plainly, exit 0.
"$bin" attach --recover < /dev/null > "$H/out1r.txt" 2> "$H/err1r.txt"; rc=$?
check "attach --recover with no folder: exit 0 and says so" $([ "$rc" = 0 ] && command grep -q "no windows to recover" "$H/out1r.txt" && echo 0 || echo 1)
"$bin" attach --recover t77 < /dev/null > "$H/out1s.txt" 2> "$H/err1s.txt"; rc=$?
check "attach --recover for an unknown address: exit 1 and says no record" $([ "$rc" = 1 ] && command grep -q "no recovery record for t77" "$H/err1s.txt" && echo 0 || echo 1)

# --print on a terminal: refused too, before any side effect.
python3 "$here/pty_client.py" "$H/out2.txt" -- "$bin" claude --keep-running -p hi
check "--print: says why" $(command grep -q -- "--print" "$H/out2.txt" && echo 0 || echo 1)
check "--print: no host directory was created" $([ ! -e "$H/.tally/hosts" ] && echo 0 || echo 1)

# A launch no supervisor would watch has no address for `tally attach`, so it is refused before any
# server exists (rc 2, nothing created). No snapshot first: the bare launch Claude would fall back to.
python3 "$here/pty_client.py" "$H/out3.txt" -- "$bin" claude --keep-running; rc=$?
check "no account to launch on: exit 2" $([ "$rc" = 2 ] && echo 0 || echo 1)
check "no account to launch on: says why" $(command grep -q "needs an eligible Claude account" "$H/out3.txt" && echo 0 || echo 1)
check "no account to launch on: no host directory was created" $([ ! -e "$H/.tally/hosts" ] && echo 0 || echo 1)

# The app's snapshot with one healthy Claude account, which is what a supervised launch is picked from.
mkdir -p "$H/Work" "$H/.tally"
cat > "$H/.tally/snapshot.json" <<JSON
{"version":2,"generatedAt":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","accounts":[{"id":"claude:Work","provider":"claude",
"label":"Work","launchHome":"$H/Work","sessionRemaining":90,"weeklyRemaining":90,"isStale":false}]}
JSON
python3 "$here/pty_client.py" "$H/out4.txt" -- "$bin" claude --account Work --keep-running; rc=$?
check "--account: exit 2" $([ "$rc" = 2 ] && echo 0 || echo 1)
check "--account: says why" $(command grep -q "cannot be used with --account" "$H/out4.txt" && echo 0 || echo 1)
check "--account: no host directory was created" $([ ! -e "$H/.tally/hosts" ] && echo 0 || echo 1)
python3 "$here/pty_client.py" "$H/out5.txt" -- "$bin" claude --no-handoff --keep-running; rc=$?
check "--no-handoff: exit 2 and no host directory" $([ "$rc" = 2 ] && [ ! -e "$H/.tally/hosts" ] && echo 0 || echo 1)

# A real launch on a pty that stays open until the "terminal" is closed.
python3 "$here/pty_client.py" "$H/screen.txt" -- "$bin" claude --keep-running &
client=$!
for _ in $(seq 1 100); do [ -s "$H/claude.pid" ] && break; sleep 0.1; done
pid=$(cat "$H/claude.pid" 2>/dev/null || echo 0)
if [ "$pid" = 0 ]; then
    # Say what the window showed, so a failure here is a diagnosis and not just a count.
    echo "--- the launch screen:"; command grep -a -v '^$' "$H/screen.txt" | head -20 | cat -v
    for s in "$H"/.tally/hosts/*.sock; do [ -S "$s" ] && "$tmux_bin" -S "$s" capture-pane -p | command grep -v '^$' | head -20; done
fi
check "the provider started" $([ "$pid" != 0 ] && kill -0 "$pid" 2>/dev/null && echo 0 || echo 1)
set -- "$H"/.tally/hosts/*.sock
sock="$1"
check "exactly one private server, under ~/.tally/hosts" $([ $# = 1 ] && [ -S "$sock" ] && echo 0 || echo 1)
pane=$("$tmux_bin" -S "$sock" display-message -p '#{pane_pid}' 2>/dev/null)
check "the provider runs under the pane's process, the supervisor that gives the window its address" \
    $([ -n "$pane" ] && [ "$(ps -o ppid= -p "$pid" | tr -d ' ')" = "$pane" ] && echo 0 || echo 1)
check "the first launch explained keep-running and left its marker" \
    $(command grep -q "tally attach" "$H/screen.txt" && [ -e "$H/.tally/keep-running-explained" ] && echo 0 || echo 1)
check "the host directory is private (0700)" $([ "$(stat -f %Lp "$H/.tally/hosts")" = 700 ] && echo 0 || echo 1)

# The terminal window closes.
kill "$client" 2>/dev/null; wait "$client" 2>/dev/null
sleep 1
check "closing the terminal leaves the provider running at the same pid" $([ "$pid" != 0 ] && kill -0 "$pid" 2>/dev/null && echo 0 || echo 1)
check "and the pane is still the same process" $([ "$("$tmux_bin" -S "$sock" display-message -p '#{pane_pid}' 2>/dev/null)" = "$pane" ] && echo 0 || echo 1)
check "nobody is attached to it" $([ "$("$tmux_bin" -S "$sock" display-message -p '#{session_attached}' 2>/dev/null)" = 0 ] && echo 0 || echo 1)
client=""

# `tally read` and `tally wait-text`: an address nobody holds, text that looks like a flag, no arguments.
"$bin" read --target t1 --json > "$H/read.json" 2> "$H/read.err"; rc=$?
check "read: an address nobody holds is not_found (3), one JSON document on stdout" \
    $([ "$rc" = 3 ] && [ "$(wc -l < "$H/read.json" | tr -d ' ')" = 1 ] && command grep -q '"state":"not_found"' "$H/read.json" && echo 0 || echo 1)
"$bin" wait-text --target t1 --timeout 1 -- --help > "$H/wait.out" 2> "$H/wait.err"; rc=$?
check "wait-text: text after -- is never read as --help (still not_found, no usage printed)" \
    $([ "$rc" = 3 ] && ! command grep -q "usage:" "$H/wait.out" && echo 0 || echo 1)
"$bin" read > "$H/read2.out" 2> "$H/read2.err"; rc=$?
check "read: no --target is a usage error (2)" $([ "$rc" = 2 ] && command grep -q "usage: tally read" "$H/read2.err" && echo 0 || echo 1)
"$bin" wait-text --target t1 > "$H/wait2.out" 2> "$H/wait2.err"; rc=$?
check "wait-text: no text is a usage error (2)" $([ "$rc" = 2 ] && command grep -q "usage: tally wait-text" "$H/wait2.err" && echo 0 || echo 1)
[ "$failures" = 0 ]
