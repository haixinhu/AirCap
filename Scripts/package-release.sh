#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SKIP_VERIFY=0
if [[ "${1:-}" == "--skip-verify" ]]; then
    SKIP_VERIFY=1
fi

if [[ "$SKIP_VERIFY" -eq 0 ]]; then
    Scripts/lint-ui-invariants.sh
    Scripts/test.sh
fi

Scripts/build-app.sh
APP="$ROOT/Build/AirCap.app"
codesign --verify --deep --strict --verbose=2 "$APP"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$ROOT/Resources/Info.plist")
DMG="$ROOT/Build/AirCap-${VERSION}-arm64.dmg"
SHA_FILE="${DMG}.sha256"

STAGE=$(mktemp -d "$ROOT/Build/.dmg-stage.XXXXXX")
cleanup() {
    rm -rf "$STAGE"
}
trap cleanup EXIT

cp -R "$APP" "$STAGE/AirCap.app"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG" "$SHA_FILE"
hdiutil create -volname "AirCap" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
shasum -a 256 "$DMG" > "$SHA_FILE"

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
    shasum -a 256 "$DMG" > "$SHA_FILE"
fi

printf 'Packaged release DMG: %s\n' "$DMG"
cat "$SHA_FILE"
