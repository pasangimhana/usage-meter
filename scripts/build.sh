#!/bin/bash
# Build "Usage Meter.app". Pass --install to copy it to ~/Applications and (re)launch it.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
APP="build/Usage Meter.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/UsageMeter "$APP/Contents/MacOS/UsageMeter"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp -R Resources/Fonts Resources/menubarTemplate.png Resources/menubarTemplate@2x.png "$APP/Contents/Resources/"

# AppIcon.icns from the generated 1024 px icon (scripts/make-icon.mjs).
ICONSET=$(mktemp -d)/AppIcon.iconset
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s Resources/AppIcon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) Resources/AppIcon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET")"

codesign --force --sign - "$APP" 2>/dev/null
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x UsageMeter 2>/dev/null || true
  mkdir -p ~/Applications
  rm -rf "$HOME/Applications/Usage Meter.app"
  cp -R "$APP" ~/Applications/
  open "$HOME/Applications/Usage Meter.app"
  echo "Installed and launched ~/Applications/Usage Meter.app"
fi
