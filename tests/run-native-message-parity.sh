#!/bin/bash
# Old against new for `tally message` native refusals: the same scenarios (tests/native-message/parity-driver.swift)
# run against the product Swift of a reference commit and of the working tree, and what each prints and exits with
# must match byte for byte. usage: tests/run-native-message-parity.sh [<ref>]   (default HEAD)
# The reference's generated bindings and header are used with the working tree's static library, so the reference
# must not ask for an export the library has since dropped (a ref from before such a removal does not link).
set -euo pipefail
cd "$(dirname "$0")/.."
ref=$(git rev-parse --verify "${1:-HEAD}^{commit}")
# PARITY_WORK=<dir> keeps the reference build and its answers between runs (a mutation loop only rebuilds the new side).
if [ -n "${PARITY_WORK:-}" ]; then work=$PARITY_WORK; mkdir -p "$work"; else
  work=$(mktemp -d)
  trap 'chmod -R u+rwX "$work"; rm -rf "$work"' EXIT
fi
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
(cd rust && cargo build --quiet --locked -p tally_ffi)
files=(TallyCLI/ClaudeNativeMessage.swift TallyCLI/NativeMessage.swift TallyCLI/CodexReceipt.swift TallyCLI/ProviderExecutable.swift rust/generated/swift/tally_ffi.swift)
mkdir -p "$work/ref/TallyCLI" "$work/ref/rust/generated/swift" "$work/ref/rust/include"
# a file the reference predates (CodexReceipt.swift) is an empty one: the old NativeMessage.swift never asks for it
for f in "${files[@]}" rust/include/tally_uniffi.h; do git show "$ref:$f" > "$work/ref/$f" 2>/dev/null || : > "$work/ref/$f"; done
build() {  # <root> <out>
  local root=$1 out=$2 srcs=()
  for f in "${files[@]}"; do srcs+=("$root/$f"); done
  swiftc -import-objc-header "$root/rust/include/tally_uniffi.h" -L rust/target/debug -ltally_ffi \
    "${srcs[@]}" tests/native-message/pinstubs.swift "$work/main.swift" -o "$out"
}
cp tests/native-message/parity-driver.swift "$work/main.swift"  # top-level code needs the file to be main.swift
[ -x "$work/old" ] || build "$work/ref" "$work/old"
rm -f "$work/new"
build "$PWD" "$work/new"
fx="$work/fx"; mkdir -p "$fx/bin"
: > "$fx/empty"; printf 'not a socket' > "$fx/plain"
head -c 65537 /dev/zero | tr '\0' x > "$fx/over"; head -c 65536 /dev/zero | tr '\0' x > "$fx/limit"
printf '\xff' > "$fx/bad-utf8"; printf '\xef\xbb\xbf' > "$fx/bom-only"; printf '\xef\xbb\xbfhello' > "$fx/bom-text"
printf '\xe2\x80\x8b' > "$fx/zwsp"; printf ' \n\t ' > "$fx/spaces"; printf 'A\0B-tail' > "$fx/nul"
python3 -c "import sys; sys.stdout.buffer.write('中'.encode()*21845)" > "$fx/multibyte-limit"
python3 -c "import sys; sys.stdout.buffer.write('中'.encode()*21846)" > "$fx/multibyte-over"
printf '#!/bin/sh\nexit 7\n' > "$fx/bin/codex"; chmod 700 "$fx/bin/codex"
mkdir -p "$fx/bin-bad"; printf 'invalid executable format\n' > "$fx/bin-bad/codex"; chmod 700 "$fx/bin-bad/codex"
mkdir -p "$fx/bin-ok"; printf '#!/bin/sh\nexit 0\n' > "$fx/bin-ok/codex"; chmod 700 "$fx/bin-ok/codex"
# a socket path that nobody listens on any more
rm -f "$fx/dead.sock"
python3 -c "import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()" "$fx/dead.sock"
scenarios=$(sed -n 's/^case "\([a-z0-9-]*\)":.*/\1/p' tests/native-message/parity-driver.swift)
fail=0; n=0
for s in $scenarios; do
  case "$s" in
    n15-spawn-fails) bin="$fx/bin-bad" ;;
    codex-exit-code) bin="$fx/bin" ;;
    *) bin="$fx/bin-ok" ;;
  esac
  for side in old new; do
    [ "$side" = old ] && [ -f "$work/$s.old.rc" ] && continue
    rm -f "$fx/live.sock"
    set +e
    PATH="$bin:/usr/bin:/bin" timeout 20 "$work/$side" "$fx" "$s" > "$work/$s.$side.out" 2> "$work/$s.$side.err"
    echo "$?" > "$work/$s.$side.rc"
    set -e
  done
  n=$((n + 1))
  if cmp -s "$work/$s.old.out" "$work/$s.new.out" && cmp -s "$work/$s.old.err" "$work/$s.new.err" && cmp -s "$work/$s.old.rc" "$work/$s.new.rc"; then
    echo "SAME  $s rc=$(cat "$work/$s.new.rc") err=$(head -c 90 "$work/$s.new.err" | tr '\n' '|')"
  else
    fail=$((fail + 1))
    echo "DIFF  $s old rc=$(cat "$work/$s.old.rc") err=$(head -c 120 "$work/$s.old.err" | tr '\n' '|') :: new rc=$(cat "$work/$s.new.rc") err=$(head -c 120 "$work/$s.new.err" | tr '\n' '|')"
  fi
done
[ "$n" -ge 40 ] || { echo "FAIL: only $n scenarios ran"; exit 1; }
echo "$n scenarios, $fail differ"
[ "$fail" -eq 0 ]
