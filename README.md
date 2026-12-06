# AirCap · 轻截

Zero-dependency native macOS 27 (Swift 6.4 / SwiftPM / Liquid Glass) screenshot, annotation, pinned window, and offline OCR/translation app.

## Build, Verify & Package

```bash
Scripts/test.sh
Scripts/build-app.sh
Scripts/verify-all.sh
Scripts/package-release.sh
```

To notarize and staple the release DMG:

```bash
NOTARY_PROFILE=<keychain-profile> Scripts/package-release.sh
```
