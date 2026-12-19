#!/bin/zsh
set -eu
root=${0:A:h:h:h}
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/fpath"
cat > "$tmp/bin/tally" <<'SCRIPT'
#!/bin/sh
printf '%s\n' "$*" >> "$TY_LOG"
[ "$*" = 'completion zsh' ] || exit 99
printf '%s\n' '    "legacy:legacy command"' '    "evil:$(touch /tmp/ty-should-not-exist)"'
SCRIPT
cat > "$tmp/bin/ty" <<'SCRIPT'
#!/bin/sh
printf '%s\n' "$*" >> "$TY_LOG"
case "$*" in
  "completion backend-zsh") printf '%s\n' '    "legacy:legacy command"' '    "evil:$(touch /tmp/ty-should-not-exist)"' ;;
  "completion targets send") printf 't7\napp/codex\n' ;;
  "completion targets read") printf 't8\n' ;;
  "completion targets submit") printf "t10\n" ;;
  "completion targets clear") printf "t11\n" ;;
  "completion targets msg") printf "t9\n" ;;
  *) exit 99 ;;
esac
SCRIPT
chmod +x "$tmp/bin/tally" "$tmp/bin/ty"
export TY_LOG="$tmp/log" PATH="$tmp/bin:/usr/bin:/bin"
fpath=("$tmp/fpath")
compdef() { :; }
_describe() { print -r -- "${(@P)4}" >> "$tmp/offer"; }
compadd() { print -r -- "${(@P)2}" >> "$tmp/offer"; }
_arguments() { print -r -- "$*" >> "$tmp/args"; }
source "$root/rust/crates/cli/src/ty.zsh"
words=(ty ''); CURRENT=2; _ty
[[ $(<"$TY_LOG") == 'completion backend-zsh' ]]
[[ $(<"$tmp/offer") == *legacy* ]]
[[ $(<"$tmp/offer") != *evil* ]]
words=(ty send ''); CURRENT=3; _ty
[[ $(<"$tmp/offer") == *app/codex* ]]
words=(ty read ''); CURRENT=3; _ty
words=(ty msg ''); CURRENT=3; _ty
[[ $(<"$tmp/offer") == *t9* ]]
[[ $(<"$tmp/offer") == *t8* ]]

words=(ty submit ''); CURRENT=3; _ty
words=(ty clear ''); CURRENT=3; _ty
[[ $(<"$tmp/offer") == *t10* && $(<"$tmp/offer") == *t11* ]]
words=(ty submit target ''); CURRENT=4; _ty
[[ $(<"$tmp/args") == *--dry-run* && $(<"$tmp/args") == *--async* && $(<"$tmp/args") == *--if* ]]
words=(ty clear target ''); CURRENT=4; _ty
[[ $(tail -n 1 "$tmp/args") == *--yes* ]]
words=(ty wait request ''); CURRENT=4; _ty
[[ $(<"$tmp/args") == *--timeout* ]]
words=(ty send target ''); CURRENT=4; _ty
[[ $(<"$tmp/args") == *--wait* && $(<"$tmp/args") == *--json* ]]

words=(ty send target -- ''); CURRENT=5; _ty
[[ $(wc -l < "$tmp/args") -eq 4 ]]
words=(ty read target ''); CURRENT=4; _ty
[[ $(<"$tmp/args") == *--lines* ]]
_tally() { print -r -- "$words[1] $words[2]" >> "$tmp/delegated"; }
words=(ty cc ''); CURRENT=3; _ty
words=(ty worktree ''); CURRENT=3; _ty
[[ $(<"$tmp/delegated") == $'tally claude\ntally worktree' ]]
[[ $(<"$TY_LOG") == $'completion backend-zsh\ncompletion targets send\ncompletion targets read\ncompletion targets msg\ncompletion targets submit\ncompletion targets clear' ]]
print 'ty completion checks passed'
cp "$root/rust/crates/cli/src/ty.zsh" "$tmp/fpath/_ty"
env -u FPATH zsh -f -c 'fpath=("$1" $fpath); autoload -Uz compinit; compinit -D; [[ ${_comps[ty]} == _ty ]]' -- "$tmp/fpath"
print 'compinit fpath check passed'
