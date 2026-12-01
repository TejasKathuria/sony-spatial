#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_PATH="$ROOT_DIR/build/Sony Spatial.app"
STAGING_DIR="$ROOT_DIR/build/dmg_staging"
DMG_PATH="$ROOT_DIR/build/Sony-Spatial-1.0.0.dmg"

"$ROOT_DIR/scripts/build_app.sh"

rm -rf "$STAGING_DIR" "$DMG_PATH"
mkdir -p "$STAGING_DIR"

cp -R "$APP_PATH" "$STAGING_DIR/Sony Spatial.app"
ln -s /Applications "$STAGING_DIR/Applications"

hdiutil create \
    -volname "Sony Spatial" \
    -srcfolder "$STAGING_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

rm -rf "$STAGING_DIR"
echo "Created $DMG_PATH"
ls -lh "$DMG_PATH"
