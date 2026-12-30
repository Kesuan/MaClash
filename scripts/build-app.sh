#!/bin/bash
# Build + assemble the macOS menu-bar app bundle.
# Defaults to ad-hoc ("-") signing for GitHub Releases and local builds;
# set MACLASH_SIGN_IDENTITY to sign with a Developer ID / Apple Development identity.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP="$ROOT/dist/MaClash.app"
SIGN_IDENTITY="${MACLASH_SIGN_IDENTITY:--}"

swift build -c release

# Stop any running instance launched from this dist bundle so it doesn't outlive the replaced app.
if pgrep -f "^$APP/Contents/MacOS/MaClash" >/dev/null 2>&1; then
  pkill -TERM -f "^$APP/Contents/MacOS/MaClash" || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -f "^$APP/Contents/MacOS/MaClash" >/dev/null 2>&1 || break
    sleep 0.2
  done
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/MaClash "$APP/Contents/MacOS/MaClash"
cp .build/release/MaClashHelper "$APP/Contents/MacOS/MaClashHelper"
cp Resources/MaClash-Info.plist "$APP/Contents/Info.plist"
cp Resources/MaClash.icns Resources/MenuLogo.png "$APP/Contents/Resources/"
if [ -x /Applications/FlClash.app/Contents/MacOS/FlClashCore ]; then
  cp /Applications/FlClash.app/Contents/MacOS/FlClashCore "$APP/Contents/MacOS/FlClashCore"
  xattr -d com.apple.quarantine "$APP/Contents/MacOS/FlClashCore" 2>/dev/null || true
fi
chmod 644 "$APP/Contents/Info.plist"
chmod 755 "$APP/Contents/MacOS/MaClash" "$APP/Contents/MacOS/MaClashHelper"
if [ -f "$APP/Contents/MacOS/FlClashCore" ]; then
  chmod 755 "$APP/Contents/MacOS/FlClashCore"
  codesign --force --sign "$SIGN_IDENTITY" --identifier com.maclash.app.core "$APP/Contents/MacOS/FlClashCore"
  shasum -a 256 "$APP/Contents/MacOS/FlClashCore" | awk '{print $1}' > "$APP/Contents/Resources/FlClashCore.sha256"
fi
codesign --force --sign "$SIGN_IDENTITY" --identifier com.maclash.app.helper "$APP/Contents/MacOS/MaClashHelper"
shasum -a 256 "$APP/Contents/MacOS/MaClashHelper" | awk '{print $1}' > "$APP/Contents/Resources/MaClashHelper.sha256"
codesign --force --sign "$SIGN_IDENTITY" --identifier com.maclash.app "$APP/Contents/MacOS/MaClash"
codesign --force --sign "$SIGN_IDENTITY" --identifier com.maclash.app "$APP"
echo "built $APP (identity=$SIGN_IDENTITY)"
