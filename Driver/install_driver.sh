#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUNDLE_SRC="$SCRIPT_DIR/build/DolbyEnablerAudio.driver"
BUNDLE_DST="/Library/Audio/Plug-Ins/HAL/DolbyEnablerAudio.driver"

if [ ! -d "$BUNDLE_SRC" ]; then
    "$SCRIPT_DIR/build_driver.sh"
fi

echo "Installing DolbyEnablerAudio.driver to /Library/Audio/Plug-Ins/HAL/..."
sudo rm -rf "$BUNDLE_DST"
sudo cp -R "$BUNDLE_SRC" "$BUNDLE_DST"
sudo chown -R root:wheel "$BUNDLE_DST"
sudo killall -9 coreaudiod || true
echo "Done! 'DolbyEnabler 7.1.4 Spatial' is now available in Audio MIDI Setup."
