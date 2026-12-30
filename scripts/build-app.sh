#!/bin/bash
# Build + assemble the macOS menu-bar app bundle. Dev/local only (ad-hoc signed).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

swift build -c release
APP="$ROOT/dist/MaClash.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchDaemons"
cp .build/release/MaClash "$APP/Contents/MacOS/MaClash"
cp .build/release/MaClashHelper "$APP/Contents/MacOS/MaClashHelper"
cp Resources/MaClash-Info.plist "$APP/Contents/Info.plist"
cp Resources/MaClash.icns Resources/MenuLogo.png "$APP/Contents/Resources/"
cp Resources/com.maclash.app.helper.plist "$APP/Contents/Library/LaunchDaemons/com.maclash.app.helper.plist"
if [ -x /Applications/FlClash.app/Contents/MacOS/FlClashCore ]; then
  cp /Applications/FlClash.app/Contents/MacOS/FlClashCore "$APP/Contents/MacOS/FlClashCore"
fi
if [ -f "$APP/Contents/MacOS/FlClashCore" ]; then
  shasum -a 256 "$APP/Contents/MacOS/FlClashCore" | awk '{print $1}' > "$APP/Contents/Resources/FlClashCore.sha256"
fi
chmod 755 "$APP/Contents/MacOS/MaClash" "$APP/Contents/MacOS/MaClashHelper" "$APP/Contents/MacOS/FlClashCore" 2>/dev/null || true
codesign --force --sign - --identifier com.maclash.app "$APP/Contents/MacOS/MaClash" 2>/dev/null || true
codesign --force --sign - --identifier com.maclash.app.helper "$APP/Contents/MacOS/MaClashHelper" 2>/dev/null || true
codesign --force --sign - --identifier com.maclash.app "$APP" 2>/dev/null || true
echo "built $APP"
