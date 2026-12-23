#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
ROOT_DIR="${SCRIPT_DIR:h}"
cd "$ROOT_DIR"

export TMPDIR="${TMPDIR:-/tmp}"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/suo-clang-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/suo-swiftpm-cache}"

CLT_FW="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
CLT_LIB="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"

DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
EXTRA_ARGS=()
if [[ "$DEV_DIR" == "/Library/Developer/CommandLineTools" && -d "$CLT_FW" ]]; then
    EXTRA_ARGS+=(
        --enable-swift-testing --disable-xctest
        -Xswiftc "-F$CLT_FW"
        -Xlinker "-F$CLT_FW"
        -Xlinker -rpath -Xlinker "$CLT_FW"
        -Xlinker -rpath -Xlinker "$CLT_LIB"
    )
fi

swift test --disable-sandbox -Xswiftc -module-cache-path -Xswiftc /tmp/suo-swift-cache "${EXTRA_ARGS[@]}"
