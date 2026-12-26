@testable import AirCapCore
import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import Carbon.HIToolbox
import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageProcessingKit
import SwiftUI
import Testing
@testable import VisionIntelKit
import os

private struct HighlighterSplitMix64 {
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
    private func makeWave2Image(width: Int = 400, height: Int = 260, red: CGFloat = 0.92) throws -> CGImage {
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
        ctx.setFillColor(CGColor(red: red, green: 0.94, blue: 0.96, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    private func makeInteractionEngine() -> CanvasInteractionEngine {
        CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 },
            onCanvasNeedsDisplay: nil
        )
    }

    // W2-T3-1: Text-snapped highlighter allows select/recolor/delete/undo and forbids drag/Option-clone/nudge/duplicate
    @Test
    func textSnappedHighlighterIsSelectableRecolorableDeletableAndCannotBeDraggedOrNudged() throws {
        let img = try makeWave2Image()
        let origRects = [CGRect(x: 60, y: 90, width: 160, height: 22)]
        let snapped = Annotation(
            kind: .highlighter,
            start: CGPoint(x: 60, y: 90),
            end: CGPoint(x: 220, y: 112),
            color: RGBAColor(red: 1.0, green: 0.94, blue: 0.28, alpha: 1.0),
            lineWidth: 24,
            highlightRects: origRects
        )
        let store = EditorStore(document: AnnotationDocument(image: img, scale: 1, annotations: [snapped]))
        let engine = makeInteractionEngine()
        store.selectTool(.select)

        // 1. Clicking & dragging in .select selects it without moving or pushing spurious undo
        engine.begin(at: CGPoint(x: 120, y: 100), in: store, optionClone: false) { _ in }
        engine.update(to: CGPoint(x: 190, y: 150), square: false, fromCenter: false, bypassSnap: true, in: store)
        engine.finish(in: store, isInlineTextActive: false)

        #expect(store.inspectorState.selectedID == snapped.id)
        #expect(store.document.annotations.count == 1)
        #expect(store.document.annotations[0].payload == snapped.payload)
        #expect(!store.canUndo)

        // 2. Option+drag does NOT clone or move a text-snapped highlighter
        engine.begin(at: CGPoint(x: 120, y: 100), in: store, optionClone: true) { _ in }
        engine.update(to: CGPoint(x: 180, y: 140), square: false, fromCenter: false, bypassSnap: true, in: store)
        engine.finish(in: store, isInlineTextActive: false)

        #expect(store.document.annotations.count == 1)
        #expect(store.document.annotations[0].payload == snapped.payload)
        #expect(!store.canUndo)

        // 3. Arrow nudge and duplicate are no-ops on text-snapped highlighter
        store.nudgeSelectedAnnotation(dx: 12, dy: -8)
        #expect(store.document.annotations[0].payload == snapped.payload)
        #expect(!store.canUndo)
        #expect(store.duplicateSelectedAnnotation() == nil)
        #expect(store.document.annotations.count == 1)

        // 4. Recolor, delete, and undo/redo work cleanly
        store.inspectorState.color = Color(.sRGB, red: 0.2, green: 0.8, blue: 0.3, opacity: 1.0)
        store.applyLiveColor()
        #expect(abs(store.document.annotations[0].color.green - 0.8) < 0.02)
        #expect(store.canUndo)

        store.deleteSelected()
        #expect(store.document.annotations.isEmpty)

        store.undo()
        #expect(store.document.annotations.count == 1)
        #expect(store.document.annotations[0].payload == snapped.payload)
    }

    // W2-T3-1: Freehand non-snapped highlighter remains freely draggable, nudgeable, and duplicatable
    @Test
    func freehandHighlighterRemainsFreelyDraggableNudgeableAndDuplicatable() throws {
        let img = try makeWave2Image()
        let freehand = Annotation(
            kind: .highlighter,
            start: CGPoint(x: 60, y: 90),
            end: CGPoint(x: 180, y: 90),
            lineWidth: 20,
            points: [CGPoint(x: 60, y: 90), CGPoint(x: 180, y: 90)]
        )
        #expect(!freehand.isPositionLocked)

        let store = EditorStore(document: AnnotationDocument(image: img, scale: 1, annotations: [freehand]))
        let engine = makeInteractionEngine()
        store.selectTool(.select)

        engine.begin(at: CGPoint(x: 100, y: 90), in: store, optionClone: false) { _ in }
        engine.update(to: CGPoint(x: 125, y: 110), square: false, fromCenter: false, bypassSnap: true, in: store)
        engine.finish(in: store, isInlineTextActive: false)

        guard case .highlighter(let movedPoints, _, _) = store.document.annotations[0].payload else {
            Issue.record("Expected highlighter payload")
            return
        }
        #expect(abs(movedPoints[0].x - 85) < 1e-4)
        #expect(abs(movedPoints[0].y - 110) < 1e-4)
        #expect(store.canUndo)

        store.nudgeSelectedAnnotation(dx: 10, dy: -5)
        guard case .highlighter(let nudgedPoints, _, _) = store.document.annotations[0].payload else {
            Issue.record("Expected highlighter payload")
            return
        }
        #expect(abs(nudgedPoints[0].x - 95) < 1e-4)
        #expect(abs(nudgedPoints[0].y - 105) < 1e-4)

        let dup = try #require(store.duplicateSelectedAnnotation())
        #expect(dup.id != freehand.id)
        #expect(store.document.annotations.count == 2)
    }

    // W2-T3-2: Drawing tools starting over existing highlighter create a new annotation instead of grabbing it
    @Test
    func drawingToolsOverExistingHighlighterCreateNewAnnotationInsteadOfGrabbing() throws {
        let img = try makeWave2Image()
        let origRects = [CGRect(x: 60, y: 90, width: 220, height: 24)]
        let snapped = Annotation(
            kind: .highlighter,
            start: CGPoint(x: 60, y: 90),
            end: CGPoint(x: 280, y: 114),
            lineWidth: 24,
            highlightRects: origRects
        )
        let drawingTools: [EditorTool] = [
            .rectangle,
            .ellipse,
            .arrow,
            .freehand,
            .text,
            .counter,
            .highlighter
        ]

        for tool in drawingTools {
            let store = EditorStore(document: AnnotationDocument(image: img, scale: 1, annotations: [snapped]))
            let engine = makeInteractionEngine()
            store.selectTool(tool)

            var startedDraft = false
            engine.begin(at: CGPoint(x: 120, y: 102), in: store, optionClone: false) { _ in
                startedDraft = true
            }
            if tool == .text {
                #expect(startedDraft)
                #expect(store.document.annotations.count == 2)
            } else if tool == .counter {
                engine.finish(in: store, isInlineTextActive: false)
                #expect(store.document.annotations.count == 2)
            } else {
                #expect(engine.creating)
                engine.update(to: CGPoint(x: 190, y: 132), square: false, fromCenter: false, bypassSnap: true, in: store)
                engine.finish(in: store, isInlineTextActive: false)
                #expect(store.document.annotations.count == 2)
            }
            #expect(store.document.annotations[0].id == snapped.id)
            #expect(store.document.annotations[0].payload == snapped.payload)
        }
    }

    // W2-T3-1 & W2-T3-2 Property: 150 seeded trials verifying highlighter lock and drawing creation invariants
    @Test
    func property_highlighterLockAndToolCreationInvariant() throws {
        let img = try makeWave2Image(width: 500, height: 340)
        var rng = HighlighterSplitMix64(seed: 0x2302_0002)
        let drawingTools: [EditorTool] = [.rectangle, .ellipse, .arrow, .freehand, .text, .counter, .highlighter]

        for _ in 0..<150 {
            let x = rng.nextDouble(in: 40...180)
            let y = rng.nextDouble(in: 40...180)
            let w = rng.nextDouble(in: 80...180)
            let h = rng.nextDouble(in: 18...26)

            let snapped = Annotation(
                kind: .highlighter,
                start: CGPoint(x: x, y: y),
                end: CGPoint(x: x + w, y: y + h),
                lineWidth: h,
                highlightRects: [CGRect(x: x, y: y, width: w, height: h)]
            )
            let free = Annotation(
                kind: .highlighter,
                start: CGPoint(x: x, y: y + 60),
                end: CGPoint(x: x + w, y: y + 60),
                lineWidth: h,
                points: [CGPoint(x: x, y: y + 60), CGPoint(x: x + w, y: y + 60)]
            )

            let store = EditorStore(document: AnnotationDocument(image: img, scale: 1, annotations: [snapped, free]))
            let engine = makeInteractionEngine()
            store.selectTool(.select)

            let dx = rng.nextDouble(in: -20...20)
            let dy = rng.nextDouble(in: -20...20)
            let hitSnapped = CGPoint(x: x + w * 0.5, y: y + h * 0.5)
            engine.begin(at: hitSnapped, in: store, optionClone: rng.nextBool()) { _ in }
            engine.update(to: CGPoint(x: hitSnapped.x + dx, y: hitSnapped.y + dy), square: false, fromCenter: false, bypassSnap: true, in: store)
            engine.finish(in: store, isInlineTextActive: false)

            #expect(store.document.annotations[0].payload == snapped.payload)
            store.selectAnnotation(id: snapped.id)
            store.nudgeSelectedAnnotation(dx: 5, dy: 5)
            #expect(store.document.annotations[0].payload == snapped.payload)

            // Freehand highlighter moves by exact drag delta
            let hitFree = CGPoint(x: x + w * 0.5, y: y + 60)
            engine.begin(at: hitFree, in: store, optionClone: false) { _ in }
            engine.update(to: CGPoint(x: hitFree.x + dx, y: hitFree.y + dy), square: false, fromCenter: false, bypassSnap: true, in: store)
            engine.finish(in: store, isInlineTextActive: false)
            guard case .highlighter(let freePoints, _, _) = store.document.annotations[1].payload else {
                Issue.record("Expected highlighter payload")
                return
            }
            #expect(abs(freePoints[0].x - (x + dx)) < 1e-4)
            #expect(abs(freePoints[0].y - (y + 60 + dy)) < 1e-4)

            // Any drawing tool over snapped highlighter creates a new annotation
            let tool = rng.pick(drawingTools)
            store.selectTool(tool)
            let beforeCount = store.document.annotations.count
            engine.begin(at: hitSnapped, in: store, optionClone: false) { _ in }
            if tool == .text || tool == .counter {
                if tool == .counter {
                    engine.finish(in: store, isInlineTextActive: false)
                }
                #expect(store.document.annotations.count == beforeCount + 1)
            } else {
                #expect(engine.creating)
                engine.update(to: CGPoint(x: hitSnapped.x + 28, y: hitSnapped.y + 18), square: false, fromCenter: false, bypassSnap: true, in: store)
                engine.finish(in: store, isInlineTextActive: false)
                #expect(store.document.annotations.count == beforeCount + 1)
            }
        }
    }

    private func waitUntilCachedLinesPopulated(in store: EditorStore) async -> Bool {
        for _ in 0..<40 {
            if store.cachedRawTextLineCountForTesting > 0 {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return store.cachedRawTextLineCountForTesting > 0
    }

    // W2-T3-3: cachedRawTextLines must invalidate on rotate, crop, resetCrop, undo, redo, and replaceBaseImage
    @Test
    func cachedRawTextLinesInvalidatesOnRotateCropResetCropUndoRedoAndReplaceBaseImage() async throws {
        OCRService.clearCache()
        defer { OCRService.clearCache() }

        let imgA = try makeWave2Image(width: 400, height: 240, red: 0.91)
        let imgB = try makeWave2Image(width: 360, height: 220, red: 0.72)

        await OCRService.$accurateRecognizeOverride.withValue({ image in
            let x = image.width == 400 ? 0.1 : 0.4
            return [OCRTextObservation(text: "Line", normalizedRect: CGRect(x: x, y: 0.2, width: 0.3, height: 0.06))]
        }) {
            let store = EditorStore(document: AnnotationDocument(image: imgA, scale: 1))

            store.selectTool(.highlighter)
            #expect(await waitUntilCachedLinesPopulated(in: store))

            // 1. rotate() immediately clears cachedRawTextLines
            store.rotate()
            #expect(store.cachedRawTextLineCountForTesting == 0)
            #expect(await waitUntilCachedLinesPopulated(in: store))

            // 2. applyCrop() immediately clears cachedRawTextLines
            store.inspectorState.pendingCrop = CGRect(x: 10, y: 10, width: 160, height: 140)
            store.applyCrop()
            #expect(store.cachedRawTextLineCountForTesting == 0)

            // 3. resetCrop() immediately clears cachedRawTextLines
            store.selectTool(.highlighter)
            #expect(await waitUntilCachedLinesPopulated(in: store))
            store.resetCrop()
            #expect(store.cachedRawTextLineCountForTesting == 0)

            // 4. undo() & redo() immediately clear cachedRawTextLines
            #expect(await waitUntilCachedLinesPopulated(in: store))
            store.undo()
            #expect(store.cachedRawTextLineCountForTesting == 0)
            #expect(await waitUntilCachedLinesPopulated(in: store))
            store.redo()
            #expect(store.cachedRawTextLineCountForTesting == 0)

            // 5. replaceBaseImage() clears cachedRawTextLines
            #expect(await waitUntilCachedLinesPopulated(in: store))
            store.replaceBaseImage(imgB, scale: 1)
            #expect(store.cachedRawTextLineCountForTesting == 0)
        }
    }

    // W2-T3-3: In-flight textLineLoadTask cancelled by rotate() must never write stale pre-rotate lines
    @Test
    func midFlightTextLineLoadTaskCancelledOnRotateNeverWritesStaleLines() async throws {
        OCRService.clearCache()
        defer { OCRService.clearCache() }

        let img = try makeWave2Image(width: 400, height: 240, red: 0.88)
        let callCount = OSAllocatedUnfairLock(initialState: 0)
        let startState = OSAllocatedUnfairLock<(entered: Bool, waiter: CheckedContinuation<Void, Never>?)>(
            initialState: (entered: false, waiter: nil)
        )
        let gateLock = OSAllocatedUnfairLock<CheckedContinuation<[OCRTextObservation], Error>?>(initialState: nil)

        defer {
            let w = startState.withLock { state -> CheckedContinuation<Void, Never>? in
                let waiter = state.waiter
                state.waiter = nil
                return waiter
            }
            w?.resume()
            let g = gateLock.withLock { cont -> CheckedContinuation<[OCRTextObservation], Error>? in
                let c = cont
                cont = nil
                return c
            }
            g?.resume(throwing: CancellationError())
        }

        try await OCRService.$accurateRecognizeOverride.withValue({ _ in
            let currentCall = callCount.withLock { count -> Int in
                count += 1
                return count
            }
            if currentCall == 1 {
                return try await withCheckedThrowingContinuation { gateCont in
                    gateLock.withLock { $0 = gateCont }
                    let waiter = startState.withLock { state -> CheckedContinuation<Void, Never>? in
                        state.entered = true
                        let w = state.waiter
                        state.waiter = nil
                        return w
                    }
                    waiter?.resume()
                }
            }
            throw CancellationError()
        }) {
            let store = EditorStore(document: AnnotationDocument(image: img, scale: 1))
            store.selectTool(.highlighter)

            await withCheckedContinuation { cont in
                let alreadyEntered = startState.withLock { state -> Bool in
                    if state.entered {
                        return true
                    }
                    state.waiter = cont
                    return false
                }
                if alreadyEntered {
                    cont.resume()
                }
            }

            // Mutate geometry while first OCR task is in-flight
            store.rotate()
            #expect(store.cachedRawTextLineCountForTesting == 0)

            let pending = gateLock.withLock { cont -> CheckedContinuation<[OCRTextObservation], Error>? in
                let c = cont
                cont = nil
                return c
            }
            pending?.resume(returning: [
                OCRTextObservation(text: "StalePreRotate", normalizedRect: CGRect(x: 0.05, y: 0.05, width: 0.4, height: 0.06))
            ])

            try await Task.sleep(for: .milliseconds(80))
            #expect(store.cachedRawTextLineCountForTesting == 0)
            #expect(store.detectedTextLines.isEmpty)
        }
    }

    // W2-T3-3 Property: Permuting geometry/history mutations never leaves stale pre-mutation text lines
    @Test
    func property_cachedTextLinesNeverStaleAcrossGeometryAndHistoryMutations() async throws {
        OCRService.clearCache()
        defer { OCRService.clearCache() }

        let base = try makeWave2Image(width: 420, height: 280, red: 0.85)
        var rng = HighlighterSplitMix64(seed: 0x2303_0003)

        await OCRService.$accurateRecognizeOverride.withValue({ image in
            let seedFrac = Double(image.width % 70) / 1000.0
            let markerX = min(0.65, 0.1 + seedFrac + Double(image.height % 100) / 1000.0)
            return [
                OCRTextObservation(
                    text: "FP-\(image.width)x\(image.height)",
                    normalizedRect: CGRect(x: markerX, y: 0.25, width: 0.2, height: 0.05)
                )
            ]
        }) {
            let store = EditorStore(document: AnnotationDocument(image: base, scale: 1))
            store.selectTool(.highlighter)

            for _ in 0..<24 {
                let op = rng.nextInt(in: 0...5)
                switch op {
                case 0:
                    store.selectTool(.highlighter)
                    _ = await waitUntilCachedLinesPopulated(in: store)
                case 1:
                    store.rotate()
                    #expect(store.cachedRawTextLineCountForTesting == 0)
                case 2:
                    let sz = store.document.baseCanvasSize
                    if sz.width > 100 && sz.height > 100 {
                        store.inspectorState.pendingCrop = CGRect(x: 10, y: 10, width: sz.width - 30, height: sz.height - 30)
                        store.applyCrop()
                        #expect(store.cachedRawTextLineCountForTesting == 0)
                    }
                case 3:
                    if store.canResetCrop {
                        store.resetCrop()
                        #expect(store.cachedRawTextLineCountForTesting == 0)
                    }
                case 4:
                    if store.canUndo {
                        store.undo()
                        #expect(store.cachedRawTextLineCountForTesting == 0)
                    }
                default:
                    if store.canRedo {
                        store.redo()
                        #expect(store.cachedRawTextLineCountForTesting == 0)
                    }
                }

                if store.inspectorState.tool == .highlighter {
                    _ = await waitUntilCachedLinesPopulated(in: store)
                }
                if let line = store.detectedTextLines.first {
                    let img = store.document.image
                    let pad = store.document.backdrop?.padding ?? 0
                    let expectedSeedFrac = Double(img.width % 70) / 1000.0
                    let expectedMarkerX = min(0.65, 0.1 + expectedSeedFrac + Double(img.height % 100) / 1000.0)
                    let expectedX = pad + expectedMarkerX * store.document.baseCanvasSize.width
                    #expect(abs(line.rect.minX - expectedX) < 0.5)
                }
            }
        }
    }

    @Test
    func property_sameColorSnappedHighlightersAutoUnionWithoutDuplicates() throws {
        let base = try makeWave2Image(width: 480, height: 240, red: 0.95)
        var rng = HighlighterSplitMix64(seed: 0x1D07_0002)

        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 240 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 240 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )

        for _ in 0..<24 {
            let store = EditorStore(document: AnnotationDocument(image: base, scale: 1))
            let y = rng.nextDouble(in: 40...180)
            let tokens = [
                CGRect(x: 40, y: y, width: 70, height: 18),
                CGRect(x: 118, y: y, width: 80, height: 18),
                CGRect(x: 206, y: y, width: 90, height: 18)
            ]
            store.setDetectedTextLinesForTesting([
                TextLineLayout(rect: CGRect(x: 40, y: y, width: 256, height: 18), columnIndex: 0, tokens: tokens)
            ])
            store.selectTool(.highlighter)

            let midY = y + 9
            engine.begin(at: CGPoint(x: 50, y: midY), in: store) { _ in }
            engine.update(to: CGPoint(x: 150, y: midY), square: false, in: store)
            engine.finish(in: store, isInlineTextActive: false)
            #expect(store.document.annotations.count == 1)
            let originalPayload = store.document.annotations[0].payload

            // Second same-color overlapping stroke extends existing highlight without creating duplicate
            engine.begin(at: CGPoint(x: 130, y: midY), in: store) { _ in }
            engine.update(to: CGPoint(x: 270, y: midY), square: false, in: store)
            engine.finish(in: store, isInlineTextActive: false)
            #expect(store.document.annotations.count == 1)
            guard case .highlighter(_, _, let mergedRects) = store.document.annotations[0].payload else {
                Issue.record("Expected highlighter payload")
                return
            }
            #expect(mergedRects.count == 1)
            #expect(mergedRects[0].minX <= 41 && mergedRects[0].maxX >= 295)

            // Undo restores previous single highlight cleanly
            store.undo()
            #expect(store.document.annotations.count == 1)
            #expect(store.document.annotations[0].payload == originalPayload)

            // Distinct color creates a separate second annotation
            store.inspectorState.color = Color(.sRGB, red: 0.988, green: 0.761, blue: 0.843, opacity: 1)
            engine.begin(at: CGPoint(x: 50, y: midY), in: store) { _ in }
            engine.update(to: CGPoint(x: 150, y: midY), square: false, in: store)
            engine.finish(in: store, isInlineTextActive: false)
            #expect(store.document.annotations.count == 2)
        }
    }
}

private struct EditorInteractionSplitMix64 {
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
    struct EditorInteractionRegressionTests {
    private final class KeyTestPanel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    private func makeTestImage(width: Int = 500, height: Int = 360) throws -> CGImage {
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
        ctx.setFillColor(CGColor(red: 0.92, green: 0.94, blue: 0.97, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    private func makeHostedCanvas(
        width: Int = 500,
        height: Int = 360,
        annotations: [Annotation] = []
    ) throws -> (window: NSWindow, container: NSView, canvas: EditorCanvasView, store: EditorStore) {
        NSApplication.shared.setActivationPolicy(.accessory)
        let img = try makeTestImage(width: width, height: height)
        let store = EditorStore(document: AnnotationDocument(image: img, scale: 1, annotations: annotations))
        store.viewportState.zoom = 1.0

        let container = NSView(frame: NSRect(x: 0, y: 0, width: CGFloat(width) + 120, height: CGFloat(height) + 120))
        let canvas = EditorCanvasView(frame: NSRect(x: 60, y: 60, width: CGFloat(width), height: CGFloat(height)))
        canvas.store = store
        store.onCommitInlineText = { [weak canvas] in canvas?.commitInlineTextEditing() }
        store.onCancelInlineText = { [weak canvas] in canvas?.cancelInlineTextEditing() }
        container.addSubview(canvas)

        let window = KeyTestPanel(
            contentRect: container.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        return (window, container, canvas, store)
    }

    private func activeInlineTextField(in canvas: EditorCanvasView) -> NSTextField? {
        for subview in canvas.subviews {
            if let tf = subview.subviews.compactMap({ $0 as? NSTextField }).first {
                return tf
            }
        }
        return nil
    }

    // W3-T3-1: .select blank-area click & Esc deselection
    @Test
    func selectToolBlankClickAndEscapeClearSelectionWithoutHijackingOutsideClicks() throws {
        let rect = Annotation(kind: .rectangle, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 160, y: 120))
        let hosted = try makeHostedCanvas(width: 480, height: 320, annotations: [rect])
        defer { hosted.window.close() }

        let canvas = hosted.canvas
        let store = hosted.store
        let overlaySubview = NSView(frame: canvas.bounds)
        canvas.addSubview(overlaySubview)

        store.selectTool(.select)
        store.selectAnnotation(id: rect.id)
        #expect(store.inspectorState.selectedID == rect.id)

        // Blank click inside canvas bounds (in superview coordinates: canvas origin is (60, 60))
        let blankSuperviewPt = NSPoint(x: 60 + 350, y: 60 + 220)
        #expect(canvas.hitTest(blankSuperviewPt) === canvas)

        // Outside-bounds click must NOT be hijacked by canvas
        let outsideSuperviewPt = NSPoint(x: 15, y: 15)
        #expect(canvas.hitTest(outsideSuperviewPt) == nil)

        // Clicking blank document point clears selectedID
        EditorCanvasVerificationDriver(canvas: canvas).click(at: CGPoint(x: 350, y: 220))
        #expect(store.inspectorState.selectedID == nil)

        // Esc (cancelOperation) clears selectedID when non-nil
        store.selectAnnotation(id: rect.id)
        #expect(store.inspectorState.selectedID == rect.id)
        canvas.cancelOperation(nil)
        #expect(store.inspectorState.selectedID == nil)
        #expect(store.document.annotations.count == 1)
    }

    // W3-T3-1 Property: 120-trial SplitMix64 across randomized hitTest points & Esc deselections
    @Test
    func property_selectBlankHitTestAndEscapeDeselectionInvariant() throws {
        var rng = EditorInteractionSplitMix64(seed: 0x3301_0001)
        let hosted = try makeHostedCanvas(width: 520, height: 360)
        defer { hosted.window.close() }

        let canvas = hosted.canvas
        let store = hosted.store
        let overlay = NSView(frame: canvas.bounds)
        canvas.addSubview(overlay)

        for _ in 0..<120 {
            let ax = rng.nextDouble(in: 30...160)
            let ay = rng.nextDouble(in: 30...140)
            let aw = rng.nextDouble(in: 60...140)
            let ah = rng.nextDouble(in: 40...100)
            let rect = Annotation(
                kind: .rectangle,
                start: CGPoint(x: ax, y: ay),
                end: CGPoint(x: ax + aw, y: ay + ah),
                isFilled: true
            )
            store.replaceBaseImage(try makeTestImage(width: 520, height: 360), scale: 1)
            store.addAnnotation(rect)
            store.selectTool(.select)
            store.selectAnnotation(id: rect.id)

            // Outside bounds in superview coordinates
            let outsidePt = rng.nextBool()
                ? NSPoint(x: rng.nextDouble(in: 0...55), y: rng.nextDouble(in: 0...470))
                : NSPoint(x: rng.nextDouble(in: 585...635), y: rng.nextDouble(in: 0...470))
            #expect(canvas.hitTest(outsidePt) == nil)

            // Blank point inside canvas bounds (strictly right/below annotation)
            let blankDocX = rng.nextDouble(in: 340...490)
            let blankDocY = rng.nextDouble(in: 260...330)
            let blankSuperviewPt = NSPoint(x: 60 + blankDocX, y: 60 + (360 - blankDocY))
            #expect(canvas.hitTest(blankSuperviewPt) === canvas)

            if rng.nextBool() {
                EditorCanvasVerificationDriver(canvas: canvas).click(at: CGPoint(x: blankDocX, y: blankDocY))
            } else {
                canvas.cancelOperation(nil)
            }
            #expect(store.inspectorState.selectedID == nil)
            #expect(store.document.annotations == [rect])
        }
    }

    // W3-T3-2 Property: 200-color SplitMix64 verifying InlineTextSession ink polarity matches AnnotationRenderer.prefersDarkBadgeInk
    @Test
    func property_inlineTextPillForegroundMatchesRendererBadgeInkPolarity() throws {
        var rng = EditorInteractionSplitMix64(seed: 0x3302_0002)
        let hosted = try makeHostedCanvas(width: 480, height: 320)
        defer { hosted.window.close() }

        let canvas = hosted.canvas
        let store = hosted.store

        let edgeColors: [RGBAColor] = [
            RGBAColor(red: 0.16, green: 0.78, blue: 0.34), // saturated green
            RGBAColor(red: 0.96, green: 0.52, blue: 0.12), // orange
            RGBAColor(red: 0.18, green: 0.48, blue: 0.96), // blue
            RGBAColor(red: 1.00, green: 0.94, blue: 0.28), // bright yellow
            RGBAColor(red: 0.99, green: 0.99, blue: 0.99), // near white
            RGBAColor(red: 0.04, green: 0.04, blue: 0.05)  // near black
        ]

        for trial in 0..<200 {
            let rgba = trial < edgeColors.count
                ? edgeColors[trial]
                : RGBAColor(
                    red: rng.nextDouble(in: 0...1),
                    green: rng.nextDouble(in: 0...1),
                    blue: rng.nextDouble(in: 0...1)
                )

            let textAnn = Annotation(
                kind: .text,
                start: CGPoint(x: 40, y: 40),
                end: CGPoint(x: 200, y: 80),
                color: rgba,
                text: "Sample",
                textSize: 24,
                textBackground: rgba
            )
            store.replaceBaseImage(try makeTestImage(width: 480, height: 320), scale: 1)
            store.addAnnotation(textAnn)
            store.selectTool(.select)
            store.selectAnnotation(id: textAnn.id)

            let viewPt = NSPoint(x: textAnn.bounds.midX, y: canvas.bounds.height - textAnn.bounds.midY)
            let winPt = canvas.convert(viewPt, to: nil)
            let dbl = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: winPt,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: hosted.window.windowNumber,
                context: nil,
                eventNumber: trial + 1,
                clickCount: 2,
                pressure: 1
            ))
            canvas.mouseDown(with: dbl)

            let tf = try #require(activeInlineTextField(in: canvas))
            let renderedColor = try #require(((tf.currentEditor() as? NSTextView)?.textColor ?? tf.textColor)?.usingColorSpace(.sRGB))
            let expectedDark = AnnotationRenderer.prefersDarkBadgeInk(on: rgba)
            let expectedInk = expectedDark ? AnnotationRenderer.darkInkColor : AnnotationRenderer.lightInkColor
            #expect(abs(Double(renderedColor.redComponent) - expectedInk.red) < 0.05)
            #expect(abs(Double(renderedColor.greenComponent) - expectedInk.green) < 0.05)
            #expect(abs(Double(renderedColor.blueComponent) - expectedInk.blue) < 0.05)

            canvas.cancelInlineTextEditing()
        }
    }

    // W3-T3-2: Double-click existing text -> mutate color/size/text -> Esc restores cleanly; commit -> 1 undo reverts atomically; hex edit preserves session
    @Test
    func inlineTextCancelRestoresStyleCommitUndoesAtomicallyAndHexFieldPreservesSession() throws {
        let initialColor = RGBAColor(red: 0.94, green: 0.27, blue: 0.22)
        let textAnn = Annotation(
            kind: .text,
            start: CGPoint(x: 60, y: 80),
            end: CGPoint(x: 180, y: 120),
            color: initialColor,
            text: "Original",
            textSize: 22,
            textBackground: nil
        )
        let hosted = try makeHostedCanvas(width: 480, height: 320, annotations: [textAnn])
        defer { hosted.window.close() }

        let canvas = hosted.canvas
        let store = hosted.store
        let undoCountBefore = store.undoCountForTesting

        func doubleClickTextAnnotation() throws {
            let cur = try #require(store.document.annotations.first(where: { $0.id == textAnn.id }))
            let viewPt = NSPoint(x: cur.bounds.midX, y: canvas.bounds.height - cur.bounds.midY)
            let winPt = canvas.convert(viewPt, to: nil)
            let dbl = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: winPt,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: hosted.window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 2,
                pressure: 1
            ))
            canvas.mouseDown(with: dbl)
        }

        // 1. Mutate color + textSize + text, then Esc cancels with zero Undo entries and restores original text + style
        try doubleClickTextAnnotation()
        #expect(store.overlayState.isEditingInlineText)
        let tf1 = try #require(activeInlineTextField(in: canvas))
        store.inspectorState.color = Color(.sRGB, red: 0.1, green: 0.7, blue: 0.9, opacity: 1.0)
        store.applyLiveColor()
        store.inspectorState.textSize = 44
        store.applyLiveTextSize()
        canvas.syncInlineEditorLifecycle()
        if let ed = tf1.currentEditor() {
            ed.string = "CancelledEdit"
        } else {
            tf1.stringValue = "CancelledEdit"
        }

        canvas.cancelOperation(nil)
        #expect(!store.overlayState.isEditingInlineText)
        #expect(store.undoCountForTesting == undoCountBefore)
        let afterCancel = try #require(store.document.annotations.first(where: { $0.id == textAnn.id }))
        #expect(afterCancel.payload == textAnn.payload)
        #expect(afterCancel.color == initialColor)

        // 2. While editing text, isEditingHexField = true + controlTextDidEndEditing preserves session
        try doubleClickTextAnnotation()
        #expect(store.overlayState.isEditingInlineText)
        let tf2 = try #require(activeInlineTextField(in: canvas))
        store.overlayState.isEditingHexField = true
        tf2.delegate?.controlTextDidEndEditing?(
            Notification(name: NSControl.textDidEndEditingNotification, object: tf2)
        )
        #expect(store.overlayState.isEditingInlineText)
        #expect(tf2.superview != nil)
        store.overlayState.isEditingHexField = false

        // 3. Mutate color + textSize + text, commit, then single store.undo() reverts all 3 atomically
        store.inspectorState.color = Color(.sRGB, red: 0.15, green: 0.75, blue: 0.35, opacity: 1.0)
        store.applyLiveColor()
        store.inspectorState.textSize = 38
        store.applyLiveTextSize()
        canvas.syncInlineEditorLifecycle()
        if let ed = tf2.currentEditor() {
            ed.string = "CommittedEdit"
        } else {
            tf2.stringValue = "CommittedEdit"
        }

        canvas.commitInlineTextEditing()
        #expect(!store.overlayState.isEditingInlineText)
        #expect(store.undoCountForTesting == undoCountBefore + 1)
        let committed = try #require(store.document.annotations.first(where: { $0.id == textAnn.id }))
        #expect(committed.payload == .text(text: "CommittedEdit", size: 38, background: nil, boxWidth: nil))
        #expect(abs(committed.color.green - 0.75) < 0.02)

        store.undo()
        let reverted = try #require(store.document.annotations.first(where: { $0.id == textAnn.id }))
        #expect(reverted.payload == textAnn.payload)
        #expect(reverted.color == initialColor)
    }

    // W3-T3-3: 60 consecutive nudges coalesce into 1 Undo entry without evicting 3 prior annotations; distinct deltas remain separate
    @Test
    func arrowNudgeCoalescesConsecutiveStepsWithoutEvictingPriorUndoEntries() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 600, height: 400), scale: 1))
        let a1 = Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 60, y: 60))
        let a2 = Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 80), end: CGPoint(x: 60, y: 120))
        let a3 = Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 140), end: CGPoint(x: 60, y: 180))
        store.addAnnotation(a1)
        store.addAnnotation(a2)
        store.addAnnotation(a3)
        #expect(store.undoCountForTesting == 3)

        let origMinX = a3.bounds.minX
        for _ in 0..<60 {
            store.nudgeSelectedAnnotation(dx: 1, dy: 0)
        }
        #expect(store.undoCountForTesting == 4)
        #expect(abs((store.document.annotations.last?.bounds.minX ?? 0) - (origMinX + 60)) < 1e-6)

        // Single undo returns a3 to exact pre-nudge origin, and all 3 prior annotations remain undoable
        store.undo()
        #expect(abs((store.document.annotations.last?.bounds.minX ?? 0) - origMinX) < 1e-6)
        store.undo()
        #expect(store.document.annotations.count == 2)
        store.undo()
        #expect(store.document.annotations.count == 1)
        store.undo()
        #expect(store.document.annotations.isEmpty)

        // Distinct steps (1, 0) then (-10, 10) stay 2 undo steps
        let b1 = Annotation(kind: .rectangle, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 150, y: 150))
        store.addAnnotation(b1)
        let baseUndo = store.undoCountForTesting
        store.nudgeSelectedAnnotation(dx: 1, dy: 0)
        store.nudgeSelectedAnnotation(dx: -10, dy: 10)
        #expect(store.undoCountForTesting == baseUndo + 2)
        store.undo()
        #expect(abs((store.document.annotations[0].bounds.minX) - 101) < 1e-6)
        store.undo()
        #expect(abs((store.document.annotations[0].bounds.minX) - 100) < 1e-6)
    }

    // W3-T3-3 Property: 150-trial SplitMix64 over random nudge step runs & selection switches
    @Test
    func property_nudgeCoalescingNeverEvictsPriorEntriesAndReplaysRunOrigins() throws {
        var rng = EditorInteractionSplitMix64(seed: 0x3303_0003)
        let steps: [(Double, Double)] = [(1, 0), (-1, 0), (0, 1), (0, -1), (10, 0), (-10, 10)]

        for _ in 0..<150 {
            let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 800, height: 600), scale: 1))
            let anchor1 = Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 50, y: 50))
            let anchor2 = Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 70), end: CGPoint(x: 50, y: 100))
            let mover1 = Annotation(kind: .rectangle, start: CGPoint(x: 350, y: 250), end: CGPoint(x: 410, y: 310))
            let mover2 = Annotation(kind: .ellipse, start: CGPoint(x: 350, y: 120), end: CGPoint(x: 410, y: 180))
            store.addAnnotation(anchor1)
            store.addAnnotation(anchor2)
            store.addAnnotation(mover1)
            store.addAnnotation(mover2)
            let baselineUndo = store.undoCountForTesting
            #expect(baselineUndo == 4)

            var expectedUndoSnapshots: [[Annotation]] = []
            var prevRun: (id: UUID, dx: Double, dy: Double)?
            let runCount = rng.nextInt(in: 3...10)

            for _ in 0..<runCount {
                let targetID = rng.nextBool() ? mover1.id : mover2.id
                if store.inspectorState.selectedID != targetID {
                    store.selectAnnotation(id: targetID)
                    prevRun = nil
                }
                let step = rng.pick(steps)
                let repeatCount = rng.nextInt(in: 1...8)
                for _ in 0..<repeatCount {
                    let beforeAnns = store.document.annotations
                    store.nudgeSelectedAnnotation(dx: step.0, dy: step.1)
                    let moved = store.document.annotations != beforeAnns
                    if moved {
                        if let prev = prevRun, prev.id == targetID, prev.dx == step.0, prev.dy == step.1 {
                            // coalesced into current run
                        } else {
                            expectedUndoSnapshots.append(beforeAnns)
                            prevRun = (targetID, step.0, step.1)
                        }
                    }
                }
            }

            #expect(store.undoCountForTesting == baselineUndo + expectedUndoSnapshots.count)
            for expected in expectedUndoSnapshots.reversed() {
                store.undo()
                #expect(store.document.annotations == expected)
            }
            #expect(store.undoCountForTesting == baselineUndo)
        }
    }

    // W3-T3-4 Property: 100-trial SplitMix64 verifying snapGuideDirtyRect never drops guides in NSUnionRect / combinedDirtyRect
    @Test
    func property_snapGuideDirtyRectHasPositiveSizeAndPreservesUnionBounds() throws {
        var rng = EditorInteractionSplitMix64(seed: 0x3304_0004)

        for _ in 0..<100 {
            let baseRect = NSRect(
                x: rng.nextDouble(in: 80...300),
                y: rng.nextDouble(in: 80...260),
                width: rng.nextDouble(in: 24...120),
                height: rng.nextDouble(in: 24...100)
            )
            let isVertical = rng.nextBool()
            let pos = rng.nextDouble(in: 10...700)
            let s = rng.nextDouble(in: 0...600)
            let e = rng.nextDouble(in: 0...600)
            let guide = SnapGuideLine(
                axis: isVertical ? .vertical : .horizontal,
                position: pos,
                start: s,
                end: e,
                isCanvasCenter: rng.nextBool()
            )

            let dirty = EditorCanvasView.snapGuideDirtyRect(for: guide)
            #expect(dirty.width >= 4.0)
            #expect(dirty.height >= 4.0)

            let combined = try #require(EditorCanvasView.combinedDirtyRect(baseRect, dirty))
            let minSpan = min(s, e)
            let maxSpan = max(s, e)
            if isVertical {
                #expect(combined.contains(NSPoint(x: pos, y: minSpan)))
                #expect(combined.contains(NSPoint(x: pos, y: maxSpan)))
            } else {
                #expect(combined.contains(NSPoint(x: minSpan, y: pos)))
                #expect(combined.contains(NSPoint(x: maxSpan, y: pos)))
            }
        }
    }

    // W3-T3-5: selectTool, deleteSelected, and undo/redo isolate presets from selected annotation styles
    @Test
    func selectToolDeleteAndUndoRestoreCleanToolPresetsWithoutPollution() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 500, height: 360), scale: 1))
        let stdColor = Color(.sRGB, red: 0.941, green: 0.267, blue: 0.220, opacity: 1)
        let greenColor = RGBAColor(red: 0.15, green: 0.78, blue: 0.30)
        let cyanColor = RGBAColor(red: 0.10, green: 0.80, blue: 0.92)

        store.selectTool(.rectangle)
        store.inspectorState.color = stdColor
        store.applyLiveColor()
        store.inspectorState.lineWidth = 5.5
        store.applyLiveLineWidth(isEditing: false)

        store.selectTool(.highlighter)
        store.inspectorState.color = Color(.sRGB, red: 1.0, green: 0.94, blue: 0.28, opacity: 1)
        store.applyLiveColor()
        store.inspectorState.lineWidth = 22.0
        store.applyLiveLineWidth(isEditing: false)

        store.selectTool(.text)
        store.inspectorState.textSize = 24.0
        store.applyLiveTextSize()
        store.inspectorState.textBackgroundEnabled = false
        store.applyLiveTextBackground()

        let greenRect = Annotation(
            kind: .rectangle,
            start: CGPoint(x: 30, y: 30),
            end: CGPoint(x: 120, y: 90),
            color: greenColor,
            lineWidth: 9.0
        )
        let cyanHighlighter = Annotation(
            kind: .highlighter,
            start: CGPoint(x: 30, y: 120),
            end: CGPoint(x: 160, y: 120),
            color: cyanColor,
            lineWidth: 32.0,
            points: [CGPoint(x: 30, y: 120), CGPoint(x: 160, y: 120)]
        )
        let bigText = Annotation(
            kind: .text,
            start: CGPoint(x: 30, y: 180),
            end: CGPoint(x: 180, y: 240),
            color: greenColor,
            text: "Big",
            textSize: 48.0,
            textBackground: greenColor
        )
        store.addAnnotation(greenRect)
        store.addAnnotation(cyanHighlighter)
        store.addAnnotation(bigText)

        // 1. Selecting green 9pt rect then switching to .arrow restores red/5.5pt
        store.selectTool(.select)
        store.selectAnnotation(id: greenRect.id)
        #expect(abs(store.inspectorState.lineWidth - 9.0) < 0.01)
        store.selectTool(.arrow)
        #expect(abs(store.inspectorState.lineWidth - 5.5) < 0.01)
        #expect(abs(store.rgbaColor().red - 0.941) < 0.02)
        store.selectTool(.rectangle)
        #expect(abs(store.inspectorState.lineWidth - 5.5) < 0.01)
        #expect(abs(store.rgbaColor().red - 0.941) < 0.02)

        // 2. Selecting cyan 32pt highlighter then switching to .highlighter or .arrow restores clean presets
        store.selectAnnotation(id: cyanHighlighter.id)
        #expect(abs(store.inspectorState.lineWidth - 32.0) < 0.01)
        store.selectTool(.highlighter)
        #expect(abs(store.inspectorState.lineWidth - 22.0) < 0.01)
        #expect(abs(store.rgbaColor().red - 1.0) < 0.02)

        store.selectAnnotation(id: cyanHighlighter.id)
        store.selectTool(.arrow)
        #expect(abs(store.inspectorState.lineWidth - 5.5) < 0.01)
        #expect(abs(store.rgbaColor().red - 0.941) < 0.02)

        // 3. Selecting 48pt/bg=true text then switching tool restores text presets (24pt, bg=false)
        store.selectAnnotation(id: bigText.id)
        #expect(abs(store.inspectorState.textSize - 48.0) < 0.01)
        #expect(store.inspectorState.textBackgroundEnabled)
        store.selectTool(.text)
        #expect(abs(store.inspectorState.textSize - 24.0) < 0.01)
        #expect(!store.inspectorState.textBackgroundEnabled)
        #expect(abs(store.rgbaColor().red - 0.941) < 0.02)

        // 4. Deleting or undoing/redoing while an annotation is selected also restores presets
        store.selectAnnotation(id: greenRect.id)
        store.deleteSelected()
        #expect(abs(store.inspectorState.lineWidth - 5.5) < 0.01)
        #expect(abs(store.rgbaColor().red - 0.941) < 0.02)

        store.undo()
        store.selectAnnotation(id: bigText.id)
        store.undo()
        #expect(abs(store.inspectorState.textSize - 24.0) < 0.01)
        #expect(!store.inspectorState.textBackgroundEnabled)
        store.selectAnnotation(id: greenRect.id)
        store.redo()
        #expect(abs(store.inspectorState.lineWidth - 5.5) < 0.01)
    }

    // W3-T3-5 Property: Seeded random sequences of (selectAnnotation, mutateSelectedStyle, selectTool) never pollute tool presets
    @Test
    func property_toolPresetsNeverDriftUnderRandomSelectionAndToolSwitches() throws {
        var rng = EditorInteractionSplitMix64(seed: 0x3305_0005)
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 500, height: 360), scale: 1))

        let rect = Annotation(
            kind: .rectangle,
            start: CGPoint(x: 30, y: 30),
            end: CGPoint(x: 110, y: 80),
            color: RGBAColor(red: 0.2, green: 0.85, blue: 0.3),
            lineWidth: 11.0
        )
        let hi = Annotation(
            kind: .highlighter,
            start: CGPoint(x: 30, y: 120),
            end: CGPoint(x: 150, y: 120),
            color: RGBAColor(red: 0.1, green: 0.7, blue: 0.95),
            lineWidth: 34.0,
            points: [CGPoint(x: 30, y: 120), CGPoint(x: 150, y: 120)]
        )
        let txt = Annotation(
            kind: .text,
            start: CGPoint(x: 30, y: 170),
            end: CGPoint(x: 160, y: 210),
            color: RGBAColor(red: 0.4, green: 0.3, blue: 0.9),
            text: "T",
            textSize: 42.0,
            textBackground: RGBAColor(red: 0.4, green: 0.3, blue: 0.9)
        )
        store.addAnnotation(rect)
        store.addAnnotation(hi)
        store.addAnnotation(txt)
        store.selectAnnotation(id: nil)

        // Pin clean presets with no selection
        store.selectTool(.rectangle)
        store.inspectorState.color = Color(.sRGB, red: 0.941, green: 0.267, blue: 0.220, opacity: 1)
        store.applyLiveColor()
        store.inspectorState.lineWidth = 5.5
        store.applyLiveLineWidth(isEditing: false)
        store.inspectorState.textSize = 24.0
        store.applyLiveTextSize()
        store.inspectorState.textBackgroundEnabled = false
        store.applyLiveTextBackground()

        store.selectTool(.highlighter)
        store.inspectorState.color = Color(.sRGB, red: 1.0, green: 0.94, blue: 0.28, opacity: 1)
        store.applyLiveColor()
        store.inspectorState.lineWidth = 22.0
        store.applyLiveLineWidth(isEditing: false)

        let ids = [rect.id, hi.id, txt.id]
        let tools: [EditorTool] = [.select, .rectangle, .ellipse, .arrow, .freehand, .highlighter, .text]

        for _ in 0..<150 {
            switch rng.nextInt(in: 0...2) {
            case 0:
                store.selectAnnotation(id: rng.pick(ids))
            case 1:
                if store.inspectorState.selectedID != nil {
                    store.inspectorState.color = Color(.sRGB, red: 0.05, green: 0.65, blue: 0.75, opacity: 1)
                    store.applyLiveColor()
                    store.inspectorState.lineWidth = rng.nextDouble(in: 12...18)
                    store.applyLiveLineWidth(isEditing: false)
                    store.inspectorState.textSize = 46.0
                    store.applyLiveTextSize()
                    store.inspectorState.textBackgroundEnabled = true
                    store.applyLiveTextBackground()
                }
            default:
                let nextTool = rng.pick(tools)
                store.selectTool(nextTool)
                if nextTool == .highlighter {
                    #expect(abs(store.inspectorState.lineWidth - 22.0) < 0.01)
                    #expect(abs(store.rgbaColor().red - 1.0) < 0.02)
                } else {
                    #expect(abs(store.inspectorState.lineWidth - 5.5) < 0.01)
                    #expect(abs(store.rgbaColor().red - 0.941) < 0.02)
                    #expect(abs(store.inspectorState.textSize - 24.0) < 0.01)
                    #expect(!store.inspectorState.textBackgroundEnabled)
                }
            }
        }
    }
    }
}

extension UIInvariantTests {
    @Suite(.serialized)
    @MainActor
    struct EditorAndHotKeyRegressionTests {
        private final class Gate2KeyPanel: NSPanel {
            override var canBecomeKey: Bool { true }
            override var isKeyWindow: Bool { super.isKeyWindow || isVisible }
        }

        private func makeTestImage(width: Int = 520, height: Int = 360) throws -> CGImage {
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
            ctx.setFillColor(CGColor(red: 0.92, green: 0.94, blue: 0.97, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return try #require(ctx.makeImage())
        }

        private func makeHostedCanvas(
            width: Int = 520,
            height: Int = 360,
            annotations: [Annotation] = []
        ) throws -> (window: NSWindow, container: NSView, canvas: EditorCanvasView, store: EditorStore) {
            NSApplication.shared.setActivationPolicy(.accessory)
            let img = try makeTestImage(width: width, height: height)
            let store = EditorStore(document: AnnotationDocument(image: img, scale: 1, annotations: annotations))
            store.viewportState.zoom = 1.0

            let container = NSView(frame: NSRect(x: 0, y: 0, width: CGFloat(width) + 120, height: CGFloat(height) + 120))
            let canvas = EditorCanvasView(frame: NSRect(x: 60, y: 60, width: CGFloat(width), height: CGFloat(height)))
            canvas.store = store
            store.onCommitInlineText = { [weak canvas] in canvas?.commitInlineTextEditing() }
            store.onCancelInlineText = { [weak canvas] in canvas?.cancelInlineTextEditing() }
            store.onUndoInlineText = { [weak canvas] in canvas?.undoInlineTextEditing() ?? false }
            container.addSubview(canvas)

            let window = Gate2KeyPanel(
                contentRect: container.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = container
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            return (window, container, canvas, store)
        }

        private func activeInlineTextField(in canvas: NSView) -> NSTextField? {
            for subview in canvas.subviews {
                if let tf = subview.subviews.compactMap({ $0 as? NSTextField }).first {
                    return tf
                }
            }
            return nil
        }

        // Track 2: AppPreferences rejects invalid shortcuts (no modifiers / shift-only / unknown keyCode) & handles clear
        @Test
        func appPreferencesRejectsInvalidGlobalShortcutsAndAllowsClearing() throws {
            let suiteName = "com.aircap.tests.gate2hotkey.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
            let original = prefs.hotKeys[.captureArea]

            let noMods = HotKeyBinding(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0)
            #expect(prefs.setHotKey(noMods, for: .captureArea) != nil)
            #expect(prefs.hotKeys[.captureArea] == original)

            let shiftOnly = HotKeyBinding(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(shiftKey))
            #expect(prefs.setHotKey(shiftOnly, for: .captureArea) != nil)
            #expect(prefs.hotKeys[.captureArea] == original)

            let invalidKey = HotKeyBinding(keyCode: UInt32(kVK_Return), carbonModifiers: UInt32(cmdKey | optionKey))
            #expect(prefs.setHotKey(invalidKey, for: .captureArea) != nil)
            #expect(prefs.hotKeys[.captureArea] == original)

            // Clearing hotkey removes binding and persists cleanly
            #expect(prefs.setHotKey(nil, for: .captureArea) == nil)
            #expect(prefs.hotKeys[.captureArea] == nil)

            let reloaded = AppPreferences(defaults: defaults, manageSystemServices: false)
            #expect(reloaded.hotKeys[.captureArea] == nil)
        }

        // Track 2 Counterexample: HotKeyManager ignores EventHotKeyID.signature, misfiring .captureArea on foreign signature with id == 1
        @Test
        func hotKeyManagerIgnoresForeignSignatureHotKeyEvents() async throws {
            let manager = HotKeyManager()
            defer { manager.unregisterAll() }

            var captureAreaTriggered = 0
            let keyCode = UInt32(kVK_F11)
            let mods = UInt32(controlKey | optionKey | shiftKey | cmdKey)
            let regStatus = manager.register(action: .captureArea, keyCode: keyCode, modifiers: mods) {
                captureAreaTriggered += 1
            }
            guard regStatus == noErr else { return }

            var event: EventRef?
            let createStatus = CreateEvent(
                nil,
                OSType(kEventClassKeyboard),
                UInt32(kEventHotKeyPressed),
                0,
                EventAttributes(kEventAttributeNone),
                &event
            )
            #expect(createStatus == noErr)
            if let event {
                defer { ReleaseEvent(event) }
                var foreignID = EventHotKeyID(signature: OSType(0x41434443), id: 1)
                let setStatus = SetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    MemoryLayout<EventHotKeyID>.size,
                    &foreignID
                )
                #expect(setStatus == noErr)
                _ = SendEventToEventTarget(event, GetApplicationEventTarget())
                try await Task.sleep(for: .milliseconds(30))
                #expect(captureAreaTriggered == 0, "HotKeyManager misfired .captureArea on foreign signature 0x41434443 with id == 1")
            }
        }

        // Track 3: EditorCanvasView hitTest on selected handle vs unselected overlay vs blank inside/outside, and cancelOperation pendingCrop vs selectedID
        @Test
        func editorCanvasHitTestSelectedHandleUnselectedOverlayAndCancelOperationCropOrder() throws {
            let rect = Annotation(kind: .rectangle, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 160, y: 120), isFilled: true)
            let hosted = try makeHostedCanvas(width: 480, height: 320, annotations: [rect])
            defer { hosted.window.close() }

            let canvas = hosted.canvas
            let store = hosted.store
            let overlaySubview = NSView(frame: canvas.bounds)
            canvas.addSubview(overlaySubview)

            store.selectTool(.select)
            store.selectAnnotation(id: nil)

            // When unselected, blank inside-bounds falls through to overlaySubview (LiveText), while annotation interior hits canvas
            let blankSuper = NSPoint(x: 60 + 350, y: 60 + 220)
            #expect(canvas.hitTest(blankSuper) === overlaySubview)

            let rectCenterSuper = NSPoint(x: 60 + 100, y: 60 + (320 - 80))
            #expect(canvas.hitTest(rectCenterSuper) === canvas)

            // When selected, handle point (SE corner: doc (160, 120)) hits canvas
            store.selectAnnotation(id: rect.id)
            let handleSuper = NSPoint(x: 60 + 160, y: 60 + (320 - 120))
            #expect(canvas.hitTest(handleSuper) === canvas)

            // cancelOperation clears pendingCrop cleanly
            store.selectTool(.crop)
            store.inspectorState.pendingCrop = CGRect(x: 20, y: 20, width: 100, height: 100)
            canvas.cancelOperation(nil)
            #expect(store.inspectorState.pendingCrop == nil)
        }

        // Track 3: snapGuideDirtyRect handles negative, large, and zero-length guides
        @Test
        func snapGuideDirtyRectHandlesNegativeLargeAndZeroLengthGuides() throws {
            let zeroV = SnapGuideLine(axis: .vertical, position: -50, start: 100, end: 100, isCanvasCenter: false)
            let zeroH = SnapGuideLine(axis: .horizontal, position: 10_000, start: -200, end: -200, isCanvasCenter: true)
            let reversedV = SnapGuideLine(axis: .vertical, position: 0, start: 500, end: -100, isCanvasCenter: false)

            for g in [zeroV, zeroH, reversedV] {
                let d = EditorCanvasView.snapGuideDirtyRect(for: g)
                #expect(d.width >= 4.0)
                #expect(d.height >= 4.0)
                let base = NSRect(x: 10, y: 10, width: 20, height: 20)
                let combined = try #require(EditorCanvasView.combinedDirtyRect(base, d))
                let minSpan = min(g.start, g.end)
                let maxSpan = max(g.start, g.end)
                if g.axis == .vertical {
                    #expect(combined.contains(NSPoint(x: g.position, y: minSpan)))
                    #expect(combined.contains(NSPoint(x: g.position, y: maxSpan)))
                } else {
                    #expect(combined.contains(NSPoint(x: minSpan, y: g.position)))
                    #expect(combined.contains(NSPoint(x: maxSpan, y: g.position)))
                }
            }
        }

        // Track 3: deleteSelected while editing draft vs existing text, undo while inline text active, childWindows focus retention
        @Test
        func inlineTextDeleteSelectedUndoAndChildWindowFocusRetention() throws {
            let existingText = Annotation(
                kind: .text,
                start: CGPoint(x: 50, y: 60),
                end: CGPoint(x: 180, y: 100),
                color: RGBAColor(red: 0.9, green: 0.2, blue: 0.2),
                text: "KeepMe",
                textSize: 22,
                textBackground: nil
            )
            let hosted = try makeHostedCanvas(width: 500, height: 340, annotations: [existingText])
            defer { hosted.window.close() }
            let canvas = hosted.canvas
            let store = hosted.store

            // 1. Delete while editing a DRAFT text discards draft with ZERO undo push
            let undoBeforeDraftDelete = store.undoCountForTesting
            store.selectTool(.text)
            EditorCanvasVerificationDriver(canvas: canvas).click(at: CGPoint(x: 240, y: 160))
            #expect(store.overlayState.isEditingInlineText)
            #expect(store.document.annotations.count == 2)
            store.deleteSelected()
            #expect(!store.overlayState.isEditingInlineText)
            #expect(store.document.annotations.count == 1)
            #expect(store.inspectorState.selectedID == nil)
            #expect(store.undoCountForTesting == undoBeforeDraftDelete)

            // 2. Delete while editing an EXISTING text reverts uncommitted changes and pushes 1 clean delete Undo
            let viewPt = NSPoint(x: existingText.bounds.midX, y: canvas.bounds.height - existingText.bounds.midY)
            let winPt = canvas.convert(viewPt, to: nil)
            let dbl = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: winPt,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: hosted.window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 2,
                pressure: 1
            ))
            canvas.mouseDown(with: dbl)
            #expect(store.overlayState.isEditingInlineText)
            let tf1 = try #require(activeInlineTextField(in: canvas))
            store.inspectorState.textSize = 48
            store.applyLiveTextSize()
            if let ed = tf1.currentEditor() { ed.string = "Mutated" }

            let undoBeforeExistingDelete = store.undoCountForTesting
            store.deleteSelected()
            #expect(!store.overlayState.isEditingInlineText)
            #expect(store.document.annotations.isEmpty)
            #expect(store.undoCountForTesting == undoBeforeExistingDelete + 1)

            // Undo restores ORIGINAL pre-edit annotation ("KeepMe", size 22)
            store.undo()
            #expect(store.document.annotations.count == 1)
            #expect(store.document.annotations[0].payload == existingText.payload)

            // 3. Undo while inline text active: with no field undo actions, cancels inline edit cleanly
            canvas.mouseDown(with: dbl)
            #expect(store.overlayState.isEditingInlineText)
            if let ed = activeInlineTextField(in: canvas)?.currentEditor() {
                ed.string = "Uncommitted"
            }
            store.undo()
            #expect(!store.overlayState.isEditingInlineText)
            #expect(store.document.annotations[0].payload == existingText.payload)

            // 4. Undo while inline text active WITH field typing undo action undoes typing without cancelling session
            canvas.mouseDown(with: dbl)
            #expect(store.overlayState.isEditingInlineText)
            let tf2 = try #require(activeInlineTextField(in: canvas))
            if let tv = tf2.currentEditor() as? NSTextView {
                tv.insertText("Typed", replacementRange: NSRange(location: (tv.string as NSString).length, length: 0))
            }
            store.undo()
            #expect(store.overlayState.isEditingInlineText)
            canvas.cancelInlineTextEditing()

            // 5. Child window (popover) open prevents controlTextDidEndEditing from committing
            canvas.mouseDown(with: dbl)
            #expect(store.overlayState.isEditingInlineText)
            let tf3 = try #require(activeInlineTextField(in: canvas))
            let childWin = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 80, height: 80),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            hosted.window.addChildWindow(childWin, ordered: .above)
            tf3.delegate?.controlTextDidEndEditing?(
                Notification(name: NSControl.textDidEndEditingNotification, object: tf3)
            )
            #expect(store.overlayState.isEditingInlineText)
            hosted.window.removeChildWindow(childWin)
            childWin.close()
            canvas.cancelInlineTextEditing()
        }

        // Track 3: syncLifecycle restores focus to inline text field after hex/childWindow closes
        @Test
        func inlineTextSyncLifecycleRestoresFocusAfterHexFieldEditingEnds() throws {
            let textAnn = Annotation(
                kind: .text,
                start: CGPoint(x: 60, y: 60),
                end: CGPoint(x: 180, y: 100),
                color: RGBAColor(red: 0.9, green: 0.2, blue: 0.2),
                text: "FocusTest",
                textSize: 22
            )
            let hosted = try makeHostedCanvas(width: 480, height: 320, annotations: [textAnn])
            defer { hosted.window.close() }
            let canvas = hosted.canvas
            let store = hosted.store

            let viewPt = NSPoint(x: textAnn.bounds.midX, y: canvas.bounds.height - textAnn.bounds.midY)
            let winPt = canvas.convert(viewPt, to: nil)
            let dbl = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: winPt,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: hosted.window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 2,
                pressure: 1
            ))
            canvas.mouseDown(with: dbl)
            #expect(store.overlayState.isEditingInlineText)
            let tf = try #require(activeInlineTextField(in: canvas))

            // Simulate hex field stealing focus, then ending hex edit
            store.overlayState.isEditingHexField = true
            let dummyField = NSTextField(frame: NSRect(x: 0, y: 0, width: 60, height: 20))
            hosted.container.addSubview(dummyField)
            hosted.window.makeFirstResponder(dummyField)
            #expect(store.overlayState.isEditingInlineText)

            store.overlayState.isEditingHexField = false
            canvas.syncInlineEditorLifecycle()
            let fr = hosted.window.firstResponder
            #expect(fr === tf || fr === tf.currentEditor())
            canvas.cancelInlineTextEditing()
        }

        // Track 3 Counterexample: AreaSelectionView inline panel missing onUndoInlineText cancels inline text on store.undo()
        @Test
        func inlineFloatingPanelUndoWhileEditingTextPreservesSessionWhenTypingUndoAvailable() throws {
            let img = try makeTestImage(width: 400, height: 300)
            let controller = CaptureSessionController()
            let inline = controller.makeInlineEditorViewForTesting(image: img, scale: 1)
            defer { inline.view.teardownForDealloc() }

            let win = Gate2KeyPanel(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.contentView = inline.view
            win.makeKeyAndOrderFront(nil)
            defer { win.close() }

            inline.editor.selectTool(.text)
            let draft = inline.editor.beginDraftTextAnnotation(at: CGPoint(x: 80, y: 80))
            // Simulate InlineTextSession begin via double-click or direct canvas text click
            inline.view.teardownInlineAnnotation()
            let inline2 = controller.makeInlineEditorViewForTesting(image: img, scale: 1)
            win.contentView = inline2.view
            _ = draft

            inline2.editor.selectTool(.text)
            let downPt = NSPoint(x: 100, y: 150)
            let winPt = inline2.view.convert(downPt, to: nil)
            let ev = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: winPt,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: win.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            inline2.view.mouseDown(with: ev)
            inline2.view.mouseUp(with: ev)
            #expect(inline2.editor.overlayState.isEditingInlineText)

            let tf = try #require(activeInlineTextField(in: inline2.view))
            let tv = try #require(tf.currentEditor() as? NSTextView)
            tv.insertText("Hello", replacementRange: NSRange(location: 0, length: 0))
            #expect(tv.undoManager?.canUndo == true)

            // Clicking the Undo toolbar button calls editor.undo(): must undo typing, NOT destroy the inline session!
            inline2.editor.undo()
            #expect(inline2.editor.overlayState.isEditingInlineText, "Inline floating panel editor.undo() cancelled inline text instead of undoing typing")
            inline2.view.teardownForDealloc()
        }

        // Track 3: Arrow nudge >600ms gap, selectTool/undo/redo/commit breaks coalescing
        @Test
        func arrowNudgeCoalescingBreaksOn600msGapUndoRedoCommitAndSelectTool() async throws {
            let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(), scale: 1))
            let rect = Annotation(kind: .rectangle, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 100, y: 100))
            store.addAnnotation(rect)
            let baseUndo = store.undoCountForTesting

            store.nudgeSelectedAnnotation(dx: 1, dy: 0)
            try await Task.sleep(for: .milliseconds(650))
            store.nudgeSelectedAnnotation(dx: 1, dy: 0)
            #expect(store.undoCountForTesting == baseUndo + 2)

            // selectTool breaks coalescing
            store.selectTool(.select)
            store.selectAnnotation(id: rect.id)
            store.nudgeSelectedAnnotation(dx: 1, dy: 0)
            #expect(store.undoCountForTesting == baseUndo + 3)

            // undo + redo break coalescing
            store.undo()
            store.redo()
            store.selectAnnotation(id: rect.id)
            store.nudgeSelectedAnnotation(dx: 1, dy: 0)
            #expect(store.undoCountForTesting == baseUndo + 4)

            // commit (via applyLiveColor) breaks coalescing
            store.inspectorState.color = Color(.sRGB, red: 0.1, green: 0.8, blue: 0.2, opacity: 1)
            store.applyLiveColor()
            store.nudgeSelectedAnnotation(dx: 1, dy: 0)
            #expect(store.undoCountForTesting == baseUndo + 6)
        }

        // Track 3 Counterexample: rotate()/applyCrop()/resetCrop()/toggleBackdropPanel() clear selectedID without restoring presets,
        // causing subsequent selectTool() to overwrite tool presets with the previously selected annotation's style!
        @Test
        func geometryMutationAndModeActivationDoNotLeakSelectedStyleIntoToolPresets() throws {
            let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 500, height: 360), scale: 1))

            // Establish clean standard preset (red, 5.5pt)
            store.selectTool(.rectangle)
            store.inspectorState.color = Color(.sRGB, red: 0.941, green: 0.267, blue: 0.220, opacity: 1)
            store.applyLiveColor()
            store.inspectorState.lineWidth = 5.5
            store.applyLiveLineWidth(isEditing: false)

            let greenRect = Annotation(
                kind: .rectangle,
                start: CGPoint(x: 40, y: 40),
                end: CGPoint(x: 120, y: 100),
                color: RGBAColor(red: 0.15, green: 0.78, blue: 0.30),
                lineWidth: 11.0
            )
            store.addAnnotation(greenRect)
            store.selectAnnotation(id: greenRect.id)
            #expect(abs(store.inspectorState.lineWidth - 11.0) < 0.01)

            // Rotating clears selectedID; must restore clean presets instead of leaving green 11pt in store.inspectorState.color/lineWidth
            store.rotate()
            #expect(store.inspectorState.selectedID == nil)
            store.selectTool(.arrow)
            #expect(abs(store.inspectorState.lineWidth - 5.5) < 0.01, "rotate() leaked selected lineWidth \(store.inspectorState.lineWidth) into tool presets")
            #expect(abs(store.rgbaColor().red - 0.941) < 0.02, "rotate() leaked selected color into tool presets")

            // Switching back to rectangle must also preserve clean presets
            store.selectTool(.rectangle)
            #expect(abs(store.inspectorState.lineWidth - 5.5) < 0.01)
            #expect(abs(store.rgbaColor().red - 0.941) < 0.02)
        }

        // Track 4: Multi-display validIntersection handles NaN, infinite, null, zero-width, zero-height, and negative coordinates
        @Test
        func validIntersectionRejectsPathologicalNaNInfiniteNullAndZeroDimensionRects() {
            let negDisplay = CGRect(x: -1920, y: -120, width: 1920, height: 1080)
            let nanRect = CGRect(x: CGFloat.nan, y: 0, width: 200, height: 200)
            let infRect = CGRect(x: CGFloat.infinity, y: 0, width: 200, height: 200)
            let infSizeRect = CGRect(x: -1000, y: 0, width: CGFloat.infinity, height: 200)
            let zeroW = CGRect(x: -1000, y: 100, width: 0, height: 200)
            let zeroH = CGRect(x: -1000, y: 100, width: 200, height: 0)

            #expect(CaptureSessionController.validIntersection(CGRect.null, with: negDisplay) == nil)
            #expect(CaptureSessionController.validIntersection(nanRect, with: negDisplay) == nil)
            #expect(CaptureSessionController.validIntersection(infRect, with: negDisplay) == nil)
            #expect(CaptureSessionController.validIntersection(infSizeRect, with: CGRect.infinite) == nil)
            #expect(CaptureSessionController.validIntersection(zeroW, with: negDisplay) == nil)
            #expect(CaptureSessionController.validIntersection(zeroH, with: negDisplay) == nil)

            let validSpan = CGRect(x: -200, y: -50, width: 400, height: 200)
            let inter = CaptureSessionController.validIntersection(validSpan, with: negDisplay)
            #expect(inter == CGRect(x: -200, y: -50, width: 200, height: 200))
        }
    }

    @Test("audit: counter edge shrink, ghost arrow/0x0 crop rejection, backdrop contentBounds clamp, and undo preserves SDR ref")
    @MainActor
    func editorAuditRegressions() throws {
        // 1. Counter shrinks via .east edge handle
        let counter = Annotation(kind: .counter, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 148, y: 148), counterNumber: 1)
        let shrunk = AnnotationResizeGeometry.resize(counter, handle: .east, to: CGPoint(x: 128, y: 124))
        #expect(abs(shrunk.bounds.width - 28.0) < 0.01 && abs(shrunk.bounds.height - 28.0) < 0.01)

        // 2. Ghost 0-length arrow and 0x0 crop are rejected
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = try #require(CGContext(
            data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 400 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.9, blue: 0.92, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let img = try #require(ctx.makeImage())
        let store = EditorStore(document: AnnotationDocument(image: img, scale: 1.0))
        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 300 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 300 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )
        store.selectTool(.arrow)
        engine.begin(at: CGPoint(x: 50, y: 50), in: store, onStartDraftText: { _ in })
        engine.finish(in: store, isInlineTextActive: false)
        #expect(store.document.annotations.isEmpty)

        store.selectTool(.crop)
        engine.begin(at: CGPoint(x: 80, y: 80), in: store, onStartDraftText: { _ in })
        engine.finish(in: store, isInlineTextActive: false)
        #expect(store.inspectorState.pendingCrop == nil)

        // 3. duplicate/nudge/text clamp strictly inside document.contentBounds when backdrop.padding > 0
        store.setBackdropEnabled(true)
        let pad = store.document.backdrop?.padding ?? 0
        #expect(pad > 0)
        let textBounds = store.fittedClampedTextBounds(text: "Hello", textSize: 20, origin: CGPoint(x: 5, y: 5), canvasBounds: store.document.contentBounds)
        #expect(textBounds.minX >= store.document.contentBounds.minX && textBounds.minY >= store.document.contentBounds.minY)
        let nearEdge = Annotation(kind: .rectangle, start: CGPoint(x: store.document.contentBounds.maxX - 30, y: store.document.contentBounds.maxY - 30), end: CGPoint(x: store.document.contentBounds.maxX - 2, y: store.document.contentBounds.maxY - 2))
        store.addAnnotation(nearEdge)
        store.selectAnnotation(id: nearEdge.id)
        store.nudgeSelectedAnnotation(dx: 50, dy: 50)
        #expect(store.selectedAnnotation!.bounds.maxX <= store.document.contentBounds.maxX + 0.01)

        // 4. Annotation-only undo/redo preserves sdrReferenceImage identity (no full HDR re-scan/re-tonemap)
        let hdrCtx = try #require(BitmapContextFactory.makeContext(
            width: 200, height: 150, precision: .hdrFloat16,
            colorSpace: BitmapContextFactory.extendedLinearDisplayP3
        ))
        hdrCtx.setFillColor(CGColor(colorSpace: BitmapContextFactory.extendedLinearDisplayP3, components: [2.5, 2.5, 2.5, 1.0])!)
        hdrCtx.fill(CGRect(x: 0, y: 0, width: 200, height: 150))
        let hdrImg = try #require(BitmapContextFactory.makeCGImage(from: hdrCtx, headroom: 2.5))
        let hdrStore = EditorStore(
            document: AnnotationDocument(image: hdrImg, scale: 1.0),
            sdrReferenceImage: img,
            hdrMetadata: HDRImageInspector.inspect(hdrImg)
        )
        hdrStore.addAnnotation(Annotation(kind: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 60, y: 60)))
        let beforeUndoRef = hdrStore.sdrReferenceImage
        hdrStore.undo()
        #expect(hdrStore.sdrReferenceImage === beforeUndoRef)
    }
}
