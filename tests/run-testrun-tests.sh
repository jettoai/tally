#!/bin/bash
# Contract tests for rust/crates/testrun (tally-testrun), the runner behind tests/run-all-tests.sh.
# Each case builds a throwaway repository root of stub suites in a temp directory and runs the real
# binary against it with --root, then checks the verdict, the exit code and the exact output shapes
# that a private checkout's reconciliation and a remote runner's watchdog parse. No Swift build.
# Count assertions with `command grep -c '^PASS:'`.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_testrun
bin="$PWD/rust/target/debug/tally-testrun"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0
rc=0

check() { # check <name> <command...>
    local name=$1
    shift
    if "$@"; then echo "PASS: $name"; else echo "FAIL: $name"; failed=$((failed + 1)); fi
}
has() { command grep -qE -- "$1" "$work/out"; }
lacks() { ! command grep -qE -- "$1" "$work/out"; }
errhas() { command grep -qE -- "$1" "$work/err"; }
is_rc() { [ "$rc" = "$1" ]; }
count_is() { [ "$(command grep -cE -- "$1" "$work/out" || true)" = "$2" ]; }

# suite <root> <relative path> <body>: an executable stub suite
suite() {
    mkdir -p "$(dirname "$1/$2")"
    printf '#!/bin/bash\n%s\n' "$3" > "$1/$2"
    chmod +x "$1/$2"
}
# run <root> [VAR=value ...]: the runner with a clean runner environment, output in $work/out and err
run() {
    local root=$1
    shift
    rc=0
    env -u TALLY_TEST_ALL -u TALLY_TEST_DIRS -u TALLY_TEST_JOBS "$@" "$bin" --root "$root" > "$work/out" 2> "$work/err" < /dev/null || rc=$?
}

ROW='^  run-[a-z0-9.-]+-tests +(PASS|FAIL) +[0-9]+s'
BEAT='^\[[0-9]{2}:[0-9]{2}:[0-9]{2}\] done run-[a-z0-9.-]+-tests (PASS|FAIL) [0-9]+s \([0-9]+/[0-9]+\)$'

# 1. all green, and the exact shapes
g="$work/green"
suite "$g" tests/run-b-tests.sh 'exit 0'
suite "$g" tests/run-a-tests.sh 'exit 0'
suite "$g" tests/run-c-tests.sh '[ "${TALLY_TEST_ALL:-}" = 1 ]' # fails unless the runner exports TALLY_TEST_ALL=1
run "$g"
check "green: exit 0" is_rc 0
check "green: opening line" has '^running 3 suites, 4 at a time$'
check "green: three PASS rows in the shape the reconciler parses" count_is '^  run-[a-z0-9.-]+-tests +PASS +[0-9]+s$' 3
check "green: rows are sorted by name" bash -c "command grep -E '$ROW' '$work/out' | awk '{print \$1}' | tr '\n' ' ' | command grep -qx 'run-a-tests run-b-tests run-c-tests '"
check "green: summary line" has '^3 suites, 0 failed, [0-9]+s wall clock$'
check "green: one heartbeat per suite" count_is "$BEAT" 3
check "green: suites ran with TALLY_TEST_ALL=1" has 'run-c-tests +PASS'

# 2. a failing suite
b="$work/bad"
suite "$b" tests/run-ok-tests.sh 'exit 0'
suite "$b" tests/run-bad-tests.sh 'echo boom-marker-line; exit 3'
run "$b"
check "fail: exit 1" is_rc 1
check "fail: FAIL row names the exit code" has '^  run-bad-tests +FAIL +[0-9]+s \(exit 3\)$'
check "fail: the other suite still PASSes" has '^  run-ok-tests +PASS +[0-9]+s$'
check "fail: failed log printed in full under its header" bash -c "command grep -A1 -x -e '----- run-bad-tests -----' '$work/out' | command grep -qx boom-marker-line"
check "fail: passing suite log is not printed" lacks '^----- run-ok-tests -----$'
check "fail: summary counts one failure" has '^2 suites, 1 failed, [0-9]+s wall clock$'

# 3. a suite killed by a signal
k="$work/kill"
suite "$k" tests/run-die-tests.sh 'kill -9 $$'
run "$k"
check "signal: exit 1" is_rc 1
check "signal: row says killed by signal 9" has '^  run-die-tests +FAIL +[0-9]+s \(killed by signal 9\)$'

# 4. the runner's own file name is filtered out and never run
s="$work/self"
suite "$s" tests/run-real-tests.sh 'exit 0'
suite "$s" tests/run-all-tests.sh 'touch "$(dirname "$0")/ran-self"; exit 1'
run "$s"
check "self: exit 0 (the stub run-all-tests.sh did not count)" is_rc 0
check "self: not in the table" lacks 'run-all-tests'
check "self: never started" test ! -e "$s/tests/ran-self"
check "self: one suite counted" has '^running 1 suites, 4 at a time$'

# 5. the recursion guard
run "$g" TALLY_TEST_ALL=1
check "guard: exit 1" is_rc 1
check "guard: says it refuses to recurse" errhas 'refusing to recurse'
check "guard: starts nothing" lacks 'running'

# 6. no suites
e="$work/empty"
mkdir -p "$e/tests"
run "$e"
check "empty: exit 1" is_rc 1
check "empty: message on stderr" errhas '^no suites matched run-\*-tests\.sh in: tests overlay/tests$'

# 7. parallelism: two suites that each wait for the other cannot pass one at a time
p="$work/par"
body() { # body <mine> <other>
    echo "touch \"\$(dirname \"\$0\")/$1\"; for _ in \$(seq 1 50); do [ -e \"\$(dirname \"\$0\")/$2\" ] && exit 0; sleep 0.1; done; exit 1"
}
suite "$p" tests/run-left-tests.sh "$(body L R)"
suite "$p" tests/run-right-tests.sh "$(body R L)"
run "$p" TALLY_TEST_JOBS=2
check "jobs=2: the two suites really ran at once" is_rc 0
check "jobs=2: opening line" has '^running 2 suites, 2 at a time$'
rm -f "$p"/tests/L "$p"/tests/R
run "$p" TALLY_TEST_JOBS=1
check "jobs=1: serial run cannot pass the rendezvous" is_rc 1

# 8. jobs value, heartbeat numbering
run "$g" TALLY_TEST_JOBS=1
check "jobs=1: green verdict is the same" is_rc 0
check "jobs=1: heartbeat numbers run 1/3 2/3 3/3" bash -c "command grep -oE '\([0-9]+/3\)\$' '$work/out' | tr '\n' ' ' | command grep -qx '(1/3) (2/3) (3/3) '"
run "$g" TALLY_TEST_JOBS=x
check "jobs=x: exit 1" is_rc 1
check "jobs=x: names the variable" errhas 'TALLY_TEST_JOBS'
check "jobs=x: starts nothing" lacks 'running'
run "$g" TALLY_TEST_JOBS=0
check "jobs=0: exit 1" is_rc 1
w="$work/wide"
for i in 1 2 3 4 5 6 7 8; do suite "$w" "tests/run-w$i-tests.sh" 'exit 0'; done
run "$w" TALLY_TEST_JOBS=8
check "jobs=8: every heartbeat number is distinct" bash -c "[ \"\$(command grep -oE '\([0-9]+/8\)\$' '$work/out' | sort -u | wc -l | tr -d ' ')\" = 8 ]"

# 9. overlay hand-over
o="$work/overlay"
suite "$o" tests/run-here-tests.sh 'exit 0'
suite "$o" overlay/tests/run-there-tests.sh 'exit 0'
suite "$o" overlay/tests/run-all 'echo "handed over: $*"; exit 7'
run "$o"
check "overlay: hands over and passes the exit code through" is_rc 7
check "overlay: the overlay runner's output is what comes out" has '^handed over:'
check "overlay: the hand-over ran no suite itself" lacks '^running'
run "$o" TALLY_TEST_DIRS=tests
check "overlay: TALLY_TEST_DIRS set means no hand-over" is_rc 0
check "overlay: and then only that directory runs" has '^running 1 suites, 4 at a time$'
chmod -x "$o/overlay/tests/run-all"
run "$o"
check "overlay: a runner that is not executable is not handed to" is_rc 0
check "overlay: both directories run, tests/ first" bash -c "command grep -E '$ROW' '$work/out' | awk '{print \$1}' | tr '\n' ' ' | command grep -qx 'run-here-tests run-there-tests '"
no="$work/nooverlay"
suite "$no" tests/run-only-tests.sh 'exit 0'
run "$no"
check "no overlay directory: runs tests/ only" has '^running 1 suites, 4 at a time$'

# 10. fail-closed on an unreadable suite
x="$work/noexec"
suite "$x" tests/run-fine-tests.sh 'exit 0'
suite "$x" tests/run-plain-tests.sh 'exit 0'
chmod -x "$x/tests/run-plain-tests.sh"
run "$x"
check "not executable: counts as a failure" is_rc 1
check "not executable: FAIL row" has '^  run-plain-tests +FAIL +[0-9]+s \(exit 126\)$'

if [ "$failed" -ne 0 ]; then
    echo "$failed assertion(s) failed"
    exit 1
fi
