#!/bin/bash
# Exercise the actual installer and Rust entry with an isolated HOME and a recording tally.
set -euo pipefail
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
cd "$(dirname "$0")/.."
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
export PATH="$CARGO_HOME/bin:$PATH"
(cd rust && cargo test --locked -p tally --bin ty)
(cd rust && cargo build --locked -p tally --bin ty)
bash tests/ty/lifecycle.sh
bash tests/ty/hooks.sh
zsh -n rust/crates/cli/src/ty.zsh
zsh tests/ty/completion.zsh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" TY_RECORD="$work/args"
bin="$HOME/.local/bin"
mkdir -p "$bin" "$work/bin"
export PATH="$bin:$work/bin:$CARGO_HOME/bin:/usr/bin:/bin:/usr/sbin:/sbin"
installer=./scripts/install-ty.sh
expect_rc() {
    local want=$1 got=0
    shift
    "$@" >"$work/out" 2>"$work/err" || got=$?
    if [[ $got != "$want" ]]; then
        echo "FAIL: $* returned $got, expected $want" >&2
        cat "$work/err" >&2
        exit 1
    fi
}
cat > "$work/bin/tally" <<'PROBE'
#!/bin/bash
printf '%s\0' "$@" > "$TY_RECORD"
printf '{"test":1}\n'
exit 17
PROBE
chmod +x "$work/bin/tally"
[[ $(command -v tally) == "$work/bin/tally" ]]
expect_rc 1 "$installer" --status
cp "$work/bin/tally" "$work/bin/ty"
expect_rc 1 "$installer"
[[ ! -e "$bin/ty" ]]
mv "$work/bin/ty" "$bin/ty"
expect_rc 1 "$installer"
expect_rc 1 "$installer" --remove
cmp "$bin/ty" "$work/bin/tally"
mv "$bin/ty" "$work/foreign"
ln -s "$work/missing" "$bin/ty"
expect_rc 1 "$installer"
[[ -L "$bin/ty" ]]
unlink "$bin/ty"
cp "$work/bin/tally" "$bin/tally"
expect_rc 1 "$installer"
cmp "$bin/tally" "$work/bin/tally"
rm "$bin/tally"
echo 'PASS: existing executables and broken links untouched'
"$installer"
[[ $(readlink "$bin/ty") == "$HOME/.local/share/tally/ty-cli/ty" ]]
[[ $(readlink "$bin/tally") == ty ]]
unlink "$bin/tally" # Simulate the previous ty-only managed installation.
expect_rc 1 "$installer" --status
"$installer"
"$installer"
"$installer" --status
[[ $(command -v tally) == "$bin/tally" ]]
cmp "$work/bin/tally" "$work/foreign"
[[ $(command -v ty) == "$bin/ty" ]]
ty completion zsh | cmp - rust/crates/cli/src/ty.zsh
ty --help > "$work/help"
[[ $(wc -l < "$work/help") -le 20 ]]
ty help approval | cmp - <(ty approval --help)
ty approval claude --check ask --interactive --json | grep -q '"action":"native_prompt"'
ty approval claude --check ask --json | grep -q '"action":"block_and_explain"'
ty approval codex --check ask --interactive --json | grep -q '"action":"block_and_explain"'
tally approval next-agent --check deny --interactive --json | grep -q '"action":"deny"'
ty approval next-agent --json | grep -q '"granted":false'
expect_rc 2 ty approval codex --check allow
expect_rc 2 ty approval claude --interactive
expect_rc 2 ty approval claude --check ask --check deny
[[ ! -e "$TY_RECORD" ]]
echo 'PASS: approval previews never execute the backend'
ty help send > "$work/send"
ty send t7 --help | cmp - "$work/send"
expect_rc 2 ty send t7
expect_rc 2 ty send t7 --json
grep -q '"usage"' "$work/out"
[[ ! -e "$TY_RECORD" ]]
echo 'PASS: help and invalid sends do not invoke tally'
expect_rc 17 ty send app/codex 'two words $(false)' --wait --json
printf '%s\0' session send --target app/codex 'two words $(false)' --wait --json | cmp - "$TY_RECORD"
grep -qx '{"test":1}' "$work/out"
expect_rc 17 ty send t7 -- --help
printf '%s\0' session send --target t7 -- --help | cmp - "$TY_RECORD"
expect_rc 17 ty session list --all --json
printf '%s\0' session list --all --json | cmp - "$TY_RECORD"
expect_rc 17 ty read t7 --lines 12
printf '%s\0' read --target t7 --lines 12 | cmp - "$TY_RECORD"
for command in cc claude cx codex; do
    case "$command" in cc|claude) expected=claude;; *) expected=codex;; esac
    expect_rc 17 ty "$command" 'two words'
    cp "$TY_RECORD" "$work/$expected.$command"
done
printf '%s\0' claude 'two words' | cmp - "$work/claude.cc"
printf '%s\0' codex 'two words' | cmp - "$work/codex.cx"
cmp "$work/claude.cc" "$work/claude.claude"
cmp "$work/codex.cx" "$work/codex.codex"
source tests/ty/native.sh
source tests/ty/dx.sh
mv "$work/bin/tally" "$work/probe"
expect_rc 1 "$installer" --status
expect_rc 1 "$installer"
expect_rc 127 ty ls
echo 'PASS: literal argv, output, exit codes and missing tally'
store="$HOME/.local/share/tally/ty-cli"
mv "$store/ty" "$work/good"
echo changed > "$store/ty"
expect_rc 1 "$installer" --remove
expect_rc 1 "$installer"
grep -qx changed "$store/ty"
mv "$work/good" "$store/ty"
unlink "$bin/tally"
ln -s "$work/foreign" "$bin/tally"
expect_rc 1 "$installer" --remove
expect_rc 1 "$installer"
[[ $(readlink "$bin/tally") == "$work/foreign" ]]
unlink "$bin/tally"
ln -s ty "$bin/tally"
"$installer" --remove
"$installer" --remove
[[ ! -L "$bin/ty" && ! -L "$bin/tally" && ! -e "$store" ]]
echo 'PASS: ownership check and removal'
