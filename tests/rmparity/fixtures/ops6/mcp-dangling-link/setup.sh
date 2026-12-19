#!/bin/bash
set -euo pipefail
cd "$1"
ln -s nowhere.json state.json
