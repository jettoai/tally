#!/bin/bash
set -euo pipefail
cd "$1"
mkdir -p link && ln -s ../real/state.json link/state.json
