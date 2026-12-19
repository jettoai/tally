#!/bin/bash
# Byte parity between the Swift JSON writers and their Rust ports (rust/crates/integrations):
#  * fixtures/json/<case>/{orig,target}.json: the layout-preserving writer
#    (Tally/Core/ClaudeJSONFormat.swift), one comparison per case.
#  * fixtures/foundation/<case>/value.json: the value written through Foundation three ways (A, B,
#    C in tests/rmparity/main.swift), one comparison per case and style. A case may name styles
#    Rust refuses on purpose in a `rust-refuses` file (a named blind spot, see BLINDSPOTS.md);
#    Swift must still write them and Rust must exit 7.
#  * fixtures/manifest/<case>/{existing.json,args}: the old manifest.json edit (Rust
#    receipt::legacy::write_manifest vs the real IntegrationsStore.writeManifest). The Swift side is
#    compiled with the source closure of tests/run-integrations-tests.sh (read from that script, so
#    the list cannot drift). RMPARITY_SWIFT_REF=<git ref> is resolved to a commit and every product
#    Swift file the run reads or compiles (closure list, closure, ClaudeJSONFormat.swift, the
#    composition pins) comes from that commit instead of the working tree (use it while another
#    change is mid-edit). So do the generated UniFFI bindings, the bridging header and the Rust static
#    library they link (built from that commit's rust/ tree): one generation, never mixed with the
#    working tree's.
#  * fixtures/settings/<case>/{tree/,run,setup}: the settings.json removals (Rust ops::settings_hooks,
#    status_line, pass_over_files vs the real static functions of IntegrationsStore, driven by
#    tests/rmparity/settings/main.swift over the same closure). `tree/` is copied twice, `run` holds
#    one oracle call per line (tab separated, paths relative to the tree), `setup` (optional) runs in
#    each copy first (chmod). Both the printed lines and the whole resulting trees (names, modes,
#    symlink targets, content hashes) must be identical.
#  * fixtures/files/<case>/{tree/,ops,setup.sh}: the file removals of package 5 (CLI link,
#    completion, prompt commands, shim + .zshenv block, skill files). The tree is copied once per
#    side, `setup.sh` (modes, anything git cannot store) runs in each copy, the ops file is run by
#    tests/rmparity/files/main.swift (real static Swift functions) and by `parity_probe files`,
#    then the result lines and the whole tree (modes, symlink targets, content hashes) must match.
#  * fixtures/ops6/<case>: the .claude.json, Codex hooks.json and Harness tools removals
#    (tests/rmparity/ops6/run.sh).
# All fixtures are hand-written. There is no expected file: both sides are real products and the
# two outputs must match byte for byte.
#
# RMPARITY_SETTINGS_DIR=<dir> replays a second set of settings cases (same layout, result trees kept
# apart under settings-extra/). tests/rmparity/runnerchecks.sh self-tests this runner's plumbing
# (absolute case paths, last line without newline, result counts, separate trees, the ref).
#
# RMPARITY_FEATURES=mutant-serde|mutant-array|mutant-noverify|mutant-ordinal|mutant-display|mutant-dropunknown builds the Rust side with that
# mutation (separate target dir, cargo tests skipped) so the runner can be shown to fail.
set -euo pipefail

# ---- plumbing (also sourced by tests/rmparity/runnerchecks.sh with RMPARITY_SOURCE_ONLY=1) ----
# Product Swift comes from the working tree, or from one commit when RMPARITY_SWIFT_REF is set.
swift_ref=""; src_root=""
srcp() { if [ -n "$swift_ref" ]; then echo "$src_root/$1"; else echo "$1"; fi; }
fetch_src() {  # <repo-relative path>: with a ref, put that commit's version under $src_root
  [ -n "$swift_ref" ] || return 0
  [ -f "$src_root/$1" ] && return 0
  mkdir -p "$src_root/$(dirname "$1")"
  git show "$swift_ref:$1" > "$src_root/$1" || { echo "FAIL: $1 is not in $swift_ref"; return 1; }
}
# prepare_sources <work dir>: sets swift_ref, src_root, closure (the files to compile).
prepare_sources() {
  local script rels f
  swift_ref=""; src_root="$1/src"
  if [ -n "${RMPARITY_SWIFT_REF:-}" ]; then
    swift_ref=$(git rev-parse --verify --quiet "${RMPARITY_SWIFT_REF}^{commit}") \
      || { echo "FAIL: RMPARITY_SWIFT_REF=$RMPARITY_SWIFT_REF is not a commit"; return 1; }
    script=$(git show "$swift_ref:tests/run-integrations-tests.sh") \
      || { echo "FAIL: no tests/run-integrations-tests.sh in $swift_ref"; return 1; }
  else
    script=$(cat tests/run-integrations-tests.sh) || return 1
  fi
  rels=$(printf '%s\n' "$script" | sed -n '/^swiftc/,/^"\$out"/p' | tr -s ' \\' '\n' \
    | command grep -E '^(Tally|TallyCLI)/.*\.swift$') || true
  [ -n "$rels" ] || { echo "FAIL: no source closure read from run-integrations-tests.sh"; return 1; }
  closure=$(for f in $rels; do fetch_src "$f" || exit 1; srcp "$f"; done) || return 1
}
# The oracle composes the removal passes itself; the product must still read the same way.
pin_in() {  # <repo-relative path> <text>
  fetch_src "$1" || return 1
  command grep -qF "$2" "$(srcp "$1")" \
    || { echo "FAIL: pass composition changed ($2 in $1), update tests/rmparity/files/main.swift"; return 1; }
}
# One line per entry: path, mode, then the link target, the content hash, or "dir".
snapshot() {
  (cd "$1" && find . | LC_ALL=C sort | while IFS= read -r p; do
    printf '%s %s ' "$p" "$(stat -f '%Sp' "$p")"
    if [ -L "$p" ]; then printf 'link->%s\n' "$(readlink "$p")"
    elif [ -f "$p" ] && [ -r "$p" ]; then shasum -a 256 < "$p" | cut -c1-64
    elif [ -f "$p" ]; then echo unreadable
    else echo dir; fi
  done)
}
# Lines in a file; a last line without a newline still counts (wc -l would skip it).
count_ops() { awk 'END { print NR }' "$1"; }
# An operations file must have lines and no blank one (a blank line would run an oracle with no call).
ops_ok() { [ -s "$1" ] && ! awk 'NF == 0 { b = 1 } END { exit !b }' "$1"; }

# settings_case <id prefix> <case dir>: both sides run the case, one PASS/FAIL line comes out.
# Needs $work, $soracle and $probe.
settings_case() {
  local dir name id side root n out_s out_r
  dir=$(cd "$2" && pwd) || { echo "FAIL: $1 case dir $2 not found"; return 0; }
  name=$(basename "$dir"); id="$1/$name"
  ops_ok "$dir/run" || { echo "FAIL: $id run file is empty or has a blank line"; return 0; }
  n=$(count_ops "$dir/run")
  for side in swift rust; do
    root="$work/$id/$side"; mkdir -p "$root"; cp -a "$dir/tree/." "$root/"
    if [ -f "$dir/setup" ]; then
      (cd "$root" && bash "$dir/setup") || { echo "FAIL: $id setup failed on the $side copy"; return 0; }
    fi
    : > "$work/$id/$side.out"
    while IFS=$'\t' read -r -a call || [ -n "${call[*]-}" ]; do
      if [ "$side" = swift ]; then "$soracle" "$root" "${call[@]}" >> "$work/$id/$side.out" || echo "rc=$?" >> "$work/$id/$side.out"
      else "$probe" settings "$root" "${call[@]}" >> "$work/$id/$side.out" || echo "rc=$?" >> "$work/$id/$side.out"; fi
    done < "$dir/run"
    snapshot "$root" > "$work/$id/$side.tree"
    chmod -R u+rwX "$root"
  done
  out_s=$(count_ops "$work/$id/swift.out"); out_r=$(count_ops "$work/$id/rust.out")
  if [ "$out_s" -ne "$n" ] || [ "$out_r" -ne "$n" ]; then
    echo "FAIL: $id $n ops but swift answered $out_s lines and rust $out_r"
  elif ! command grep -q '^rc=' "$work/$id/swift.out" "$work/$id/rust.out" \
     && cmp -s "$work/$id/swift.out" "$work/$id/rust.out" && cmp -s "$work/$id/swift.tree" "$work/$id/rust.tree"; then
    echo "PASS: $id"
  else
    echo "FAIL: $id out: $(diff "$work/$id/swift.out" "$work/$id/rust.out" 2>&1 | head -2 | tr '\n' ' ') tree: $(diff "$work/$id/swift.tree" "$work/$id/rust.tree" 2>&1 | head -2 | tr '\n' ' ')"
  fi
}
# settings_sets <committed dir> <extra dir, may be missing>: the two sets keep separate result trees,
# so a case name used in both cannot share one.
settings_sets() {
  local dir
  for dir in "$1"/*/; do [ -d "$dir" ] && settings_case settings "$dir"; done
  for dir in "$2"/*/; do [ -d "$dir" ] && settings_case settings-extra "$dir"; done
  return 0
}
# files_case <case dir>: needs $work, $foracle and $probe.
files_case() {
  local dir name id side rs=0 rr=0 n
  dir=$(cd "$1" && pwd) || { echo "FAIL: files case dir $1 not found"; return 0; }
  name=$(basename "$dir"); id="files/$name"
  ops_ok "$dir/ops" || { echo "FAIL: $id ops file is empty or has a blank line"; return 0; }
  n=$(count_ops "$dir/ops")
  mkdir -p "$work/$id/swift" "$work/$id/rust"
  for side in swift rust; do
    cp -RP "$dir/tree/." "$work/$id/$side/"
    if [ -f "$dir/setup.sh" ]; then
      (cd "$work/$id/$side" && bash "$dir/setup.sh") || { echo "FAIL: $id setup.sh failed on the $side copy"; return 0; }
    fi
  done
  "$foracle" "$work/$id/swift" "$dir/ops" > "$work/$id/swift.result" || rs=$?
  "$probe" files "$work/$id/rust" "$dir/ops" > "$work/$id/rust.result" || rr=$?
  snapshot "$work/$id/swift" > "$work/$id/swift.tree"
  snapshot "$work/$id/rust" > "$work/$id/rust.tree"
  if [ "$rs" -ne 0 ] || [ "$rr" -ne 0 ]; then
    echo "FAIL: $id rc swift=$rs rust=$rr"
  elif [ "$(count_ops "$work/$id/swift.result")" -ne "$n" ] || [ "$(count_ops "$work/$id/rust.result")" -ne "$n" ]; then
    echo "FAIL: $id $n ops but swift answered $(count_ops "$work/$id/swift.result") lines and rust $(count_ops "$work/$id/rust.result")"
  elif ! cmp -s "$work/$id/swift.result" "$work/$id/rust.result"; then
    echo "FAIL: $id results differ: swift=[$(tr '\n' ';' < "$work/$id/swift.result")] rust=[$(tr '\n' ';' < "$work/$id/rust.result")]"
  elif ! cmp -s "$work/$id/swift.tree" "$work/$id/rust.tree"; then
    echo "FAIL: $id trees differ: $(diff "$work/$id/swift.tree" "$work/$id/rust.tree" | head -4 | tr '\n' ';')"
  else
    echo "PASS: $id"
  fi
}
if [ -n "${RMPARITY_SOURCE_ONLY:-}" ]; then return 0 2>/dev/null || exit 0; fi

cd "$(dirname "$0")/.."
bash tests/rmparity/runnerchecks.sh
export PATH="$HOME/.cargo/bin:$PATH" MACOSX_DEPLOYMENT_TARGET=14.0

features="parity-probe"
target_dir="target/rmparity-probe"
if [ -n "${RMPARITY_FEATURES:-}" ]; then
  features="parity-probe,$RMPARITY_FEATURES"
  target_dir="target/rmparity-probe-mutant"
else
  (cd rust && cargo test --quiet --locked -p tally_integrations)
fi
(cd rust && cargo build --quiet --locked -p tally_integrations --features "$features" \
  --bin parity_probe --target-dir "$target_dir")
probe="rust/$target_dir/debug/parity_probe"
"$probe" --version

work=$(mktemp -d)
prepare_sources "$work" || exit 1
# The closure compiles SessionMonitoring.swift, which asks the Rust core (session-send/monitoring.rs), so the
# oracles link the generated bindings and the same static library the integrations runner links.
fetch_src rust/generated/swift/tally_ffi.swift || exit 1
fetch_src rust/include/tally_uniffi.h || exit 1
closure="$closure $(srcp rust/generated/swift/tally_ffi.swift)"
# Bindings, header and static library are ONE generation: with RMPARITY_SWIFT_REF all three come from that
# commit (the library is built from the commit's rust/ tree, 2.6 MB), so an FFI interface that is mid-edit in
# the working tree cannot leave the ref's bindings calling symbols the working tree's library no longer has.
ffi_lib=rust/target/release
if [ -n "$swift_ref" ]; then
  mkdir -p "$work/ref-rust"
  git archive "$swift_ref" rust | tar -x -C "$work/ref-rust" || { echo "FAIL: cannot extract rust/ of $swift_ref"; exit 1; }
  (cd "$work/ref-rust/rust" && cargo build --quiet --release --locked -p tally_ffi)
  ffi_lib="$work/ref-rust/rust/target/release"
else
  (cd rust && cargo build --quiet --release --locked -p tally_ffi)
fi
ffi_link="-import-objc-header $(srcp rust/include/tally_uniffi.h) -L $ffi_lib -ltally_ffi"
export RMPARITY_FFI_LINK="$ffi_link"
fetch_src Tally/Core/ClaudeJSONFormat.swift || exit 1
oracle="$work/oracle"
swiftc -O -o "$oracle" tests/rmparity/main.swift tests/rmparity/anyjson.swift "$(srcp Tally/Core/ClaudeJSONFormat.swift)"

fixtures=tests/rmparity/fixtures/json
foundation=tests/rmparity/fixtures/foundation
manifests=tests/rmparity/fixtures/manifest

# Swift oracle for the manifest mode: main.swift plus the integrations source closure (prepare_sources).
moracle="$work/manifest-oracle"
# The compiler refuses a build when an input changes under it; one retry covers an editor save.
swiftc -Onone $ffi_link -o "$moracle" tests/rmparity/manifest/main.swift $closure \
  || swiftc -Onone $ffi_link -o "$moracle" tests/rmparity/manifest/main.swift $closure
soracle="$work/settings-oracle"
swiftc -Onone $ffi_link -o "$soracle" tests/rmparity/settings/main.swift $closure \
  || swiftc -Onone $ffi_link -o "$soracle" tests/rmparity/settings/main.swift $closure
settings=tests/rmparity/fixtures/settings
# RMPARITY_SETTINGS_DIR (see the header) holds local copies of real files that must not be committed.
# Swift oracle for the files mode: the same closure, the real static removal functions.
foracle="$work/files-oracle"
swiftc -Onone $ffi_link -o "$foracle" tests/rmparity/files/main.swift $closure \
  || swiftc -Onone $ffi_link -o "$foracle" tests/rmparity/files/main.swift $closure
# Its `shim` op restates the three lines that compose removeShim (the instance method reads the real
# ~/.tally and cannot be aimed at a tree); pin them so a change there cannot slip past the parity.
shimsrc=$(echo "$closure" | command grep 'IntegrationsShim\.swift')
for pin in 'try Self.removeShimScript(at: shim.scriptURL)' 'Self.shimScriptMayRemain($0.scriptURL)' 'if !anyLeft { try Self.stripBlock(in: Self.zshenvURL) }'; do
  command grep -qF "$pin" $shimsrc || { echo "FAIL: removeShim changed ($pin), update tests/rmparity/files/main.swift"; exit 1; }
done
# The same for the two receipt passes the oracle's `pass-skill` and `pass-command` restate.
pin_in Tally/Stores/IntegrationsSkill.swift 'let pass = Self.removalPass(files.map(\.path), owes: Self.skillPathOutstanding) {' || exit 1
pin_in Tally/Stores/IntegrationsSkill.swift 'try Self.removeSkillFiles([URL(fileURLWithPath: $0)])' || exit 1
pin_in Tally/Stores/IntegrationsPromptCommand.swift 'Self.promptCommandPathOutstanding($0, command: command)' || exit 1
pin_in Tally/Stores/IntegrationsPromptCommand.swift 'try Self.removePromptCommandEveryName(in: URL(fileURLWithPath: $0), command: command)' || exit 1
filesdir=tests/rmparity/fixtures/files
# git and `tally run` leave out folders named .claude* and .tally* (the repo ignores them), so a
# fixture built from them would be tested empty on a remote machine: refuse such names, and an empty tree.
if [ -n "$(find "$filesdir" \( -name '.claude*' -o -name '.tally*' \) -print -quit)" ]; then
  echo "FAIL: a files fixture path starts with .claude or .tally (use a neutral name such as claude-home)"; exit 1
fi
for dir in "$filesdir"/*/; do
  [ -n "$(find "$dir/tree" -mindepth 1 \( -type f -o -type l \) -print -quit 2>/dev/null)" ] \
    || { echo "FAIL: files fixture $dir has an empty tree"; exit 1; }
done
for dim in zshenv shim skill prompt completion clilink; do
  compgen -G "$filesdir/$dim-*/" >/dev/null || { echo "FAIL: no case for files dimension $dim"; exit 1; }
done
# Coverage precondition per dimension, not a total count: a dimension with no case fails the run.
for dim in f1-agent f1-knock f1-notification f1-artifact f1-prompt f1-statusline f1-from f2 f3 f4 keep shape; do
  compgen -G "$settings/$dim-*/" >/dev/null || { echo "FAIL: no case for settings dimension $dim"; exit 1; }
done
extra_settings=${RMPARITY_SETTINGS_DIR:-/nonexistent}
# `tally run` leaves any `.claude*` folder out of the copy it sends, which would silently empty a
# case that models a Claude home; fixtures name their homes something else (homeA, homeB, ...).
if find "$settings" "$extra_settings" -name '.claude*' 2>/dev/null | command grep -q .; then
  echo "FAIL: a settings fixture path starts with .claude (not synced to remote machines)"; exit 1
fi
for dim in indent keyorder arrays scalars unicode reject dupkey symlinkfree; do
  compgen -G "$fixtures/$dim-*/" >/dev/null || { echo "FAIL: no case for dimension $dim"; exit 1; }
done
for dim in sortkeys empty layout floats ints strings nested; do
  compgen -G "$foundation/$dim-*/" >/dev/null || { echo "FAIL: no case for foundation dimension $dim"; exit 1; }
done
for dim in add delete keep empty nonascii unknown unreadable; do
  compgen -G "$manifests/$dim-*/" >/dev/null || { echo "FAIL: no case for manifest dimension $dim"; exit 1; }
done

# ops6: the .claude.json, Codex hooks.json and Harness tools removals (tests/rmparity/ops6/run.sh).
bash tests/rmparity/ops6/run.sh "$probe" "$work" "$closure"
bash tests/rmparity/foundation_read_check.sh

{
for dir in "$fixtures"/*/; do
  name=$(basename "$dir")
  mkdir -p "$work/$name"
  rs=0; rr=0
  "$oracle" claudejson "$dir/orig.json" "$dir/target.json" "$work/$name/swift.out" || rs=$?
  "$probe" claudejson "$dir/orig.json" "$dir/target.json" "$work/$name/rust.out" || rr=$?
  if [ "$rs" -eq 0 ] && [ "$rr" -eq 0 ] && [ -s "$work/$name/swift.out" ] && [ -s "$work/$name/rust.out" ]; then
    if cmp -s "$work/$name/swift.out" "$work/$name/rust.out"; then
      echo "PASS: $name"
    else
      echo "FAIL: $name outputs differ: $(cmp "$work/$name/swift.out" "$work/$name/rust.out" 2>&1 | head -1)"
    fi
  elif [ "$rs" -eq 7 ] && [ "$rr" -eq 7 ]; then
    echo "PASS: $name (both refuse)"
  else
    echo "FAIL: $name rc swift=$rs rust=$rr"
  fi
done
for dir in "$foundation"/*/; do
  name=$(basename "$dir")
  for style in A B C; do
    id="foundation/$name/$style"
    mkdir -p "$work/$id"
    rs=0; rr=0
    "$oracle" foundation "$style" "$dir/value.json" "$work/$id/swift.out" || rs=$?
    "$probe" foundation "$style" "$dir/value.json" "$work/$id/rust.out" || rr=$?
    if [ -f "$dir/rust-refuses" ] && command grep -qw "$style" "$dir/rust-refuses"; then
      if [ "$rs" -eq 0 ] && [ "$rr" -eq 7 ]; then echo "PASS: $id (rust refuses, named blind spot)"
      else echo "FAIL: $id expected Rust to refuse, rc swift=$rs rust=$rr"; fi
    elif [ "$rs" -eq 0 ] && [ "$rr" -eq 0 ] && [ -s "$work/$id/swift.out" ] && [ -s "$work/$id/rust.out" ]; then
      if cmp -s "$work/$id/swift.out" "$work/$id/rust.out"; then echo "PASS: $id"
      else echo "FAIL: $id outputs differ: $(cmp "$work/$id/swift.out" "$work/$id/rust.out" 2>&1 | head -1)"; fi
    else
      echo "FAIL: $id rc swift=$rs rust=$rr"
    fi
  done
done
for dir in "$manifests"/*/; do
  name=$(basename "$dir")
  id="manifest/$name"
  mkdir -p "$work/$id"
  args=(); while IFS= read -r line || [ -n "$line" ]; do args+=("$line"); done < "$dir/args"
  existing=-; [ -f "$dir/existing.json" ] && existing="$dir/existing.json"
  rs=0; rr=0
  set +u  # an empty paths list leaves ${args[@]:4} unset under bash 3.2
  "$moracle" "$existing" "${args[0]}" "${args[1]}" "${args[2]}" "$work/$id/swift.out" "${args[3]}" "${args[@]:4}" || rs=$?
  "$probe" manifest "$existing" "${args[0]}" "${args[1]}" "${args[2]}" "$work/$id/rust.out" "${args[3]}" "${args[@]:4}" || rr=$?
  set -u
  if [ "$rs" -eq 0 ] && [ "$rr" -eq 0 ] && [ -s "$work/$id/swift.out" ] && [ -s "$work/$id/rust.out" ]; then
    if cmp -s "$work/$id/swift.out" "$work/$id/rust.out"; then echo "PASS: $id"
    else echo "FAIL: $id outputs differ: $(cmp "$work/$id/swift.out" "$work/$id/rust.out" 2>&1 | head -1)"; fi
  else
    echo "FAIL: $id rc swift=$rs rust=$rr"
  fi
done
} | tee "$work/log"

# Settings mode (package 4): result lines and the whole tree after the calls must be identical.
{
settings_sets "$settings" "$extra_settings"
} | tee "$work/settings-log"
settings_fails=$(command grep -c '^FAIL:' "$work/settings-log" || true)
settings_passes=$(command grep -c '^PASS:' "$work/settings-log" || true)
settings_cases=$(find "$settings" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
[ -d "$extra_settings" ] && settings_cases=$(( settings_cases + $(find "$extra_settings" -mindepth 1 -maxdepth 1 -type d | wc -l) ))
echo "settings: cases=$settings_cases pass=$settings_passes fail=$settings_fails log=$work/settings-log"
if [ "$settings_fails" -ne 0 ] || [ "$settings_cases" -le 0 ] || [ "$settings_passes" -ne "$settings_cases" ]; then
  trap 'exit 1' EXIT
fi

# Files mode (package 5): result lines and the whole tree after the ops must be identical.
{
for dir in "$filesdir"/*/; do files_case "$dir"; done
} | tee "$work/files-log"
files_fails=$(command grep -c '^FAIL:' "$work/files-log" || true)
files_passes=$(command grep -c '^PASS:' "$work/files-log" || true)
files_cases=$(find "$filesdir" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
echo "files: cases=$files_cases pass=$files_passes fail=$files_fails log=$work/files-log"
if [ "$files_fails" -ne 0 ] || [ "$files_cases" -le 0 ] || [ "$files_passes" -ne "$files_cases" ]; then
  # The summary below is the script's last line and decides its exit; this makes a files failure
  # fail the run as well.
  trap 'exit 1' EXIT
fi

fails=$(command grep -c '^FAIL:' "$work/log" || true)
passes=$(command grep -c '^PASS:' "$work/log" || true)
cases=$(( $(find "$fixtures" -mindepth 1 -maxdepth 1 -type d | wc -l) + 3 * $(find "$foundation" -mindepth 1 -maxdepth 1 -type d | wc -l) + $(find "$manifests" -mindepth 1 -maxdepth 1 -type d | wc -l) ))
echo "cases=$cases pass=$passes fail=$fails log=$work/log"
[ "$fails" -eq 0 ] && [ "$cases" -gt 0 ] && [ "$passes" -eq "$cases" ]
