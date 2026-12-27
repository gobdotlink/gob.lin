#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# The programs that transcribe recordings. scripts/build.sh puts them into the app from .build.
scripts/build-transcriber.sh

# Build the Swift package executable. Per-file -O lets Swift schedule optimized batches
# concurrently and start dependent modules before the previous one finishes code generation.
derived=.build/release-xcode
xcodebuild -quiet -project Goblin.xcodeproj -scheme GoblinApp -configuration Release \
    -destination generic/platform=macOS ARCHS=arm64 -derivedDataPath "$derived" \
    -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO \
    SWIFT_COMPILATION_MODE=singlefile SWIFT_OPTIMIZATION_LEVEL=-O CLANG_ENABLE_CODE_COVERAGE=NO \
    STRIP_INSTALLED_PRODUCT=NO LD_RUNPATH_SEARCH_PATHS=@loader_path build >&2
printf '%s\n' "$derived/Build/Products/Release"
