#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/Build/AirCap.app"
IDENTITY="${SIGN_IDENTITY:-Apple Development}"
PRODUCT="AirCap"
if [[ "${1:-}" == "--verify" ]]; then
    PRODUCT="AirCapVerify"
fi

cd "$ROOT"
swift build -c release --product "$PRODUCT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/.build/release/$PRODUCT" "$APP/Contents/MacOS/AirCap"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcons/AppIconDefault.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/Resources/AppIcons/AppIconDark.icns" "$APP/Contents/Resources/AppIconDark.icns"
cp "$ROOT/Resources/AppIcons/MenuBarIcon/MenuBarIcon-18.png" "$APP/Contents/Resources/MenuBarIcon.png"
cp "$ROOT/Resources/AppIcons/MenuBarIcon/MenuBarIcon-36.png" "$APP/Contents/Resources/MenuBarIcon@2x.png"
cp "$ROOT/Resources/AppIcons/MenuBarIcon/MenuBarIcon-54.png" "$APP/Contents/Resources/MenuBarIcon@3x.png"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
codesign --verify --verbose=2 "$APP"
printf '%s\n' "$APP"
