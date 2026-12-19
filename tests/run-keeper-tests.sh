#!/bin/bash
# The keeper (rust/crates/sys/src/keeper.rs) stays resident as the shell's job for `tally claude`,
# `codex` and `start`, and cleans up when the Swift supervisor dies without doing so itself. Builds
# the entry, puts a fake supervisor and fake agent (tests/keeper/) where the Swift CLI goes, and runs
# the matrix of deaths x shells on private ptys. macOS only (libproc, kqueue). No Swift build needed.
set -euo pipefail
[ "$(uname)" = Darwin ] || { echo "SKIP: the keeper is macOS only"; exit 0; }
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
if [ -n "${TALLY_ENTRY_BIN:-}" ]; then
    entry_bin="$TALLY_ENTRY_BIN"
else
    (cd rust && cargo build --quiet --release --locked -p tally)
    entry_bin=rust/target/release/tally
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
helpers="$work/App/Contents/Helpers"
mkdir -p "$helpers/swift"
cp "$entry_bin" "$helpers/tally"
cp tests/keeper/fake_supervisor.py "$helpers/swift/tally"
cp tests/keeper/fake_child.py "$helpers/swift/fake_child.py"
exec python3 tests/keeper/matrix.py "$work"
