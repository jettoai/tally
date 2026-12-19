# Sourced only in run-ty-tests.sh, with a private HOME and fake backend.
[[ "$HOME" == "$work/home" && "$bin" == "$work/home/.local/bin" ]]
cat > "$work/bin/tally" <<'FAKE'
#!/bin/bash
set -eu
case "$*" in
  'session list --json'|'session list --all --json')
    printf '%s\0' "$@" > "$TY_RECORD"
    echo '{"version":1,"windows":[{"provider":"claude","address":"t7","label":"app/claude","sendVia":["native_message"],"isSelf":false},{"provider":"codex","address":"t8","label":"app/codex","pid":12,"supervisorPid":11,"isSelf":false,"sendVia":["type"]},{"provider":"codex","address":"t9","label":"a/codex","pid":14,"supervisorPid":13,"sendVia":["type"]},{"provider":"codex","address":"ta","label":"a/codex","pid":16,"supervisorPid":15}]}'
    ;;
  'status --json')
    home=/example
    pid=12
    case "${MODE:-}" in
      moved) pid=42 ;;
      lost) home='' ;;
      changed) if [[ -f "$TY_RECORD.seen" ]]; then home=/another; fi; touch "$TY_RECORD.seen" ;;
    esac
    caps='"type","native_message"'
    [[ "${MODE:-}" != nomessage ]] || caps='"type"'
    printf '{"version":1,"sessions":[{"provider":"codex","address":"t8","pid":%s,"supervisorPid":11,"supervised":true,"home":"%s","transcriptSessionID":"11111111-2222-3333-4444-555555555555","sendCapabilities":[%s]}]}\n' "$pid" "$home" "$caps"
    ;;
  *)
    printf '%s\0' "$@" > "$TY_RECORD.delivered"
    case "${MODE:-}" in
      ok) echo '{"provider":"codex","state":"native-exited","nativeExitCode":0,"dryRun":false,"home":"/example"}'; exit 0 ;;
      got) echo '{"provider":"codex","state":"native-exited","nativeExitCode":0,"dryRun":false,"home":"/example","received":true,"receiptState":"delivered"}'; exit 0 ;;
      dry) echo '{"provider":"codex","state":"dry-run","dryRun":true,"home":"/example"}'; exit 0 ;;
    esac
    exit 17 ;;
esac
FAKE
ty ls --all --json > "$work/roster"
printf '%s\0' session list --all --json | cmp - "$TY_RECORD"
grep -q '"messageVia":"queue"' "$work/roster"
grep -q '"messageVia":"socket"' "$work/roster"
grep -q '"messageVia":null' "$work/roster"
! grep -q /example "$work/roster" || exit 1
ty completion targets msg > "$work/targets"
printf '%s\n' t7 app/claude t8 app/codex | cmp - "$work/targets"
expect_rc 2 ty msg t8 --wait text
expect_rc 2 ty msg t8 text --target t7
expect_rc 2 ty msg t8 --dry-run
expect_rc 2 ty msg t8 ' '
expect_rc 8 ty msg a/codex text
expect_rc 3 ty msg t9 text --json
grep -q '"native_message"' "$work/out"
expect_rc 3 ty message codex --target t7 text
MODE=moved expect_rc 4 ty msg t8 text
MODE=lost expect_rc 3 ty msg t8 text
MODE=changed expect_rc 4 ty msg t8 text
[[ ! -e "$TY_RECORD.delivered" ]]
expect_rc 17 ty msg app/codex --dry-run 'two words'
printf '%s\0' message codex --home /example --thread 11111111-2222-3333-4444-555555555555 --dry-run -- 'two words' | cmp - "$TY_RECORD.delivered"
cp "$TY_RECORD.delivered" "$work/pinned"
expect_rc 17 tally message codex --target t8 'two words' --dry-run
cmp "$work/pinned" "$TY_RECORD.delivered"
expect_rc 17 ty msg t7 -- --help
printf '%s\0' message claude --target t7 --json -- --help | cmp - "$TY_RECORD.delivered"
expect_rc 17 tally msg t8 --file /example/body
printf '%s\0' message codex --home /example --thread 11111111-2222-3333-4444-555555555555 --file /example/body | cmp - "$TY_RECORD.delivered"
MODE=ok expect_rc 0 ty msg t8 --json text
grep -q '"state":"queued"' "$work/out"
grep -q '"state":"unconfirmed"' "$work/out"
! grep -q /example "$work/out" || exit 1
MODE=got expect_rc 0 ty msg t8 --json text
grep -q '"state":"received"' "$work/out"
# the route is the backend's: a window whose status says no native_message is refused, whatever else it carries
rm -f "$TY_RECORD.delivered"
MODE=nomessage expect_rc 3 ty msg t8 text
[[ ! -e "$TY_RECORD.delivered" ]]
MODE=dry expect_rc 0 ty msg t8 --dry-run --json text
grep -q '"state":"dry-run"' "$work/out"
grep -q '"written":"nothing"' "$work/out"
MODE=dry expect_rc 1 ty msg t8 --json text
grep -q '"kind":"backend_failed"' "$work/out"
echo 'PASS: native addressing, ambiguity, stale target, no typing fallback and dry-run'
