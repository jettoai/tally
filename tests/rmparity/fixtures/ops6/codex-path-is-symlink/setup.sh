#!/bin/bash
set -euo pipefail
cd "$1"
mkdir -p codex && ln -s ../elsewhere/real.json codex/hooks.json
