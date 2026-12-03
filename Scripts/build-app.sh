#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/Build/AirCap.app"
IDENTITY="${SIGN_IDENTITY:-Apple Development}"

cd "$ROOT"
swift build -c release
mkdir -p "$APP/Contents/MacOS"
cp "$ROOT/.build/release/AirCap" "$APP/Contents/MacOS/AirCap"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
codesign --verify --verbose=2 "$APP"
printf '%s\n' "$APP"
