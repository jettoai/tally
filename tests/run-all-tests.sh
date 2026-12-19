#!/bin/bash
export PATH="$HOME/.cargo/bin:$PATH"; root="$(cd "$(dirname "$0")/.." && pwd)" && cargo build --quiet --locked --manifest-path "$root/rust/Cargo.toml" -p tally_testrun && exec "$root/rust/target/debug/tally-testrun" --root "$root" "$@"
