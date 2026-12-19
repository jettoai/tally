#!/bin/bash
# `--keep-running` and `tally attach`: the Rust crate's tests (a real tmux on an isolated socket), then
# a smoke run of the built CLI itself (tests/terminalhost/smoke.sh) and the kill-the-host-and-recover run
# (tests/terminalhost/recover.sh). All need tmux.
# TALLY_CLI_BIN=<path> picks the CLI binary for the smoke run; without it the smoke run is skipped
# and says so, because building TallyCLI is the helpgate suite's business (run-helpgate-tests.sh).
# Count assertions with `command grep -c '^PASS:'`.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
# A unix socket path may not pass ~104 bytes, so the scratch directory must be short.
scratch=$(mktemp -d /tmp/thr.XXXXXX)
trap 'rm -rf "$scratch"' EXIT
(cd rust && TMPDIR="$scratch" cargo test --quiet --locked -p tally_terminal_host)
echo "PASS: terminal-host crate tests"
if [ -n "${TALLY_CLI_BIN:-}" ]; then
    bash tests/terminalhost/smoke.sh "$TALLY_CLI_BIN"
    bash tests/terminalhost/recover.sh "$TALLY_CLI_BIN"
else
    echo "SKIP: smoke run of the CLI (set TALLY_CLI_BIN)"
fi
