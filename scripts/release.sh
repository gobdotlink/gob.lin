#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "${1:-}" = --help ]; then
    printf 'Usage: scripts/release.sh <major.minor.patch>\nRun from clean, up-to-date main. Commits the version and pushes main with a release tag; the Release workflow signs, notarizes and publishes it.\n'
    exit 0
fi
if [ "$#" -ne 1 ]; then printf 'Usage: scripts/release.sh <major.minor.patch>\n' >&2; exit 2; fi
version=$1
repository=gobdotlink/gob.lin
fail() { printf 'release: %s\n' "$*" >&2; exit 1; }
command -v python3 >/dev/null || fail 'Python 3 is required for version validation.'
[ -z "$(git status --porcelain)" ] || fail 'Working tree is dirty.'
[ "$(git branch --show-current)" = main ] || fail 'Run from main.'
git fetch origin main --tags
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || fail 'main must match origin/main. Pull or push your changes first.'
if git rev-parse -q --verify "refs/tags/v$version" >/dev/null; then fail 'Release tag already exists.'; fi

# Validate before changing any files. Keep the CLI and app versions in sync.
python3 - "$version" <<'PY'
import pathlib, plistlib, re, sys
version = sys.argv[1]
def parse(value):
    if not re.fullmatch(r'(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)', value):
        sys.exit('release: use a stable major.minor.patch version without a v prefix')
    parts = tuple(map(int, value.split('.')))
    if any(part > 2**63 - 1 for part in parts):
        sys.exit('release: version component is too large')
    return parts
plist = plistlib.loads(pathlib.Path('Resources/Info.plist').read_bytes())
if parse(version) <= parse(plist['CFBundleShortVersionString']):
    sys.exit('release: version must increase')
source = pathlib.Path('Sources/GoblinCore/GoblinMetadata.swift').read_text()
if f'public static let version = "{plist["CFBundleShortVersionString"]}"' not in source:
    sys.exit('release: CLI and app versions differ')
if not str(plist['CFBundleVersion']).isdigit():
    sys.exit('release: invalid bundle build number')
PY

temporary=$(mktemp -d)
cp Resources/Info.plist "$temporary/Info.plist"
cp Sources/GoblinCore/GoblinMetadata.swift "$temporary/GoblinMetadata.swift"
committed=false
cleanup() {
    if ! "$committed"; then
        git restore --staged -- Resources/Info.plist Sources/GoblinCore/GoblinMetadata.swift
        cp "$temporary/Info.plist" Resources/Info.plist
        cp "$temporary/GoblinMetadata.swift" Sources/GoblinCore/GoblinMetadata.swift
    fi
    rm -rf "$temporary"
}
trap cleanup EXIT
python3 - "$version" <<'PY'
import pathlib, plistlib, re, sys
path = pathlib.Path('Resources/Info.plist')
plist = plistlib.loads(path.read_bytes())
plist['CFBundleShortVersionString'] = sys.argv[1]
plist['CFBundleVersion'] = str(int(plist['CFBundleVersion']) + 1)
path.write_bytes(plistlib.dumps(plist, sort_keys=False))
path = pathlib.Path('Sources/GoblinCore/GoblinMetadata.swift')
path.write_text(re.sub(r'public static let version = "[^"]+"',
                       f'public static let version = "{sys.argv[1]}"', path.read_text()))
PY

# Validate before committing/publishing. A failure restores the version files.
swift build --build-tests --disable-index-store
GOBLIN_PREBUILT=1 scripts/smoke.sh
# One at a time, as on GitHub: many tests reading audio at once can leave no thread for any of them to finish on.
swift test --skip-build --no-parallel
GOBLIN_PREBUILT=1 scripts/check-updates.sh
python3 scripts/check-repository.py
git add Resources/Info.plist Sources/GoblinCore/GoblinMetadata.swift
git commit -m "Release v$version"
committed=true
git tag -a "v$version" -m "Release v$version"
git push --atomic origin main "v$version"
printf 'Pushed v%s. The Release workflow signs, notarizes and publishes it:\nhttps://github.com/%s/actions/workflows/release.yml\n' "$version" "$repository"
