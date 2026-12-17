import AppKit
import AnnotationEditorKit
@testable import CaptureKitEngine
import CoreFoundationKit
import CoreGraphics
import os
import OutputAndCloudKit
import SwiftUI
import Testing
@testable import TranslationKit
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
    func pinnedPanelClosesOnEscapeAndCommandW() throws {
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

        let panel1 = manager.present(image: image, scale: 1)
        #expect(manager.panelCount == 1)
        #expect(panel1.performKeyEquivalent(with: escEvent))
        #expect(manager.panelCount == 0)

        let panel2 = manager.present(image: image, scale: 1)
        #expect(manager.panelCount == 1)
        panel2.cancelOperation(nil)
        #expect(manager.panelCount == 0)
    }

    @Test
    func pinnedPanelAllowsClosingNarrowSingleLineImagesUnder40ptHeight() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let manager = PinnedWindowManager()
        defer { manager.closeAll() }

        let narrowImage = try makeSyntheticImage(width: 180, height: 24)
        let panel = manager.present(image: narrowImage, scale: 1)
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
    func highlighterEditorialPresetsAndDefaultColorMaintainWCAGAAAContrast() {
        let presets = InlineAnnotationColorPicker.highlighterPresets
        #expect(presets.count == 5)

        let white = (r: 1.0, g: 1.0, b: 1.0)
        let alpha = 0.78
        let blackLum = PixelColorSampler.relativeLuminance(red: 0, green: 0, blue: 0)
        for preset in presets {
            let srgb = NSColor(preset.color).usingColorSpace(.sRGB)
            #expect(srgb != nil)
            if let srgb {
                let compR = white.r * (1.0 - alpha + alpha * Double(srgb.redComponent))
                let compG = white.g * (1.0 - alpha + alpha * Double(srgb.greenComponent))
                let compB = white.b * (1.0 - alpha + alpha * Double(srgb.blueComponent))
                let bgLum = PixelColorSampler.relativeLuminance(red: compR, green: compG, blue: compB)
                let contrast = (max(bgLum, blackLum) + 0.05) / (min(bgLum, blackLum) + 0.05)
                #expect(contrast >= 10.0)
            }
        }

        let image = try! makeSyntheticImage(width: 120, height: 80)
        let store = EditorStore(document: AnnotationDocument(image: image, scale: 1))
        store.selectTool(.highlighter)
        let selected = NSColor(store.color).usingColorSpace(.sRGB)
        let firstPreset = NSColor(presets[0].color).usingColorSpace(.sRGB)
        #expect(selected != nil && firstPreset != nil)
        if let selected, let firstPreset {
            #expect(abs(selected.redComponent - firstPreset.redComponent) < 0.01)
            #expect(abs(selected.greenComponent - firstPreset.greenComponent) < 0.01)
            #expect(abs(selected.blueComponent - firstPreset.blueComponent) < 0.01)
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

    @Test
    func inlineTranslationPreservesBlocksOnDeliveryAndClearsOnCancel() async throws {
        let image = try makeSyntheticImage(width: 240, height: 120)
        let editor = EditorStore(document: AnnotationDocument(image: image, scale: 1))
        let sampleBlock = TranslatedTextBlock(
            sourceText: "Overview",
            translatedText: "概览",
            normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.15),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false
        )
        editor.setTranslationActive(true)
        editor.translationStore.blocks = [sampleBlock]

        let view = AreaSelectionView(
            snapshot: DisplaySnapshot(displayID: 1, cgFrame: ScreenRect(x: 0, y: 0, width: 240, height: 120), scale: 1, image: image, elapsed: .zero),
            mode: .interactiveArea
        )
        view.beginInlineAnnotation(captured: CapturedImage(image: image, scale: 1, displayID: nil, sourceName: "区域", elapsed: nil), rect: NSRect(x: 0, y: 0, width: 240, height: 120))
        view.setEditorForTesting(editor)
        view.teardownInlineAnnotation(preserveTranslation: true)
        #expect(editor.translationStore.blocks == [sampleBlock])

        let cancelEditor = EditorStore(document: AnnotationDocument(image: image, scale: 1))
        cancelEditor.setTranslationActive(true)
        cancelEditor.translationStore.blocks = [sampleBlock]
        let cancelView = AreaSelectionView(
            snapshot: DisplaySnapshot(displayID: 1, cgFrame: ScreenRect(x: 0, y: 0, width: 240, height: 120), scale: 1, image: image, elapsed: .zero),
            mode: .interactiveArea
        )
        cancelView.beginInlineAnnotation(captured: CapturedImage(image: image, scale: 1, displayID: nil, sourceName: "区域", elapsed: nil), rect: NSRect(x: 0, y: 0, width: 240, height: 120))
        cancelView.setEditorForTesting(cancelEditor)
        cancelView.teardownInlineAnnotation(preserveTranslation: false)
        #expect(cancelEditor.translationStore.blocks.isEmpty)
    }

    @Test
    func unifiedTranslationPipelineProducesIdenticalBlocksForQuickAndEditorPaths() async throws {
        let image = try makeSyntheticImage(width: 240, height: 120)
        TranslationService.clearCache()
        OCRService.clearCache()
        defer {
            TranslationService.clearCache()
            OCRService.clearCache()
        }

        let obs = [
            OCRTextObservation(text: "Overview", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.25, height: 0.08), confidence: 0.99),
            OCRTextObservation(text: "Files", normalizedRect: CGRect(x: 0.1, y: 0.25, width: 0.18, height: 0.08), confidence: 0.99)
        ]

        let pipelineOut = try await OCRService.$accurateRecognizeOverride.withValue({ _ in obs }) {
            try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                texts.map { "译:\($0)" }
            }) {
                try await TranslationOverlayRenderer.translateImageBlocks(image: image, direction: .automatic)
            }
        }

        let intelStore = ImageIntelligenceStore()
        await OCRService.$accurateRecognizeOverride.withValue({ _ in obs }) {
            await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                texts.map { "译:\($0)" }
            }) {
                await intelStore.translateImage(image, force: true)
            }
        }

        #expect(pipelineOut.blocks.map(\.sourceText) == intelStore.blocks.map(\.sourceText))
        #expect(pipelineOut.blocks.map(\.translatedText) == intelStore.blocks.map(\.translatedText))
        #expect(pipelineOut.translatedText == intelStore.translatedText)
    }
}
