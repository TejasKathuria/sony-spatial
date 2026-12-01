#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/build/Sony Spatial.app"

echo "1. Building CoreAudio 7.1.4 virtual driver..."
"$ROOT_DIR/Driver/build_driver.sh"

echo "2. Building Sony Spatial app..."
cd "$ROOT_DIR"
export CLANG_MODULE_CACHE_PATH="/tmp/dolbyenabler-clang-cache"
export SWIFT_MODULECACHE_PATH="/tmp/dolbyenabler-swift-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$SWIFT_MODULECACHE_PATH"
swift build -c release --disable-sandbox -Xswiftc -module-cache-path -Xswiftc "$SWIFT_MODULECACHE_PATH"

BIN_PATH="$(swift build -c release --disable-sandbox --show-bin-path)/DolbyEnabler"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/DolbyEnabler"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
if [ -f "$ROOT_DIR/Resources/AppIcon.icns" ]; then
    cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi
cp -R "$ROOT_DIR/Driver/build/DolbyEnablerAudio.driver" "$APP_DIR/Contents/Resources/DolbyEnablerAudio.driver"

codesign --force --deep --sign - "$APP_DIR"

echo "Built $APP_DIR"
