#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/env.sh
sdk=$(Scripts/sparkle.sh)
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
target="$PWD/dist/$version"
mkdir -p "$target" .build/KitPetch.iconset
run_swift build -c release -debug-info-format none --build-system native
bin=$(run_swift build -c release -debug-info-format none --build-system native --show-bin-path)
# Build outside file-provider folders, which add FinderInfo before signing.
stage=$(mktemp -d "${TMPDIR:-/tmp}/KitPetch-build.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/KitPetch.app"
mkdir -p "$app/Contents/"{MacOS,Resources,Frameworks}
cp -RX "$sdk/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$app/Contents/Frameworks/"
cp -RX "$bin/KitPetch_KitPetch.bundle" "$app/Contents/Resources/"
install -m 644 LICENSE "$app/Contents/Resources/KitPetch-LICENSE.txt"
install -m 644 "$sdk/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
install -m 755 "$bin/KitPetch" "$app/Contents/MacOS/KitPetch"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
swift -module-cache-path "$CLANG_MODULE_CACHE_PATH" Scripts/Icon.swift .build/KitPetch.iconset "$app/Contents/Resources/KitPetch.icns"
if [[ -n "${KITPETCH_SIGN_IDENTITY:-}" ]]; then
    [[ "$KITPETCH_SIGN_IDENTITY" != "-" ]] || { echo "不能使用临时签名打包。" >&2; exit 1; }
    /usr/bin/codesign --force --sign "$KITPETCH_SIGN_IDENTITY" --timestamp=none "$app"
else
    # Swift's arm64 linker reserves a temporary signature slot. Let the
    # local signer allocate a clean one in our freshly built staging copy.
    /usr/bin/codesign --remove-signature "$app/Contents/MacOS/KitPetch"
    Scripts/LocalSigning/sign.sh "$app"
fi
Scripts/LocalSigning/validate.sh "$app"
if [[ "${1:-}" == "--dmg" ]]; then
    Scripts/make-dmg.sh "$app" "$PWD/dist/KitPetch-$version.dmg"
fi

if [[ -d "$target/KitPetch.app" ]]; then
    mv "$target/KitPetch.app" "$stage/Previous.app"
fi
cp -RX "$app" "$target/KitPetch.app"
# Avoid extra Finder metadata on the outer directory from file providers.
mkdir "$stage/readback"
cp -RX "$target/KitPetch.app" "$stage/readback/KitPetch.app"
Scripts/LocalSigning/validate.sh "$stage/readback/KitPetch.app"
echo "$target/KitPetch.app"
