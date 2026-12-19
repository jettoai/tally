#!/bin/bash
# Real Rust entry point, isolated preferences and user-owned programs only.
set -euo pipefail
cd "$(dirname "$0")/../.."
command -v jq >/dev/null || { echo 'FAIL: jq is required' >&2; exit 1; }
umask 077
root=$(mktemp -d /tmp/ty-hooks.XXXXXXXX)
trap 'rm -rf "$root"' EXIT
export HOME="$root" CFFIXED_USER_HOME="$root" TEST_NOT_INHERITED=1
unset TALLY_HOOK_ACTIVE
mkdir -p "$HOME/.tally/hooks"
ty=rust/target/debug/ty
cat > "$HOME/.tally/hooks/notify" <<'SCRIPT'
#!/bin/sh
set -eu
test "$TALLY_HOOK_ACTIVE" = 1
test -z "${TEST_NOT_INHERITED:-}"
/bin/cat >> "$HOME/events"
SCRIPT
chmod 700 "$HOME/.tally/hooks/notify"
echo '{"hooks":[{"on":"account.low","provider":"claude","run":"~/.tally/hooks/notify"}]}' > "$HOME/.tally/hooks.json"
"$ty" hooks check | grep -q "1 hooks configured"
"$ty" hooks list | grep -q 'account.low'
"$ty" hooks test account.low > "$HOME/sample"
"$ty" hooks test account.low --provider codex --run
test ! -e "$HOME/events"
"$ty" hooks test account.low --run
"$ty" warning --threshold 10 --messages off
"$ty" warning --json > "$HOME/warning"
if "$ty" warning --threshold 16 2>/dev/null; then exit 1; fi
jq -se --slurpfile s "$HOME/sample" 'length == 1 and .[0] == $s[0] and .[0].test == true and .[0].fields.remaining_percent == "10"' "$HOME/events" >/dev/null
jq -e '. == {"messages":"off","threshold":10}' "$HOME/warning" >/dev/null
# If supplied, exercise the matching macOS Debug helper and the real cross-process claim.
if [[ -n "${TALLY_TEST_DEBUG_HELPER:-}" ]]; then
helper=$TALLY_TEST_DEBUG_HELPER
# One delivery with a 12 s watchdog (macOS has no timeout); a killed helper fails.
deliver() {
    local event helper_pid dog rc=0
    event=$(jq -nc --arg c "$1" '{provider:"claude",account_id:"example",window:"weekly",cycle:$c,remaining_percent:"10",threshold:"10",prompt:"private"}' | base64 | tr -d '\n')
    env -i HOME="$HOME" CFFIXED_USER_HOME="$HOME" PATH=/usr/bin:/bin TALLY_LOCAL_EVENT="$event" "$helper" __deliver-local-event account.low &
    helper_pid=$!
    (sleep 12; kill "$helper_pid" 2>/dev/null) &
    dog=$!
    wait "$helper_pid" || rc=$?
    kill "$dog" 2>/dev/null || true
    wait "$dog" 2>/dev/null || true
    return "$rc"
}
pids=()
for _ in $(seq 13); do deliver 10000 & pids+=($!); done
for p in "${pids[@]}"; do wait "$p"; done
deliver 10060
deliver 20000
jq -se '[.[].test] == [true,false,false] and ([.[1:][].fields.cycle] == ["10000","20000"]) and all(.[]; .fields | has("prompt") | not)' "$HOME/events" >/dev/null
echo "PASS: 13 concurrent helper deliveries, reset drift, next cycle and field filtering"
fi
chmod 722 "$HOME/.tally/hooks/notify"
if "$ty" hooks check 2>/dev/null; then exit 1; fi
echo 'PASS: hooks, preview, filters, program permissions and quota preferences'
