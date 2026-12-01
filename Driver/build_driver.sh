#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"
BUNDLE_DIR="$BUILD_DIR/DolbyEnablerAudio.driver"

rm -rf "$BUNDLE_DIR"
mkdir -p "$BUNDLE_DIR/Contents/MacOS"

clang -O2 -Wall -Wextra -Werror \
    -arch arm64 -arch x86_64 \
    -mmacosx-version-min=13.0 \
    -bundle \
    -framework CoreAudio \
    -framework CoreFoundation \
    "$SCRIPT_DIR/DolbyEnablerDriver.c" \
    -o "$BUNDLE_DIR/Contents/MacOS/DolbyEnablerAudio"

cp "$SCRIPT_DIR/Info.plist" "$BUNDLE_DIR/Contents/Info.plist"
codesign --force --deep --sign - "$BUNDLE_DIR"

echo "Built $BUNDLE_DIR"
