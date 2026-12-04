#!/bin/bash
# Makes Resources/AppIcon.icns and docs/logo.png from scripts/make-icon.swift.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

swift "$ROOT/scripts/make-icon.swift" "$WORK/icon.png"

SET="$WORK/AppIcon.iconset"
mkdir -p "$SET"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$WORK/icon.png" --out "$SET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$WORK/icon.png" --out "$SET/icon_${size}x${size}@2x.png" >/dev/null
done

mkdir -p "$ROOT/Resources" "$ROOT/docs"
iconutil -c icns "$SET" -o "$ROOT/Resources/AppIcon.icns"
sips -z 256 256 "$WORK/icon.png" --out "$ROOT/docs/logo.png" >/dev/null
echo "Made Resources/AppIcon.icns and docs/logo.png"
