#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --target GoblinCore
binary_directory=$(swift build --show-bin-path)
check_directory=$(mktemp -d .build/development-log-check.XXXXXX)
trap 'rm -rf "$check_directory"' EXIT
if [ -f "$binary_directory/GoblinCore.o" ]; then
    objects=("$binary_directory/GoblinCore.o")
else
    objects=("$binary_directory"/GoblinCore.build/*.swift.o)
fi
sources=(
    Sources/GoblinApp/Diagnostics/DiagnosticsModel.swift
    Sources/GoblinApp/Permissions/PermissionModel.swift
    Sources/GoblinApp/Hotkeys/EventTap.swift
    Sources/GoblinApp/Hotkeys/HotkeyShortcut.swift
    Sources/GoblinApp/GoblinBrand.swift
)
swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macosx26.0" \
    -I "$binary_directory/Modules" -I "$binary_directory" -I Sources/CSQLite \
    "${sources[@]}" scripts/checks/development-logs.swift \
    "${objects[@]}" -lsqlite3 \
    -o "$check_directory/check"
"$check_directory/check" --without-stamp
ln -s "$binary_directory/Goblin_GoblinCore.bundle" "$check_directory/Goblin_GoblinCore.bundle"
"$check_directory/check"
