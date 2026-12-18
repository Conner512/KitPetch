#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
source Scripts/env.sh
bin="$PWD/.build/$(uname -m)-apple-macosx/release"
xcrun swiftc -O -parse-as-library -module-cache-path "$CLANG_MODULE_CACHE_PATH" -target "$(uname -m)-apple-macos14.0" \
  -I "$bin/Modules" -F "$bin" -framework Sparkle -Xlinker -rpath -Xlinker "$bin" \
  -Xlinker -filelist -Xlinker "$bin/KitPetch.product/Objects.LinkFileList" \
  -lsqlite3 Scripts/Benchmark/Comparison/main.swift -o .build/ComparisonBench
.build/ComparisonBench
