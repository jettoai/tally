#!/bin/bash
# The stack gate's own tests (rust/crates/stackgate, bin tally-stackgate). Four layers:
#   1. cargo test -p tally_stackgate: hand-written arm64 text, no binary (balanced green; leak, join,
#      indirect, unknown sp red), the symbol and census parsers, and the TARGETS/EXCLUDED tables
#   2. population: the census of sleeping/polling loops in TallyCLI/ reconciles with TARGETS/EXCLUDED
#   3. fixtures: three shipped builds that must keep their verdicts (0.85.138 Codex red, 0.85.140 Claude
#      green, 0.85.141 Claude red). They are 15 MB each and not in git: see tests/supervisor-stackgate/fixtures.md
#      for how to get them and their SHA-256. A missing or mismatching fixture prints SKIP and is counted,
#      never green.
#   4. STACKGATE_BINARY: when set to a built tally (thin arm64 or universal), the gate must pass on it.
#      scripts/build-release.sh runs the same check on every release build.
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
FIX="${STACKGATE_FIXTURES:-$HOME/.cache/tally-stackgate-fixtures}"
pass=0; fail=0; skip=0
ok()   { echo "PASS $1"; pass=$((pass + 1)); }
bad()  { echo "FAIL $1"; fail=$((fail + 1)); }
skp()  { echo "SKIP $1"; skip=$((skip + 1)); }

# release: the debug build analyses the 72-head 0.85.141 function about 3x slower
cargo build --release --quiet --locked --manifest-path rust/Cargo.toml -p tally_stackgate --bin tally-stackgate || { echo "FAIL build tally-stackgate"; exit 1; }
GATE=rust/target/release/tally-stackgate

cargo test --quiet --locked --manifest-path rust/Cargo.toml -p tally_stackgate > /tmp/stackgate-selftest.$$ 2>&1 && ok "cargo test -p tally_stackgate" || { cat /tmp/stackgate-selftest.$$; bad "cargo test -p tally_stackgate"; }
rm -f /tmp/stackgate-selftest.$$

"$GATE" population . > /tmp/stackgate-pop.$$ 2>&1 && ok "population reconciles" || { cat /tmp/stackgate-pop.$$; bad "population reconciles"; }
rm -f /tmp/stackgate-pop.$$

# fixture NAME SHA256 EXPECTED-LINE-REGEX...  : run the gate, then require each regex to match a line. The
# gate must also have reached its closing summary: a tool that died half way leaves earlier lines that would
# still match.
fixture() {
  local name="$1" sha="$2"; shift 2
  local path="$FIX/$name"
  if [ ! -f "$path" ]; then skp "$name: fixture missing at $path (see tests/supervisor-stackgate/fixtures.md)"; return; fi
  if [ "$(shasum -a 256 "$path" | cut -d' ' -f1)" != "$sha" ]; then bad "$name: SHA-256 differs from fixtures.md"; return; fi
  local out rc
  out=$("$GATE" check "$path" 2>&1); rc=$?
  if [ "$rc" -gt 1 ] || ! printf '%s\n' "$out" | command grep -Eq '^stackgate: (RED|GREEN) \('; then
    printf '%s\n' "$out" | head -30; bad "$name: the gate did not finish (rc=$rc)"; return
  fi
  local rx
  for rx in "$@"; do
    if printf '%s\n' "$out" | command grep -Eq "$rx"; then ok "$name: $rx"; else printf '%s\n' "$out" | head -30; bad "$name: no line matches $rx"; fi
  done
}
fixture tally-0.85.138-arm64 237228167ff28df91a53403b67d4e341da93c781ac3a23ea32bd882a433e82dd \
  '^RED  runCodexSupervised ' 'stack slots reserved and not given back, at: .*0x100093644'
fixture tally-0.85.140-arm64 60c8726042b9ba5aca0387877e902d762268bb7653e00980aea0867e2c0b6f03 \
  '^ok   runSupervised \[0x[0-9a-f]+\] loops=49 red=0'
fixture tally-0.85.141-arm64 d82ffef3aac311a506f3bf69072a0a487a31f80a386455c3ceb838981e8b5641 \
  '^RED  runSupervised \[0x[0-9a-f]+\] loops=72 '

if [ -n "${STACKGATE_BINARY:-}" ]; then
  "$GATE" check "$STACKGATE_BINARY" > /tmp/stackgate-bin.$$ 2>&1 && ok "binary $STACKGATE_BINARY passes" || { cat /tmp/stackgate-bin.$$; bad "binary $STACKGATE_BINARY passes"; }
  rm -f /tmp/stackgate-bin.$$
else
  skp "STACKGATE_BINARY not set: no build to gate (the release script gates its own)"
fi

echo "stackgate tests: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
