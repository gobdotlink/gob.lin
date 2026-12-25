#!/bin/bash
set -euo pipefail
# Link a synthetic check to the same objects as the app, excluding its entry point.
cd "$(dirname "$0")/../.."
name=$1
shift
[ -n "${GOBLIN_PREBUILT:-}" ] || swift build --product GoblinApp
binary_directory=$(swift build --show-bin-path)
check_directory=$(mktemp -d "$PWD/.build/$name-check.XXXXXX")
trap 'rm -rf "$check_directory"' EXIT
if [ "$name" = mascot ]; then cp -R Sources/GoblinApp/Assets "$check_directory/Assets"; fi
ln -s "$binary_directory"/*.bundle "$check_directory/"
python3 scripts/checks/app-objects.py "$binary_directory" > "$check_directory/objects"
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx26.0 -I Sources/CSQLite \
    -I .build/checkouts/FluidAudio/Sources/MachTaskSelfWrapper/include \
    -I .build/checkouts/FluidAudio/Sources/FastClusterWrapper/include \
    "scripts/checks/$name.swift" "@$check_directory/objects" -lc++ -lsqlite3 -o "$check_directory/check"
"$check_directory/check" "$@"
