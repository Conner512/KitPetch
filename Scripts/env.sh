#!/bin/bash
export CLANG_MODULE_CACHE_PATH="$PWD/.build/cache/clang"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/cache/swift"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$SWIFTPM_MODULECACHE_OVERRIDE"
run_swift() {
    local cmd="$1"
    shift
    swift "$cmd" --cache-path "$PWD/.build/cache/pm" --config-path "$PWD/.build/config" --security-path "$PWD/.build/security" --disable-sandbox "$@"
}
