#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/env.sh
Scripts/sparkle.sh >/dev/null
export KITPETCH_LAYOUT_DIR="$PWD/.build/layout"
release=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
build=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" Resources/Info.plist)
export KITPETCH_PREVIEW_VERSION="$release ($build)"
mkdir -p .build/KitPetch.iconset
swift -module-cache-path "$CLANG_MODULE_CACHE_PATH" Scripts/Icon.swift .build/KitPetch.iconset .build/KitPetch.icns
run_swift test "$@"
