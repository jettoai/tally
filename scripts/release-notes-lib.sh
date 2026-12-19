# Release notes v2 glue. Sourced (never executed) by release-notes-check.sh, release-notes-prepare.sh,
# release.sh and the overlay's scripts. The caller defines die(). This file only (1) gets the
# uk-release-notes CLI and (2) strings the CLI and the Rust gate together; every judgment (which tag is the
# base, whether the target may be checked, the merged document, what the appcast item must carry) lives in
# rust/crates/stackgate/src/relnotes.rs, subcommands notes-* of tally-stackgate.
#
# CLI (uk-release-notes from @taiwanbigdata/ui-kit): no npm dependency is added to this repo. Taken from
#   1. UK_RELEASE_NOTES, the absolute path of an installed CLI (*.mjs runs under node), else
#   2. pnpm dlx at the pinned UK_VERSION (private GitHub Packages; needs GH_PACKAGES_TOKEN, which only
#      goes into a 0600 temp file, never argv).
# shortcut: the pin lives in UK_VERSION; change it when ui-kit moves.
#
# Rust gate: TALLY_STACKGATE (a built tally-stackgate) when set, else cargo run from the tree this file
# sits in (the overlay's scripts source this file from the public tree, so the gate is always the public one).

UK_VERSION="2.104.2"
FRAG="release-notes/fragments"
LEDGER="release-notes/releases.json"
RN_TREE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# rn_gate <notes-subcommand> ...: the Rust release notes gate; its stderr says why it refused.
rn_gate() {
  if [ -n "${TALLY_STACKGATE:-}" ]; then "$TALLY_STACKGATE" "$@"; return; fi
  PATH="$HOME/.cargo/bin:$PATH" cargo run --release --quiet --locked --manifest-path "$RN_TREE/rust/Cargo.toml" \
    -p tally_stackgate --bin tally-stackgate -- "$@"
}

# rn_resolve_uk <tmp dir>: sets the UK array; call it as: uk <subcommand> ...
rn_resolve_uk() {
  local tmp="$1" old_umask
  UK=()
  if [ -n "${UK_RELEASE_NOTES:-}" ]; then
    [ -f "$UK_RELEASE_NOTES" ] || die "UK_RELEASE_NOTES does not exist: $UK_RELEASE_NOTES"
    case "$UK_RELEASE_NOTES" in
      *.mjs|*.js) UK=(node "$UK_RELEASE_NOTES") ;;
      *) [ -x "$UK_RELEASE_NOTES" ] || die "UK_RELEASE_NOTES is not executable: $UK_RELEASE_NOTES"; UK=("$UK_RELEASE_NOTES") ;;
    esac
  else
    command -v pnpm > /dev/null 2>&1 || die "no UK_RELEASE_NOTES and no pnpm: cannot get uk-release-notes"
    [ -n "${GH_PACKAGES_TOKEN:-}" ] || die "no UK_RELEASE_NOTES and no GH_PACKAGES_TOKEN (@taiwanbigdata is on GitHub Packages)"
    old_umask=$(umask); umask 077
    printf '%s\n' '@taiwanbigdata:registry=https://npm.pkg.github.com' "//npm.pkg.github.com/:_authToken=${GH_PACKAGES_TOKEN}" > "$tmp/npmrc"
    umask "$old_umask"
    export NPM_CONFIG_USERCONFIG="$tmp/npmrc"
    UK=(pnpm --loglevel=error --package="@taiwanbigdata/ui-kit@${UK_VERSION}" dlx uk-release-notes)
  fi
}
uk() { "${UK[@]}" "$@"; }

# rn_base_prior <out file>: sets BASE_TAG and BASE (the base of the release), writes the previous ledger to <out file>.
rn_base_prior() {
  local line
  line=$(rn_gate notes-base "$PWD" "$1") || die "cannot determine the base of this release"
  read -r BASE_TAG BASE <<< "$line"
}

# rn_render <fragments dir> <ledger> <prior> <version> <out .html>: sets RN_RESULT to rendered or empty.
rn_render() {
  local rc=0
  RN_RESULT=$(uk sparkle-html --fragments "$1" --releases "$2" --prior "$3" --version "$4" --locale en --out "$5") || rc=$?
  [ "$rc" -eq 0 ] || die "sparkle-html failed (rc=$rc): content did not verify, or the latest ledger version is not $4"
  case "$RN_RESULT" in rendered|empty) ;; *) die "unexpected sparkle-html output: '$RN_RESULT'" ;; esac
}

# rn_render_repo <repo root> <version> <out .html> <tmp dir>: rn_render for the committed ledger at the HEAD of <repo root>.
rn_render_repo() {
  local root="$1" version="$2" out="$3" tmp="$4"
  pushd "$root" > /dev/null || die "cannot enter $root"
  rn_base_prior "$tmp/prior.json"
  git show "HEAD:$LEDGER" > "$tmp/releases.json" || die "$root has no $LEDGER at HEAD"
  rn_render "$FRAG" "$tmp/releases.json" "$tmp/prior.json" "$version" "$out"
  popd > /dev/null
}
