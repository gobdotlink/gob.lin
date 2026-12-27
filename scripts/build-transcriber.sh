#!/bin/bash
# Builds the two programs that transcribe recordings with Cohere Transcribe, each on top of a speech engine at a pinned
# version: Helpers/TranscriberNano into .build/transcriber-nano, and Helpers/Transcriber into .build/transcriber, whose
# compiler is downloaded, checked and deleted again. Nothing is installed. Does nothing while the last results are up to date.
set -euo pipefail
cd "$(dirname "$0")/.."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

nano=.build/transcriber-nano
stamp=$(cat scripts/build-transcriber.sh Helpers/TranscriberNano/Package.* Helpers/TranscriberNano/Sources/*/* | shasum -a 256 | cut -d' ' -f1)
if [ "$(cat "$nano/stamp" 2>/dev/null)" != "$stamp" ]; then
    printf 'Building the recordings transcriber for the Nano model\n' >&2
    # Xcode 26 tries to compile the copied Metal 4 sources for macOS 15. The engine compiles them at runtime.
    (cd Helpers/TranscriberNano && xcodebuild -quiet -scheme goblin-transcriber-nano -configuration Release \
        -destination generic/platform=macOS ARCHS=arm64 -derivedDataPath "$work/nano" -onlyUsePackageVersionsFromResolvedFile \
        'EXCLUDED_SOURCE_FILE_NAMES=*.metal' CODE_SIGNING_ALLOWED=NO ENABLE_CODE_COVERAGE=NO COMPILER_INDEX_STORE_ENABLE=NO build) >&2
    products="$work/nano/Build/Products/Release"
    kernels="$products/cohere-metal_CohereMetal.bundle/Contents/Resources"
    mkdir -p "$kernels"
    cp "$work/nano/SourcePackages/checkouts/cohere-metal/Sources/CohereMetal/"{Kernels,Alignment,Compact,Draft}.metal "$kernels/"
    # Check resource lookup in the app layout after removing the build folder.
    try="$work/try.app/Contents"
    mkdir -p "$try/Helpers" "$try/Resources"
    cp Resources/Info.plist "$try/"
    mv "$products/goblin-transcriber-nano" "$try/Helpers/"
    cp -R "$products/cohere-metal_CohereMetal.bundle" "$try/Resources/"
    rm -rf "$work/nano"
    said=$("$try/Helpers/goblin-transcriber-nano" transcribe --model "$work/none" </dev/null 2>/dev/null) && status=0 || status=$?
    if [ "$status" != 1 ] || [[ "$said" != *'"event":"error"'* || "$said" == *Kernels.metal* ]]; then
        printf 'The recordings transcriber for the Nano model does not run: status %s, %s\n' "$status" "$said" >&2
        exit 1
    fi
    rm -rf "$nano"
    mkdir -p "$nano"
    mv "$try/Helpers/goblin-transcriber-nano" "$try/Resources/cohere-metal_CohereMetal.bundle" "$nano/"
    printf '%s\n' "$stamp" > "$nano/stamp"
fi

engine=https://github.com/AidenGeunGeun/Vein.git
engine_commit=d1266a626fa3879c56c73dcfeb9b379786b5c2b6
compiler_version=0.0.24
compiler=https://github.com/anomalyco/blood/releases/download/v$compiler_version/blood-$compiler_version-macos-arm64.tar.gz
compiler_sha256=092cfc0b1a1b47b59e237d0ccf419a0c39ccc57e2f88b348fea947490574fac7

output=.build/transcriber
stamp=$(cat scripts/build-transcriber.sh Helpers/Transcriber/* | shasum -a 256 | cut -d' ' -f1)
if [ "$(cat "$output/stamp" 2>/dev/null)" = "$stamp" ]; then exit 0; fi
if ! xcrun metal --version >/dev/null 2>&1; then
    printf 'The recordings transcriber needs the Metal toolchain: xcodebuild -downloadComponent MetalToolchain\n' >&2
    exit 1
fi

printf 'Building the recordings transcriber\n' >&2
mkdir "$work/compiler" "$work/home"
curl -q --fail --silent --show-error --location --proto-redir =https --retry 3 --output "$work/compiler.tar.gz" "$compiler"
printf '%s  %s\n' "$compiler_sha256" "$work/compiler.tar.gz" | shasum -a 256 --check --quiet >&2
tar -xzf "$work/compiler.tar.gz" -C "$work/compiler"
# A commit's name is a digest of its content, so git checks what it fetches.
git init --quiet "$work/engine"
git -C "$work/engine" fetch --quiet --depth 1 "$engine" "$engine_commit"
git -C "$work/engine" checkout --quiet --detach FETCH_HEAD
[ "$(git -C "$work/engine" rev-parse HEAD)" = "$engine_commit" ]

# The engine stays as it is. Its app is left out, and our program takes that place in the workspace.
cp -R Helpers/Transcriber "$work/engine/goblin_transcriber"
printf 'Workspace { toolchain: "%s", members: ["engine", "goblin_transcriber"] }\n' "$compiler_version" > "$work/engine/workspace.blood"
compile() (
    cd "$work/engine"
    # Offline, with every cache in the temporary folder, and for the oldest chip whatever this Mac has.
    env HOME="$work/home" BLOOD_HOME="$work/home" BLOOD_CACHE_DIR="$work/cache" BLOOD_PKG_CACHE="$work/packages" \
        BLOOD_DAEMON=0 BLOOD_OFFLINE=1 BLOOD_CPU=apple-m1 "$work/compiler/blood" "$@" >&2
)
compile test goblin_transcriber
compile build goblin_transcriber.main -o "$work/goblin-transcriber"
make -C "$work/engine" --silent build/vein.metallib >&2

# Without a model it has to say so in the way that the app reads.
try="$work/try.app/Contents"
mkdir -p "$try/Helpers" "$try/Resources"
cp Resources/Info.plist "$try/"
mv "$work/goblin-transcriber" "$try/Helpers/"
cp "$work/engine/build/vein.metallib" "$try/Resources/goblin-transcriber.metallib"
said=$("$try/Helpers/goblin-transcriber" transcribe --model "$work/none" </dev/null 2>/dev/null) && status=0 || status=$?
if [ "$status" != 1 ] || [[ "$said" != *'"event":"error"'* || "$said" != *'"code":"model"'* ]]; then
    printf 'The recordings transcriber does not run: status %s, %s\n' "$status" "$said" >&2
    exit 1
fi
rm -rf "$output"
mkdir -p "$output"
mv "$try/Helpers/goblin-transcriber" "$try/Resources/goblin-transcriber.metallib" "$output/"
printf '%s\n' "$stamp" > "$output/stamp"
