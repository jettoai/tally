#!/bin/bash
# Re-runs the supervisor suite with the window-status PTY test writing its de-identified answers
# (argv, rc and JSON for the c1 sequence and each other case) to the directory given.
# Usage: tests/supervisor/windowstatus-evidence.sh <output-dir>
set -euo pipefail
[ $# -eq 1 ] || { echo "usage: $0 <output-dir>" >&2; exit 2; }
mkdir -p "$1"
dir=$(cd "$1" && pwd)
cd "$(dirname "$0")/../.."
TALLY_WINDOWSTATUS_EVIDENCE="$dir" ./tests/run-supervisor-tests.sh
