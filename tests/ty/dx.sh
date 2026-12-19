# Same private home and recording backend as the installer checks. No provider processes.
[[ "$HOME" == "$work/home" && "$(command -v tally)" == "$bin/tally" ]]
cat > "$work/bin/tally" <<'FAKE'
#!/bin/bash
set -eu
case "$*" in
  "session list --json") echo '{"version":1,"windows":[{"address":"t7","label":"app/claude","provider":"claude","stateSource":"claude_native","pid":16,"supervisorPid":12,"state":"idle","doneUnseen":false,"sendVia":["type"]},{"address":"t8","label":"app/codex","provider":"codex","pid":26,"supervisorPid":22,"state":"working","sendVia":["type"]}]}' ;;
  "session send "*)
    printf '%s\0' "$@" > "$TY_RECORD.submitted"
    [[ $4 == t7 && $5 == --composer-only && $6 == --json ]] || exit 50
    if [[ $7 == --wait ]]; then
        sleep 0.2
        echo '{"requestId":"12345678-1234-1234-1234-12345678ABCD","target":{"address":"t7","provider":"claude"},"transport":{"kind":"type","state":"submitted","written":"whole"},"completion":{"state":"completed","answer":"private reply"},"receipt":{"state":"unconfirmed"},"error":null}'
    else
        echo '{"requestId":"12345678-1234-1234-1234-1234567890ab","target":{"address":"t7","provider":"claude"},"transport":{"kind":"type","state":"submitted","written":"whole"},"receipt":{"state":"unconfirmed"},"completion":{"state":"not_requested"},"error":null}'
    fi ;;
  *) touch "$TY_RECORD.unexpected"; exit 88 ;;
esac
FAKE
for verb in submit clear wait; do
    ty help "$verb" > "$work/guide"
    tally "$verb" --help | cmp - "$work/guide"
done
expect_rc 2 ty submit t7 /clear
expect_rc 2 ty submit t8 /compact
expect_rc 2 ty submit t7 /compact --async
expect_rc 3 ty submit t8 test --if idle
expect_rc 3 ty clear t8 --yes
expect_rc 2 ty clear t7 --dry-run --yes
expect_rc 2 ty wait t7
expect_rc 1 ty wait 11111111-1111-1111-1111-111111111111 --json
grep -q unconfirmed "$work/out"
ty submit app/claude 'private prompt' --dry-run --json | grep -q '"written":"nothing"'
[[ ! -f "$TY_RECORD.submitted" && ! -f "$TY_RECORD.unexpected" ]]
ty submit app/claude /compact --if idle --json > "$work/sync"
printf '%s\0' session send --target t7 --composer-only --json --no-queue -- /compact | cmp - "$TY_RECORD.submitted"
expect_rc 1 ty wait 12345678-1234-1234-1234-1234567890ab --json
grep -q unconfirmed "$work/out"
ty submit app/claude 'private prompt' --async --timeout 12 --json > "$work/pending"
id=$(sed -n 's/.*"requestId":"\([^"]*\)".*/\1/p' "$work/pending")
[[ ${#id} == 36 ]]
tally wait "$id" --timeout 5 --json > "$work/completed"
printf '%s\0' session send --target t7 --composer-only --json --wait --timeout 12 -- 'private prompt' | cmp - "$TY_RECORD.submitted"
grep -q '"state":"completed"' "$work/completed"
grep -q '"backendRequestId":"12345678-1234-1234-1234-12345678ABCD"' "$work/completed"
! grep -r 'private prompt\|private reply' "$HOME/.tally/ty-requests" || exit 1
echo 'PASS: safe submit, dry runs, busy clear refusal, async request tracking and privacy'
