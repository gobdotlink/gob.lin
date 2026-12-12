#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
check_directory=$(mktemp -d)
trap 'rm -rf "$check_directory"' EXIT
cp scripts/checks/native-pasteboard.swift "$check_directory/main.swift"
swiftc -swift-version 6 Sources/GoblinCore/InsertionPolicy.swift Sources/GoblinCore/DictationContext.swift Sources/GoblinCore/Tone.swift \
    Sources/GoblinApp/Insertion/PasteboardTransaction.swift Sources/GoblinApp/Insertion/KeyboardLayout.swift \
    "$check_directory/main.swift" -o "$check_directory/check"
"$check_directory/check"
mkdir "$check_directory/handoff"
cp scripts/checks/paste-handoff.swift "$check_directory/handoff/main.swift"
swiftc -swift-version 6 Sources/GoblinApp/Insertion/PasteboardTransaction.swift \
    "$check_directory/handoff/main.swift" -o "$check_directory/handoff/check"
"$check_directory/handoff/check"
