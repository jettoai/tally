#!/bin/bash
# Opt-in only. Leave the installed tally, its hooks and other tools named ty intact.
set -euo pipefail
usage() { echo "usage: scripts/install-ty.sh [--remove | --status]"; }
fail() { echo "install-ty: $*" >&2; exit 1; }
case "$#:${1:-}" in
    0:|1:--remove|1:--status) ;;
    1:--help|1:-h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac
[[ "$HOME" = /* && "$HOME" != / ]] || fail "HOME must be an absolute user directory."
link="$HOME/.local/bin/ty"
alias_link="$HOME/.local/bin/tally"
store="$HOME/.local/share/tally/ty-cli"
binary="$store/ty"
owner="$store/sha256"
present() { [[ -e "$1" || -L "$1" ]]; }
digest() { /usr/bin/shasum -a 256 < "$1" | cut -d' ' -f1; }
managed() {
    [[ -L "$link" && "$(readlink "$link")" = "$binary" && ! -L "$store" &&
       -f "$binary" && ! -L "$binary" && -f "$owner" && ! -L "$owner" &&
       "$(digest "$binary")" = "$(cat "$owner")" ]]
}

alias_managed() { [[ -L "$alias_link" && "$(readlink "$alias_link")" = ty ]]; }
backend_exists() {
    local dir candidate
    local -a dirs
    IFS=: read -r -a dirs <<< "$PATH"
    for dir in "${dirs[@]}"; do
        candidate="${dir:-.}/tally"
        [[ "$candidate" = "$alias_link" ]] && continue
        [[ -f "$candidate" && -x "$candidate" ]] || continue
        if [[ -f "$binary" && "$candidate" -ef "$binary" ]]; then continue; fi
        return 0
    done
    return 1
}
check_path() {
    [[ "$(command -v ty || :)" = "$link" ]] || fail "Your PATH does not select $link."
    [[ "$(command -v tally || :)" = "$alias_link" ]] || fail "Your PATH does not select $alias_link."
    backend_exists || fail "A separate tally backend is missing from PATH."
}

if [[ ${1:-} = --status ]]; then
    if managed; then
        echo "Managed shortcut: $link"
        alias_managed || fail "The tally alias is missing or changed."
        check_path
        exit 0
    fi
    if present "$link"; then fail "Unmanaged shortcut at $link."; fi
    echo "Tally shortcut absent. Current ty: $(command -v ty || echo none)"
    exit 1
fi

if [[ ${1:-} = --remove ]]; then
    if ! present "$link" && ! present "$store" && ! present "$alias_link"; then echo "Tally shortcut already absent."; exit 0; fi
    managed || fail "The shortcut or its contents changed. Nothing removed."
    if present "$alias_link"; then
        alias_managed || fail "The tally alias changed. Nothing removed."
        rm "$alias_link"
    fi
    rm "$link" "$binary" "$owner"
    rmdir "$store" 2>/dev/null || :
    echo "Removed the Tally shortcut."
    exit 0
fi

if present "$link" || present "$store"; then
    managed || fail "Existing ty or installation directory. Nothing replaced."
fi
if present "$alias_link"; then
    managed && alias_managed || fail "Existing tally alias at $alias_link. Nothing replaced."
fi
other=$(command -v ty || :)
[[ -z "$other" || "$other" = "$link" ]] || fail "Another ty is active at $other. Use tally instead."
backend_exists || fail "Install a separate tally CLI in PATH first."
# Verify the local directory precedes any existing executables before modifying files.
for name in ty tally; do
    selected=$(command -v "$name" || :)
    if [[ -n "$selected" && "$selected" != "$HOME/.local/bin/$name" ]]; then
        before=${PATH%%"$HOME/.local/bin"*}
        case ":$before:" in *":$(dirname "$selected"):"*) fail "Your PATH selects $selected before the shortcut.";; esac
    fi
done
case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) fail 'Add $HOME/.local/bin to PATH before installing.' ;;
esac
root=$(cd "$(dirname "$0")/.." && pwd)
(
    cd "$root/rust"
    export PATH="$HOME/.cargo/bin:$PATH"
    cargo build --release --locked -p tally --bin ty --target-dir "$root/rust/target"
)
src="$root/rust/target/release/ty"
[[ -x "$src" ]] || fail "Missing build product."
mkdir -p "$HOME/.local/bin" "$(dirname "$store")"
if ! present "$store"; then
    mkdir "$store"
    trap 'rm -f "$binary" "$owner"; rmdir "$store" 2>/dev/null || :' EXIT
    install -m 755 "$src" "$binary"
    digest "$binary" > "$owner"
    ln -sn "$binary" "$link"
    trap - EXIT
else
    managed || fail "The shortcut changed during the build. Nothing replaced."
    if ! cmp -s "$src" "$binary"; then
        stage=$(mktemp -d "$store/update.XXXXXX")
        trap 'rm -f "$stage/ty" "$stage/sha256"; rmdir "$stage"' EXIT
        install -m 755 "$src" "$stage/ty"
        digest "$stage/ty" > "$stage/sha256"
        mv "$stage/ty" "$binary"
        mv "$stage/sha256" "$owner"
    fi
fi
if ! present "$alias_link"; then
    ln -s ty "$alias_link"
fi
check_path
echo "Ready: $link and $alias_link. Run ty --help."
