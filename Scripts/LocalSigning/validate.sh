#!/bin/bash
set -euo pipefail
app=$1
base="$(cd "$(dirname "$0")/../.." && pwd -P)"
cert="$base/.kitpetch-signing.nosync/certificate.der"
tools="$base/Scripts/LocalSigning"
if [[ -n "${KITPETCH_SIGN_IDENTITY:-}" ]]; then
    /usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
    [[ "$(/usr/bin/codesign -dr - "$app" 2>&1)" != *"cdhash H"* ]] || exit 1
    exit 0
fi

[[ $(/usr/bin/shasum -a 256 "$cert" | /usr/bin/awk '{print $1}') == "$(cat "$tools/signer.sha256")" ]] ||
    { echo '无法匹配 KitPetch 原签名证书。' >&2; exit 1; }
python3 "$tools/verify.py" "$app" "$cert"
if output=$(/usr/bin/codesign --verify --strict --deep --verbose=2 "$app" 2>&1); then
    echo "$output"
else
    echo "$output" >&2
    # Only permit explicitly requested local offline builds with verified CMS,
    # code and resources when the host cannot validate Apple binaries either.
    if [[ "${KITPETCH_OFFLINE_BUILD:-0}" != 1 || "$output" != *CSSMERR_TP_NOT_TRUSTED* ]]; then exit 1; fi
    reference=$(/usr/bin/codesign --verify --strict /usr/bin/true 2>&1 || true)
    [[ "$reference" == *CSSMERR_TP_NOT_TRUSTED* ]] || exit 1
    echo '仅离线签名完整性校验通过。当前环境无法核验系统信任，未完成 Gatekeeper 或权限验证。' >&2
fi
