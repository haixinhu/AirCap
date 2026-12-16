import AppKit
import AnnotationEditorKit
import CaptureKitEngine
import CoreGraphics
import OutputAndCloudKit
import SwiftUI
import Testing
@testable import VisionIntelKit
@testable import AirCapCore

private func makeSyntheticImage(width: Int, height: Int) throws -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw CaptureError.missingImage
    }
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let cg = ctx.makeImage() else {
        throw CaptureError.missingImage
    }
    return cg
}

@MainActor
@Suite(.serialized)
struct IntelligenceExitAndWorkflowTests {
    @Test
    func pinnedPanelExitsTranslationAndLiveTextOnEscapeAndCommandW() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let manager = PinnedWindowManager()
        defer { manager.closeAll() }

        let image = try makeSyntheticImage(width: 240, height: 120)
        let escEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))

        let livePanel = manager.present(image: image, scale: 1, mode: .liveText)
        #expect(manager.panelCount == 1)
        #expect(livePanel.isLiveTextActive)
        #expect(livePanel.performKeyEquivalent(with: escEvent))
        #expect(manager.panelCount == 0)

        let transPanel = manager.present(image: image, scale: 1, mode: .translation)
        #expect(manager.panelCount == 1)
        #expect(transPanel.isTranslationActive)
        transPanel.cancelOperation(nil)
        #expect(manager.panelCount == 0)
    }

    @Test
    func pinnedPanelAllowsClosingNarrowSingleLineImagesUnder40ptHeight() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let manager = PinnedWindowManager()
        defer { manager.closeAll() }

        let narrowImage = try makeSyntheticImage(width: 180, height: 24)
        let panel = manager.present(image: narrowImage, scale: 1, mode: .liveText)
        #expect(manager.panelCount == 1)
        panel.cancelOperation(nil)
        #expect(manager.panelCount == 0)
    }

    @Test
    func editorCanvasExitsTranslationOnEscapeAndYieldsCopyOnlyWhenTextSelected() throws {
        let image = try makeSyntheticImage(width: 320, height: 200)
        let store = EditorStore(document: AnnotationDocument(image: image, scale: 1))
        let canvas = EditorCanvasView()
        canvas.frame = NSRect(x: 0, y: 0, width: 320, height: 200)

        let rect = Annotation(kind: .rectangle, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 160, y: 120))
        store.addAnnotation(rect)
        store.selectAnnotation(id: nil)

        #expect(!store.shouldYieldCopyShortcut)
        store.liveTextSelectedText = "selected snippet"
        #expect(store.shouldYieldCopyShortcut)
        store.liveTextSelectedText = ""
        #expect(!store.shouldYieldCopyShortcut)

        store.setTranslationActive(true)
        #expect(store.isTranslationActive)
        let mirrorCanvas = EditorCanvasView()
        mirrorCanvas.store = store
        mirrorCanvas.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        mirrorCanvas.cancelOperation(nil)
        #expect(!store.isTranslationActive)
        #expect(!store.isLiveTextActive)
    }

    @Test
    func captureQuickOCRCopiesMergedTextSilentlyByDefaultAndToastsWhenEnabledOrFailed() async throws {
        let store = CaptureStore.shared
        let prefs = AppPreferences.shared
        let prevToastPref = prefs.showQuickOCRToast
        store.resetOutputHandlersToDefault()
        defer {
            prefs.showQuickOCRToast = prevToastPref
            store.resetOutputHandlersToDefault()
            store.pinnedManager.closeAll()
        }

        let sample = try makeSyntheticImage(width: 240, height: 80)
        var copiedText: String?
        var toastMessages: [(String, Bool)] = []

        store.quickRegionHandler = {
            CapturedImage(image: sample, scale: 1, displayID: nil, sourceName: "快速区域", elapsed: nil)
        }
        store.quickOCRHandler = { _ in
            "第一行中文\n第二行中文\n\nHello\nworld"
        }
        store.pasteboardTextCopyHandler = { text in
            copiedText = text
        }
        store.quickToastHandler = { message, isError in
            toastMessages.append((message, isError))
        }

        // Default: silent copy, zero success toast
        prefs.showQuickOCRToast = false
        await store.captureQuickOCR()
        #expect(copiedText == "第一行中文第二行中文\n\nHello world")
        #expect(store.pinnedCount == 0)
        #expect(!store.isCapturing)
        #expect(toastMessages.isEmpty)

        // When enabled in Settings: toast fires
        prefs.showQuickOCRToast = true
        await store.captureQuickOCR()
        #expect(toastMessages.count == 1)
        #expect(toastMessages.first?.1 == false)

        // Empty OCR result always surfaces an error toast even when showQuickOCRToast is false
        prefs.showQuickOCRToast = false
        toastMessages.removeAll()
        store.quickOCRHandler = { _ in "   " }
        await store.captureQuickOCR()
        #expect(toastMessages.count == 1)
        #expect(toastMessages.first?.1 == true)
    }

    @Test
    func iPhoneColorGridPaletteHasComplete10x12ValidSRGBMatrix() {
        #expect(IPhoneColorGridPalette.rows.count == 10)
        for row in IPhoneColorGridPalette.rows {
            #expect(row.count == 12)
            for swatch in row {
                let srgb = NSColor(swatch).usingColorSpace(.sRGB)
                #expect(srgb != nil)
                if let srgb {
                    #expect(srgb.redComponent >= 0 && srgb.redComponent <= 1)
                    #expect(srgb.greenComponent >= 0 && srgb.greenComponent <= 1)
                    #expect(srgb.blueComponent >= 0 && srgb.blueComponent <= 1)
                }
            }
        }
    }

    @Test
    func quickTranslateShortcutHasZeroChromeAndCopiesOrDismissesCleanly() async throws {
        let binding = try #require(AppPreferences.defaultHotKeys[.quickTranslate])
        #expect(binding.displayString == "⌃⌥⌘T")

        let pillModel = QuickTranslatePillModel()
        #expect(pillModel.phase == .translating)
        pillModel.phase = .ready
        #expect(pillModel.phase == .ready)
        pillModel.phase = .copied
        #expect(pillModel.phase == .copied)

        let store = CaptureStore.shared
        store.resetOutputHandlersToDefault()
        defer {
            store.resetOutputHandlersToDefault()
            store.pinnedManager.closeAll()
        }

        var copiedText: String?
        var toastCount = 0
        store.pasteboardTextCopyHandler = { copiedText = $0 }
        store.quickToastHandler = { _, _ in toastCount += 1 }

        // 1. Copy path copies translated text, creates zero pinned panels, opens zero editor windows
        store.quickTranslateSessionHandler = { _ in
            .copied("翻译后的纯文本")
        }
        await store.captureQuickTranslate()
        #expect(copiedText == "翻译后的纯文本")
        #expect(store.pinnedCount == 0)
        #expect(store.editor == nil)
        #expect(!store.isCapturing)
        #expect(toastCount == 0)

        // 2. Dismiss path exits cleanly with zero residue
        copiedText = nil
        store.quickTranslateSessionHandler = { _ in
            .dismissed
        }
        await store.captureQuickTranslate()
        #expect(copiedText == nil)
        #expect(store.pinnedCount == 0)
        #expect(store.editor == nil)
        #expect(!store.isCapturing)
    }

    @Test
    func quickOCRUsesColumnOrderedDenoisedLayout() async throws {
        let store = CaptureStore.shared
        let prefs = AppPreferences.shared
        let prevToastPref = prefs.showQuickOCRToast
        store.resetOutputHandlersToDefault()
        OCRService.clearCache()
        defer {
            prefs.showQuickOCRToast = prevToastPref
            store.resetOutputHandlersToDefault()
            OCRService.clearCache()
            store.pinnedManager.closeAll()
        }

        let sample = try makeSyntheticImage(width: 320, height: 180)
        var copiedText: String?
        prefs.showQuickOCRToast = false
        store.quickRegionHandler = {
            CapturedImage(image: sample, scale: 1, displayID: nil, sourceName: "快速区域", elapsed: nil)
        }
        store.pasteboardTextCopyHandler = { copiedText = $0 }
        store.quickToastHandler = { _, _ in }

        await OCRService.$accurateRecognizeOverride.withValue({ _ in
            [
                OCRTextObservation(text: "S", normalizedRect: CGRect(x: 0.05, y: 0.10, width: 0.015, height: 0.025), confidence: 0.30),
                OCRTextObservation(text: "Left.swift", normalizedRect: CGRect(x: 0.075, y: 0.10, width: 0.22, height: 0.025), confidence: 0.96),
                OCRTextObservation(text: "Right Top", normalizedRect: CGRect(x: 0.65, y: 0.10, width: 0.22, height: 0.025), confidence: 0.96),
                OCRTextObservation(text: "Left Bottom", normalizedRect: CGRect(x: 0.05, y: 0.24, width: 0.24, height: 0.025), confidence: 0.96),
                OCRTextObservation(text: "Right Bottom", normalizedRect: CGRect(x: 0.65, y: 0.24, width: 0.22, height: 0.025), confidence: 0.96)
            ]
        }) {
            await store.captureQuickOCR()
        }

        let text = try #require(copiedText)
        #expect(!text.contains("S Left.swift"))
        #expect(text.contains("Left.swift"))
        let leftBottomIdx = text.range(of: "Left Bottom")?.lowerBound
        let rightTopIdx = text.range(of: "Right Top")?.lowerBound
        #expect(leftBottomIdx != nil && rightTopIdx != nil)
        if let l = leftBottomIdx, let r = rightTopIdx {
            #expect(l < r)
        }
    }

    @Test
    func quickTranslateLoupeAllowedDuringFramingAndHiddenDuringTranslation() {
        #expect(CaptureSessionController.shouldShowLoupe(isAnnotating: false, isQuickTranslating: false, isWindowMode: false))
        #expect(!CaptureSessionController.shouldShowLoupe(isAnnotating: false, isQuickTranslating: true, isWindowMode: false))
        #expect(!CaptureSessionController.shouldShowLoupe(isAnnotating: true, isQuickTranslating: false, isWindowMode: false))
        #expect(!CaptureSessionController.shouldShowLoupe(isAnnotating: false, isQuickTranslating: false, isWindowMode: true))
    }
}
