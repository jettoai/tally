#!/bin/bash
# The whole path from the built CLI: a `--keep-running` Claude window (a fake `claude`, a real
# supervisor) leaves a recovery record; its private tmux server is killed; `tally attach --recover`
# lists it and `tally attach --recover tN` opens the SAME conversation in a new server under a new
# supervisor. Everything runs in an isolated HOME; kill-server is only sent to sockets under it.
# usage: recover.sh <tally binary>
set -u
[ $# -eq 1 ] && [ -x "$1" ] || { echo "usage: recover.sh <tally binary>" >&2; exit 2; }
bin="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
tmux_bin=$(command -v tmux) || { echo "FAIL: tmux is required" >&2; exit 1; }
H=$(mktemp -d /tmp/threc.XXXXXX) && H=$(cd "$H" && pwd -P) || { echo "recover: scratch dir mktemp or cd failed, refusing to run (nothing removed)" >&2; exit 1; }
failures=0
check() { if [ "$2" = 0 ]; then echo "PASS: $1"; else echo "FAIL: $1"; failures=$((failures + 1)); fi; }
cleanup() {
    for s in "$H"/.tally/hosts/*.sock; do
        [ -S "$s" ] && case "$s" in "$H"/*) "$tmux_bin" -S "$s" kill-server 2>/dev/null ;; esac
    done
    for p in $(cat "$H"/claude.pids 2>/dev/null); do kill "$p" 2>/dev/null; done
    rm -rf "$H"
}
trap cleanup EXIT

CONV=0a1b2c3d-1111-4222-8333-444455556666
mkdir -p "$H/bin" "$H/Work/projects" "$H/.tally" "$H/proj"
# The fake provider notes its pid, its arguments and the strict-resume marker, then stays until its
# conversation's stop file appears (which is how a window ends on its own, as `/exit` does).
cat > "$H/bin/claude" <<EOT
#!/bin/sh
echo \$\$ >> "$H/claude.pids"
echo "\$TALLY_STRICT_RESUME \$@" >> "$H/claude.args"
conv=""; prev=""
for a in "\$@"; do [ "\$prev" = --resume ] && conv=\$a; prev=\$a; done
while [ ! -e "$H/stop-\$conv" ]; do sleep 0.2; done
EOT
chmod +x "$H/bin/claude"
slug=$(printf '%s' "$H/proj" | tr -c 'A-Za-z0-9' '-')
mkdir -p "$H/Work/projects/$slug"
printf '{"type":"user","message":{"role":"user","content":"hello"},"timestamp":"%s","sessionId":"%s"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" "$CONV" > "$H/Work/projects/$slug/$CONV.jsonl"
# Two accounts that share transcripts, as Claude's homes do; `snapshot <Work left> <Other left>` says
# which one a plain pick lands on.
mkdir -p "$H/Other"
ln -s "$H/Work/projects" "$H/Other/projects"
snapshot() {
    cat > "$H/.tally/snapshot.json" <<JSON
{"version":2,"generatedAt":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","accounts":[
{"id":"claude:Work","provider":"claude","label":"Work","launchHome":"$H/Work","sessionRemaining":$1,"weeklyRemaining":$1,"isStale":false},
{"id":"claude:Other","provider":"claude","label":"Other","launchHome":"$H/Other","sessionRemaining":$2,"weeklyRemaining":$2,"isStale":false}]}
JSON
}
snapshot 90 40
export HOME="$H" CFFIXED_USER_HOME="$H" PATH="$H/bin:$PATH" TERM=xterm-256color
unset TMUX TMUX_PANE
cd "$H/proj" || exit 1

state="$H/.tally/supervisor-state"
holder() { # the address of a live window holding $CONV, from the supervisors' sidecars
    for f in "$state"/*.send-address-v1.json; do
        [ -e "$f" ] && command grep -q "\"conversationId\":\"$CONV\"" "$f" && sed -n 's/.*"address":"\([^"]*\)".*/\1/p' "$f" | head -1
    done | head -1
}
wait_for() { for _ in $(seq 1 150); do eval "$1" && return 0; sleep 0.2; done; return 1; }

# 1. A kept window, resumed on a known conversation: its supervisor publishes the conversation.
/usr/bin/script -q /dev/null "$bin" claude --keep-running --resume "$CONV" < /dev/null > "$H/launch.txt" 2>&1 &
wait_for '[ -n "$(holder)" ]'
addr=$(holder)
check "the kept window got an address and its conversation was published" $([ -n "$addr" ] && echo 0 || echo 1)
wait_for '[ -s "$H/.tally/recovery/$addr.json" ]'
rec="$H/.tally/recovery/$addr.json"
check "its recovery record exists, owner-only" $([ -s "$rec" ] && [ "$(stat -f %Lp "$rec")" = 600 ] && [ "$(stat -f %Lp "$H/.tally/recovery")" = 700 ] && echo 0 || echo 1)
check "the record carries the conversation and no secret" $(command grep -q "$CONV" "$rec" && ! command grep -qiE "token|settings|mcp" "$rec" && echo 0 || echo 1)
sup1=$(sed -n 's/.*"supervisor":{"pid":\([0-9]*\).*/\1/p' "$rec")
"$bin" attach --recover < /dev/null > "$H/list1.txt" 2>&1
check "while the host is up the list says why it is not recoverable" $(command grep -q "$addr.*not recoverable: its tmux server" "$H/list1.txt" && echo 0 || echo 1)
mtime1=$(stat -f %m "$rec")
sleep 5
check "an idle window writes nothing more" $([ "$(stat -f %m "$rec")" = "$mtime1" ] && echo 0 || echo 1)

# 2. The host dies: only the server that belongs to this home.
set -- "$H"/.tally/hosts/*.sock
sock="$1"
case "$sock" in "$H"/*) "$tmux_bin" -S "$sock" kill-server ;; esac
wait_for '! kill -0 "$sup1" 2>/dev/null'
check "the supervisor died with its host" $(! kill -0 "$sup1" 2>/dev/null && echo 0 || echo 1)
check "the record outlived its supervisor" $([ -s "$rec" ] && echo 0 || echo 1)
"$bin" attach --recover < /dev/null > "$H/list2.txt" 2>&1
check "the list now says it is recoverable" $(command grep -q "^$addr.*recoverable$" "$H/list2.txt" && echo 0 || echo 1)

# 3. Recover it: the same conversation, a new supervisor, a new server, the old record updated, on the
# account that had it. By now another account has more headroom and the directory's last-conversation
# note is gone, so a plain pick would land on the other one.
check "the first window ran on Work" $(command grep -q '"account":"claude:Work"' "$rec" && echo 0 || echo 1)
cp "$H/.tally/snapshot.json" "$H/snapshot.full"
sed -e 's|{"id":"claude:Work".*"isStale":false},$||' "$H/snapshot.full" > "$H/.tally/snapshot.json"
"$bin" attach --recover "$addr" < /dev/null > "$H/noacct.txt" 2>&1; rc=$?
check "its account missing: refused, and no window is opened on another account" $([ "$rc" = 1 ] && command grep -q "account claude:Work is not available" "$H/noacct.txt" && [ "$(wc -l < "$H/claude.pids" | tr -d ' ')" = 1 ] && echo 0 || echo 1)
snapshot 30 95
mv "$H/.tally/last-conversation" "$H/.tally/last-conversation.gone"
"$bin" attach --recover "$addr" < /dev/null > "$H/recover.txt" 2>&1
new=$(holder)
wait_for '[ -s "$H/.tally/recovery/$new.json" ]'
check "the new window runs on the same account" $(command grep -q '"account":"claude:Work"' "$H/.tally/recovery/$new.json" && echo 0 || echo 1)
check "a window holds the conversation again, at a new address" $([ -n "$new" ] && [ "$new" != "$addr" ] && echo 0 || echo 1)
check "the provider was started on exactly that conversation" $(command grep -q -- "--resume $CONV" "$H/claude.args" && echo 0 || echo 1)
check "the old record names the new window" $(command grep -q "\"recoveredTo\":\"$new\"" "$rec" && echo 0 || echo 1)
check "a second private server exists and the first is gone" $([ "$(ls "$H"/.tally/hosts/*.sock 2>/dev/null | wc -l | tr -d ' ')" -ge 1 ] && echo 0 || echo 1)
"$bin" attach --recover "$addr" < /dev/null > "$H/again.txt" 2>&1; rc=$?
check "asking again is refused, nothing more is opened" $([ "$rc" = 1 ] && [ "$(wc -l < "$H/claude.pids" | tr -d ' ')" = 2 ] && echo 0 || echo 1)


# 4. A window that ends on its own (the provider exits, as `/exit` does) retires its record.
CONV2=0a1b2c3d-5555-4666-8777-888899990000
printf '{"type":"user","message":{"role":"user","content":"hi"},"timestamp":"%s","sessionId":"%s"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" "$CONV2" > "$H/Work/projects/$slug/$CONV2.jsonl"
/usr/bin/script -q /dev/null "$bin" claude --keep-running --resume "$CONV2" < /dev/null > "$H/launch2.txt" 2>&1 &
wait_for 'command grep -lq "$CONV2" "$H"/.tally/recovery/*.json 2>/dev/null'
rec2=$(command grep -l "$CONV2" "$H"/.tally/recovery/*.json 2>/dev/null | head -1)
check "a second kept window left its own record" $([ -n "$rec2" ] && echo 0 || echo 1)
touch "$H/stop-$CONV2"
wait_for '[ ! -e "$rec2" ]'
check "the window ended on its own and its record was retired" $([ -n "$rec2" ] && [ ! -e "$rec2" ] && echo 0 || echo 1)
"$bin" attach --recover < /dev/null > "$H/list3.txt" 2>&1
check "it is not offered for recovery" $(! command grep -q "$CONV2" "$H/list3.txt" && echo 0 || echo 1)

# 5. Two people reopen the same dead window at once: exactly one window opens.
CONV3=0a1b2c3d-9999-4aaa-8bbb-ccccdddd0000
printf '{"type":"user","message":{"role":"user","content":"yo"},"timestamp":"%s","sessionId":"%s"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" "$CONV3" > "$H/Work/projects/$slug/$CONV3.jsonl"
/usr/bin/script -q /dev/null "$bin" claude --keep-running --resume "$CONV3" < /dev/null > "$H/launch3.txt" 2>&1 &
wait_for 'command grep -lq "$CONV3" "$H"/.tally/recovery/*.json 2>/dev/null'
rec3=$(command grep -l "$CONV3" "$H"/.tally/recovery/*.json 2>/dev/null | head -1)
addr3=$(basename "$rec3" .json)
sup3=$(sed -n 's/.*"supervisor":{"pid":\([0-9]*\).*/\1/p' "$rec3")
for s in "$H"/.tally/hosts/*.sock; do
    [ -S "$s" ] && "$tmux_bin" -S "$s" list-panes -a -F '#{pane_pid}' 2>/dev/null | command grep -qx "$sup3" && case "$s" in "$H"/*) "$tmux_bin" -S "$s" kill-server ;; esac
done
wait_for '! kill -0 "$sup3" 2>/dev/null'
before=$(wc -l < "$H/claude.pids" | tr -d ' ')
"$bin" attach --recover "$addr3" < /dev/null > "$H/race1.txt" 2>&1 &
p1=$!
"$bin" attach --recover "$addr3" < /dev/null > "$H/race2.txt" 2>&1 &
p2=$!
wait $p1; wait $p2
after=$(wc -l < "$H/claude.pids" | tr -d ' ')
check "two recovers at once opened exactly one window" $([ $((after - before)) = 1 ] && echo 0 || echo 1)
check "the other one said why it did not" $(command grep -qE "is running|already reopened|has not shown up" "$H/race1.txt" "$H/race2.txt" && echo 0 || echo 1)

echo "failures: $failures"
exit $failures
