import AppKit
import AnnotationEditorKit
@testable import CaptureKitEngine
import CoreFoundationKit
import CoreGraphics
import os
import IntelligenceOverlayKit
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

extension UIInvariantTests {
    @MainActor
    @Suite(.serialized)
    struct IntelligenceExitAndWorkflowTests {
        private func pumpMainRunLoopOnce() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        private func makeIsolatedStore() -> (store: CaptureStore, prefs: AppPreferences, cleanup: () -> Void) {
            let suiteName = "AirCap.IntelWorkflow.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName) ?? .standard
            let prefs = AppPreferences(defaults: defaults)
            let store = CaptureStore(preferences: prefs)
            let cleanup = {
                store.resetOutputHandlersToDefault()
                store.pinnedManager.closeAll()
                store.handleEditorSessionEnded()
                defaults.removePersistentDomain(forName: suiteName)
            }
            return (store, prefs, cleanup)
        }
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
        let env = makeIsolatedStore()
        let store = env.store
        let prefs = env.prefs
        defer { env.cleanup() }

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
        #expect(pillModel.copiedTarget == nil)
        pillModel.phase = .ready
        #expect(pillModel.phase == .ready)
        pillModel.copiedTarget = .text
        #expect(pillModel.copiedTarget == .text)
        pillModel.copiedTarget = nil
        #expect(pillModel.copiedTarget == nil)

        let env = makeIsolatedStore()
        let store = env.store
        defer { env.cleanup() }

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
        let env = makeIsolatedStore()
        let store = env.store
        let prefs = env.prefs
        OCRService.clearCache()
        defer {
            OCRService.clearCache()
            env.cleanup()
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

    @Test
    func quickTranslateSupportsLightweightCopyImageAlongsideCopyText() async throws {
        let pillModel = QuickTranslatePillModel()
        #expect(pillModel.phase == .translating)
        #expect(pillModel.copiedTarget == nil)
        pillModel.phase = .ready
        pillModel.copiedTarget = .image
        #expect(pillModel.copiedTarget == .image)

        let env = makeIsolatedStore()
        let store = env.store
        defer { env.cleanup() }

        let sample = try makeSyntheticImage(width: 320, height: 200)
        var copiedImages: [(width: Int, height: Int, scale: Double)] = []
        var copiedTexts: [String] = []
        var toasts: [(String, Bool)] = []
        store.pasteboardCopyHandler = { image, scale in
            copiedImages.append((image.width, image.height, scale))
        }
        store.pasteboardTextCopyHandler = { text in
            copiedTexts.append(text)
        }
        store.quickToastHandler = { msg, isError in
            toasts.append((msg, isError))
        }

        // 1. Copy translated image path copies Retina composite image without saving to disk or opening editor
        store.quickTranslateSessionHandler = { _ in
            .copiedImage(sample, 2.0)
        }
        await store.captureQuickTranslate()
        #expect(copiedImages.count == 1)
        #expect(copiedImages.first?.width == 320)
        #expect(copiedImages.first?.height == 200)
        #expect(copiedImages.first?.scale == 2.0)
        #expect(copiedTexts.isEmpty)
        #expect(store.pinnedCount == 0)
        #expect(store.editor == nil)
        #expect(!store.isCapturing)
        #expect(toasts.isEmpty)

        // 2. Copy image failure surfaces error toast cleanly without crashing
        store.pasteboardCopyHandler = { _, _ in
            throw ImageOutputError.pasteboardWriteFailed
        }
        await store.captureQuickTranslate()
        #expect(toasts.count == 1)
        #expect(toasts.first?.1 == true)
        #expect(!store.isCapturing)
    }

    @Test
    func captureOverlayWindowLevelStaysBelowForceQuitAndNeverUsesNonActivatingPanel() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let screen = try #require(NSScreen.main ?? NSScreen.screens.first)
        let overlayLevel = CaptureSessionController.overlayLevelForTesting
        let inspectorLevel = CaptureSessionController.inspectorLevelForTesting

        #expect(overlayLevel.rawValue > NSWindow.Level.statusBar.rawValue)
        #expect(overlayLevel.rawValue < NSWindow.Level.popUpMenu.rawValue)
        #expect(overlayLevel.rawValue < NSWindow.Level.screenSaver.rawValue)
        #expect(inspectorLevel.rawValue > overlayLevel.rawValue)
        #expect(inspectorLevel.rawValue < NSWindow.Level.popUpMenu.rawValue)

        var cancelled = false
        let panel = CaptureSessionController.makeCapturePanelForTesting(
            screen: screen,
            contentView: NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        ) {
            cancelled = true
        }
        defer { panel.close() }

        #expect(panel.level == overlayLevel)
        #expect(!panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.canBecomeKey)
        #expect(panel.canBecomeMain)
        panel.cancelOperation(nil)
        #expect(cancelled)
    }

    @Test
    func automatedTestGuardBlocksLiveFullscreenCaptureOverlayAcrossAllModes() async throws {
        #expect(CaptureSessionController.isRunningUnderAutomatedTests)
        let image = try makeSyntheticImage(width: 240, height: 160)
        let controller = CaptureSessionController()
        let modes: [CaptureSessionController.TestSessionMode] = [
            .scrolling,
            .quickArea,
            .quickTranslate,
            .delayedArea,
            .interactiveArea
        ]

        for mode in modes {
            do {
                try await controller.runNonEmptyDisplayGuardForTesting(mode: mode, image: image)
                Issue.record("Expected CaptureError.cancelled guard for mode \(mode)")
            } catch let error as CaptureError {
                #expect(error == .cancelled)
            }
            #expect(!controller.hasActiveSession)
            #expect(!controller.hasActiveEscapeMonitorsForTesting)
        }
    }

    @Test
    func captureSessionEscapeMonitorsRightClickTaskCancellationAndDeinitAreBulletproof() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let image = try makeSyntheticImage(width: 240, height: 160)

        // 1. Staged Escape during inline annotation: exits translation first, then exits session
        do {
            let controller = CaptureSessionController()
            let (inlineView, editor) = controller.makeInlineEditorViewForTesting(image: image, scale: 2)
            editor.setTranslationActive(true)
            #expect(editor.isTranslationActive)

            let task = Task { @MainActor in
                try await controller.runHeadlessEscapeSessionForTesting(
                    mode: .interactiveArea,
                    annotatingView: inlineView
                )
            }
            for _ in 0..<40 where !controller.hasActiveSession {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(controller.hasActiveSession)
            #expect(controller.hasActiveEscapeMonitorsForTesting)

            // First Esc exits translation overlay while keeping capture session alive
            #expect(controller.handleEscapeKeyEvent())
            #expect(!editor.isTranslationActive)
            #expect(controller.hasActiveSession)

            // Second Esc cancels capture session and tears down all monitors
            #expect(controller.handleEscapeKeyEvent())
            let outcome = try await task.value
            #expect(outcome == "cancelled")
            #expect(!controller.hasActiveSession)
            #expect(!controller.hasActiveEscapeMonitorsForTesting)
        }

        // 2. Right-click cancels pre-selection and quick-translate immediately
        do {
            let selectingView = AreaSelectionView(
                snapshot: nil,
                image: image,
                scale: 1,
                cgFrame: ScreenRect(x: 0, y: 0, width: 240, height: 160),
                displayID: 0,
                mode: .interactiveArea
            )
            var selectionCancelled = false
            selectingView.onCancel = { selectionCancelled = true }
            let rightClick = try #require(NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: NSPoint(x: 40, y: 40),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ))
            selectingView.rightMouseDown(with: rightClick)
            #expect(selectionCancelled)

            let qtView = AreaSelectionView(
                snapshot: nil,
                image: image,
                scale: 1,
                cgFrame: ScreenRect(x: 0, y: 0, width: 240, height: 160),
                displayID: 0,
                mode: .quickTranslate
            )
            qtView.frame = NSRect(x: 0, y: 0, width: 240, height: 160)
            let captured = CapturedImage(image: image, scale: 1, displayID: nil, sourceName: "选区", elapsed: nil)
            qtView.beginQuickTranslate(captured: captured, rect: NSRect(x: 20, y: 20, width: 120, height: 80))
            var qtDismissed = false
            qtView.onFinishQuickTranslate = { outcome in
                if case .dismissed = outcome {
                    qtDismissed = true
                }
            }
            qtView.rightMouseDown(with: rightClick)
            #expect(qtDismissed)
        }

        // 3. External Task cancellation tears down active session and monitors without retain cycle
        weak var weakController: CaptureSessionController?
        do {
            let controller = CaptureSessionController()
            weakController = controller
            let task = Task { @MainActor in
                try await controller.runHeadlessEscapeSessionForTesting(mode: .quickArea)
            }
            for _ in 0..<40 where !controller.hasActiveSession {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(controller.hasActiveEscapeMonitorsForTesting)
            task.cancel()
            do {
                _ = try await task.value
                Issue.record("Expected CaptureError.cancelled when task cancelled")
            } catch let error as CaptureError {
                #expect(error == .cancelled)
            }
            #expect(!controller.hasActiveSession)
            #expect(!controller.hasActiveEscapeMonitorsForTesting)
        }
        for _ in 0..<10 where weakController != nil {
            pumpMainRunLoopOnce()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(weakController == nil)
    }

    @Test
    func property_randomizedCaptureSessionExitCyclesNeverLeakMonitorsOrTrapSession() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        var state: UInt64 = 0xCA97_0027
        func nextInt(_ upper: Int) -> Int {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            let value = z ^ (z >> 31)
            return Int(value % UInt64(upper))
        }

        let modes: [CaptureSessionController.TestSessionMode] = [
            .scrolling,
            .quickArea,
            .quickTranslate,
            .delayedArea,
            .interactiveArea
        ]

        let controller = CaptureSessionController()
        for _ in 0..<20 {
            let mode = modes[nextInt(modes.count)]
            let trigger = nextInt(3)
            let task = Task { @MainActor in
                try await controller.runHeadlessEscapeSessionForTesting(mode: mode)
            }
            for _ in 0..<40 where !controller.hasActiveSession {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(controller.hasActiveSession)
            #expect(controller.hasActiveEscapeMonitorsForTesting)

            switch trigger {
            case 0:
                #expect(controller.handleEscapeKeyEvent())
            case 1:
                controller.cancel()
            default:
                task.cancel()
            }

            switch mode {
            case .interactiveArea:
                let out = try await task.value
                #expect(out == "cancelled")
            case .quickTranslate:
                let out = try await task.value
                #expect(out == "dismissed")
            case .scrolling, .quickArea, .delayedArea:
                do {
                    _ = try await task.value
                    Issue.record("Expected CaptureError.cancelled for \(mode)")
                } catch let error as CaptureError {
                    #expect(error == .cancelled)
                }
            }

            #expect(!controller.hasActiveSession)
            #expect(!controller.hasActiveEscapeMonitorsForTesting)
        }
    }

    @Test
    func quickTranslateIgnoresCopyShortcutsWhileTranslatingAndCopiesOnlyWhenReady() async throws {
        let image = try makeSyntheticImage(width: 240, height: 160)
        let qtView = AreaSelectionView(
            snapshot: nil,
            image: image,
            scale: 1,
            cgFrame: ScreenRect(x: 0, y: 0, width: 240, height: 160),
            displayID: 0,
            mode: .quickTranslate
        )
        qtView.frame = NSRect(x: 0, y: 0, width: 240, height: 160)
        let captured = CapturedImage(image: image, scale: 1, displayID: nil, sourceName: "选区", elapsed: nil)
        qtView.beginQuickTranslate(captured: captured, rect: NSRect(x: 20, y: 20, width: 120, height: 80))

        var finishedCount = 0
        qtView.onFinishQuickTranslate = { _ in
            finishedCount += 1
        }

        let cmdC = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ))
        let shiftCmdC = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "C",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ))

        // While still translating: ⌘C and ⇧⌘C MUST be ignored and must NOT dismiss/cancel translation
        #expect(!qtView.handleQuickTranslateKeyDown(event: cmdC))
        #expect(!qtView.handleQuickTranslateKeyDown(event: shiftCmdC))
        #expect(finishedCount == 0)

        // Once ready: ⌘C and ⇧⌘C copy immediately without dismissing the overlay
        let sampleBlock = TranslatedTextBlock(
            sourceText: "Overview",
            translatedText: "概览",
            normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false
        )
        var copiedTexts: [String] = []
        var copiedImages: [(width: Int, height: Int, scale: Double)] = []
        qtView.onCopyQuickTranslateText = { text in
            copiedTexts.append(text)
        }
        qtView.onCopyQuickTranslateImage = { image, scale in
            copiedImages.append((image.width, image.height, scale))
        }
        qtView.applyQuickTranslateResult(QuickTranslateOverlayResult(blocks: [sampleBlock], translatedText: "概览"))

        #expect(qtView.handleQuickTranslateKeyDown(event: cmdC))
        #expect(copiedTexts == ["概览"])
        #expect(finishedCount == 0)

        #expect(qtView.handleQuickTranslateKeyDown(event: shiftCmdC))
        for _ in 0..<40 where copiedImages.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(copiedImages.count == 1)
        #expect(copiedImages.first?.width == image.width)
        #expect(copiedImages.first?.height == image.height)
        #expect(finishedCount == 0)

        // Right-click outside or inside exits cleanly via .dismissed
        let rightClick = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 30, y: 30),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        qtView.rightMouseDown(with: rightClick)
        #expect(finishedCount == 1)
        qtView.teardownForDealloc()
    }

    @Test
    func captureSessionYieldsGlobalEscapeHotKeyForIMEWhileEditingTextInKeyPanel() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let image = try makeSyntheticImage(width: 240, height: 160)
        let controller = CaptureSessionController()
        let (inlineView, editor) = controller.makeInlineEditorViewForTesting(image: image, scale: 1)

        let task = Task { @MainActor in
            try await controller.runHeadlessEscapeSessionForTesting(
                mode: .interactiveArea,
                annotatingView: inlineView
            )
        }
        for _ in 0..<40 where !controller.hasActiveSession {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(controller.hasActiveGlobalEscapeHotKeyForTesting)

        // When editing hex/text in key capture panel: global Carbon Esc yields so IME handles Esc natively
        editor.isEditingHexField = true
        controller.syncGlobalEscapeHotKeySuspension(assumeKeyWindowForTesting: true)
        #expect(!controller.hasActiveGlobalEscapeHotKeyForTesting)

        // If focus leaves capture panel (not key): global Esc immediately restores so user can never get trapped
        controller.syncGlobalEscapeHotKeySuspension(assumeKeyWindowForTesting: false)
        #expect(controller.hasActiveGlobalEscapeHotKeyForTesting)

        // When text/hex editing ends: global Esc stays active
        editor.isEditingHexField = false
        controller.syncGlobalEscapeHotKeySuspension(assumeKeyWindowForTesting: true)
        #expect(controller.hasActiveGlobalEscapeHotKeyForTesting)

        controller.cancel()
        let outcome = try await task.value
        #expect(outcome == "cancelled")
        #expect(!controller.hasActiveEscapeMonitorsForTesting)
    }

    @Test
    func automatedTestGuardBlocksLiveCaptureEntryPointsImmediately() async {
        let controller = CaptureSessionController()
        do {
            _ = try await controller.captureInteractiveSession()
            Issue.record("Expected CaptureError.cancelled in automated test harness")
        } catch let error as CaptureError {
            #expect(error == .cancelled)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        do {
            _ = try await controller.captureQuickTranslateSession { _ in
                QuickTranslateOverlayResult(blocks: [], translatedText: "")
            }
            Issue.record("Expected CaptureError.cancelled in automated test harness")
        } catch let error as CaptureError {
            #expect(error == .cancelled)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(!controller.hasActiveSession)
    }
}
}
