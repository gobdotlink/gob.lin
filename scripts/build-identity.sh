#!/bin/sh
set -eu
# The package plugin also runs for GoblinCore in the Xcode app build.
repository="$1"
destination="$2"
revision=$(git -C "$repository" rev-parse HEAD 2>/dev/null || printf unknown)
case "$revision" in *[!0-9a-f]*|'') revision=unknown ;; esac
dirty=null
if [ "$revision" != unknown ] && changes=$(git --no-optional-locks -C "$repository" status --porcelain --untracked-files=normal); then
    if [ -n "$changes" ]; then dirty=true; else dirty=false; fi
fi
mkdir -p "$destination"
cat > "$destination/GoblinBuildStamp.json" <<STAMP
{
    "revision": "$revision",
    "dirty": $dirty,
    "builtAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
    "id": "$(uuidgen)"
}
STAMP
