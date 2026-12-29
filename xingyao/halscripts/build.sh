#!/bin/bash
# build.sh — build ./xy-audiocontrol from xy-audiocontrol.swift (swiftc -O,
# system frameworks only). No privileges needed; output lands next to this script.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

swiftc -parse-as-library -O -o xy-audiocontrol xy-audiocontrol.swift \
    -framework CoreAudio -framework Foundation

echo "built: $SCRIPT_DIR/xy-audiocontrol"
lipo -info ./xy-audiocontrol || true
./xy-audiocontrol --help || true
