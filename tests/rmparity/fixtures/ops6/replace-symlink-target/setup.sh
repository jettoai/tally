#!/bin/bash
set -euo pipefail
cd "$1"
ln -s real.txt link.txt
