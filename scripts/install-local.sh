#!/bin/zsh
# Build MacIsle and install it to /Applications with stable local code signing.
# Stable signing preserves macOS privacy grants (Accessibility, Automation, Audio Capture) across rebuilds.
# Usage: scripts/install-local.sh [--no-build]
set -euo pipefail
cd "$(dirname "$0")/.."

IDENTITY="MacIsle Local Signing"
if ! security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
  IDENTITY="-"
fi

if [[ "${1:-}" != "--no-build" ]]; then
  xcodebuild -project boringNotch.xcodeproj -scheme boringNotch -configuration Release \
    -derivedDataPath build/dd -disableAutomaticPackageResolution -skipPackageUpdates \
    CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" \
    ENABLE_HARDENED_RUNTIME=NO build 2>&1 | grep -E "error:|BUILD (SUCCEEDED|FAILED)"
fi

APP_SRC="build/dd/Build/Products/Release/MacIsle.app"
APP="/Applications/MacIsle.app"
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
[ -d "$APP_SRC" ] || { echo "build failed"; exit 1; }

if pgrep -x MacIsle >/dev/null; then
  osascript -e 'tell application "MacIsle" to quit' 2>/dev/null || true
  for _ in 1 2 3 4 5 6; do pgrep -x MacIsle >/dev/null || break; sleep 0.3; done
  pgrep -x MacIsle >/dev/null && kill -9 $(pgrep -x MacIsle) 2>/dev/null || true
fi
pkill -9 -f "Boring Notch.app/Contents/MacOS/Boring Notch" 2>/dev/null || true
pkill -f "mediaremote-adapter.pl" 2>/dev/null || true
sleep 0.4

[ -d "/Applications/Boring Notch.app" ] && mv "/Applications/Boring Notch.app" ~/.Trash/"Boring Notch (old MacIsle build) $(date +%s).app"
rm -rf "$APP"
ditto "$APP_SRC" "$APP"

codesign --force --sign "$IDENTITY" --timestamp=none "$APP/Contents/Frameworks/MediaRemoteAdapter.framework/Versions/A"
codesign --force --sign "$IDENTITY" --timestamp=none --entitlements boringNotch/boringNotch.entitlements "$APP"
codesign --verify --deep --strict "$APP"

$LSREG -u "$PWD/$APP_SRC" 2>/dev/null || true
$LSREG -f "$APP"
open "$APP" --args --desk-settings
sleep 1.5
pgrep -fl MacIsle
codesign -d -r- "$APP" 2>&1 | grep -E "designated|Authority" || true
echo "installed $APP (identity: $IDENTITY)"
