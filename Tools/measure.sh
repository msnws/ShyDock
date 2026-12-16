#!/bin/zsh
# Measures how fast ShyDock reacts: runs build/ShyDock.app with debug logging,
# moves a test window onto and off the Dock, and prints hide/show latencies.
# Your Dock will slide in and out while this runs.
#   Tools/measure.sh [trials] [path/to/ShyDock binary]
set -euo pipefail
cd "${0:A:h}/.."

TRIALS=${1:-3}
BIN=${2:-build/ShyDock.app/Contents/MacOS/ShyDock}
OUT=build/measure
mkdir -p "$OUT"

swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" -sdk "$(xcrun --show-sdk-path)" \
  Tools/testwindow.swift -o build/testwindow

# Skip the first-run Accessibility prompt while testing, and undo that afterwards.
ASKED_SET=0
if ! defaults read dev.shydock.ShyDock askedForAccessibility >/dev/null 2>&1; then
  defaults write dev.shydock.ShyDock askedForAccessibility -bool true
  ASKED_SET=1
fi

SHYDOCK_DEBUG=1 "$BIN" > "$OUT/shydock.log" 2>&1 &
SD=$!
cleanup() {
  kill -TERM $SD 2>/dev/null || true
  sleep 1
  (( ASKED_SET )) && defaults delete dev.shydock.ShyDock askedForAccessibility 2>/dev/null || true
}
trap cleanup EXIT

sleep 2
build/testwindow "$TRIALS" > "$OUT/testwindow.log"
sleep 0.5
cleanup
trap - EXIT
python3 -I Tools/latency.py "$OUT/testwindow.log" "$OUT/shydock.log"
