#!/bin/bash
# Fails a build whose Info.plist cannot tell a running supervisor whether it must be replaced: a
# missing or misspelt floor would silently turn a required fix into a deferred one.
# Usage: check-supervisor-floor.sh <Info.plist>
set -euo pipefail

key() { /usr/libexec/PlistBuddy -c "Print $2" "$1" 2> /dev/null; }
floor=$(key "$1" TallySupervisorFloor) || { echo "TallySupervisorFloor missing from $1" >&2; exit 1; }
version=$(key "$1" CFBundleShortVersionString) || { echo "no version in $1" >&2; exit 1; }
dotted='^[0-9]+(\.[0-9]+)*$'
[[ $floor =~ $dotted && $version =~ $dotted ]] \
  || { echo "unreadable TallySupervisorFloor '$floor' or version '$version'" >&2; exit 1; }
[ "$(printf '%s\n%s\n' "$floor" "$version" | sort -V | tail -1)" = "$version" ] \
  || { echo "TallySupervisorFloor $floor is above version $version" >&2; exit 1; }
