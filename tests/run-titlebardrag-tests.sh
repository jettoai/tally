#!/bin/bash
# Compiles the title-bar drag geometry (Tally/Core/TitleBarDragGeometry.swift) with PointerIntent and
# a small assertion harness, then reads the window wiring (TitleBarDragWindow and the controllers
# that use it) as text: a real window and a real pointer cannot be driven from here.
# Exits non-zero on failure.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)/run
swiftc -o "$out" tests/titlebardrag/main.swift Tally/Core/TitleBarDragGeometry.swift Tally/Core/PointerIntent.swift
"$out"
