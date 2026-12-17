import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import AirCapCore

private struct Track4Wave3SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(nextUInt64() % span)
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[nextInt(in: 0...(items.count - 1))]
    }
}

extension UIInvariantTests {
    @Suite(.serialized)
    @MainActor
    struct Wave3Track4IntegrationTests {
    private func makeTestImage(width: Int = 320, height: Int = 200) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.85, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    // W3-T4-0: CaptureStore wires onHotKeyRecordingChanged (suspend/resume) and hotKeyConflictProbe (no false self-conflict)
    @Test
    func captureStoreWiresHotKeySuspensionAndConflictProbeWithoutSelfConflict() throws {
        let suiteName = "com.aircap.tests.track4hotkey.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        let store = CaptureStore(preferences: prefs)
        defer { prefs.setHotKeyRecordingActive(false) }

        #expect(prefs.onHotKeyRecordingChanged != nil)
        #expect(prefs.hotKeyConflictProbe != nil)

        // Use an uncommon binding on .captureWindow so system registration succeeds deterministically
        let customBinding = HotKeyBinding(
            keyCode: UInt32(kVK_F11),
            carbonModifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey)
        )
        let setupErr = prefs.setHotKey(customBinding, for: .captureWindow)
        if setupErr == nil {
            store.registerHotKeys()
            if store.registeredHotKeyBindingForTesting(.captureWindow) != nil {
                // Re-saving the exact same binding to .captureWindow while not suspended must NOT self-conflict
                #expect(prefs.setHotKey(customBinding, for: .captureWindow) == nil)
            }
        }

        // Recording active suspends all registered hotkeys; ending recording resumes them
        prefs.setHotKeyRecordingActive(true)
        #expect(store.isHotKeysSuspendedForTesting)
        #expect(store.registeredHotKeyBindingForTesting(.captureArea) == nil)
        #expect(store.registeredHotKeyBindingForTesting(.captureWindow) == nil)

        // While suspended, an external HotKeyManager claiming a binding causes conflict probe rejection
        let external = HotKeyManager()
        defer { external.unregisterAll() }
        let extBinding = HotKeyBinding(
            keyCode: UInt32(kVK_F12),
            carbonModifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey)
        )
        if external.register(action: .captureFullScreen, keyCode: extBinding.keyCode, modifiers: extBinding.carbonModifiers, handler: {}) == noErr {
            let previous = prefs.hotKeys[.captureFullScreen]
            let err = prefs.setHotKey(extBinding, for: .captureFullScreen)
            #expect(err != nil)
            #expect(prefs.hotKeys[.captureFullScreen] == previous)
        }

        prefs.setHotKeyRecordingActive(false)
        #expect(!store.isHotKeysSuspendedForTesting)
    }

    // W3-T4-1: Inline floating panel ⌘C copies and yields on text input or LiveText selection
    @Test
    func inlineFloatingPanelCommandCCopiesAndYieldsOnTextInputOrLiveTextSelection() throws {
        let img = try makeTestImage()
        let controller = CaptureSessionController()
        let inline = controller.makeInlineEditorViewForTesting(image: img, scale: 1)
        defer { inline.view.teardownForDealloc() }

        var copiedOutcomes = 0
        inline.view.onCompleteOutcome = { outcome in
            if case .copy = outcome {
                copiedOutcomes += 1
            }
        }

        let cmdCEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_C)
        ))

        // 1. Default inline state: ⌘C triggers .copy
        #expect(!inline.editor.shouldYieldCopyShortcut)
        #expect(inline.view.handleKeyboardShortcut(event: cmdCEvent))
        #expect(copiedOutcomes == 1)

        // 2. Non-empty LiveText selection yields ⌘C
        inline.editor.liveTextSelectedText = "Copied Live Text"
        #expect(inline.editor.shouldYieldCopyShortcut)
        #expect(!inline.view.handleKeyboardShortcut(event: cmdCEvent))
        #expect(copiedOutcomes == 1)
        inline.editor.liveTextSelectedText = ""

        // 3. Editing hex field yields ⌘C
        inline.editor.isEditingHexField = true
        #expect(inline.editor.shouldYieldCopyShortcut)
        #expect(!inline.view.handleKeyboardShortcut(event: cmdCEvent))
        #expect(copiedOutcomes == 1)
        inline.editor.isEditingHexField = false

        // 4. Editing inline text annotation yields ⌘C
        inline.editor.isEditingInlineText = true
        #expect(inline.editor.shouldYieldCopyShortcut)
        #expect(!inline.view.handleKeyboardShortcut(event: cmdCEvent))
        #expect(copiedOutcomes == 1)
        inline.editor.isEditingInlineText = false

        // 5. Seeded truth-table check across modifier & yield states
        var rng = Track4Wave3SplitMix64(seed: 0x3401_0001)
        let modOptions: [NSEvent.ModifierFlags] = [
            [.command],
            [.command, .shift],
            [.command, .option],
            [.command, .control],
            []
        ]
        for _ in 0..<80 {
            let mods = rng.pick(modOptions)
            let isLiveTextSel = rng.nextBool()
            let isHex = rng.nextBool()
            let isInline = rng.nextBool()
            inline.editor.liveTextSelectedText = isLiveTextSel ? "sel" : ""
            inline.editor.isEditingHexField = isHex
            inline.editor.isEditingInlineText = isInline

            let ev = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "c",
                charactersIgnoringModifiers: "c",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_C)
            ))

            let baseMods = mods.intersection([.command, .control, .option])
            let shouldYield = isLiveTextSel || isHex || isInline
            let expectedHandled = (baseMods == .command) && !shouldYield
            let beforeCount = copiedOutcomes
            let handled = inline.view.handleKeyboardShortcut(event: ev)
            #expect(handled == expectedHandled)
            #expect(copiedOutcomes == beforeCount + (expectedHandled ? 1 : 0))
        }
    }

    // W3-T4-3 Property: 200-trial SplitMix64 multi-display validIntersection never leaks CGRect.null / +Infinity
    @Test
    func property_multiDisplayValidIntersectionRejectsDisjointNullAndReturnsFiniteOverlaps() {
        var rng = Track4Wave3SplitMix64(seed: 0x3403_0003)

        for _ in 0..<200 {
            let primaryBounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
            let secondaryBounds = rng.nextBool()
                ? CGRect(x: -1920, y: 0, width: 1920, height: 1080)
                : CGRect(x: 1440, y: -120, width: 2560, height: 1440)
            let displays = [primaryBounds, secondaryBounds]

            let windowRect: CGRect? = switch rng.nextInt(in: 0...4) {
            case 0:
                nil
            case 1:
                // Strictly on secondary display
                CGRect(
                    x: secondaryBounds.minX + 100,
                    y: secondaryBounds.minY + 100,
                    width: 420,
                    height: 300
                )
            case 2:
                // Strictly on primary display
                CGRect(
                    x: rng.nextDouble(in: 50...800),
                    y: rng.nextDouble(in: 50...500),
                    width: rng.nextDouble(in: 80...400),
                    height: rng.nextDouble(in: 60...300)
                )
            case 3:
                // Spanning across both displays
                CGRect(
                    x: secondaryBounds.minX >= 0 ? 1200 : -200,
                    y: 120,
                    width: 500,
                    height: 320
                )
            default:
                // Completely off all displays
                CGRect(x: 9000, y: 9000, width: 300, height: 200)
            }

            for display in displays {
                let result = CaptureSessionController.validIntersection(windowRect, with: display)
                guard let win = windowRect else {
                    #expect(result == nil)
                    continue
                }
                let rawInter = win.intersection(display)
                let expectedValid = !rawInter.isNull && !rawInter.isEmpty
                if expectedValid {
                    #expect(result != nil)
                    if let r = result {
                        #expect(!r.isNull)
                        #expect(!r.isEmpty)
                        #expect(r.origin.x.isFinite && r.origin.y.isFinite)
                        #expect(r.width.isFinite && r.height.isFinite)
                        #expect(r.width > 0 && r.height > 0)
                        #expect(r == rawInter)
                    }
                } else {
                    #expect(result == nil)
                }
            }
        }
    }

    // W3-T4-2: Cancelled window capture does not open an empty Deep Editor when editor == nil, and preserves prior editor if open
    @Test
    func cancelledWindowCaptureDoesNotOpenEmptyEditorAndPreservesExistingEditor() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let suiteName = "com.aircap.tests.track4cancel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        let store = CaptureStore(preferences: prefs)
        defer {
            store.hideMainWindow()
            store.handleEditorSessionEnded()
            defaults.removePersistentDomain(forName: suiteName)
        }

        store.windowCaptureHandler = {
            throw CaptureError.cancelled
        }

        // 1. Fresh state (editor == nil): cancel does NOT pop open empty editor window
        await store.captureWindow()
        #expect(store.editor == nil)
        #expect(!store.isEditorWindowVisible)
        #expect(!store.canCopyOrSave)
        #expect(store.status == "已取消截图")

        // 2. Existing editor open before capture: cancelling preserves and re-shows existing editor
        let img = try makeTestImage()
        let rect = Annotation(kind: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 80, y: 60))
        let existingEditor = EditorStore(document: AnnotationDocument(image: img, scale: 1, annotations: [rect]))
        store.editor = existingEditor
        store.canCopyOrSave = true

        await store.captureWindow()
        #expect(store.editor === existingEditor)
        #expect(store.editor?.document.annotations == [rect])
        #expect(store.isEditorWindowVisible)
        #expect(store.status == "已取消截图")
    }
    }
}
