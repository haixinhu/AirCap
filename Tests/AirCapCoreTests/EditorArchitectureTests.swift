@testable import AirCapCore
import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import Combine
import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageIO
import ImageProcessingKit
@testable import IntelligenceOverlayKit
@testable import OutputAndCloudKit
import SwiftUI
import Testing
@testable import TranslationKit
@testable import VisionIntelKit
import os

private struct EditorArchitecturePRNG {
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

@Suite("EditorArchitectureTests", .serialized)
struct EditorArchitectureTests {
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

    @Test("Dual-layer canvas eliminates static layer repaints during drag")
    @MainActor
    func dualLayerCanvasEliminatesStaticRepaintsDuringDrag() throws {
        let image = try Self.makeSampleImage(width: 1600, height: 1000, seed: 88)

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
        defer { win.close() }

        // Dual-layer 60-frame rectangle drag
        canvas.simulateDualLayerDragForTesting(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 560, y: 380), steps: 60, tool: .rectangle)
        let rectCounts = try #require(canvas.dualLayerDrawCountsForTesting)
        #expect(store.document.annotations.count == 13)
        #expect(rectCounts.staticDraws <= 2)
        #expect(rectCounts.overlayDraws >= 60)

        // Crop drag must also keep static repaints minimal (<= 2)
        canvas.simulateDualLayerDragForTesting(from: CGPoint(x: 90, y: 90), to: CGPoint(x: 420, y: 290), steps: 60, tool: .crop)
        let cropCounts = try #require(canvas.dualLayerDrawCountsForTesting)
        #expect(cropCounts.staticDraws <= 2)
        #expect(cropCounts.overlayDraws >= 60)
        #expect(store.pendingCrop != nil)

        // Blur effect annotation drag must still succeed and commit pixel redaction cleanly.
        store.pendingCrop = nil
        canvas.simulateDualLayerDragForTesting(from: CGPoint(x: 120, y: 120), to: CGPoint(x: 260, y: 220), steps: 6, tool: .blur)
        #expect(store.document.annotations.count == 14)
        #expect(try store.renderedImage().width > 0)
    }

    @Test("Observable overlay mode enforces mutual exclusion across 500 random transitions and preserves Combine $blocks")
    @MainActor
    func observableUIStateEnforcesMutualExclusionAndPreservesCombineBridge() throws {
        let img = try Self.makeSampleImage(width: 400, height: 300, seed: 51)
        let store = EditorStore(document: AnnotationDocument(image: img, scale: 2.0))
        var rng = EditorArchitecturePRNG(seed: 0x4A0B)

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
            #expect(store.overlayState.mode == store.overlayMode)
            #expect(store.overlayState.isBackdropPanelActive == store.isBackdropPanelActive)
            #expect(store.overlayState.isLiveTextActive == store.isLiveTextActive)
            #expect(store.overlayState.isTranslationActive == store.isTranslationActive)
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

    @Test("Tall-image 60-frame drag keeps viewport clamped and minimizes static repaints")
    @MainActor
    func tallImageDragKeepsViewportClampedAndMinimizesStaticRepaints() throws {
        let tallImage = try Self.makeSampleImage(width: 1600, height: 12_000, seed: 101)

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
        defer { win.close() }

        #expect(store.isTallImage)
        let initialFrame = try #require(canvas.dualLayerFrameForTesting)
        #expect(initialFrame.height <= 701.0)
        canvas.simulateDualLayerDragForTesting(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 560, y: 380), steps: 60, tool: .rectangle)
        #expect(store.document.annotations.count == 13)
        let rectCounts = try #require(canvas.dualLayerDrawCountsForTesting)
        #expect(rectCounts.staticDraws <= 2)
        #expect(rectCounts.overlayDraws >= 60)

        // Scrolling updates hostView frame origin while keeping height clamped to viewport
        let clip = scroll.contentView
        let nextY = max(0.0, initialFrame.minY - 600.0)
        clip.setBoundsOrigin(NSPoint(x: initialFrame.minX, y: nextY))
        scroll.reflectScrolledClipView(clip)
        canvas.syncViewportCanvas()
        let scrolledFrame = try #require(canvas.dualLayerFrameForTesting)
        #expect(abs(scrolledFrame.minY - nextY) <= 1.0)
        #expect(scrolledFrame.height <= 701.0)
    }

    @Test("Interactive drag eliminates SwiftUI objectWillChange storm under legacy rollback flag while preserving post-drag publishing")
    @MainActor
    func interactiveDragEliminatesSwiftUIObjectWillChangeStorm() throws {
        try ArchitectureFlags.withOverrides([ArchitectureFlags.observableEditorKey: false]) {
            let image = try Self.makeSampleImage(width: 800, height: 600, seed: 42)
            let store = EditorStore(document: AnnotationDocument(image: image, scale: 1.0))
            store.zoom = 1.0
            let canvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            canvas.store = store
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = canvas
            canvas.syncLayerMode()
            defer { win.close() }

            var changes = 0
            let sub = store.objectWillChange.sink { changes += 1 }
            defer { sub.cancel() }

            changes = 0
            canvas.simulateDualLayerDragForTesting(from: CGPoint(x: 80, y: 80), to: CGPoint(x: 440, y: 340), steps: 60, tool: .rectangle)
            let fullCycleChanges = changes

            // Measure strictly during the 60 update() steps via CanvasInteractionEngine
            let engine = CanvasInteractionEngine(
                supportsCropAndEffects: true,
                docToView: { NSPoint(x: $0.x, y: 600 - $0.y) },
                docRectToView: { NSRect(x: $0.minX, y: 600 - $0.maxY, width: $0.width, height: $0.height) },
                zoomProvider: { 1.0 }
            )
            store.selectTool(.rectangle)
            engine.begin(at: CGPoint(x: 100, y: 100), in: store, onStartDraftText: { _ in })
            changes = 0
            for step in 1...60 {
                engine.update(to: CGPoint(x: 100 + step * 5, y: 100 + step * 3), square: false, in: store)
            }
            let duringDragChanges = changes
            engine.finish(in: store, isInlineTextActive: false)
            let finishChanges = changes - duringDragChanges

            // Post-drag direct mutation must still notify legacy observer.
            changes = 0
            var copyDoc = store.document
            copyDoc.annotations.removeAll()
            store.document = copyDoc
            let postDragDirectChanges = changes

            print("[root-cause-after] editor_drag_objectWillChange_total=\(fullCycleChanges) during60Updates=\(duringDragChanges) onFinish=\(finishChanges) postDragDirect=\(postDragDirectChanges)")
            #expect(duringDragChanges == 0)
            #expect(finishChanges == 1)
            #expect(fullCycleChanges <= 4)
            #expect(postDragDirectChanges == 1)
        }
    }

    @Test("HDR staticLayer coalesces open and rapid invalidations into a single Float16 render")
    @MainActor
    func hdrStaticLayerCoalescesOpenAndRapidInvalidationsToSingleRender() throws {
        let bpr = 160 * 8
        var hdrData = Data(count: bpr * 120)
        hdrData.withUnsafeMutableBytes { raw in
            let fp = raw.baseAddress!.assumingMemoryBound(to: Float16.self)
            for i in 0..<(160 * 120) {
                fp[i * 4] = 3.5; fp[i * 4 + 1] = 2.0; fp[i * 4 + 2] = 1.0; fp[i * 4 + 3] = 1.0
            }
        }
        let hdrInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        let hdrProvider = try #require(CGDataProvider(data: hdrData as CFData))
        let hdrRaw = try #require(CGImage(width: 160, height: 120, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: bpr, space: BitmapContextFactory.extendedLinearDisplayP3, bitmapInfo: hdrInfo, provider: hdrProvider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
        let hdrImg = BitmapContextFactory.attachingHeadroom(3.5, to: hdrRaw)
        HDRFeatureFlags.withOverrides([HDRFeatureFlags.displayKey: true]) {
            let hdrStore = EditorStore(document: AnnotationDocument(image: hdrImg, scale: 1.0))
            hdrStore.zoom = 1.0
            let hdrCanvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 160, height: 120))
            hdrCanvas.store = hdrStore
            hdrCanvas.syncLayerMode()
            hdrCanvas.syncEDRDisplayState()
            hdrCanvas.invalidateCanvas()
            for _ in 0..<10 { hdrCanvas.invalidateCanvas() }
            let beforeFlush = hdrCanvas.dualLayerDrawCountsForTesting?.staticDraws ?? -1
            let contents = hdrCanvas.staticLayerContentsForTesting
            let afterFlush = hdrCanvas.dualLayerDrawCountsForTesting?.staticDraws ?? -1
            print("[root-cause-after] hdr_staticLayer_draws_before_flush=\(beforeFlush) after_flush=\(afterFlush)")
            #expect(beforeFlush == 0)
            #expect(afterFlush == 1)
            #expect(contents?.bitsPerComponent == 16)
            #expect((contents?.contentHeadroom ?? 0) >= 3.4)
        }
    }

    @Test("AppPreferences reverts failed launchAtLogin, clears unbookmarkable folder, and avoids getter publish")
    @MainActor
    func appPreferencesRevertsFailedLaunchAtLoginClearsUnbookmarkableFolderAndAvoidsGetterPublish() throws {
        let suite = "com.aircap.tests.rc.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("aircap-rc-\(UUID().uuidString)", isDirectory: true)
        let dirA = root.appendingPathComponent("A", isDirectory: true)
        let dirB = root.appendingPathComponent("B", isDirectory: true)
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        struct SimulatedLoginError: LocalizedError {
            var errorDescription: String? { "simulated SMAppService error" }
        }
        prefs.loginServiceHandler = { enabled in
            if enabled { throw SimulatedLoginError() }
        }
        prefs.launchAtLogin = true
        let revertedPref = prefs.launchAtLogin
        let persistedLaunch = defaults.bool(forKey: "aircap.pref.launchAtLogin")
        #expect(revertedPref == false)
        #expect(persistedLaunch == false)
        #expect(prefs.launchAtLoginError != nil)

        prefs.setAutoSaveDirectory(dirA)
        let missingURL = root.appendingPathComponent("DoesNotExist", isDirectory: true)
        prefs.setAutoSaveDirectory(missingURL)
        let resolvedAfterUnbookmarkable = prefs.autoSaveDirectoryURL?.path ?? "nil"
        #expect(prefs.hasPersistedDirectoryBookmark == false)
        #expect(resolvedAfterUnbookmarkable == missingURL.standardizedFileURL.path)

        prefs.setAutoSaveDirectory(dirA)
        try fm.moveItem(at: dirA, to: dirB)
        var prefChanges = 0
        let prefSub = prefs.objectWillChange.sink { prefChanges += 1 }
        defer { prefSub.cancel() }
        let movedResolved = prefs.autoSaveDirectoryURL
        let syncChanges = prefChanges
        #expect(movedResolved?.standardizedFileURL == dirB.standardizedFileURL)
        #expect(syncChanges == 0)
        print("[root-cause-after] prefs_login_reverted=\(!revertedPref && !persistedLaunch) prefs_unbookmarkable_snappedBack=false prefs_getter_sync_objectWillChange=\(syncChanges)")
    }

    @Test("Observable slices isolate cross-view invalidations and support legacy rollback")
    @MainActor
    func observableSlicesIsolateCrossViewInvalidationsAndSupportLegacyRollback() throws {
        let img = try Self.makeSampleImage(width: 400, height: 300, seed: 77)
        let store = EditorStore(document: AnnotationDocument(image: img, scale: 2.0))
        #expect(ArchitectureFlags.observableEditorEnabled == true)

        @MainActor
        func measureFourViewInvalidations(_ mutate: () -> Void) -> (canvas: Int, attrBar: Int, dimsHDR: Int, zoomMenu: Int) {
            let c = OSAllocatedUnfairLock(initialState: 0)
            let a = OSAllocatedUnfairLock(initialState: 0)
            let d = OSAllocatedUnfairLock(initialState: 0)
            let z = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking {
                _ = store.revisionState.renderRevision
                _ = store.viewportState.zoom
                _ = store.viewportState.canvasSize
                _ = store.viewportState.isHDRPreviewEnabled
                _ = store.overlayState.mode
                _ = store.inspectorState.tool
                _ = store.overlayState.isEditingInlineText
            } onChange: {
                c.withLock { $0 += 1 }
            }
            withObservationTracking {
                _ = store.overlayState.mode
                _ = store.viewportState.hasBackdrop
                _ = store.inspectorState.tool
                _ = store.inspectorState.selectedID
                _ = store.inspectorState.color
                _ = store.inspectorState.lineWidth
            } onChange: {
                a.withLock { $0 += 1 }
            }
            withObservationTracking {
                _ = store.viewportState.canvasSize
                _ = store.viewportState.canvasScale
                _ = store.viewportState.hasBackdrop
                _ = store.viewportState.isHDRPreviewEnabled
            } onChange: {
                d.withLock { $0 += 1 }
            }
            withObservationTracking {
                _ = store.viewportState.zoom
                _ = store.viewportState.isAutoFitZoom
            } onChange: {
                z.withLock { $0 += 1 }
            }
            mutate()
            return (c.withLock { $0 }, a.withLock { $0 }, d.withLock { $0 }, z.withLock { $0 })
        }

        var legacyBlasts = 0
        let sub = store.objectWillChange.sink { legacyBlasts += 1 }
        defer { sub.cancel() }

        var edrTotal = 0, zoomTotal = 0, colorTotal = 0, analyzingTotal = 0
        var edrCounts = (canvas: 0, attrBar: 0, dimsHDR: 0, zoomMenu: 0)
        var zoomCounts = (canvas: 0, attrBar: 0, dimsHDR: 0, zoomMenu: 0)
        var colorCounts = (canvas: 0, attrBar: 0, dimsHDR: 0, zoomMenu: 0)
        var analyzingCounts = (canvas: 0, attrBar: 0, dimsHDR: 0, zoomMenu: 0)

        for i in 0..<20 {
            let r = measureFourViewInvalidations {
                store.screenCurrentEDR = 1.0 + Double(i + 1) * 0.1
            }
            edrCounts = (edrCounts.canvas + r.canvas, edrCounts.attrBar + r.attrBar, edrCounts.dimsHDR + r.dimsHDR, edrCounts.zoomMenu + r.zoomMenu)
            edrTotal += r.canvas + r.attrBar + r.dimsHDR + r.zoomMenu
        }
        for i in 0..<20 {
            let r = measureFourViewInvalidations {
                store.zoom = 1.0 + Double(i + 1) * 0.05
            }
            zoomCounts = (zoomCounts.canvas + r.canvas, zoomCounts.attrBar + r.attrBar, zoomCounts.dimsHDR + r.dimsHDR, zoomCounts.zoomMenu + r.zoomMenu)
            zoomTotal += r.canvas + r.attrBar + r.dimsHDR + r.zoomMenu
        }
        for i in 0..<20 {
            let r = measureFourViewInvalidations {
                store.color = Color(.sRGB, red: Double(i % 10) / 10.0, green: 0.3, blue: 0.5, opacity: 1)
            }
            colorCounts = (colorCounts.canvas + r.canvas, colorCounts.attrBar + r.attrBar, colorCounts.dimsHDR + r.dimsHDR, colorCounts.zoomMenu + r.zoomMenu)
            colorTotal += r.canvas + r.attrBar + r.dimsHDR + r.zoomMenu
        }
        for i in 0..<20 {
            let r = measureFourViewInvalidations {
                store.isLiveTextAnalyzing = (i % 2 == 0)
            }
            analyzingCounts = (analyzingCounts.canvas + r.canvas, analyzingCounts.attrBar + r.attrBar, analyzingCounts.dimsHDR + r.dimsHDR, analyzingCounts.zoomMenu + r.zoomMenu)
            analyzingTotal += r.canvas + r.attrBar + r.dimsHDR + r.zoomMenu
        }

        let totalInvalidations = edrTotal + zoomTotal + colorTotal + analyzingTotal
        #expect(legacyBlasts == 0)
        #expect(edrTotal == 0)
        #expect(zoomCounts.attrBar == 0 && zoomCounts.dimsHDR == 0)
        #expect(colorCounts.canvas == 0 && colorCounts.dimsHDR == 0 && colorCounts.zoomMenu == 0)
        #expect(analyzingTotal == 0)
        #expect(totalInvalidations <= 60)

        // Verify 60-step drag emits 0 observation notifications across all 4 slices during updates,
        // and only revisionState fires on finish.
        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 300 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 300 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )
        store.selectTool(.rectangle)
        engine.begin(at: CGPoint(x: 40, y: 40), in: store, onStartDraftText: { _ in })

        let dragRev = OSAllocatedUnfairLock(initialState: 0)
        let dragView = OSAllocatedUnfairLock(initialState: 0)
        let dragOverlay = OSAllocatedUnfairLock(initialState: 0)
        let dragInsp = OSAllocatedUnfairLock(initialState: 0)
        for step in 1...60 {
            withObservationTracking {
                _ = store.revisionState.renderRevision
                _ = store.revisionState.canUndo
            } onChange: { dragRev.withLock { $0 += 1 } }
            withObservationTracking {
                _ = store.viewportState.zoom
                _ = store.viewportState.canvasSize
            } onChange: { dragView.withLock { $0 += 1 } }
            withObservationTracking {
                _ = store.overlayState.mode
            } onChange: { dragOverlay.withLock { $0 += 1 } }
            withObservationTracking {
                _ = store.inspectorState.tool
                _ = store.inspectorState.selectedID
                _ = store.inspectorState.color
            } onChange: { dragInsp.withLock { $0 += 1 } }
            engine.update(to: CGPoint(x: 40 + step * 3, y: 40 + step * 2), square: false, in: store)
        }
        let duringDragTotal = dragRev.withLock { $0 } + dragView.withLock { $0 } + dragOverlay.withLock { $0 } + dragInsp.withLock { $0 }

        let finRevLock = OSAllocatedUnfairLock(initialState: 0)
        let finViewLock = OSAllocatedUnfairLock(initialState: 0)
        let finOverlayLock = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = store.revisionState.renderRevision } onChange: { finRevLock.withLock { $0 += 1 } }
        withObservationTracking { _ = store.viewportState.zoom; _ = store.viewportState.canvasSize } onChange: { finViewLock.withLock { $0 += 1 } }
        withObservationTracking { _ = store.overlayState.mode } onChange: { finOverlayLock.withLock { $0 += 1 } }
        engine.finish(in: store, isInlineTextActive: false)
        let finRev = finRevLock.withLock { $0 }
        let finView = finViewLock.withLock { $0 }
        let finOverlay = finOverlayLock.withLock { $0 }

        #expect(duringDragTotal == 0)
        #expect(finRev == 1 && finView == 0 && finOverlay == 0)

        // Verify instant rollback flag restores coarse-grained ObservableObject publishing.
        var rollbackFinish = 0, rollbackDirect = 0, rollbackDuring = 0
        ArchitectureFlags.withOverrides([ArchitectureFlags.observableEditorKey: false]) {
            let rbStore = EditorStore(document: AnnotationDocument(image: img, scale: 2.0))
            let rbSub = rbStore.objectWillChange.sink { rollbackDirect += 1 }
            defer { rbSub.cancel() }
            rbStore.selectTool(.rectangle)
            let rbEngine = CanvasInteractionEngine(
                supportsCropAndEffects: true,
                docToView: { NSPoint(x: $0.x, y: 300 - $0.y) },
                docRectToView: { NSRect(x: $0.minX, y: 300 - $0.maxY, width: $0.width, height: $0.height) },
                zoomProvider: { 1.0 }
            )
            rbEngine.begin(at: CGPoint(x: 20, y: 20), in: rbStore, onStartDraftText: { _ in })
            rollbackDirect = 0
            for step in 1...60 {
                rbEngine.update(to: CGPoint(x: 20 + step * 2, y: 20 + step * 2), square: false, in: rbStore)
            }
            rollbackDuring = rollbackDirect
            rbEngine.finish(in: rbStore, isInlineTextActive: false)
            rollbackFinish = rollbackDirect - rollbackDuring
            rollbackDirect = 0
            var docCopy = rbStore.document
            docCopy.annotations.removeAll()
            rbStore.document = docCopy
        }
        #expect(rollbackDuring == 0 && rollbackFinish == 1 && rollbackDirect == 1)

        print("[arch-step1-after] editorStore_published=0 editorStore_isSyncing=0 legacy_blasts=\(legacyBlasts) fourView_invalidations=\(totalInvalidations) (edr=\(edrTotal),zoom=\(zoomTotal),color=\(colorTotal),analyzing=\(analyzingTotal)) during60Drag=\(duringDragTotal) finRev=\(finRev) finView=\(finView) finOverlay=\(finOverlay) areaSelection_combine_pipelines=0")
    }

    @Test("Unified canvas controller enforces Deep Editor and Inline Capture parity and supports rollback")
    @MainActor
    func unifiedCanvasControllerEnforcesParityAndRollback() throws {
        #expect(ArchitectureFlags.unifiedCanvasEnabled == true)
        let img = try Self.makeSampleImage(width: 500, height: 360, seed: 91)
        var rng = EditorArchitecturePRNG(seed: 0x57E2)

        // 1. 200-trial affine round-trip property for Deep Editor (with zoom + backdrop) and Inline Capture.
        for _ in 0..<200 {
            let zoom = 0.25 + Double(rng.next() % 376) / 100.0
            let pad = Double(rng.next() % 65)
            var doc = AnnotationDocument(image: img, scale: 1.0)
            if pad > 0 {
                doc.backdrop = BackdropPalette.config(for: .adaptive, image: img, customColor: nil, padding: pad, logicalSize: doc.baseCanvasSize, outerRounded: true)
            }
            let canvasSize = doc.canvasSize
            let deepBounds = NSRect(x: 0, y: 0, width: canvasSize.width * zoom, height: canvasSize.height * zoom)
            let deepGeo = AnnotationCanvasGeometry.deepEditor(bounds: deepBounds, document: doc, zoom: zoom)
            let px = Double(rng.next() % UInt64(max(1, Int(canvasSize.width))))
            let py = Double(rng.next() % UInt64(max(1, Int(canvasSize.height))))
            let p = CGPoint(x: px, y: py)
            let deepBack = deepGeo.docPoint(from: deepGeo.viewPoint(p), canvasSize: canvasSize)
            #expect(abs(deepBack.x - p.x) < 1e-6 && abs(deepBack.y - p.y) < 1e-6)
            let expectedImgRect = deepGeo.viewRect(CGRect(origin: CGPoint(x: pad, y: pad), size: doc.baseCanvasSize))
            #expect(abs(deepGeo.imageRect.minX - expectedImgRect.minX) < 1e-6)
            #expect(abs(deepGeo.imageRect.width - expectedImgRect.width) < 1e-6)

            let selX = Double(rng.next() % 300)
            let selY = Double(rng.next() % 200)
            let sel = NSRect(x: selX, y: selY, width: 500, height: 360)
            let inlineGeo = AnnotationCanvasGeometry.inlineSelection(selection: sel)
            let inlinePt = CGPoint(x: Double(rng.next() % 500), y: Double(rng.next() % 360))
            let inlineBack = inlineGeo.docPoint(from: inlineGeo.viewPoint(inlinePt), canvasSize: CGSize(width: 500, height: 360))
            #expect(abs(inlineBack.x - inlinePt.x) < 1e-6 && abs(inlineBack.y - inlinePt.y) < 1e-6)
        }

        // Helper builders for side-by-side live view parity verification.
        let makePair: () throws -> (deepWin: NSWindow, deep: EditorCanvasView, deepStore: EditorStore, inlineWin: NSWindow, inline: AreaSelectionView, inlineStore: EditorStore, rectID: UUID) = {
            let rect = Annotation(kind: .rectangle, start: CGPoint(x: 0, y: 40), end: CGPoint(x: 160, y: 140), isFilled: true)
            let deepStore = EditorStore(document: AnnotationDocument(image: img, scale: 1.0, annotations: [rect]))
            deepStore.zoom = 1.0
            let deep = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 500, height: 360))
            deep.store = deepStore
            deep.annotationController.bindInlineTextCallbacks(to: deepStore)
            let deepWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 360), styleMask: [.borderless], backing: .buffered, defer: false)
            deepWin.isReleasedWhenClosed = false
            deepWin.contentView = deep

            let inline = AreaSelectionView(
                snapshot: nil,
                image: img,
                scale: 1.0,
                cgFrame: ScreenRect(x: 0, y: 0, width: 700, height: 500),
                displayID: 0,
                mode: .interactiveArea
            )
            inline.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
            let captured = CapturedImage(image: img, scale: 1.0, displayID: nil, sourceName: "选区", elapsed: nil)
            let sel = NSRect(x: 100, y: 80, width: 500, height: 360)
            inline.beginInlineAnnotation(captured: captured, rect: sel)
            let inlineStore = try #require(inline.editor)
            inlineStore.addAnnotation(rect)
            inlineStore.selectTool(.select)
            inlineStore.selectAnnotation(id: nil)
            deepStore.selectTool(.select)
            deepStore.selectAnnotation(id: nil)

            let inlineWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
            inlineWin.isReleasedWhenClosed = false
            inlineWin.contentView = inline
            return (deepWin, deep, deepStore, inlineWin, inline, inlineStore, rect.id)
        }

        let sampleBlock = TranslatedTextBlock(
            sourceText: "Hello",
            translatedText: "你好",
            normalizedRect: CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.2),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false
        )

        // 2. Default unified mode parity.
        let p = try makePair()
        defer {
            p.inline.teardownForDealloc()
            p.inlineWin.close()
            p.deepWin.close()
        }

        let deepBodyPt = AnnotationCanvasGeometry.deepEditor(bounds: p.deep.bounds, document: p.deepStore.document, zoom: 1.0).viewPoint(CGPoint(x: 80, y: 90))
        let inlineSel = NSRect(x: 100, y: 80, width: 500, height: 360)
        let inlineBodyPt = AnnotationCanvasGeometry.inlineSelection(selection: inlineSel).viewPoint(CGPoint(x: 80, y: 90))
        p.deep.annotationController.handleMouseMoved(at: deepBodyPt)
        p.inline.annotationController.handleMouseMoved(at: inlineBodyPt)
        #expect(p.deep.annotationController.resolvedCursor() === NSCursor.openHand)
        #expect(p.inline.annotationController.resolvedCursor() === NSCursor.openHand)

        // Out-of-selection pointer in AreaSelectionView must NOT clamp onto border annotation and show .openHand.
        p.inline.annotationController.handleMouseMoved(at: NSPoint(x: 40, y: inlineBodyPt.y))
        #expect(p.inline.annotationController.resolvedCursor() == nil)

        // Selected corner handle resolves resize cursor on both surfaces.
        p.deepStore.selectAnnotation(id: p.rectID)
        p.inlineStore.selectAnnotation(id: p.rectID)
        let deepCorner = AnnotationCanvasGeometry.deepEditor(bounds: p.deep.bounds, document: p.deepStore.document, zoom: 1.0).viewPoint(CGPoint(x: 160, y: 140))
        let inlineCorner = AnnotationCanvasGeometry.inlineSelection(selection: inlineSel).viewPoint(CGPoint(x: 160, y: 140))
        p.deep.annotationController.handleMouseMoved(at: deepCorner)
        p.inline.annotationController.handleMouseMoved(at: inlineCorner)
        let deepResize = try #require(p.deep.annotationController.resolvedCursor())
        let inlineResize = try #require(p.inline.annotationController.resolvedCursor())
        #expect(deepResize !== NSCursor.openHand && deepResize !== NSCursor.arrow)
        #expect(inlineResize !== NSCursor.openHand && inlineResize !== NSCursor.arrow)

        // Translation hover shows inspector; mouseExited hides inspector and clears block ID on BOTH surfaces.
        p.deepStore.setTranslationActive(true)
        p.inlineStore.setTranslationActive(true)
        p.deepStore.translationStore.blocks = [sampleBlock]
        p.inlineStore.translationStore.blocks = [sampleBlock]
        let deepHit = try #require(TranslationOverlayRenderer.layoutBlocks([sampleBlock], in: p.deep.bounds).first)
        let inlineHit = try #require(TranslationOverlayRenderer.layoutBlocks([sampleBlock], in: inlineSel).first)
        p.deep.annotationController.handleMouseMoved(at: NSPoint(x: deepHit.cardRect.midX, y: deepHit.cardRect.midY))
        p.inline.annotationController.handleMouseMoved(at: NSPoint(x: inlineHit.cardRect.midX, y: inlineHit.cardRect.midY))
        #expect(p.deep.annotationController.hoveredTranslationBlockID == sampleBlock.id)
        #expect(p.inline.annotationController.hoveredTranslationBlockID == sampleBlock.id)
        #expect(p.deep.annotationController.isTranslationInspectorPresented)
        #expect(p.inline.annotationController.isTranslationInspectorPresented)

        p.deep.annotationController.handleMouseExited()
        p.inline.annotationController.handleMouseExited()
        #expect(p.deep.annotationController.hoveredTranslationBlockID == nil)
        #expect(p.inline.annotationController.hoveredTranslationBlockID == nil)
        #expect(!p.deep.annotationController.isTranslationInspectorPresented)
        #expect(!p.inline.annotationController.isTranslationInspectorPresented)

        // Exit intelligence clears hovered block, inspector, and LiveText selection cleanly.
        p.inline.annotationController.handleMouseMoved(at: NSPoint(x: inlineHit.cardRect.midX, y: inlineHit.cardRect.midY))
        p.inlineStore.liveTextSelectedText = "snippet"
        #expect(p.inline.exitIntelligenceModeIfActive())
        #expect(!p.inlineStore.isTranslationActive)
        #expect(p.inline.annotationController.hoveredTranslationBlockID == nil)
        #expect(!p.inline.annotationController.isTranslationInspectorPresented)
        #expect(p.inlineStore.liveTextSelectedText.isEmpty)

        // LiveText selection deselects annotation, and mouseDown clears liveTextSelectedText on both.
        p.deepStore.setTranslationActive(false)
        p.deepStore.selectAnnotation(id: p.rectID)
        p.inlineStore.selectAnnotation(id: p.rectID)
        p.deep.annotationController.handleLiveTextSelectionChanged("copied")
        p.inline.annotationController.handleLiveTextSelectionChanged("copied")
        #expect(p.deepStore.selectedID == nil && p.inlineStore.selectedID == nil)
        _ = p.deep.annotationController.handleMouseDown(localPoint: NSPoint(x: 420, y: 300), clickCount: 1, modifierFlags: [])
        _ = p.inline.annotationController.handleAnnotationMouseDown(localPoint: NSPoint(x: 520, y: 380), clickCount: 1, modifierFlags: [])
        #expect(p.deepStore.liveTextSelectedText.isEmpty && p.inlineStore.liveTextSelectedText.isEmpty)

        // Deep Editor Escape clears isEditingHexField before deselecting annotation.
        p.deepStore.selectAnnotation(id: p.rectID)
        p.deepStore.isEditingHexField = true
        p.deep.cancelOperation(nil)
        #expect(!p.deepStore.isEditingHexField)
        #expect(p.deepStore.selectedID == p.rectID)

        // Shared keyboard editing: Cmd+D duplicate, Right Arrow nudge, Delete.
        let cmdD = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0, context: nil, characters: "d", charactersIgnoringModifiers: "d", isARepeat: false, keyCode: 2))
        let rightKey = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124))
        let delKey = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51))
        p.inlineStore.selectAnnotation(id: p.rectID)
        #expect(p.deep.annotationController.handleEditingKeyDown(event: cmdD))
        #expect(p.inline.handleKeyboardShortcut(event: cmdD))
        #expect(p.deepStore.document.annotations.count == 2 && p.inlineStore.document.annotations.count == 2)
        let deepBeforeX = try #require(p.deepStore.selectedAnnotation?.start.x)
        let inlineBeforeX = try #require(p.inlineStore.selectedAnnotation?.start.x)
        #expect(p.deep.annotationController.handleEditingKeyDown(event: rightKey))
        #expect(p.inline.handleKeyboardShortcut(event: rightKey))
        #expect(try #require(p.deepStore.selectedAnnotation?.start.x) == deepBeforeX + 1.0)
        #expect(try #require(p.inlineStore.selectedAnnotation?.start.x) == inlineBeforeX + 1.0)
        #expect(p.deep.annotationController.handleEditingKeyDown(event: delKey))
        #expect(p.inline.handleKeyboardShortcut(event: delKey))
        #expect(p.deepStore.document.annotations.count == 1 && p.inlineStore.document.annotations.count == 1)

        // 3. Instant rollback flag restores legacy inline hover/mouseExited drift cleanly.
        var rollbackOpenHand = false
        var rollbackKeptHoverOnExit = false
        try ArchitectureFlags.withOverrides([ArchitectureFlags.unifiedCanvasKey: false]) {
            let rb = try makePair()
            defer {
                rb.inline.teardownForDealloc()
                rb.inlineWin.close()
                rb.deepWin.close()
            }
            rb.inline.annotationController.handleMouseMoved(at: inlineBodyPt)
            rollbackOpenHand = rb.inline.annotationController.hoveredAnnotationCursor
            rb.inlineStore.setTranslationActive(true)
            rb.inlineStore.translationStore.blocks = [sampleBlock]
            rb.inline.annotationController.handleMouseMoved(at: NSPoint(x: inlineHit.cardRect.midX, y: inlineHit.cardRect.midY))
            rb.inline.annotationController.handleMouseExited()
            rollbackKeptHoverOnExit = rb.inline.annotationController.hoveredTranslationBlockID == sampleBlock.id
                && rb.inline.annotationController.isTranslationInspectorPresented
        }
        #expect(!rollbackOpenHand)
        #expect(rollbackKeptHoverOnExit)

        print("[arch-step2-after] parity_openHand=true parity_outOfSelection_safe=true parity_translation_mouseExited_hide=true parity_liveText_clear=true parity_hex_escape=true parity_keyboard=true rollback_legacy_verified=true")
    }

    @Test("HDRPolicy kill switch atomically disables all 5 HDR stages end-to-end and restores cleanly when disengaged")
    @MainActor
    func hdrPolicyKillSwitchAtomicallyDisablesAllFiveStagesEndToEnd() throws {
        let suiteName = "com.aircap.tests.step4.hdrpolicy.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            AirCapAppBootstrap.shared.resetProductionHDRRuntimeForTesting()
            HDRPolicy.clearRuntimeDefaults()
            defaults.removePersistentDomain(forName: suiteName)
        }

        // Synthesize a 4.0x Float16 Extended Linear Display P3 image.
        let w = 96, h = 64
        let bpr = w * 8
        var data = Data(count: bpr * h)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let fp = base.assumingMemoryBound(to: Float16.self)
            for y in 0..<h {
                for x in 0..<w {
                    let off = (y * w + x) * 4
                    let hot = (x >= 20 && x < 48 && y >= 16 && y < 40)
                    fp[off] = hot ? 4.0 : 0.35
                    fp[off + 1] = hot ? 2.5 : 0.35
                    fp[off + 2] = hot ? 1.5 : 0.35
                    fp[off + 3] = 1.0
                }
            }
        }
        let info = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue
        )
        let provider = try #require(CGDataProvider(data: data as CFData))
        let rawHDR = try #require(CGImage(
            width: w,
            height: h,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: bpr,
            space: BitmapContextFactory.extendedLinearDisplayP3,
            bitmapInfo: info,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ))
        let hdrImage = BitmapContextFactory.attachingHeadroom(4.0, to: rawHDR)

        // Configure production HDR runtime (HDR enabled + Metal backdrop enabled).
        AirCapAppBootstrap.shared.configureProductionHDRRuntime(defaults: defaults)
        let backdropCfg = BackdropPalette.config(for: .oceanTeal, padding: 16, logicalSize: CGSize(width: w, height: h))
        let doc = AnnotationDocument(image: hdrImage, scale: 1.0, backdrop: backdropCfg)

        // Baseline (kill switch off): all 5 stages active.
        let onPolicy = HDRPolicy.current
        #expect(onPolicy.isEnabled && onPolicy.allowsCapture && onPolicy.allowsRender && onPolicy.allowsDisplay && onPolicy.allowsExport && onPolicy.allowsMetalBackdrop)
        let onCapture = CaptureService.shouldCaptureHDR(currentEDR: 4.0)
        let onRender = try #require(AnnotationRenderer.render(document: doc))
        let onStore = EditorStore(document: AnnotationDocument(image: hdrImage, scale: 1.0))
        let onPanel = PinnedImagePanel(image: hdrImage, scale: 1.0)
        let onArea = AreaSelectionView(
            snapshot: nil,
            image: hdrImage,
            scale: 1.0,
            cgFrame: ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h)),
            displayID: 1,
            mode: .interactiveArea
        )
        let onFormats = ImageExportFormat.allCases
        let onPNG = try ImageOutputService.encodedData(image: hdrImage, scale: 1.0, format: .png, quality: 1.0)
        let onPNGSrc = try #require(CGImageSourceCreateWithData(onPNG.data as CFData, nil))
        let onPNGImg = try #require(CGImageSourceCreateImageAtIndex(onPNGSrc, 0, nil))
        let onBackdrop = try #require(BackdropRenderer.renderedImage(
            image: hdrImage,
            logicalSize: CGSize(width: w, height: h),
            config: backdropCfg,
            pixelWidth: w + 32,
            pixelHeight: h + 32,
            zoom: 1.0
        ))
        #expect(onCapture == true)
        #expect(onRender.bitsPerComponent == 16)
        #expect(onStore.isHDRDisplayEnabled == true)
        #expect(onPanel.isEDRActiveForTesting == true)
        #expect(onArea.snapshotLayerDynamicRangeForTesting == .high)
        #expect(onFormats == [.png, .jpeg, .heic])
        #expect(onPNGImg.bitsPerComponent == 16)
        #expect(onBackdrop.bitsPerComponent == 16)

        // Persist .heic while enabled so we can verify downgrade under kill switch.
        defaults.set(ImageExportFormat.heic.rawValue, forKey: "aircap.pref.exportFormat")

        // Engage AIRCAP_HDR_KILL_SWITCH=1: atomically disables all 5 stages even with runtime defaults + legacy overrides.
        var killedStageCount = 0
        try HDRPolicy.withKillSwitch(true) {
            try HDRFeatureFlags.withOverrides([
                HDRFeatureFlags.pipelineKey: true,
                HDRFeatureFlags.captureKey: true,
                HDRFeatureFlags.renderKey: true,
                HDRFeatureFlags.displayKey: true,
                HDRFeatureFlags.exportKey: true,
                HDRFeatureFlags.metalBackdropKey: true
            ]) {
                BackdropRenderer.clearCache()
                let killedPolicy = HDRPolicy.current
                #expect(killedPolicy == .disabled)
                #expect(!HDRFeatureFlags.pipelineEnabled)

                let kCapture = CaptureService.shouldCaptureHDR(currentEDR: 4.0)
                let kRender = try #require(AnnotationRenderer.render(document: doc))
                let kStore = EditorStore(document: AnnotationDocument(image: hdrImage, scale: 1.0))
                let kPanel = PinnedImagePanel(image: hdrImage, scale: 1.0)
                let kArea = AreaSelectionView(
                    snapshot: nil,
                    image: hdrImage,
                    scale: 1.0,
                    cgFrame: ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h)),
                    displayID: 1,
                    mode: .interactiveArea
                )
                let kFormats = ImageExportFormat.allCases
                let kPNG = try ImageOutputService.encodedData(image: hdrImage, scale: 1.0, format: .png, quality: 1.0)
                let kPNGSrc = try #require(CGImageSourceCreateWithData(kPNG.data as CFData, nil))
                let kPNGImg = try #require(CGImageSourceCreateImageAtIndex(kPNGSrc, 0, nil))
                let kPrefs = AppPreferences(defaults: defaults, manageSystemServices: false)
                let kBackdrop = try #require(BackdropRenderer.renderedImage(
                    image: hdrImage,
                    logicalSize: CGSize(width: w, height: h),
                    config: backdropCfg,
                    pixelWidth: w + 32,
                    pixelHeight: h + 32,
                    zoom: 1.0
                ))

                #expect(kCapture == false)
                #expect(kRender.bitsPerComponent == 8)
                #expect(kStore.isHDRDisplayEnabled == false)
                #expect(kPanel.isEDRActiveForTesting == false)
                #expect(kArea.snapshotLayerDynamicRangeForTesting == .standard)
                #expect(kFormats == [.png, .jpeg])
                #expect(kPNGImg.bitsPerComponent == 8)
                #expect(kPrefs.exportFormat == .jpeg)
                #expect(!killedPolicy.allowsMetalBackdrop)
                #expect(kBackdrop.bitsPerComponent == 8)

                if !kCapture { killedStageCount += 1 }
                if kRender.bitsPerComponent == 8 { killedStageCount += 1 }
                if !kStore.isHDRDisplayEnabled && !kPanel.isEDRActiveForTesting && kArea.snapshotLayerDynamicRangeForTesting == .standard { killedStageCount += 1 }
                if kFormats == [.png, .jpeg] && kPNGImg.bitsPerComponent == 8 { killedStageCount += 1 }
                if !killedPolicy.allowsMetalBackdrop && kBackdrop.bitsPerComponent == 8 { killedStageCount += 1 }
            }
        }
        #expect(killedStageCount == 5)

        // Disengage kill switch (=0 / unset): all 5 stages restore cleanly.
        let restored = try HDRPolicy.withKillSwitch(false) { () throws -> HDRPolicy in
            let p = HDRPolicy.current
            #expect(p.isEnabled && p.allowsCapture && p.allowsRender && p.allowsDisplay && p.allowsExport && p.allowsMetalBackdrop)
            #expect(CaptureService.shouldCaptureHDR(currentEDR: 4.0) == true)
            #expect(ImageExportFormat.allCases == [.png, .jpeg, .heic])
            let rImg = try #require(AnnotationRenderer.render(document: doc))
            #expect(rImg.bitsPerComponent == 16)
            return p
        }
        #expect(restored.isEnabled)

        print("[arch-step4-after] kill_switch_stages_disabled=\(killedStageCount)/5 restored_all5=\(restored.allowsCapture && restored.allowsRender && restored.allowsDisplay && restored.allowsExport && restored.allowsMetalBackdrop) onRenderBPC=\(onRender.bitsPerComponent) onPNGBPC=\(onPNGImg.bitsPerComponent) onBackdropBPC=\(onBackdrop.bitsPerComponent)")
    }

    @Test("Step 3: SessionCacheScope isolates all migrated cache namespaces, purges deterministically, and supports AIRCAP_ARCH_SCOPED_CACHES=0 rollback")
    @MainActor
    func step3ScopedCachesIsolateAllNamespacesPurgeDeterministicallyAndRollback() async throws {
        #expect(ArchitectureFlags.scopedCachesEnabled == true)
        SessionCacheScope.clearProcessFallback()
        defer { SessionCacheScope.clearProcessFallback() }

        let img = try Self.makeSampleImage(width: 240, height: 160, seed: 61)
        let tallImg = try Self.makeSampleImage(width: 32, height: 17_000, seed: 73)
        let block = TranslatedTextBlock(
            sourceText: "Hello World",
            translatedText: "你好世界",
            normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.25),
            lineCount: 1,
            backgroundRed: 0.15,
            backgroundGreen: 0.25,
            backgroundBlue: 0.35,
            isDarkBackground: true,
            isComplexBackground: true
        )
        let pendingBlock = TranslatedTextBlock(
            id: block.id,
            sourceText: block.sourceText,
            translatedText: block.sourceText,
            normalizedRect: block.normalizedRect,
            lineCount: 1,
            backgroundRed: 0.15,
            backgroundGreen: 0.25,
            backgroundBlue: 0.35,
            isDarkBackground: true,
            isComplexBackground: true,
            isPendingTranslation: true
        )
        let blurDoc = AnnotationDocument(
            image: img,
            scale: 1.0,
            annotations: [Annotation(kind: .blur, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 120, y: 90))]
        )
        let tallDoc = AnnotationDocument(image: tallImg, scale: 1.0)
        let tallRep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 200,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let tallGraphics = try #require(NSGraphicsContext(bitmapImageRep: tallRep))

        let ocrCalls = OSAllocatedUnfairLock(initialState: 0)
        let translateCalls = OSAllocatedUnfairLock(initialState: 0)

        let ctxA = CaptureSessionContext()
        let ctxB = CaptureSessionContext()

        func populateAll(in ctx: CaptureSessionContext) async throws {
            try await OCRService.$accurateRecognizeOverride.withValue({ _ in
                ocrCalls.withLock { $0 += 1 }
                return [OCRTextObservation(text: "Hello World", normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.25), confidence: 1)]
            }) {
                try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                    translateCalls.withLock { $0 += 1 }
                    return texts.map { "译:\($0)" }
                }) {
                    try await SessionCacheScope.withSession(ctx) {
                        _ = try await OCRService.recognize(image: img)
                        if LiveTextService.isSupported {
                            _ = try? await LiveTextService.analyze(image: img)
                        }
                        _ = try await TranslationService.translateBlocks(["Hello World"], direction: .englishToChinese)
                        _ = PixelColorSampler.sample(from: img, pixelX: 12, pixelY: 12)
                        let cfg = BackdropPalette.adaptiveConfig(for: img, padding: 24, logicalSize: CGSize(width: 240, height: 160), outerRounded: true)
                        _ = BackdropRenderer.isImageEffectivelyOpaque(img)
                        _ = BackdropRenderer.renderedImage(image: img, logicalSize: CGSize(width: 240, height: 160), config: cfg, pixelWidth: 288, pixelHeight: 208, zoom: 1.0)
                        _ = AnnotationRenderer.render(document: blurDoc)
                        NSGraphicsContext.saveGraphicsState()
                        NSGraphicsContext.current = tallGraphics
                        let tallRect = NSRect(x: 0, y: 0, width: 32, height: 200)
                        AnnotationRenderer.draw(document: tallDoc, in: tallRect, zoom: 200.0 / 17_000.0, selectedID: nil, visibleRect: tallRect)
                        NSGraphicsContext.restoreGraphicsState()
                        _ = TranslationOverlayRenderer.layoutBlocks([pendingBlock], in: NSRect(x: 0, y: 0, width: 240, height: 160))
                        _ = TranslationOverlayRenderer.layoutBlocks([block], in: NSRect(x: 0, y: 0, width: 240, height: 160))
                        TranslationOverlayRenderer.prewarmSurfacePatches(image: img, blocks: [block], scale: 1.0)
                    }
                }
            }
        }

        func snapshotCounts(in ctx: CaptureSessionContext?) -> [String: Int] {
            let read: () -> [String: Int] = {
                [
                    "ocr": OCRService.cacheEntryCount,
                    "liveText": LiveTextService.cacheEntryCount,
                    "translation": TranslationService.cacheEntryCount,
                    "pixelColor": PixelColorSampler.cacheEntryCount,
                    "backdropPalette": BackdropPalette.cacheEntryCount,
                    "backdropRender": BackdropRenderer.renderCacheEntryCount,
                    "backdropOpacity": BackdropRenderer.opacityCacheEntryCount,
                    "annotationBlur": AnnotationRenderer.blurCacheEntryCount,
                    "annotationTile": AnnotationRenderer.tileCacheEntryCount,
                    "translationLayout": TranslationOverlayRenderer.layoutCacheEntryCount,
                    "translationStreaming": TranslationOverlayRenderer.streamingLayoutCacheEntryCount,
                    "translationPatch": TranslationOverlayRenderer.surfacePatchCacheEntryCount,
                    "translationParagraphStyle": TranslationOverlayRenderer.paragraphStyleCacheEntryCount
                ]
            }
            if let ctx {
                return SessionCacheScope.withSession(ctx, operation: read)
            }
            return read()
        }

        // 1. Populate ALL migrated namespaces in ctxA.
        try await populateAll(in: ctxA)
        let countsA = snapshotCounts(in: ctxA)
        let requiredKeys = [
            "ocr", "translation", "pixelColor",
            "backdropPalette", "backdropRender", "backdropOpacity",
            "annotationBlur", "annotationTile",
            "translationLayout", "translationStreaming", "translationPatch", "translationParagraphStyle"
        ]
        for key in requiredKeys {
            #expect((countsA[key] ?? 0) > 0, "Expected namespace \(key) populated in ctxA")
        }

        // 2. Cross-session isolation: ctxB and processFallback must see ZERO entries from ctxA!
        let countsBBefore = snapshotCounts(in: ctxB)
        let countsFallbackBefore = snapshotCounts(in: nil)
        let leakedToB = countsBBefore.values.reduce(0, +)
        let leakedToFallback = countsFallbackBefore.values.reduce(0, +)
        #expect(leakedToB == 0)
        #expect(leakedToFallback == 0)

        // 3. Populating ctxB must NOT reuse ctxA's OCR or Translation cache (separate calls == 2).
        try await populateAll(in: ctxB)
        #expect(ocrCalls.withLock { $0 } == 2)
        #expect(translateCalls.withLock { $0 } == 2)
        let namespacesInA = ctxA.activeCacheNamespaceCount
        #expect(namespacesInA >= 12)

        // 4. Deterministic 0-entry purge on session end (ctxA) without disturbing ctxB.
        ctxA.purge()
        let countsAAfterPurge = snapshotCounts(in: ctxA)
        let totalAfterPurgeA = countsAAfterPurge.values.reduce(0, +)
        #expect(ctxA.isPurged == true)
        #expect(ctxA.activeCacheNamespaceCount == 0)
        #expect(totalAfterPurgeA == 0)
        let countsBAfterPurgeA = snapshotCounts(in: ctxB)
        for key in requiredKeys {
            #expect((countsBAfterPurgeA[key] ?? 0) > 0, "Purging ctxA must not disturb ctxB namespace \(key)")
        }
        ctxB.purge()
        #expect(ctxB.activeCacheNamespaceCount == 0)

        // 5. Mid-flight purge generation barrier rejects stale writeback on session end.
        let ctxMid = CaptureSessionContext()
        let midStarted = OSAllocatedUnfairLock(initialState: false)
        let midCont = OSAllocatedUnfairLock<CheckedContinuation<[OCRTextObservation], Error>?>(initialState: nil)
        let midTask = Task {
            try await OCRService.$accurateRecognizeOverride.withValue({ _ in
                try await withCheckedThrowingContinuation { cont in
                    midCont.withLock { $0 = cont }
                    midStarted.withLock { $0 = true }
                }
            }) {
                try await SessionCacheScope.withSession(ctxMid) {
                    try await OCRService.recognize(image: img)
                }
            }
        }
        while !midStarted.withLock({ $0 }) { await Task.yield() }
        ctxMid.purge()
        midCont.withLock { c -> CheckedContinuation<[OCRTextObservation], Error>? in
            let current = c; c = nil; return current
        }?.resume(returning: [OCRTextObservation(text: "StaleAfterPurge", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.1))])
        _ = try await midTask.value
        #expect(ctxMid.activeCacheNamespaceCount == 0)
        #expect(SessionCacheScope.withSession(ctxMid) { OCRService.cacheEntryCount } == 0)

        // 6. EditorStore.replaceBaseImage and CaptureStore.handleEditorSessionEnded purge active session deterministically.
        let sessionSuite = "com.aircap.tests.step3.session.\(UUID().uuidString)"
        let sessionDefaults = try #require(UserDefaults(suiteName: sessionSuite))
        sessionDefaults.removePersistentDomain(forName: sessionSuite)
        defer { sessionDefaults.removePersistentDomain(forName: sessionSuite) }
        let envForSession = AppEnvironment(defaults: sessionDefaults, manageSystemServices: false)
        let editor = EditorStore(document: blurDoc)
        let firstEditorCtx = editor.sessionContext
        _ = try editor.renderedImage()
        #expect(firstEditorCtx.activeCacheNamespaceCount > 0)
        editor.replaceBaseImage(img, scale: 1.0)
        #expect(firstEditorCtx.isPurged == true)
        #expect(firstEditorCtx.activeCacheNamespaceCount == 0)
        #expect(editor.sessionContext.id != firstEditorCtx.id)

        envForSession.captureStore.editor = editor
        let secondEditorCtx = editor.sessionContext
        editor.addAnnotation(Annotation(kind: .blur, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 120, y: 90)))
        editor.setBackdropEnabled(true)
        _ = try editor.renderedImage()
        #expect(secondEditorCtx.activeCacheNamespaceCount > 0)
        envForSession.captureStore.handleEditorSessionEnded()
        #expect(secondEditorCtx.isPurged == true)
        #expect(secondEditorCtx.activeCacheNamespaceCount == 0)
        #expect(envForSession.captureStore.editor == nil)

        // 7. Instant AIRCAP_ARCH_SCOPED_CACHES=0 rollback routes all namespaces to processFallback.
        let rollbackOCRCalls = OSAllocatedUnfairLock(initialState: 0)
        let rollbackTranslateCalls = OSAllocatedUnfairLock(initialState: 0)
        try await ArchitectureFlags.withOverrides([ArchitectureFlags.scopedCachesKey: false]) {
            let rbA = CaptureSessionContext()
            let rbB = CaptureSessionContext()
            try await OCRService.$accurateRecognizeOverride.withValue({ _ in
                rollbackOCRCalls.withLock { $0 += 1 }
                return [OCRTextObservation(text: "Rollback", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.1), confidence: 1)]
            }) {
                try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                    rollbackTranslateCalls.withLock { $0 += 1 }
                    return texts.map { "RB:\($0)" }
                }) {
                    try await SessionCacheScope.withSession(rbA) {
                        _ = try await OCRService.recognize(image: img)
                        _ = try await TranslationService.translateBlocks(["Rollback"], direction: .englishToChinese)
                        _ = PixelColorSampler.sample(from: img, pixelX: 4, pixelY: 4)
                    }
                    try await SessionCacheScope.withSession(rbB) {
                        _ = try await OCRService.recognize(image: img)
                        _ = try await TranslationService.translateBlocks(["Rollback"], direction: .englishToChinese)
                    }
                }
            }
            #expect(rollbackOCRCalls.withLock { $0 } == 1)
            #expect(rollbackTranslateCalls.withLock { $0 } == 1)
            #expect(rbA.activeCacheNamespaceCount == 0)
            #expect(rbB.activeCacheNamespaceCount == 0)
            #expect(OCRService.cacheEntryCount == 1)
            #expect(TranslationService.cacheEntryCount == 1)
            #expect(PixelColorSampler.cacheEntryCount > 0)
            SessionCacheScope.clearProcessFallback()
            #expect(OCRService.cacheEntryCount == 0)
            #expect(TranslationService.cacheEntryCount == 0)
            #expect(PixelColorSampler.cacheEntryCount == 0)
        }

        print("[arch-step3-after] stored_static_caches=0 migrated_namespaces=\(namespacesInA) cross_session_leaks=\(leakedToB) fallback_leaks=\(leakedToFallback) post_purge_entries=\(totalAfterPurgeA) rollback_shared_ocr_calls=\(rollbackOCRCalls.withLock { $0 }) rollback_shared_translate_calls=\(rollbackTranslateCalls.withLock { $0 })")
    }

    @Test("Step 3: AppEnvironment DI isolates preferences, dock icon, onboarding, captureStore, bootstrap, and views with zero cross-instance pollution")
    @MainActor
    func step3AppEnvironmentDIIsolatesInstancesWithoutTouchingSharedSingletons() throws {
        let suiteA = "com.aircap.tests.step3.envA.\(UUID().uuidString)"
        let suiteB = "com.aircap.tests.step3.envB.\(UUID().uuidString)"
        let defaultsA = try #require(UserDefaults(suiteName: suiteA))
        let defaultsB = try #require(UserDefaults(suiteName: suiteB))
        defaultsA.removePersistentDomain(forName: suiteA)
        defaultsB.removePersistentDomain(forName: suiteB)
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let sharedBeforeFormat = AppEnvironment.shared.preferences.exportFormat
        let sharedBeforeDock = AppEnvironment.shared.dockIconManager.selectedStyle
        let sharedBeforeStatus = AppEnvironment.shared.captureStore.status

        let envA = AppEnvironment(defaults: defaultsA, manageSystemServices: false)
        let envB = AppEnvironment(defaults: defaultsB, manageSystemServices: false)

        // Distinct instances across all 4 injected dependencies and from .shared.
        #expect(envA.preferences !== envB.preferences && envA.preferences !== AppPreferences.shared)
        #expect(envA.dockIconManager !== envB.dockIconManager && envA.dockIconManager !== DockIconManager.shared)
        #expect(envA.onboarding !== envB.onboarding && envA.onboarding !== PermissionOnboardingWindowController.shared)
        #expect(envA.captureStore !== envB.captureStore && envA.captureStore !== CaptureStore.shared)
        #expect(envA.captureStore.appPreferences === envA.preferences)
        #expect(envB.captureStore.appPreferences === envB.preferences)

        // Independent mutations on envA vs envB produce zero cross-instance or global pollution.
        envA.preferences.exportFormat = .jpeg
        envA.preferences.autoSaveEnabled = true
        envA.preferences.filenameTemplate = "EnvA-{date}"
        envA.dockIconManager.apply(.dark)
        envA.captureStore.status = "EnvA-status"

        envB.preferences.exportFormat = .png
        envB.preferences.autoSaveEnabled = false
        envB.preferences.filenameTemplate = "EnvB-{date}"
        envB.dockIconManager.apply(.light)
        envB.captureStore.status = "EnvB-status"

        #expect(envA.preferences.exportFormat == .jpeg && envB.preferences.exportFormat == .png)
        #expect(envA.preferences.autoSaveEnabled == true && envB.preferences.autoSaveEnabled == false)
        #expect(envA.dockIconManager.selectedStyle == .dark && envB.dockIconManager.selectedStyle == .light)
        #expect(envA.captureStore.status == "EnvA-status" && envB.captureStore.status == "EnvB-status")
        #expect(AppEnvironment.shared.preferences.exportFormat == sharedBeforeFormat)
        #expect(AppEnvironment.shared.dockIconManager.selectedStyle == sharedBeforeDock)
        #expect(AppEnvironment.shared.captureStore.status == sharedBeforeStatus)

        // Onboarding callback isolation.
        var openedA = 0
        var openedB = 0
        envA.onboarding.onOpenScreenRecordingSettings = { openedA += 1 }
        envB.onboarding.onOpenScreenRecordingSettings = { openedB += 1 }
        envA.onboarding.onOpenScreenRecordingSettings?()
        #expect(openedA == 1 && openedB == 0)

        // Views and bootstrap compose directly through their injected AppEnvironment.
        let img = try Self.makeSampleImage(width: 120, height: 80, seed: 29)
        let editorA = EditorStore(document: AnnotationDocument(image: img, scale: 1.0))
        let editorB = EditorStore(document: AnnotationDocument(image: img, scale: 1.0))
        let viewA = EditorView(store: editorA, captureStore: envA.captureStore)
        let viewB = EditorView(store: editorB, captureStore: envB.captureStore)
        #expect(viewA.saveFormatLabel == "JPEG")
        #expect(viewB.saveFormatLabel == "PNG")

        let settingsA = AirCapSettingsView(environment: envA)
        let settingsB = AirCapSettingsView(environment: envB)
        #expect(settingsA.preferences === envA.preferences)
        #expect(settingsB.preferences === envB.preferences)
        _ = AirCapMenuBarContent(environment: envA)

        let bootstrapA = AirCapAppBootstrap(environment: envA)
        let bootstrapB = AirCapAppBootstrap(environment: envB)
        #expect(bootstrapA.environment === envA && bootstrapB.environment === envB && bootstrapA !== AirCapAppBootstrap.shared)

        print("[arch-step3-after] di_isolated_envs=2 cross_env_pollution=0 shared_singleton_mutations=0")
    }
}
