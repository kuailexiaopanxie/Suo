#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
ROOT_DIR="${SCRIPT_DIR:h}"
CONFIG="${1:-release}"
ARCH_MODE="${2:-native}"

cd "$ROOT_DIR"

export TMPDIR="${TMPDIR:-/tmp}"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/suo-clang-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/suo-swiftpm-cache}"

STAGE_APP="/tmp/Suo_build_stage/Suo.app"
APP_DIR="$ROOT_DIR/dist/Suo.app"
rm -rf "/tmp/Suo_build_stage" "$APP_DIR"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources" "$ROOT_DIR/dist"

if [[ "$ARCH_MODE" == "universal" ]]; then
    echo "==> Building Suo ($CONFIG, universal arm64 + x86_64)..."
    swift build --disable-sandbox -c "$CONFIG" --arch arm64 -Xswiftc -module-cache-path -Xswiftc /tmp/suo-swift-cache
    swift build --disable-sandbox -c "$CONFIG" --arch x86_64 -Xswiftc -module-cache-path -Xswiftc /tmp/suo-swift-cache
    ARM_BIN="$(swift build --disable-sandbox -c "$CONFIG" --arch arm64 --show-bin-path)/Suo"
    X86_BIN="$(swift build --disable-sandbox -c "$CONFIG" --arch x86_64 --show-bin-path)/Suo"
    lipo -create "$ARM_BIN" "$X86_BIN" -output "$STAGE_APP/Contents/MacOS/Suo"
    lipo -info "$STAGE_APP/Contents/MacOS/Suo"
elif [[ "$ARCH_MODE" == "arm64" ]]; then
    echo "==> Building Suo ($CONFIG, arm64)..."
    swift build --disable-sandbox -c "$CONFIG" --arch arm64 -Xswiftc -module-cache-path -Xswiftc /tmp/suo-swift-cache
    ARM_BIN="$(swift build --disable-sandbox -c "$CONFIG" --arch arm64 --show-bin-path)/Suo"
    cp "$ARM_BIN" "$STAGE_APP/Contents/MacOS/Suo"
    lipo -info "$STAGE_APP/Contents/MacOS/Suo"
else
    echo "==> Building Suo ($CONFIG, native)..."
    swift build --disable-sandbox -c "$CONFIG" -Xswiftc -module-cache-path -Xswiftc /tmp/suo-swift-cache
    BIN_PATH="$(swift build --disable-sandbox -c "$CONFIG" --show-bin-path)/Suo"
    cp "$BIN_PATH" "$STAGE_APP/Contents/MacOS/Suo"
fi

chmod +x "$STAGE_APP/Contents/MacOS/Suo"
cp "$ROOT_DIR/Resources/Info.plist" "$STAGE_APP/Contents/Info.plist"
printf "APPL????" > "$STAGE_APP/Contents/PkgInfo"

swiftc -module-cache-path /tmp/suo-swift-cache "$ROOT_DIR/scripts/generate_icon.swift" -o "$ROOT_DIR/.build/generate_icon"
"$ROOT_DIR/.build/generate_icon" \
    "$ROOT_DIR/Resources/MacIconSource.jpg" \
    "$STAGE_APP/Contents/Resources/AppIcon.icns" \
    "$ROOT_DIR/iOSCompanion/Resources/iOSIconSource.jpg" \
    "$ROOT_DIR/iOSCompanion/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
echo "==> Generated macOS AppIcon.icns & iOS AppIcon-1024.png from brand icons"

SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
echo "==> Signing $STAGE_APP (identity: $SIGN_IDENTITY)..."
codesign --force --deep --entitlements "$ROOT_DIR/Resources/Suo.entitlements" --sign "$SIGN_IDENTITY" "$STAGE_APP"
codesign --verify --deep --strict "$STAGE_APP"

/usr/bin/ditto --noextattr --norsrc "$STAGE_APP" "$APP_DIR"
rm -rf "/tmp/Suo_build_stage"

echo "==> Built & verified successfully: $APP_DIR"
