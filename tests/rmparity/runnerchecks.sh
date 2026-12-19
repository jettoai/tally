#!/bin/bash
# Self-test of the plumbing in tests/run-rmparity-tests.sh (P2-6071). The runner's functions are
# sourced (RMPARITY_SOURCE_ONLY=1) and driven with fake oracles that really write files, so every
# check asserts a side effect (a file written, a tree kept apart, the text read from a commit),
# never only a return code. No swiftc, no cargo.
# RMPARITY_RUNNER=<path> points at another copy of the runner (used to show each check can go red).
set -uo pipefail
here=$(cd "$(dirname "$0")/../.." && pwd)
runner=${RMPARITY_RUNNER:-$here/tests/run-rmparity-tests.sh}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
RMPARITY_SOURCE_ONLY=1 source "$runner" || { echo "FAIL: cannot source $runner"; exit 1; }
set +e
checks=0; fails=0
check() { local d=$1; shift; checks=$((checks + 1)); if "$@" >/dev/null 2>&1; then echo "PASS: $d"; else echo "FAIL: $d"; fails=$((fails + 1)); fi; }
has() { [ "$(cat "$1" 2>/dev/null)" = "$2" ]; }  # file content equals text
lacks() { [ ! -e "$1" ]; }

# Fake oracles. settings: `<root> write <rel> <text>` prints ok, `<root> mute` prints nothing.
# files: `<root> <ops file>` does the same per line (a last line without newline is read).
cat > "$tmp/fake-settings" <<'EOF'
#!/bin/bash
root=$1; shift
case $1 in write) printf '%s\n' "$3" > "$root/$2"; echo ok;; mute) ;; *) echo "err:$1";; esac
EOF
cat > "$tmp/fake-probe" <<'EOF'
#!/bin/bash
# the Rust probe: `settings <root> ...` or `files <root> <ops>`
mode=$1; shift
d=$(dirname "$0")
if [ "$mode" = settings ]; then exec "$d/fake-settings" "$@"; else exec "$d/${FAKE_FILES:-fake-files-good}" "$@"; fi
EOF
cat > "$tmp/fake-files-good" <<'EOF'
#!/bin/bash
root=$1; ops=$2
while IFS=$'\t' read -r op rel text || [ -n "$op" ]; do
  case $op in write) printf '%s\n' "$text" > "$root/$rel"; echo ok;; mute) ;; esac
done < "$ops"
EOF
cat > "$tmp/fake-files" <<'EOF'
#!/bin/bash
# like fake-files-good, but it stops at the last newline: an oracle that drops an unterminated last op.
root=$1; ops=$2
while IFS=$'\t' read -r op rel text; do
  case $op in write) printf '%s\n' "$text" > "$root/$rel"; echo ok;; esac
done < "$ops"
EOF
chmod +x "$tmp"/fake-*
soracle="$tmp/fake-settings"; probe="$tmp/fake-probe"; foracle="$tmp/fake-files-good"
work="$tmp/work"; mkdir -p "$work"
T=$'\t'
# mkcase <dir> <run/ops content as printf format> [setup text]
mkcase() { mkdir -p "$1/tree"; : > "$1/tree/keep"; printf "$2" > "$1/$3"; }

cd "$tmp"  # a relative case path joined onto the repo root would not survive here

# 1. A case directory given as an absolute path: its setup really runs (in the tree copy).
mkcase "$tmp/abs/c1" "write${T}out.txt${T}one\n" run
printf 'touch SETUP_RAN\n' > "$tmp/abs/c1/setup"
out=$(settings_case settings-extra "$tmp/abs/c1")
check "abs path: reported PASS" test "$out" = "PASS: settings-extra/c1"
check "abs path: setup ran in the swift copy" test -f "$work/settings-extra/c1/swift/SETUP_RAN"
check "abs path: setup ran in the rust copy" test -f "$work/settings-extra/c1/rust/SETUP_RAN"
check "abs path: a failing setup is a FAIL line" test "$(printf 'exit 3\n' > "$tmp/abs/c1/setup"; settings_case settings-extra "$tmp/abs/c1" | cut -c1-5)" = FAIL:

# 2. A last operation without a newline still runs, and the result lines must match the op count.
mkcase "$tmp/b2/c2" "write${T}a.txt${T}first\nwrite${T}b.txt${T}second" run
out=$(settings_case settings "$tmp/b2/c2")
check "last line: reported PASS" test "$out" = "PASS: settings/c2"
check "last line: second file written (swift)" has "$work/settings/c2/swift/b.txt" second
check "last line: second file written (rust)" has "$work/settings/c2/rust/b.txt" second
mkcase "$tmp/b2/c2m" "write${T}a.txt${T}first\nmute" run
check "result count: an oracle answering fewer lines than ops is a FAIL" \
  test "$(settings_case settings "$tmp/b2/c2m" | cut -c1-5)" = FAIL:
mkcase "$tmp/b2/c2b" "write${T}a.txt${T}first\n\nwrite${T}b.txt${T}second\n" run
check "blank line in the run file is a FAIL" test "$(settings_case settings "$tmp/b2/c2b" | cut -c1-5)" = FAIL:
# files mode: same two rules (the fake probe reads the unterminated last op, fake-files drops it)
mkcase "$tmp/f2/c3" "write${T}a.txt${T}first\nwrite${T}b.txt${T}second" ops
out=$(files_case "$tmp/f2/c3")
check "files last line: reported PASS" test "$out" = "PASS: files/c3"
check "files last line: second file written (rust)" has "$work/files/c3/rust/b.txt" second
check "files last line: second file written (swift)" has "$work/files/c3/swift/b.txt" second
# both sides drop it: they still agree with each other, only the op count can catch it
foracle="$tmp/fake-files"; export FAKE_FILES=fake-files
check "files: both sides dropping the unterminated last op is a FAIL" \
  test "$(files_case "$tmp/f2/c3" | cut -c1-5)" = FAIL:
foracle="$tmp/fake-files-good"; unset FAKE_FILES

# 3. The committed set and the extra set may share a case name: they must not share a result tree.
mkcase "$tmp/set/built/same" "write${T}b.txt${T}builtin\n" run
mkcase "$tmp/set/extra/same" "write${T}e.txt${T}extra\n" run
settings_sets "$tmp/set/built" "$tmp/set/extra" > "$tmp/set.log"
check "same name: both reported PASS" test "$(command grep -c '^PASS:' "$tmp/set.log")" = 2
check "same name: committed tree has its file" has "$work/settings/same/swift/b.txt" builtin
check "same name: extra tree has its file" has "$work/settings-extra/same/swift/e.txt" extra
check "same name: committed tree has none of the extra file" lacks "$work/settings/same/swift/e.txt"
check "same name: extra tree has none of the committed file" lacks "$work/settings-extra/same/swift/b.txt"
check "same name: a missing extra dir is skipped" test "$(settings_sets "$tmp/set/built" /nonexistent | cut -c1-5)" = PASS:

# 4. RMPARITY_SWIFT_REF: everything the run reads comes from the chosen commit, not the working tree.
rr="$tmp/refrepo"; mkdir -p "$rr/tests" "$rr/Tally/Core" "$rr/Tally/Stores"
cat > "$rr/tests/run-integrations-tests.sh" <<'EOF'
swiftc -O -o "$out" \
  Tally/Core/ClaudeJSONFormat.swift \
  Tally/Stores/IntegrationsSkill.swift \
  main.swift
"$out"
EOF
echo ref-version > "$rr/Tally/Core/ClaudeJSONFormat.swift"
echo 'PIN-IN-REF' > "$rr/Tally/Stores/IntegrationsSkill.swift"
git -C "$rr" init -q && git -C "$rr" add -A \
  && git -C "$rr" -c user.name=t -c user.email=t@t commit -q -m ref
sha=$(git -C "$rr" rev-parse HEAD)
echo tree-version > "$rr/Tally/Core/ClaudeJSONFormat.swift"            # working tree drifts from the ref
echo 'PIN-IN-TREE' > "$rr/Tally/Stores/IntegrationsSkill.swift"
# ref_probe <ref or empty> <command...>: runs the command in the scratch repo with prepare_sources done
ref_probe() { ( cd "$rr" && rm -rf "$tmp/rw" && mkdir "$tmp/rw" \
  && if [ -n "$1" ]; then export RMPARITY_SWIFT_REF=$1; else unset RMPARITY_SWIFT_REF; fi; shift \
  && prepare_sources "$tmp/rw" >/dev/null && "$@" ); }
not() { ! "$@"; }
S=Tally/Stores/IntegrationsSkill.swift; J=Tally/Core/ClaudeJSONFormat.swift
read_json_format() { fetch_src $J && cat "$(srcp $J)"; }
closure_first() { echo "$closure" | head -1; }
resolved_ref() { echo "$swift_ref"; }
check "ref: the pin of the ref is found" ref_probe "$sha" pin_in $S PIN-IN-REF
check "ref: a pin only in the working tree is not found" not ref_probe "$sha" pin_in $S PIN-IN-TREE
check "ref: without a ref the working tree pin is found" ref_probe "" pin_in $S PIN-IN-TREE
check "ref: without a ref a pin only in the commit is not found" not ref_probe "" pin_in $S PIN-IN-REF
check "ref: ClaudeJSONFormat.swift (first oracle) is the ref version" test "$(ref_probe "$sha" read_json_format)" = ref-version
check "ref: without a ref it is the working tree version" test "$(ref_probe "" read_json_format)" = tree-version
check "ref: closure compiles the ref copy, not the working tree" test "$(ref_probe "$sha" closure_first)" = "$tmp/rw/src/$J"
check "ref: a branch-like name is resolved to the commit" test "$(ref_probe HEAD resolved_ref)" = "$sha"
check "ref: a ref that is not a commit stops the run" not ref_probe no-such-ref true

echo "runnerchecks: checks=$checks fail=$fails"
[ "$fails" -eq 0 ] && [ "$checks" -gt 0 ]
