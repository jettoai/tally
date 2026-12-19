#!/bin/bash
# Lock for the central `--help` gate (TallyCLI/CLIHelp.swift): the dispatch source and the table the
# built binary reports must agree both ways, and every registered path must answer `--help` with its
# usage inside a sandbox that forbids side effects (tests/helpgate/check.py says how).
# TALLY_CLI_BIN=<path> tests that binary instead of building this tree's TallyCLI (an overlay's).
# Count assertions with `command grep -c '^PASS:'`.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -n "${TALLY_CLI_BIN:-}" ]; then
    bin="$TALLY_CLI_BIN"
else
    # The Xcode project is generated, not tracked: build it when it is missing.
    [ -d Tally.xcodeproj ] || xcodegen generate --spec project.yml
    xcodebuild build -project Tally.xcodeproj -scheme TallyCLI -configuration Debug \
        -destination 'platform=macOS' -derivedDataPath build/cli-dd -quiet \
        CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=""
    bin=build/cli-dd/Build/Products/Debug/tally
fi
exec python3 tests/helpgate/check.py "$bin" "$PWD"
