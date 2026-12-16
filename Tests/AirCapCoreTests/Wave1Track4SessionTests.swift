import AppKit
import AnnotationEditorKit
import CaptureKitEngine
import CoreFoundationKit
import CoreGraphics
import Foundation
import os
import OutputAndCloudKit
import Testing
@testable import TranslationKit
@testable import VisionIntelKit
@testable import AirCapCore

private struct SessionSplitMix64 {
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
}

extension UIInvariantTests {
    private func makeSessionTestImage(width: Int = 200, height: Int = 140) throws -> CGImage {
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
        ctx.setFillColor(CGColor(red: 0.25, green: 0.45, blue: 0.75, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    private func populateAllSensitiveCaches(using image: CGImage) async throws {
        _ = try await OCRService.$accurateRecognizeOverride.withValue({ _ in
            [OCRTextObservation(text: "SecretToken", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.1))]
        }) {
            try await OCRService.recognize(image: image)
        }
        _ = try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
            texts.map { "T:\($0)" }
        }) {
            try await TranslationService.translateBlocks(["SecretInput"], direction: .englishToChinese)
        }
        if LiveTextService.isSupported {
            _ = try? await LiveTextService.analyze(image: image)
        }
        _ = PixelColorSampler.sample(from: image, pixelX: 8, pixelY: 8)
        let block = TranslatedTextBlock(
            sourceText: "SecretInput",
            translatedText: "SecretOutput",
            normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.2),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false
        )
        _ = TranslationOverlayRenderer.layoutBlocks([block], in: NSRect(x: 0, y: 0, width: 200, height: 140))

        #expect(OCRService.cacheEntryCount > 0)
        #expect(TranslationService.cacheEntryCount > 0)
        #expect(PixelColorSampler.cacheEntryCount > 0)
        #expect(TranslationOverlayRenderer.layoutCacheEntryCount > 0)
    }

    private func assertAllSensitiveCachesEmpty() {
        #expect(OCRService.cacheEntryCount == 0)
        #expect(TranslationService.cacheEntryCount == 0)
        #expect(LiveTextService.cacheEntryCount == 0)
        #expect(PixelColorSampler.cacheEntryCount == 0)
        #expect(TranslationOverlayRenderer.layoutCacheEntryCount == 0)
    }

    private func resetSessionTestState() {
        NSApp?.windows.filter { !($0 is NSPanel) }.forEach { $0.close() }
        CaptureStore.shared.resetOutputHandlersToDefault()
        CaptureStore.shared.pinnedManager.closeAll()
        CaptureStore.shared.handleEditorSessionEnded()
        CaptureStore.shared.resetSessionFlagForTesting()
    }

    // W1-T4-1: Cancelling NSSavePanel after interactive save keeps editor, annotations, and opens Deep Editor
    @Test
    func interactiveSaveCancelledPreservesEditorAndAnnotationsAndShowsMainWindow() async throws {
        defer { resetSessionTestState() }
        resetSessionTestState()

        let img = try makeSessionTestImage()
        let rect = Annotation(kind: .rectangle, start: CGPoint(x: 12, y: 12), end: CGPoint(x: 80, y: 60))
        let blur = Annotation(kind: .blur, start: CGPoint(x: 90, y: 20), end: CGPoint(x: 150, y: 70))
        let annotatedEditor = EditorStore(document: AnnotationDocument(
            image: img,
            scale: 2,
            annotations: [rect, blur]
        ))

        CaptureStore.shared.saveImageHandler = { _, _ in
            throw ImageOutputError.saveCancelled
        }

        let captured = CapturedImage(image: img, scale: 2, displayID: nil, sourceName: "选区截图", elapsed: nil)
        await CaptureStore.shared.handleInteractiveOutcome(.save(captured, annotatedEditor))

        #expect(CaptureStore.shared.editor === annotatedEditor)
        #expect(annotatedEditor.document.annotations.count == 2)
        #expect(annotatedEditor.document.annotations[0].id == rect.id)
        #expect(annotatedEditor.document.annotations[1].id == blur.id)
        #expect(CaptureStore.shared.canCopyOrSave)
        #expect(CaptureStore.shared.isEditorWindowVisible)
        #expect(CaptureStore.shared.status.contains("取消保存"))
        #expect(!CaptureStore.shared.hasCompletedCurrentSession)
    }

    // W1-T4-2: QuickOCR, QuickTranslate, and Interactive idle exits must leave zero sensitive cache residue
    @Test
    func sensitiveCachesArePurgedAcrossQuickOCRQuickTranslateAndInteractiveIdleExits() async throws {
        defer { resetSessionTestState() }
        resetSessionTestState()

        let store = CaptureStore.shared
        let prefs = AppPreferences.shared
        let prevToast = prefs.showQuickOCRToast
        prefs.showQuickOCRToast = false
        defer { prefs.showQuickOCRToast = prevToast }

        let img = try makeSessionTestImage()
        store.pasteboardTextCopyHandler = { _ in }
        store.quickToastHandler = { _, _ in }

        // 1. QuickOCR success
        try await populateAllSensitiveCaches(using: img)
        store.quickRegionHandler = {
            CapturedImage(image: img, scale: 1, displayID: nil, sourceName: "快速区域", elapsed: nil)
        }
        store.quickOCRHandler = { _ in "Detected" }
        await store.captureQuickOCR()
        assertAllSensitiveCachesEmpty()

        // 2. QuickOCR cancelled
        try await populateAllSensitiveCaches(using: img)
        store.quickRegionHandler = {
            throw CaptureError.cancelled
        }
        await store.captureQuickOCR()
        assertAllSensitiveCachesEmpty()

        // 3. QuickOCR error
        try await populateAllSensitiveCaches(using: img)
        store.quickRegionHandler = {
            throw CaptureError.missingImage
        }
        await store.captureQuickOCR()
        assertAllSensitiveCachesEmpty()

        // 4. QuickTranslate cancelled (Esc)
        try await populateAllSensitiveCaches(using: img)
        store.quickTranslateSessionHandler = { _ in
            throw CaptureError.cancelled
        }
        await store.captureQuickTranslate()
        assertAllSensitiveCachesEmpty()

        // 5. QuickTranslate failed
        try await populateAllSensitiveCaches(using: img)
        store.quickTranslateSessionHandler = { _ in
            .failed("mock failure")
        }
        await store.captureQuickTranslate()
        assertAllSensitiveCachesEmpty()

        // 6. Interactive cancelled & copiedColor
        try await populateAllSensitiveCaches(using: img)
        await store.handleInteractiveOutcome(.cancelled)
        assertAllSensitiveCachesEmpty()

        try await populateAllSensitiveCaches(using: img)
        await store.handleInteractiveOutcome(.copiedColor("#FFFFFF"))
        assertAllSensitiveCachesEmpty()
    }

    // W1-T4-2 Regression: Esc cancelling QuickTranslate while OCR is in-flight must cancel overlay task and leave zero cache residue
    @Test
    func quickTranslateEscCancelMidFlightOCRNeverPopulatesTranslationOrOCRCaches() async throws {
        defer { resetSessionTestState() }
        resetSessionTestState()

        OCRService.clearCache()
        TranslationService.clearCache()
        LiveTextService.clearCache()
        PixelColorSampler.clearCache()
        TranslationOverlayRenderer.clearLayoutCache()

        let store = CaptureStore.shared
        let controller = CaptureSessionController()
        let img = try makeSessionTestImage()

        let ocrStartStateLock = OSAllocatedUnfairLock<(started: Bool, waiter: CheckedContinuation<Void, Never>?)>(
            initialState: (started: false, waiter: nil)
        )
        let ocrGateLock = OSAllocatedUnfairLock<CheckedContinuation<[OCRTextObservation], Error>?>(initialState: nil)
        let translateCallCount = OSAllocatedUnfairLock(initialState: 0)

        defer {
            let pendingStart = ocrStartStateLock.withLock { state -> CheckedContinuation<Void, Never>? in
                let waiter = state.waiter
                state.waiter = nil
                return waiter
            }
            pendingStart?.resume()
            let pendingGate = ocrGateLock.withLock { cont -> CheckedContinuation<[OCRTextObservation], Error>? in
                let value = cont
                cont = nil
                return value
            }
            pendingGate?.resume(returning: [])
        }

        store.pasteboardTextCopyHandler = { _ in }
        store.quickToastHandler = { _, _ in }
        store.quickTranslateSessionHandler = { translator in
            try await controller.runQuickTranslateSessionForTesting(image: img, translator: translator)
        }

        try await OCRService.$accurateRecognizeOverride.withValue({ _ in
            try await withCheckedThrowingContinuation { gateCont in
                ocrGateLock.withLock { $0 = gateCont }
                let waiter = ocrStartStateLock.withLock { state -> CheckedContinuation<Void, Never>? in
                    state.started = true
                    let w = state.waiter
                    state.waiter = nil
                    return w
                }
                waiter?.resume()
            }
        }) {
            try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                translateCallCount.withLock { $0 += 1 }
                return texts.map { "Translated:\($0)" }
            }) {
                let captureTask = Task { @MainActor in
                    await store.captureQuickTranslate()
                }

                await withCheckedContinuation { startCont in
                    let alreadyStarted = ocrStartStateLock.withLock { state -> Bool in
                        if state.started {
                            return true
                        }
                        state.waiter = startCont
                        return false
                    }
                    if alreadyStarted {
                        startCont.resume()
                    }
                }

                // User presses Esc while OCRService.recognize is paused in-flight
                controller.cancel()
                await captureTask.value

                // Simulate in-flight OCR resuming after Esc teardown already purged caches
                let pendingGate = ocrGateLock.withLock { cont -> CheckedContinuation<[OCRTextObservation], Error>? in
                    let value = cont
                    cont = nil
                    return value
                }
                pendingGate?.resume(returning: [
                    OCRTextObservation(
                        text: "TopSecretLine",
                        normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.1)
                    )
                ])

                try await Task.sleep(for: .milliseconds(100))

                #expect(translateCallCount.withLock { $0 } == 0)
                #expect(store.editor == nil)
                #expect(store.pinnedCount == 0)
                assertAllSensitiveCachesEmpty()
            }
        }
    }

    // W1-T4-2 Property: Random permutations of idle exits across modes retain zero global cache entries
    @Test
    func property_idleCaptureExitsNeverRetainSensitiveCaches() async throws {
        defer { resetSessionTestState() }
        resetSessionTestState()

        let store = CaptureStore.shared
        let prefs = AppPreferences.shared
        let prevToast = prefs.showQuickOCRToast
        prefs.showQuickOCRToast = false
        defer { prefs.showQuickOCRToast = prevToast }

        store.pasteboardTextCopyHandler = { _ in }
        store.quickToastHandler = { _, _ in }

        let img = try makeSessionTestImage()
        var rng = SessionSplitMix64(seed: 0x1402_0002)

        for _ in 0..<24 {
            try await populateAllSensitiveCaches(using: img)
            let mode = rng.nextInt(in: 0...9)
            switch mode {
            case 0:
                store.quickRegionHandler = { CapturedImage(image: img, scale: 1, displayID: nil, sourceName: "Q", elapsed: nil) }
                store.quickOCRHandler = { _ in "OCR" }
                await store.captureQuickOCR()
            case 1:
                store.quickRegionHandler = { CapturedImage(image: img, scale: 1, displayID: nil, sourceName: "Q", elapsed: nil) }
                store.quickOCRHandler = { _ in "   " }
                await store.captureQuickOCR()
            case 2:
                store.quickRegionHandler = { throw CaptureError.cancelled }
                await store.captureQuickOCR()
            case 3:
                store.quickRegionHandler = { throw CaptureError.missingImage }
                await store.captureQuickOCR()
            case 4:
                store.quickTranslateSessionHandler = { _ in .copied("译文") }
                await store.captureQuickTranslate()
            case 5:
                store.quickTranslateSessionHandler = { _ in .dismissed }
                await store.captureQuickTranslate()
            case 6:
                store.quickTranslateSessionHandler = { _ in .empty }
                await store.captureQuickTranslate()
            case 7:
                store.quickTranslateSessionHandler = { _ in throw CaptureError.cancelled }
                await store.captureQuickTranslate()
            case 8:
                await store.handleInteractiveOutcome(.cancelled)
            default:
                await store.handleInteractiveOutcome(.copiedColor("rgb(1, 2, 3)"))
            }

            #expect(store.editor == nil)
            #expect(store.pinnedCount == 0)
            assertAllSensitiveCachesEmpty()
        }
    }

    // W1-T4-3: Empty-screen exit resumes active continuation across all 5 session modes without deadlock
    @Test
    func captureSessionControllerEmptyDisplayExitsCleanlyAcrossAllModes() async throws {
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
                try await controller.runEmptyDisplaySessionForTesting(mode: mode)
                Issue.record("Expected CaptureError.noDisplay for mode \(mode)")
            } catch let error as CaptureError {
                #expect(error == .noDisplay)
            }
        }

        // Controller must be idle after empty-screen errors so subsequent sessions do not hit .sessionAlreadyActive
        do {
            try await controller.runEmptyDisplaySessionForTesting(mode: .scrolling)
            Issue.record("Expected second scrolling run to throw .noDisplay, not succeed")
        } catch let error as CaptureError {
            #expect(error == .noDisplay)
        }
    }

    // W1-T4-4: Exhaustive 16-state truth table for C key color-copy shortcut + multi-display visibility guard
    @Test
    func colorCopyShortcutTruthTableAndMultiDisplayVisibilityGuard() {
        let bools = [false, true]
        for isAnnotating in bools {
            for isQuickTranslating in bools {
                for isWindowMode in bools {
                    for hasSelection in bools {
                        let actual = CaptureSessionController.shouldAllowColorCopyShortcut(
                            isAnnotating: isAnnotating,
                            isQuickTranslating: isQuickTranslating,
                            isWindowMode: isWindowMode,
                            hasSelection: hasSelection
                        )
                        let expected = !isAnnotating && !isQuickTranslating && !isWindowMode && !hasSelection
                        #expect(actual == expected)
                    }
                }
            }
        }

        // Multi-display guard: ordered-out or sibling annotating/quick-translating panels block color copy
        let siblingAnnotating = [
            CaptureSessionController.ColorCopyPanelState(
                isVisible: true,
                containsMouse: false,
                isAnnotating: true,
                isQuickTranslating: false,
                isWindowMode: false,
                hasSelection: false
            ),
            CaptureSessionController.ColorCopyPanelState(
                isVisible: true,
                containsMouse: true,
                isAnnotating: false,
                isQuickTranslating: false,
                isWindowMode: false,
                hasSelection: false
            )
        ]
        #expect(CaptureSessionController.activeColorCopyPanelIndex(in: siblingAnnotating) == nil)

        let siblingQuickTranslate = [
            CaptureSessionController.ColorCopyPanelState(
                isVisible: true,
                containsMouse: false,
                isAnnotating: false,
                isQuickTranslating: true,
                isWindowMode: false,
                hasSelection: false
            ),
            CaptureSessionController.ColorCopyPanelState(
                isVisible: true,
                containsMouse: true,
                isAnnotating: false,
                isQuickTranslating: false,
                isWindowMode: false,
                hasSelection: false
            )
        ]
        #expect(CaptureSessionController.activeColorCopyPanelIndex(in: siblingQuickTranslate) == nil)

        let orderedOutPanel = [
            CaptureSessionController.ColorCopyPanelState(
                isVisible: false,
                containsMouse: true,
                isAnnotating: false,
                isQuickTranslating: false,
                isWindowMode: false,
                hasSelection: false
            )
        ]
        #expect(CaptureSessionController.activeColorCopyPanelIndex(in: orderedOutPanel) == nil)

        let selectionActive = [
            CaptureSessionController.ColorCopyPanelState(
                isVisible: true,
                containsMouse: true,
                isAnnotating: false,
                isQuickTranslating: false,
                isWindowMode: false,
                hasSelection: true
            )
        ]
        #expect(CaptureSessionController.activeColorCopyPanelIndex(in: selectionActive) == nil)

        let validLoupePanel = [
            CaptureSessionController.ColorCopyPanelState(
                isVisible: true,
                containsMouse: false,
                isAnnotating: false,
                isQuickTranslating: false,
                isWindowMode: false,
                hasSelection: false
            ),
            CaptureSessionController.ColorCopyPanelState(
                isVisible: true,
                containsMouse: true,
                isAnnotating: false,
                isQuickTranslating: false,
                isWindowMode: false,
                hasSelection: false
            )
        ]
        #expect(CaptureSessionController.activeColorCopyPanelIndex(in: validLoupePanel) == 1)
    }
}
