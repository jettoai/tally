#!/bin/bash
# Older supervisors read this key from the new bundle before deciding to stop their child.
# A nonzero floor can restart existing agents even when the new code defaults to preserving them.
# Usage: check-supervisor-floor.sh <Info.plist>
set -euo pipefail

key() { /usr/libexec/PlistBuddy -c "Print $2" "$1" 2> /dev/null; }
floor=$(key "$1" TallySupervisorFloor) || { echo "TallySupervisorFloor missing from $1" >&2; exit 1; }
version=$(key "$1" CFBundleShortVersionString) || { echo "no version in $1" >&2; exit 1; }
dotted='^[0-9]+(\.[0-9]+)*$'
[[ $floor =~ $dotted && $version =~ $dotted ]] \
  || { echo "unreadable TallySupervisorFloor '$floor' or version '$version'" >&2; exit 1; }
[ "$floor" = "0.0.0" ] || { echo "TallySupervisorFloor must be 0.0.0 to preserve running sessions" >&2; exit 1; }
[ "$(printf '%s\n%s\n' "$floor" "$version" | sort -V | tail -1)" = "$version" ] \
  || { echo "TallySupervisorFloor $floor is above version $version" >&2; exit 1; }
