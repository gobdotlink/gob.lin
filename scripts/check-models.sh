#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product GoblinApp
binary_directory=$(swift build --show-bin-path)
objects="$binary_directory/model-check-objects.txt"
python3 scripts/checks/app-objects.py "$binary_directory" > "$objects"
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx26.0 \
    -I Sources/CSQLite \
    -I .build/checkouts/FluidAudio/Sources/MachTaskSelfWrapper/include \
    -I .build/checkouts/FluidAudio/Sources/FastClusterWrapper/include \
    scripts/checks/models.swift "@$objects" -lc++ -lsqlite3 -o "$binary_directory/ModelChecks"
"$binary_directory/ModelChecks" "$@"
