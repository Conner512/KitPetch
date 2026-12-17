#!/bin/bash
# Opt-in creation only. Never replace a previous local signing key.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
box="$PWD/.kitpetch-signing.nosync"
if [[ -e "$box" || -L "$box" || -e Scripts/LocalSigning/signer.sha256 ]]; then
    echo "已有签名身份或指纹。请复用原工程的专用私钥，不会覆盖或重新生成。" >&2
    exit 1
fi
if [[ "$(/usr/bin/id -u)" == 0 ]]; then echo "请以本机普通用户运行。" >&2; exit 1; fi
mkdir -m 700 "$box"
# Do not generate the private material in a managed cloud folder.
export CLANG_MODULE_CACHE_PATH="$PWD/.build/cache/clang"
/usr/bin/xcrun swift -module-cache-path "$CLANG_MODULE_CACHE_PATH" - "$box" <<'SWIFT'
import Foundation
var folder = URL(fileURLWithPath: CommandLine.arguments.last!, isDirectory: true)
guard !FileManager.default.isUbiquitousItem(at: folder) else {
    fatalError("签名目录处于云同步范围，已停止。")
}
var properties = URLResourceValues()
properties.isExcludedFromBackup = true
try folder.setResourceValues(properties)
SWIFT
cat > "$box/settings.cnf" <<'EOF'
[req]
prompt = no
distinguished_name = dn
x509_extensions = signing
[dn]
CN = KitPetch Local Code Signing
[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF
/usr/bin/openssl req -new -x509 -config "$box/settings.cnf" -sha256 -newkey rsa:3072 -nodes -days 3650 \
    -keyout "$box/signing.key" -outform DER -out "$box/certificate.der"
rm "$box/settings.cnf"
chmod 600 "$box/signing.key" "$box/certificate.der"
/usr/bin/shasum -a 256 "$box/certificate.der" | /usr/bin/awk '{print $1}' > Scripts/LocalSigning/signer.sha256
echo "专用身份已创建。请保留本机签名目录，不要分享、提交或同步它。"
