#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -n "${SIGN_IDENTITY+x}" ]]; then
    IDENTITY="$SIGN_IDENTITY"
elif security find-identity -v -p codesigning 2>/dev/null | grep -q "Apple Development"; then
    IDENTITY="Apple Development"
else
    IDENTITY="-"
    printf '[build-app] No '\''Apple Development'\'' certificate found; falling back to local ad-hoc signing ('\''-'\'').\n' >&2
fi

PRODUCT="AirCap"
APP_NAME="AirCap.app"
EXECUTABLE_NAME="AirCap"
DISPLAY_NAME="AirCap"
IS_VERIFY=0

if [[ "$#" -gt 1 ]]; then
    printf 'Usage: %s [--verify]\n' "$0" >&2
    exit 2
elif [[ "$#" -eq 1 ]]; then
    if [[ "$1" == "--verify" ]]; then
        PRODUCT="AirCapVerify"
        APP_NAME="AirCapVerify.app"
        EXECUTABLE_NAME="AirCapVerify"
        DISPLAY_NAME="AirCapVerify"
        IS_VERIFY=1
    else
        printf 'Usage: %s [--verify]\n' "$0" >&2
        exit 2
    fi
fi

APP="$ROOT/Build/$APP_NAME"

cd "$ROOT"
swift build -c release --product "$PRODUCT"

mkdir -p "$ROOT/Build"
STAGE="$(mktemp -d "$ROOT/Build/.build-app-stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
STAGE_APP="$STAGE/$APP_NAME"

mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"
cp "$ROOT/.build/release/$PRODUCT" "$STAGE_APP/Contents/MacOS/$EXECUTABLE_NAME"
cp "$ROOT/Resources/Info.plist" "$STAGE_APP/Contents/Info.plist"
if [[ "$IS_VERIFY" -eq 1 ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $EXECUTABLE_NAME" "$STAGE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName $DISPLAY_NAME" "$STAGE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $DISPLAY_NAME" "$STAGE_APP/Contents/Info.plist"
fi
cp "$ROOT/Resources/AppIcons/AppIconDefault.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/Resources/AppIcons/AppIconDark.icns" "$STAGE_APP/Contents/Resources/AppIconDark.icns"
cp "$ROOT/Resources/AppIcons/MenuBarIcon/MenuBarIcon-18.png" "$STAGE_APP/Contents/Resources/MenuBarIcon.png"
cp "$ROOT/Resources/AppIcons/MenuBarIcon/MenuBarIcon-36.png" "$STAGE_APP/Contents/Resources/MenuBarIcon@2x.png"
cp "$ROOT/Resources/AppIcons/MenuBarIcon/MenuBarIcon-54.png" "$STAGE_APP/Contents/Resources/MenuBarIcon@3x.png"

SHADER_SRC="$ROOT/Shaders/AirCapShaders.metal"
if [[ -f "$SHADER_SRC" ]] && xcrun -sdk macosx metal --version >/dev/null 2>&1; then
    xcrun -sdk macosx metal -O2 -c "$SHADER_SRC" -o "$STAGE/AirCapShaders.air"
    xcrun -sdk macosx metallib "$STAGE/AirCapShaders.air" -o "$STAGE_APP/Contents/Resources/AirCapShaders.metallib"
fi

if [[ "$IDENTITY" == "-" ]]; then
    codesign --force --sign - "$STAGE_APP"
else
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$STAGE_APP"
fi
codesign --verify --deep --strict --verbose=2 "$STAGE_APP"

if pgrep -x "$EXECUTABLE_NAME" >/dev/null 2>&1; then
    pkill -x "$EXECUTABLE_NAME" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pgrep -x "$EXECUTABLE_NAME" >/dev/null 2>&1 || break
        sleep 0.2
    done
    if pgrep -x "$EXECUTABLE_NAME" >/dev/null 2>&1; then
        pkill -9 -x "$EXECUTABLE_NAME" 2>/dev/null || true
        sleep 0.1
    fi
fi

rm -rf "$APP"
mv "$STAGE_APP" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
printf '%s\n' "$APP"
