#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[ -n "${GOBLIN_PREBUILT:-}" ] || swift build --target GoblinCore >/dev/null
binary_directory=$(swift build --show-bin-path)
# Swift Build (the default from Swift 6.4) and the native build system lay their output out differently.
if [ -f "$binary_directory/GoblinCore.o" ]; then
    modules=$binary_directory; objects=("$binary_directory/GoblinCore.o")
else
    modules=$binary_directory/Modules; objects=("$binary_directory"/GoblinCore.build/*.swift.o)
fi
temporary=$(mktemp -d)
trap 'rm -rf "$temporary"' EXIT
swiftc -parse-as-library -swift-version 6 \
    -I "$modules" -I Sources/CSQLite \
    Sources/GoblinApp/RewriteCredentials.swift scripts/checks/rewrite-credentials.swift \
    "${objects[@]}" -o "$temporary/check"
"$temporary/check"
