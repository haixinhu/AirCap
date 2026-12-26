@testable import AirCapCore
import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import Carbon.HIToolbox
import CoreFoundationKit
import CoreGraphics
import Foundation
import IntelligenceOverlayKit
import OutputAndCloudKit
import Testing
@testable import TranslationKit
@testable import VisionIntelKit
import os

private struct LifecycleSplitMix64 {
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

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }
}

extension UIInvariantTests {
    private func pumpRunLoopOnce() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }

    private func drainMainRunLoop() async {
        for _ in 0..<6 {
            pumpRunLoopOnce()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // W1-T2-4: Closing PermissionOnboardingWindow via NSWindow.close() must release window and cancel tasks
    @Test
    func permissionOnboardingWindowReleasesAndCancelsTasksWhenClosedDirectlyViaWindow() async {
        NSApplication.shared.setActivationPolicy(.accessory)
        defer { PermissionOnboardingWindowController.shared.close() }

        weak var weakWin: NSWindow?
        autoreleasepool {
            PermissionOnboardingWindowController.shared.show()
            weakWin = PermissionOnboardingWindowController.shared.captureExemptWindow
            #expect(weakWin != nil)
            #expect(PermissionOnboardingWindowController.shared.isLifecycleActiveForTesting)
            weakWin?.close()
        }

        #expect(PermissionOnboardingWindowController.shared.captureExemptWindow == nil)
        #expect(!PermissionOnboardingWindowController.shared.isLifecycleActiveForTesting)

        await drainMainRunLoop()
        #expect(weakWin == nil)
    }

    // W1-T2-4 Property: Repeated open/close cycles across close paths remain idempotent with zero leaked windows
    @Test
    func property_permissionOnboardingRepeatedOpenCloseCycleHasZeroLeaks() async {
        NSApplication.shared.setActivationPolicy(.accessory)
        defer { PermissionOnboardingWindowController.shared.close() }

        var rng = LifecycleSplitMix64(seed: 0x1204_0004)
        for _ in 0..<12 {
            let closeViaWindow = rng.nextBool()
            let extraCloseCalls = rng.nextBool()
            weak var weakWin: NSWindow?

            autoreleasepool {
                PermissionOnboardingWindowController.shared.show()
                if rng.nextBool() {
                    PermissionOnboardingWindowController.shared.show()
                }
                weakWin = PermissionOnboardingWindowController.shared.captureExemptWindow
                #expect(weakWin != nil)
                #expect(PermissionOnboardingWindowController.shared.isLifecycleActiveForTesting)

                if closeViaWindow {
                    weakWin?.close()
                } else {
                    PermissionOnboardingWindowController.shared.close()
                }
                if extraCloseCalls {
                    PermissionOnboardingWindowController.shared.close()
                }
            }

            #expect(PermissionOnboardingWindowController.shared.captureExemptWindow == nil)
            #expect(!PermissionOnboardingWindowController.shared.isLifecycleActiveForTesting)

            await drainMainRunLoop()
            #expect(weakWin == nil)
        }
    }

    // W1-T2-5: AirCapAppBootstrap launch must not unconditionally prewarm OCRService
    @Test
    func appBootstrapLaunchDoesNotTriggerUnconditionalOCRPrewarm() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let runtimeURL = repoRoot.appendingPathComponent("Sources/AirCapCore/AirCapAppRuntime.swift")
        let runtimeSource = try String(contentsOf: runtimeURL, encoding: .utf8)
        #expect(!runtimeSource.contains("OCRService.prewarm"))
        #expect(!runtimeSource.contains("Task.sleep"))

        let prevHideDock = AppPreferences.shared.hideDockIcon
        defer {
            AppPreferences.shared.hideDockIcon = prevHideDock
            NSApplication.shared.setActivationPolicy(.accessory)
        }

        AirCapAppBootstrap.shared.start { _ in false }
        NotificationCenter.default.post(name: NSApplication.didFinishLaunchingNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(450))
        #expect(AppPreferences.shared.onDockVisibilityChanged != nil)
    }
}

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

    // Cancelling NSSavePanel after interactive save cleanly ends session without opening Deep Editor
    @Test
    func interactiveSaveCancelledReleasesSessionWithoutOpeningMainWindow() async throws {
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

        #expect(CaptureStore.shared.editor == nil)
        #expect(!CaptureStore.shared.canCopyOrSave)
        #expect(!CaptureStore.shared.isEditorWindowVisible)
        #expect(CaptureStore.shared.status.contains("取消保存"))
        #expect(!CaptureStore.shared.hasCompletedCurrentSession)
    }

    // Cancelling NSSavePanel while already inside Deep Editor keeps the window and annotations open
    @Test
    func deepEditorSaveCancelledKeepsEditorWindowAndAnnotations() async throws {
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
        let captured = CapturedImage(image: img, scale: 2, displayID: nil, sourceName: "选区截图", elapsed: nil)

        await CaptureStore.shared.handleInteractiveOutcome(.deepEdit(captured, annotatedEditor))
        #expect(CaptureStore.shared.isEditorWindowVisible)

        CaptureStore.shared.saveImageHandler = { _, _ in
            throw ImageOutputError.saveCancelled
        }
        let result = await CaptureStore.shared.saveImage()

        let isCancelled: Bool
        if case .cancelled = result { isCancelled = true } else { isCancelled = false }
        #expect(isCancelled)
        #expect(CaptureStore.shared.editor === annotatedEditor)
        #expect(annotatedEditor.document.annotations.count == 2)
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

private struct SessionIntegrationSplitMix64 {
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
    struct SessionIntegrationTests {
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
        inline.editor.overlayState.liveTextSelectedText = "Copied Live Text"
        #expect(inline.editor.shouldYieldCopyShortcut)
        #expect(!inline.view.handleKeyboardShortcut(event: cmdCEvent))
        #expect(copiedOutcomes == 1)
        inline.editor.overlayState.liveTextSelectedText = ""

        // 3. Editing hex field yields ⌘C
        inline.editor.overlayState.isEditingHexField = true
        #expect(inline.editor.shouldYieldCopyShortcut)
        #expect(!inline.view.handleKeyboardShortcut(event: cmdCEvent))
        #expect(copiedOutcomes == 1)
        inline.editor.overlayState.isEditingHexField = false

        // 4. Editing inline text annotation yields ⌘C
        inline.editor.overlayState.isEditingInlineText = true
        #expect(inline.editor.shouldYieldCopyShortcut)
        #expect(!inline.view.handleKeyboardShortcut(event: cmdCEvent))
        #expect(copiedOutcomes == 1)
        inline.editor.overlayState.isEditingInlineText = false

        // 5. Seeded truth-table check across modifier & yield states
        var rng = SessionIntegrationSplitMix64(seed: 0x3401_0001)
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
            inline.editor.overlayState.liveTextSelectedText = isLiveTextSel ? "sel" : ""
            inline.editor.overlayState.isEditingHexField = isHex
            inline.editor.overlayState.isEditingInlineText = isInline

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
        var rng = SessionIntegrationSplitMix64(seed: 0x3403_0003)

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
