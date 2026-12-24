@testable import AirCapCore
import AnnotationEditorKit
import AppKit
import Combine
import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageProcessingKit
import os
@testable import OutputAndCloudKit
import Testing
@testable import VisionIntelKit

private struct Phase4PRNG {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

@Suite("Phase4ArchitectureTests", .serialized)
struct Phase4ArchitectureTests {
    private static func makeSampleImage(width: Int, height: Int, seed: UInt8 = 17) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: Double(seed) / 255.0, green: 0.42, blue: 0.68, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.92, blue: 0.25, alpha: 1.0))
        ctx.fill(CGRect(x: width / 6, y: height / 4, width: width / 2, height: height / 3))
        return try #require(ctx.makeImage())
    }

    @Test("Session-scoped caches isolate OCR across contexts and purge deterministically on session end")
    @MainActor
    func sessionScopedCachesIsolateOCRAndPurgeOnSessionEnd() async throws {
        defer { FeatureFlags.shared.resetOverrides() }
        FeatureFlags.shared.setOverride(true, for: .sessionScopedCaches)
        OCRService.clearCache()

        let img = try Self.makeSampleImage(width: 320, height: 200, seed: 33)
        let ctxA = CaptureSessionContext()
        let ctxB = CaptureSessionContext()
        let calls = OSAllocatedUnfairLock(initialState: 0)

        try await OCRService.$accurateRecognizeOverride.withValue({ _ in
            calls.withLock { $0 += 1 }
            return [OCRTextObservation(text: "Hello", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.15), confidence: 1)]
        }) {
            _ = try await CaptureSessionContext.$current.withValue(ctxA) {
                try await OCRService.recognize(image: img)
            }
            _ = try await CaptureSessionContext.$current.withValue(ctxA) {
                try await OCRService.recognize(image: img)
            }
            #expect(calls.withLock { $0 } == 1)

            // Context B must NOT see Context A's OCR cache entry.
            _ = try await CaptureSessionContext.$current.withValue(ctxB) {
                try await OCRService.recognize(image: img)
            }
            #expect(calls.withLock { $0 } == 2)

            // Global OCRService cache remains untouched by session-scoped calls.
            #expect(OCRService.cacheEntryCount == 0)

            // Purging Context A clears its namespace cache.
            ctxA.purge()
            #expect(ctxA.isPurged == true)
            #expect(ctxA.activeCacheNamespaceCount == 0)
        }

        // CaptureStore purges activeSessionContext on handleEditorSessionEnded().
        let store = CaptureStore.shared
        let editor = EditorStore(document: AnnotationDocument(image: img, scale: 2.0))
        let editorCtx = editor.sessionContext
        store.editor = editor
        store.handleEditorSessionEnded()
        #expect(store.editor == nil)
        #expect(store.activeSessionContext == nil)
        _ = editorCtx
    }

    @Test("Dual-layer canvas eliminates static layer repaints during drag and benchmarks speedup")
    @MainActor
    func dualLayerCanvasEliminatesStaticRepaintsDuringDragAndBenchmarksSpeedup() throws {
        defer { FeatureFlags.shared.resetOverrides() }
        let image = try Self.makeSampleImage(width: 1600, height: 1000, seed: 88)

        func makeScene() -> (NSWindow, EditorCanvasView, EditorStore) {
            var doc = AnnotationDocument(image: image, scale: 2.0)
            doc.backdrop = BackdropPalette.config(for: .adaptive, image: image, customColor: nil, padding: 48, logicalSize: doc.baseCanvasSize, outerRounded: true)
            for idx in 0..<12 {
                let x = 80.0 + Double(idx % 4) * 140.0
                let y = 80.0 + Double(idx / 4) * 110.0
                doc.annotations.append(Annotation(
                    kind: idx % 2 == 0 ? .rectangle : .ellipse,
                    start: CGPoint(x: x, y: y),
                    end: CGPoint(x: x + 90, y: y + 60),
                    color: RGBAColor(red: 0.9, green: 0.25, blue: 0.2, alpha: 1.0),
                    lineWidth: 4.0
                ))
            }
            let store = EditorStore(document: doc)
            store.zoom = 1.0
            let canvas = EditorCanvasView(frame: NSRect(origin: .zero, size: doc.canvasSize))
            canvas.store = store
            let win = NSWindow(
                contentRect: NSRect(origin: .zero, size: doc.canvasSize),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.contentView = canvas
            canvas.syncLayerMode()
            return (win, canvas, store)
        }

        // Legacy single-layer 60-frame drag
        FeatureFlags.shared.setOverride(false, for: .dualLayerInteractiveCanvas)
        let (legacyWin, legacyCanvas, legacyStore) = makeScene()
        let legacyT0 = ContinuousClock.now
        legacyCanvas.performDualLayerDragBenchmark(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 560, y: 380), steps: 60, tool: .rectangle)
        let legacyElapsed = legacyT0.duration(to: .now)
        let legacyMs = Double(legacyElapsed.components.seconds) * 1000.0 + Double(legacyElapsed.components.attoseconds) / 1e15
        #expect(legacyStore.document.annotations.count == 13)
        legacyWin.close()

        // Dual-layer 60-frame rectangle drag
        FeatureFlags.shared.setOverride(true, for: .dualLayerInteractiveCanvas)
        let (dualWin, dualCanvas, dualStore) = makeScene()
        let dualT0 = ContinuousClock.now
        dualCanvas.performDualLayerDragBenchmark(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 560, y: 380), steps: 60, tool: .rectangle)
        let dualElapsed = dualT0.duration(to: .now)
        let dualMs = Double(dualElapsed.components.seconds) * 1000.0 + Double(dualElapsed.components.attoseconds) / 1e15
        let rectCounts = try #require(dualCanvas.dualLayerDrawCountsForTesting)
        #expect(dualStore.document.annotations.count == 13)
        #expect(rectCounts.staticDraws <= 2)
        #expect(rectCounts.overlayDraws >= 60)

        // Crop drag must also keep static repaints minimal (<= 2)
        dualCanvas.performDualLayerDragBenchmark(from: CGPoint(x: 90, y: 90), to: CGPoint(x: 420, y: 290), steps: 60, tool: .crop)
        let cropCounts = try #require(dualCanvas.dualLayerDrawCountsForTesting)
        #expect(cropCounts.staticDraws <= 2)
        #expect(cropCounts.overlayDraws >= 60)
        #expect(dualStore.pendingCrop != nil)

        // Blur effect annotation drag must still succeed and commit pixel redaction cleanly.
        dualStore.pendingCrop = nil
        dualCanvas.performDualLayerDragBenchmark(from: CGPoint(x: 120, y: 120), to: CGPoint(x: 260, y: 220), steps: 6, tool: .blur)
        #expect(dualStore.document.annotations.count == 14)
        #expect(try dualStore.renderedImage().width > 0)
        dualWin.close()

        let speedup = legacyMs / max(0.001, dualMs)
        print(String(
            format: "[benchmark] dualLayerDrag60: legacy=%.2fms vs dualLayer=%.2fms (%.2fx faster) rectStatic=%d rectOverlay=%d cropStatic=%d cropOverlay=%d",
            legacyMs, dualMs, speedup, rectCounts.staticDraws, rectCounts.overlayDraws, cropCounts.staticDraws, cropCounts.overlayDraws
        ))
    }

    @Test("Observable overlay mode enforces mutual exclusion across 500 random transitions and preserves Combine $blocks")
    @MainActor
    func observableUIStateEnforcesMutualExclusionAndPreservesCombineBridge() throws {
        defer { FeatureFlags.shared.resetOverrides() }
        FeatureFlags.shared.setOverride(true, for: .observableUIState)

        let img = try Self.makeSampleImage(width: 400, height: 300, seed: 51)
        let store = EditorStore(document: AnnotationDocument(image: img, scale: 2.0))
        var rng = Phase4PRNG(seed: 0x4A0B)

        for _ in 0..<500 {
            switch rng.next() % 9 {
            case 0: store.toggleBackdropPanel()
            case 1: store.setLiveTextActive(rng.next() % 2 == 0)
            case 2: store.setTranslationActive(rng.next() % 2 == 0)
            case 3: store.selectTool(rng.next() % 2 == 0 ? .rectangle : .select)
            case 4: store.selectAnnotation(id: nil)
            case 5: store.isBackdropPanelActive = true
            case 6: store.isLiveTextActive = true
            case 7: store.isTranslationActive = true
            default: store.setOverlayMode(.none)
            }

            let activeFlags = [
                store.isBackdropPanelActive,
                store.isLiveTextActive,
                store.isTranslationActive
            ].filter { $0 }.count
            #expect(activeFlags <= 1)
            #expect(store.overlayUIState.overlayMode == store.overlayMode)
            #expect(store.overlayUIState.isBackdropPanelActive == store.isBackdropPanelActive)
            #expect(store.overlayUIState.isLiveTextActive == store.isLiveTextActive)
            #expect(store.overlayUIState.isTranslationActive == store.isTranslationActive)
            let expectedMode: EditorOverlayMode = store.isBackdropPanelActive ? .backdrop
                : (store.isLiveTextActive ? .liveText : (store.isTranslationActive ? .translation : .none))
            #expect(store.overlayMode == expectedMode)
        }

        // Preserve Combine $blocks bridge used by frozen Stage52StreamingTests.
        var received: [[TranslatedTextBlock]] = []
        let bag = store.translationStore.$blocks.dropFirst().sink { received.append($0) }
        let sample = TranslatedTextBlock(
            sourceText: "Hello",
            translatedText: "你好",
            normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.1),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false
        )
        store.translationStore.finishStreamingProgress([sample])
        #expect(received.last == [sample])
        bag.cancel()
    }

    @Test("Security-scoped bookmarks persist across fresh AppPreferences, track moved folders, and clear on raw path override")
    @MainActor
    func securityScopedBookmarksPersistAcrossFreshAppPreferencesAndTrackMovedFolder() throws {
        defer { FeatureFlags.shared.resetOverrides() }
        FeatureFlags.shared.setOverride(true, for: .securityScopedBookmarks)

        let suite = "com.aircap.tests.bookmarks.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("aircap-pref-bm-\(UUID().uuidString)", isDirectory: true)
        let dirA = root.appendingPathComponent("SavesA", isDirectory: true)
        let dirB = root.appendingPathComponent("SavesB", isDirectory: true)
        let dirRaw = root.appendingPathComponent("RawOverride", isDirectory: true)
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirRaw, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let prefs1 = AppPreferences(defaults: defaults, manageSystemServices: false)
        prefs1.setAutoSaveDirectory(dirA)
        #expect(prefs1.hasPersistedDirectoryBookmark == true)
        #expect(prefs1.autoSaveDirectoryURL?.standardizedFileURL == dirA.standardizedFileURL)

        // Move folder on disk and reload a fresh AppPreferences instance.
        try fm.moveItem(at: dirA, to: dirB)
        let prefs2 = AppPreferences(defaults: defaults, manageSystemServices: false)
        #expect(prefs2.autoSaveDirectoryURL?.standardizedFileURL == dirB.standardizedFileURL)
        #expect(URL(fileURLWithPath: prefs2.autoSaveDirectoryPath).standardizedFileURL == dirB.standardizedFileURL)

        // Direct raw path overwrite clears stale bookmark so explicit path wins.
        prefs2.autoSaveDirectoryPath = dirRaw.path
        #expect(prefs2.hasPersistedDirectoryBookmark == false)
        #expect(prefs2.autoSaveDirectoryURL?.standardizedFileURL == dirRaw.standardizedFileURL)
    }

    @Test("Tall-image 60-frame drag benchmark measures viewport repaints and latency")
    @MainActor
    func tallImageDragBenchmarkMeasuresStaticAndOverlayRepaints() throws {
        defer { FeatureFlags.shared.resetOverrides() }
        let tallImage = try Self.makeSampleImage(width: 1600, height: 12_000, seed: 101)

        func makeTallScene() -> (NSWindow, NSScrollView, EditorCanvasView, EditorStore) {
            var doc = AnnotationDocument(image: tallImage, scale: 2.0)
            for idx in 0..<12 {
                let x = 80.0 + Double(idx % 4) * 140.0
                let y = 60.0 + Double(idx / 4) * 110.0
                doc.annotations.append(Annotation(
                    kind: idx % 2 == 0 ? .rectangle : .ellipse,
                    start: CGPoint(x: x, y: y),
                    end: CGPoint(x: x + 90, y: y + 60),
                    color: RGBAColor(red: 0.9, green: 0.25, blue: 0.2, alpha: 1.0),
                    lineWidth: 4.0
                ))
            }
            let store = EditorStore(document: doc)
            store.zoom = 1.0
            let canvas = EditorCanvasView(frame: NSRect(origin: .zero, size: doc.canvasSize))
            canvas.store = store
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.documentView = canvas
            canvas.observeScrollClipView(scroll.contentView)
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.contentView = scroll
            scroll.layoutSubtreeIfNeeded()
            canvas.syncLayerMode()
            return (win, scroll, canvas, store)
        }

        // Baseline single-layer / viewport drag
        FeatureFlags.shared.setOverride(false, for: .dualLayerInteractiveCanvas)
        let (legacyWin, _, legacyCanvas, legacyStore) = makeTallScene()
        #expect(legacyStore.isTallImage)
        let legacyT0 = ContinuousClock.now
        legacyCanvas.performDualLayerDragBenchmark(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 560, y: 380), steps: 60, tool: .rectangle)
        let legacyElapsed = legacyT0.duration(to: .now)
        let legacyMs = Double(legacyElapsed.components.seconds) * 1000.0 + Double(legacyElapsed.components.attoseconds) / 1e15
        #expect(legacyStore.document.annotations.count == 13)
        legacyWin.close()

        // Dual-layer viewport-aware canvas enabled for tall images too
        FeatureFlags.shared.setOverride(true, for: .dualLayerInteractiveCanvas)
        let (dualWin, dualScroll, dualCanvas, dualStore) = makeTallScene()
        #expect(dualStore.isTallImage)
        let initialFrame = try #require(dualCanvas.dualLayerFrameForTesting)
        #expect(initialFrame.height <= 701.0)
        let dualT0 = ContinuousClock.now
        dualCanvas.performDualLayerDragBenchmark(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 560, y: 380), steps: 60, tool: .rectangle)
        let dualElapsed = dualT0.duration(to: .now)
        let dualMs = Double(dualElapsed.components.seconds) * 1000.0 + Double(dualElapsed.components.attoseconds) / 1e15
        #expect(dualStore.document.annotations.count == 13)
        let rectCounts = try #require(dualCanvas.dualLayerDrawCountsForTesting)
        #expect(rectCounts.staticDraws <= 2)
        #expect(rectCounts.overlayDraws >= 60)

        // Scrolling updates hostView frame origin while keeping height clamped to viewport
        let clip = dualScroll.contentView
        let nextY = max(0.0, initialFrame.minY - 600.0)
        clip.setBoundsOrigin(NSPoint(x: initialFrame.minX, y: nextY))
        dualScroll.reflectScrolledClipView(clip)
        dualCanvas.syncViewportCanvas()
        let scrolledFrame = try #require(dualCanvas.dualLayerFrameForTesting)
        #expect(abs(scrolledFrame.minY - nextY) <= 1.0)
        #expect(scrolledFrame.height <= 701.0)
        dualWin.close()

        let speedup = legacyMs / max(0.001, dualMs)
        print(String(
            format: "[benchmark] tallImageDrag60: legacy=%.2fms vs dualLayer=%.2fms (%.2fx faster) static=%d overlay=%d",
            legacyMs, dualMs, speedup, rectCounts.staticDraws, rectCounts.overlayDraws
        ))
    }
}
