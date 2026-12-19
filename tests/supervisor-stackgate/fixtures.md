# Stack gate fixtures (not in git)

Three shipped arm64 `tally` binaries pin the gate's verdicts. Put them, thin arm64, in
`$STACKGATE_FIXTURES` (default `~/.cache/tally-stackgate-fixtures/`) under the names below.
`tests/run-stackgate-tests.sh` checks the SHA-256 and prints SKIP when a file is missing.

| File | Build | Expected | SHA-256 | Where it came from |
|---|---|---|---|---|
| `tally-0.85.138-arm64` | 0.85.138 (UUID BC4D9A71-F82A-3FB0-AC45-4B7BFD97A9E1) | `runCodexSupervised` RED, head 0x100093644 (the `sub x24, x8, x20` of the 2026-12-07 Codex crash) | `237228167ff28df91a53403b67d4e341da93c781ac3a23ea32bd882a433e82dd` | `Contents/Helpers/swift/tally` of the 0.85.138 DMG (tally-pro `build/feed`), `lipo -thin arm64` |
| `tally-0.85.140-arm64` | 0.85.140 (UUID 1EAB7F58-CC56-3383-B14E-449D6B9AEA22) | `runSupervised` green | `60c8726042b9ba5aca0387877e902d762268bb7653e00980aea0867e2c0b6f03` | the `Tally.dmg` of GitHub release v0.85.140 (`jettoai/tally`), same path, `lipo -thin arm64` |
| `tally-0.85.141-arm64` | 0.85.141 (UUID 8B77C157-5F31-35E0-99AC-3A56A23D9F67) | `runSupervised` RED, 72 loop heads (9 unreturned stack slots per pass; the 2026-12-08 crashes) | `d82ffef3aac311a506f3bf69072a0a487a31f80a386455c3ceb838981e8b5641` | `/Applications/Tally.app/Contents/Helpers/swift/tally` while 0.85.141 was installed, `lipo -thin arm64` |

Only the functions named in the test are asserted per fixture: the old builds do not have
`pumpClaudeSupervisor` and friends, so the whole-gate verdict on them is RED for more than one reason.
