#!/bin/bash
# Fetch the official SwiftPM archive (including the release tools and LICENSE).
set -euo pipefail
cd "$(dirname "$0")/.."
version=2.11.0
digest=f5328479d1cc4474e22ee872b4bba05f1db736490aedf9edfa50cf07f98a6c15
root="$PWD/.build/sparkle"
archive="$root/$version.zip"
mkdir -p "$root"
work=$(mktemp -d "$root/extract.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
verify() { [[ "$(shasum -a 256 "$1" | awk '{print $1}')" == "$digest" ]]; }
if [[ ! -f "$archive" ]] || ! verify "$archive"; then
    curl -fLsS --proto '=https' --proto-redir '=https' --retry 2 --max-time 180 \
        "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-for-Swift-Package-Manager.zip" -o "$work/sdk.zip"
    verify "$work/sdk.zip" || { echo "Sparkle SHA-256 mismatch" >&2; exit 1; }
    mv "$work/sdk.zip" "$archive"
fi
if [[ ! -f "$root/$version/.ready" ]]; then
    ditto -xk "$archive" "$work/sdk"
    test -x "$work/sdk/bin/sign_update"
    test -f "$work/sdk/Sparkle.xcframework/Info.plist"
    touch "$work/sdk/.ready"
    mv "$work/sdk" "$root/$version"
fi
echo "$root/$version"
