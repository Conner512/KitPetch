#!/bin/bash
# Build a verified, read-only UDZO image without mounting a disk or installing the app.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
unset CDPATH

if [[ $# -ne 2 || "$1" != *.app || "$2" != *.dmg ]]; then
    echo "用法：$0 APP_PATH.app DMG_PATH.dmg" >&2
    exit 64
fi

app=$(cd -P -- "$1" && pwd -P)
if [[ ! -f "$app/Contents/Info.plist" || ! -x "$app/Contents/MacOS/KitPetch" ]]; then
    echo "请先构建完整的 KitPetch.app。" >&2
    exit 66
fi
plutil -lint -s "$app/Contents/Info.plist"
output=$2
[[ $output == /* ]] || output="$PWD/$output"
folder=$(dirname "$output")
# Reject nested output even if its parent directory has not been created yet.
ancestor=$folder
while [[ ! -e $ancestor ]]; do ancestor=$(dirname "$ancestor"); done
ancestor=$(cd -P "$ancestor" && pwd -P)
if [[ "$ancestor/" == "$app/"* ]]; then
    echo "DMG 不能写入应用包内。" >&2
    exit 64
fi
mkdir -p "$folder"
folder=$(cd "$folder" && pwd -P)
output="$folder/$(basename "$output")"
preview="${output%.dmg}-Preview.png"
if [[ "$folder/" == "$app/"* || -d "$output" || -L "$output" || -d "$preview" || -L "$preview" ]]; then
    echo "请选择应用包以外的普通 DMG 文件路径。" >&2
    exit 64
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/kitpetch-dmg.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
[[ "$version" =~ ^[0-9]+([.][0-9]+){1,3}$ && ${#version} -le 18 ]] || exit 65
volume="KitPetch $version"
stage="$work/$volume"
mkdir "$stage"
cp -RX "$app" "$stage/KitPetch.app"
"$(dirname "$0")/LocalSigning/validate.sh" "$stage/KitPetch.app"
ln -s /Applications "$stage/Applications"
layout="$(dirname "$0")/DMG/Layout.py"
python3 -B "$layout" prepare "$stage" "$work/Installer.png"

# hdiutil create -srcfolder needs Disk Arbitration on some macOS versions.
# makehybrid builds HFS+ from the staging tree directly. The conversion adds
# compression and checksums. Only replace an earlier build after verification.
hdiutil makehybrid -quiet -hfs -hfs-volume-name "$volume" -hfs-openfolder "$stage" \
    -o "$work/raw.dmg" "$stage"
python3 -B "$layout" apply "$stage" "$work/raw.dmg"
hdiutil convert -quiet -format UDZO -o "$work/KitPetch.dmg" "$work/raw.dmg"
hdiutil verify "$work/KitPetch.dmg"
mv -f "$work/Installer.png" "$preview"
mv -f "$work/KitPetch.dmg" "$output"
printf '已生成 %s\n' "$output"
