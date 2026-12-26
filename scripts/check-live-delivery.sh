#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[ -n "${GOBLIN_PREBUILT:-}" ] || swift build --product GoblinApp
check_directory=$(mktemp -d)
trap 'rm -rf "$check_directory"' EXIT
ln -s "$PWD"/.build/debug/*.bundle "$check_directory/"
python3 scripts/checks/app-objects.py .build/debug > "$check_directory/objects"
swiftc -parse-as-library -swift-version 6 -I Sources/CSQLite \
    -I .build/checkouts/FluidAudio/Sources/MachTaskSelfWrapper/include \
    -I .build/checkouts/FluidAudio/Sources/FastClusterWrapper/include \
    scripts/checks/live-delivery.swift "@$check_directory/objects" -lc++ -lsqlite3 -o "$check_directory/check"
"$check_directory/check"
