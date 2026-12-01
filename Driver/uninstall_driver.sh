#!/bin/bash
set -euo pipefail

BUNDLE_DST="/Library/Audio/Plug-Ins/HAL/DolbyEnablerAudio.driver"
if [ -d "$BUNDLE_DST" ]; then
    sudo rm -rf "$BUNDLE_DST"
    sudo killall -9 coreaudiod || true
    echo "Removed DolbyEnablerAudio.driver and restarted coreaudiod."
else
    echo "DolbyEnablerAudio.driver is not installed."
fi
