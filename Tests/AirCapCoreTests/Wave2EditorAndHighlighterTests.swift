import AppKit
import AnnotationEditorKit
import CoreFoundationKit
import CoreGraphics
import Foundation
import os
import SwiftUI
import Testing
@testable import VisionIntelKit
@testable import AirCapCore

private struct Wave2SplitMix64 {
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

        #expect(store.selectedID == snapped.id)
        #expect(store.document.annotations.count == 1)
        #expect(store.document.annotations[0].highlightRects == origRects)
        #expect(!store.canUndo)

        // 2. Option+drag does NOT clone or move a text-snapped highlighter
        engine.begin(at: CGPoint(x: 120, y: 100), in: store, optionClone: true) { _ in }
        engine.update(to: CGPoint(x: 180, y: 140), square: false, fromCenter: false, bypassSnap: true, in: store)
        engine.finish(in: store, isInlineTextActive: false)

        #expect(store.document.annotations.count == 1)
        #expect(store.document.annotations[0].highlightRects == origRects)
        #expect(!store.canUndo)

        // 3. Arrow nudge and duplicate are no-ops on text-snapped highlighter
        store.nudgeSelectedAnnotation(dx: 12, dy: -8)
        #expect(store.document.annotations[0].highlightRects == origRects)
        #expect(!store.canUndo)
        #expect(store.duplicateSelectedAnnotation() == nil)
        #expect(store.document.annotations.count == 1)

        // 4. Recolor, delete, and undo/redo work cleanly
        store.color = Color(.sRGB, red: 0.2, green: 0.8, blue: 0.3, opacity: 1.0)
        store.applyLiveColor()
        #expect(abs(store.document.annotations[0].color.green - 0.8) < 0.02)
        #expect(store.canUndo)

        store.deleteSelected()
        #expect(store.document.annotations.isEmpty)

        store.undo()
        #expect(store.document.annotations.count == 1)
        #expect(store.document.annotations[0].highlightRects == origRects)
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

        #expect(abs(store.document.annotations[0].points[0].x - 85) < 1e-4)
        #expect(abs(store.document.annotations[0].points[0].y - 110) < 1e-4)
        #expect(store.canUndo)

        store.nudgeSelectedAnnotation(dx: 10, dy: -5)
        #expect(abs(store.document.annotations[0].points[0].x - 95) < 1e-4)
        #expect(abs(store.document.annotations[0].points[0].y - 105) < 1e-4)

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
            #expect(store.document.annotations[0].highlightRects == origRects)
        }
    }

    // W2-T3-1 & W2-T3-2 Property: 150 seeded trials verifying highlighter lock and drawing creation invariants
    @Test
    func property_highlighterLockAndToolCreationInvariant() throws {
        let img = try makeWave2Image(width: 500, height: 340)
        var rng = Wave2SplitMix64(seed: 0x2302_0002)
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

            #expect(store.document.annotations[0].highlightRects == snapped.highlightRects)
            store.selectAnnotation(id: snapped.id)
            store.nudgeSelectedAnnotation(dx: 5, dy: 5)
            #expect(store.document.annotations[0].highlightRects == snapped.highlightRects)

            // Freehand highlighter moves by exact drag delta
            let hitFree = CGPoint(x: x + w * 0.5, y: y + 60)
            engine.begin(at: hitFree, in: store, optionClone: false) { _ in }
            engine.update(to: CGPoint(x: hitFree.x + dx, y: hitFree.y + dy), square: false, fromCenter: false, bypassSnap: true, in: store)
            engine.finish(in: store, isInlineTextActive: false)
            #expect(abs(store.document.annotations[1].points[0].x - (x + dx)) < 1e-4)
            #expect(abs(store.document.annotations[1].points[0].y - (y + 60 + dy)) < 1e-4)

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
            store.pendingCrop = CGRect(x: 10, y: 10, width: 160, height: 140)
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
        var rng = Wave2SplitMix64(seed: 0x2303_0003)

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
                        store.pendingCrop = CGRect(x: 10, y: 10, width: sz.width - 30, height: sz.height - 30)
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

                if store.tool == .highlighter {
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
        var rng = Wave2SplitMix64(seed: 0x1D07_0002)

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

            // Second same-color overlapping stroke extends existing highlight without creating duplicate
            engine.begin(at: CGPoint(x: 130, y: midY), in: store) { _ in }
            engine.update(to: CGPoint(x: 270, y: midY), square: false, in: store)
            engine.finish(in: store, isInlineTextActive: false)
            #expect(store.document.annotations.count == 1)
            let mergedRects = store.document.annotations[0].highlightRects
            #expect(mergedRects.count == 1)
            #expect(mergedRects[0].minX <= 41 && mergedRects[0].maxX >= 295)

            // Undo restores previous single highlight cleanly
            store.undo()
            #expect(store.document.annotations.count == 1)
            #expect(store.document.annotations[0].highlightRects[0].maxX < 210)

            // Distinct color creates a separate second annotation
            store.color = Color(.sRGB, red: 0.988, green: 0.761, blue: 0.843, opacity: 1)
            engine.begin(at: CGPoint(x: 50, y: midY), in: store) { _ in }
            engine.update(to: CGPoint(x: 150, y: midY), square: false, in: store)
            engine.finish(in: store, isInlineTextActive: false)
            #expect(store.document.annotations.count == 2)
        }
    }
}
