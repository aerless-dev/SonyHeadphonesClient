#!/bin/bash
# Builds "Headphone Control.app" next to this script. Requires the main project to be built once (build/ dir).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/.."
B="$ROOT/build"
export PATH="$HOME/Dev/.buildenv/bin:$PATH"
cmake --build "$B" --target SonyHeadphonesClient >/dev/null
APP="$HERE/Headphone Control.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
clang++ -std=c++20 -O2 -fobjc-arc -ObjC++ -I "$ROOT/libmdr/include" -I "$ROOT/libmdr-bt/include" -I "$B" \
  "$HERE/main.mm" "$B/libmdr-bt/src/libmdr-bt.a" "$B/libmdr/src/libmdr.a" "$B/_deps/fmt-build/libfmt.a" \
  -framework Cocoa -framework WebKit -framework CoreAudio -framework IOBluetooth -framework CoreBluetooth -framework Foundation \
  -o "$APP/Contents/MacOS/HeadphoneControl"
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
cp "$HERE/ui.html" "$APP/Contents/Resources/ui.html"
if [ -f "$HERE/AppIcon.icns" ]; then cp "$HERE/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"; fi
codesign --force --sign - -r='designated => identifier "ai.aerless.headphonecontrol"' "$APP" >/dev/null 2>&1
echo "Built: $APP"
