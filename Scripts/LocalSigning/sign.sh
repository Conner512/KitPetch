#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
app=$1
box="$PWD/.kitpetch-signing.nosync"
cert="$box/certificate.der"
key="$box/signing.key"
if [[ ! -d "$box" || ! -f "$key" || ! -f "$cert" || -L "$box" || -L "$key" || -L "$cert" ]]; then
    echo "未找到 KitPetch 原有的专用签名身份。请使用最初的本机工程，构建不会退回临时签名。" >&2
    exit 1
fi
[[ $(/usr/bin/stat -f '%u:%Lp' "$box") == "$UID:700" &&
   $(/usr/bin/stat -f '%u:%Lp' "$key") == "$UID:600" ]] || { echo "签名目录或私钥权限不正确。" >&2; exit 1; }
pin=$(/bin/cat Scripts/LocalSigning/signer.sha256)
[[ $(/usr/bin/shasum -a 256 "$cert" | /usr/bin/awk '{print $1}') == "$pin" ]] || { echo "签名证书已改变，停止构建。" >&2; exit 1; }
/usr/bin/openssl x509 -inform DER -in "$cert" -checkend 0 -noout
helper=$(mktemp -d "${TMPDIR:-/tmp}/KitPetch-sign.XXXXXXXX")
trap 'rm -rf "$helper"' EXIT
/usr/bin/xcrun clang -fobjc-arc -Wall -Werror Scripts/LocalSigning/LocalSign.m -framework Security -framework Foundation -o "$helper/KitPetchSign"
/usr/bin/openssl rsa -in "$key" -outform DER | "$helper/KitPetchSign" "$app" "$cert"
