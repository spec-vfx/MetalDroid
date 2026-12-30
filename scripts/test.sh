#!/bin/bash
# Command Line Tools ship Swift Testing outside the paths `swift test` searches,
# so point at it explicitly. With full Xcode selected the flags aren't needed.
set -euo pipefail
cd "$(dirname "$0")/.."
DEV="$(xcode-select -p)"
FLAGS=()
if [[ "$DEV" == */CommandLineTools ]]; then
  FW="$DEV/Library/Developer/Frameworks"
  FLAGS=(-Xswiftc -F -Xswiftc "$FW" -Xswiftc -plugin-path -Xswiftc "$DEV/usr/lib/swift/host/plugins/testing"
         -Xlinker -F -Xlinker "$FW" -Xlinker -rpath -Xlinker "$FW"
         -Xlinker -rpath -Xlinker "$DEV/Library/Developer/usr/lib")
fi
exec swift test ${FLAGS[@]+"${FLAGS[@]}"} "$@"
