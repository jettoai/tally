#!/bin/bash
# Compiles the resize anchor's pure geometry (Tally/Core/ResizeAnchor.swift) with a small assertion
# harness and runs it. No Xcode test target; the window controllers apply this arithmetic through
# NSWindow.setFrameOrigin (WindowPlacement.swift), whose content anchor content.swift checks on
# real, never-shown AppKit windows.
# Exits non-zero on failure.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)/run
export PATH="$HOME/.cargo/bin:$PATH" MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --quiet --locked --manifest-path rust/Cargo.toml -p tally_ffi
swiftc -import-objc-header rust/include/tally_uniffi.h -L rust/target/debug -ltally_ffi -o "$out" \
    rust/generated/swift/tally_ffi.swift Tally/Core/EdgeStripMetrics.swift Tally/Core/EdgeWaitQueue.swift Tally/Core/EdgeDockLayout.swift tests/windowanchor/main.swift tests/windowanchor/popover.swift \
    tests/windowanchor/wait.swift tests/windowanchor/summon.swift tests/windowanchor/content.swift tests/windowanchor/level.swift \
    Tally/MenuBar/EdgeStripPlacement.swift Tally/Views/EdgeStrip/EdgeOutline.swift \
    Tally/Core/WindowPlacement.swift Tally/Core/ResizeAnchor.swift Tally/Core/ViewOptionsCardPlacement.swift \
    Tally/Core/StatusAnchor.swift Tally/Core/TogglePress.swift Tally/Core/PanelPinLevel.swift
"$out"
