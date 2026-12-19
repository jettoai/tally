#!/bin/bash
# The ops6 part of tests/run-rmparity-tests.sh: byte parity of three removals against the real Swift
# functions, one comparison per case in tests/rmparity/fixtures/ops6/<case>/:
#   .claude.json MCP server   IntegrationsStore.removeMCPServer / editClaudeState (ops::claude_state)
#   Codex hooks.json          CodexSessionHooks.remove(root:)                     (ops::codex_hooks)
#   Harness tools             HarnessTools.remove                                  (ops::harness_tools)
#   HarnessIO.replace         the compare-then-rename write under the last one     (ops::harness_io)
# A case is: `op` (one line: kind and arguments), `tree/` (the starting files; `@ROOT@` becomes the
# work path), optional `setup.sh` (modes and links git cannot hold) and, for harness cases, the
# variant name that tests/rmparity/ops6/harness_tree.py builds the tree from (hashes depend on bytes).
# The same tree is rebuilt at the SAME path for each side, run once by the Swift oracle and once by
# the Rust probe; then the two result trees (every path, mode, link target, size and sha256) and the
# outcome class (the error kind, not its message) must be identical. No expected file exists.
# usage: ops6/run.sh <parity_probe> <work dir> <swift source closure>
set -euo pipefail
probe=$1; work=$2; closure=$3
fixtures=tests/rmparity/fixtures/ops6
oracle="$work/ops6-oracle"
# The compiler refuses a build when an input changes under it; one retry covers an editor save.
swiftc -Onone ${RMPARITY_FFI_LINK:-} -o "$oracle" tests/rmparity/ops6/main.swift $closure \
  || swiftc -Onone ${RMPARITY_FFI_LINK:-} -o "$oracle" tests/rmparity/ops6/main.swift $closure
# Coverage precondition per component, not a total count.
for kind in mcp codex harness replace; do
  compgen -G "$fixtures/$kind-*/" >/dev/null || { echo "FAIL: no ops6 case for $kind"; exit 1; }
done
# tally run leaves out every folder whose name starts with .claude, so a fixture path like that
# would test an empty tree on a remote machine and pass; refuse it here.
if find tests/rmparity/fixtures -name '.claude*' | command grep -q .; then
  echo "FAIL: a fixture path starts with .claude (tally run drops those)"; exit 1
fi
canon=$(cd "$work" && pwd -P)

dump() {
  (cd "$1" && find . -print0 | sort -z | while IFS= read -r -d '' p; do
    mode=$(stat -f '%Sp' "$p")
    if [ -L "$p" ]; then echo "$p $mode -> $(readlink "$p")"
    elif [ -f "$p" ]; then echo "$p $mode $(shasum -a 256 < "$p" 2>/dev/null | cut -c1-64 || true) $(wc -c < "$p" 2>/dev/null | tr -d ' ' || true)"
    else echo "$p $mode"; fi
  done) | sed -E 's|removed-[0-9A-Fa-f]{8}-[0-9A-Fa-f-]{27}\.json|removed-X.json|'
}

log="$work/ops6.log"
: > "$log"
for dir in "$fixtures"/*/; do
  name=$(basename "$dir")
  read -r kind a b c < "$dir/op" || [ -n "$kind" ]  # an op line without a newline still counts
  mkdir -p "$canon/ops6/$name"
  for side in swift rust; do
    tree="$canon/ops6/$name/tree"
    if [ -e "$tree" ]; then chmod -R u+rwx "$tree" 2>/dev/null || true; rm -rf "$tree"; fi
    mkdir -p "$tree"
    if [ -d "$dir/tree" ]; then cp -R "$dir/tree/." "$tree/"; fi
    find "$tree" -type f -name '*.json' -exec sed -i '' "s|@ROOT@|$tree|g" {} +
    if [ "$kind" = harness ]; then python3 -I tests/rmparity/ops6/harness_tree.py "$tree" "$a"; fi
    if [ -f "$dir/setup.sh" ]; then bash "$dir/setup.sh" "$tree"; fi
    res="$canon/ops6/$name/$side.result"
    rm -f "$res"
    if [ "$side" = swift ]; then runner=("$oracle"); else runner=("$probe" ops6); fi
    rc=0
    case "$kind" in
      mcp) "${runner[@]}" mcp "$tree/$a" "$b" "$res" || rc=$? ;;
      codex) "${runner[@]}" codex "$tree/$a" "$res" || rc=$? ;;
      harness) "${runner[@]}" harness "$tree/state" "$res" || rc=$? ;;
      replace)
        exp=-; rep=-
        if [ "$b" != - ]; then exp="$PWD/$dir/$b"; fi
        if [ "$c" != - ]; then rep="$PWD/$dir/$c"; fi
        "${runner[@]}" replace "$tree/$a" "$exp" "$rep" "$res" || rc=$? ;;
      *) rc=99 ;;
    esac
    if [ "$rc" -ne 0 ] || [ ! -s "$res" ]; then echo "crash:rc=$rc" > "$res"; fi
    dump "$tree" > "$canon/ops6/$name/$side.dump"
  done
  s="$canon/ops6/$name"
  if command grep -q '^crash' "$s/swift.result" "$s/rust.result"; then
    echo "FAIL: ops6/$name oracle or probe crashed: swift=$(cat "$s/swift.result") rust=$(cat "$s/rust.result")"
  elif [ "$(cat "$s/swift.result")" != "$(cat "$s/rust.result")" ]; then
    echo "FAIL: ops6/$name outcome swift=$(cat "$s/swift.result") rust=$(cat "$s/rust.result")"
  elif cmp -s "$s/swift.dump" "$s/rust.dump"; then
    echo "PASS: ops6/$name ($(cat "$s/swift.result"))"
  else
    echo "FAIL: ops6/$name result trees differ: $(diff "$s/swift.dump" "$s/rust.dump" | head -3 | tr '\n' ' ')"
  fi >> "$log"
done
cat "$log"
fails=$(command grep -c '^FAIL:' "$log" || true)
passes=$(command grep -c '^PASS:' "$log" || true)
cases=$(find "$fixtures" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
echo "ops6 cases=$cases pass=$passes fail=$fails log=$log"
[ "$fails" -eq 0 ] && [ "$cases" -gt 0 ] && [ "$passes" -eq "$cases" ]
