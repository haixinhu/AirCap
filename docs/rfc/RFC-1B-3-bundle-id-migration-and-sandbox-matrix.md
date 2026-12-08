# RFC-1B-3: Bundle ID Split (`dev` vs `release`), Migration, and App Sandbox Compatibility Matrix

- **Status**: Proposed (Phase 1B)
- **Target Files**: `Resources/Info.plist`, `Scripts/build-app.sh`, `Scripts/package-release.sh`, `Sources/AirCapCore/AppPreferences.swift`

## 1. Problem Statement

`Resources/Info.plist` currently hardcodes `CFBundleIdentifier = com.aircap.app.dev` for every build — including `Scripts/build-app.sh` (dev & `--verify`) and `Scripts/package-release.sh` (release DMG). Shipping a production release with `.dev` causes:

1. **TCC Screen Recording & Preferences Collision**: Local debug/verify runs share the same TCC `kTCCServiceScreenCapture` entry and `UserDefaults.standard` domain (`~/Library/Preferences/com.aircap.app.dev.plist`) as the user's installed release app.
2. **App Sandbox Readiness Unknown**: Current entitlements/build scripts use Hardened Runtime (`codesign --options runtime`) without App Sandbox (`com.apple.security.app-sandbox`), and `AppPreferences.autoSaveDirectoryURL` stores plain filesystem paths rather than security-scoped bookmarks.

## 2. Bundle ID Split & Migration Strategy

### 2.1 Build-Time Bundle ID Injection

Keep `Resources/Info.plist` at `com.aircap.app.dev` as the safe default for local development and `--verify` self-tests, and parameterize `Scripts/build-app.sh`:

| Build Mode | Command | `CFBundleIdentifier` | Notes |
| --- | --- | --- | --- |
| Dev / Verify | `Scripts/build-app.sh` / `--verify` | `com.aircap.app.dev` | Isolated dev TCC & `UserDefaults` |
| Release | `Scripts/build-app.sh --release` (called by `Scripts/package-release.sh`) | `com.aircap.app` | Injected into `$APP/Contents/Info.plist` via `PlistBuddy` before `codesign` |

```bash
# In Scripts/build-app.sh (before codesign):
if [[ "$RELEASE_MODE" -eq 1 ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.aircap.app" "$APP/Contents/Info.plist"
fi
```

### 2.2 TCC & Preferences Migration

1. **Screen Recording TCC**: macOS TCC binds `kTCCServiceScreenCapture` to `(Bundle ID, Code Signing Designated Requirement)`. Users upgrading from `com.aircap.app.dev` to `com.aircap.app` will see a one-time `PermissionOnboardingWindowController` prompt to grant Screen Recording to `com.aircap.app`.
2. **Preferences Migration**: On first launch under `com.aircap.app`, if `UserDefaults.standard` has no `aircap.preferences.migrated` flag and `UserDefaults(suiteName: "com.aircap.app.dev")` contains existing keys (`exportFormat`, `filenameTemplate`, hotkey bindings, etc.), copy them once into `UserDefaults.standard` and set `aircap.preferences.migrated = true`.

## 3. App Sandbox vs Direct Notarized Distribution Compatibility Matrix

| Capability | Current Implementation | Direct Release (Hardened Runtime + Notarization) | Mac App Store / App Sandbox (`com.apple.security.app-sandbox`) | Required Work for Sandbox |
| --- | --- | --- | --- | --- |
| Screen & Window Capture | `ScreenCaptureKit` (`SCShareableContent`, `SCScreenshotManager`, `SCStream`) + `CGPreflightScreenCaptureAccess` | **Supported** | **Supported** | None (macOS TCC handles Screen Recording consent) |
| Global HotKeys | Carbon `RegisterEventHotKey` (`HotKeyManager.swift`) | **Supported** | **Supported** (with caveats) | No extra entitlement needed for `RegisterEventHotKey`; global `CGEventTap` would fail, so keep Carbon `RegisterEventHotKey` |
| Save Panel (`NSSavePanel`) | `ImageOutputService.saveWithPanel` | **Supported** | **Supported** | Add `com.apple.security.files.user-selected.read-write` |
| **Auto-Save Directory** | `AppPreferences.autoSaveDirectoryURL` stores plain path / `URL` (`saveDirectly`) | **Supported** | **BLOCKED without bookmarks** | Must persist `url.bookmarkData(options: .withSecurityScope)` + call `startAccessingSecurityScopedResource()` / `stopAccessingSecurityScopedResource()` + add `com.apple.security.files.bookmarks.app-scope` |
| Pasteboard Write | `NSPasteboard.general` (`ImageOutputService.writeToPasteboard`) | **Supported** | **Supported** | None |
| OCR & Live Text | `Vision` (`VNRecognizeTextRequest`, `ImageAnalyzer`) | **Supported** | **Supported** | None (in-process / system XPC) |
| Offline Translation | Apple `Translation` (`TranslationSession`, `LanguageAvailability`) | **Supported** | **Supported** | None |
| Scroll Disk Staging | `StripDiskStagingBuffer` (`FileManager.default.temporaryDirectory`) | **Supported** | **Supported** | `temporaryDirectory` resolves inside the app's sandbox container (`~/Library/Containers/com.aircap.app/Data/tmp`) |
| Open System Settings | `NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:...")!)` | **Supported** | **Supported** | System URL scheme allowed |

## 4. Phased Rollout Recommendation

1. **Immediate (Next Release)**: Ship Direct Distribution (Notarized DMG via `Scripts/package-release.sh`) with Hardened Runtime + `com.aircap.app` Bundle ID split + one-time `UserDefaults` migration. Zero functional blockers.
2. **Pre-Sandbox Prerequisite**: Upgrade `AppPreferences.autoSaveDirectoryURL` to Security-Scoped Bookmarks (`withSecurityScope`) with graceful fallback if bookmark resolution becomes stale.
3. **Optional App Sandbox Enablement**: Add `Resources/AirCap.entitlements` with `com.apple.security.app-sandbox`, `com.apple.security.files.user-selected.read-write`, and `com.apple.security.files.bookmarks.app-scope`, then validate `saveDirectly` and `NSSavePanel` under sandboxed execution.
