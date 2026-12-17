import AnnotationEditorKit
import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import AirCapCore

private struct EditorWave3SplitMix64 {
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
    struct Wave3EditorInteractionTests {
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
        store.zoom = 1.0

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
        #expect(store.selectedID == rect.id)

        // Blank click inside canvas bounds (in superview coordinates: canvas origin is (60, 60))
        let blankSuperviewPt = NSPoint(x: 60 + 350, y: 60 + 220)
        #expect(canvas.hitTest(blankSuperviewPt) === canvas)

        // Outside-bounds click must NOT be hijacked by canvas
        let outsideSuperviewPt = NSPoint(x: 15, y: 15)
        #expect(canvas.hitTest(outsideSuperviewPt) == nil)

        // Clicking blank document point clears selectedID
        canvas.performVerificationClick(at: CGPoint(x: 350, y: 220))
        #expect(store.selectedID == nil)

        // Esc (cancelOperation) clears selectedID when non-nil
        store.selectAnnotation(id: rect.id)
        #expect(store.selectedID == rect.id)
        canvas.cancelOperation(nil)
        #expect(store.selectedID == nil)
        #expect(store.document.annotations.count == 1)
    }

    // W3-T3-1 Property: 120-trial SplitMix64 across randomized hitTest points & Esc deselections
    @Test
    func property_selectBlankHitTestAndEscapeDeselectionInvariant() throws {
        var rng = EditorWave3SplitMix64(seed: 0x3301_0001)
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
                canvas.performVerificationClick(at: CGPoint(x: blankDocX, y: blankDocY))
            } else {
                canvas.cancelOperation(nil)
            }
            #expect(store.selectedID == nil)
            #expect(store.document.annotations == [rect])
        }
    }

    // W3-T3-2 Property: 200-color SplitMix64 verifying InlineTextSession ink polarity matches AnnotationRenderer.prefersDarkBadgeInk
    @Test
    func property_inlineTextPillForegroundMatchesRendererBadgeInkPolarity() throws {
        var rng = EditorWave3SplitMix64(seed: 0x3302_0002)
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
        #expect(store.isEditingInlineText)
        let tf1 = try #require(activeInlineTextField(in: canvas))
        store.color = Color(.sRGB, red: 0.1, green: 0.7, blue: 0.9, opacity: 1.0)
        store.applyLiveColor()
        store.textSize = 44
        store.applyLiveTextSize()
        canvas.syncInlineEditorLifecycle()
        if let ed = tf1.currentEditor() {
            ed.string = "CancelledEdit"
        } else {
            tf1.stringValue = "CancelledEdit"
        }

        canvas.cancelOperation(nil)
        #expect(!store.isEditingInlineText)
        #expect(store.undoCountForTesting == undoCountBefore)
        let afterCancel = try #require(store.document.annotations.first(where: { $0.id == textAnn.id }))
        #expect(afterCancel.text == "Original")
        #expect(abs(afterCancel.textSize - 22) < 0.01)
        #expect(afterCancel.color == initialColor)

        // 2. While editing text, isEditingHexField = true + controlTextDidEndEditing preserves session
        try doubleClickTextAnnotation()
        #expect(store.isEditingInlineText)
        let tf2 = try #require(activeInlineTextField(in: canvas))
        store.isEditingHexField = true
        tf2.delegate?.controlTextDidEndEditing?(
            Notification(name: NSControl.textDidEndEditingNotification, object: tf2)
        )
        #expect(store.isEditingInlineText)
        #expect(tf2.superview != nil)
        store.isEditingHexField = false

        // 3. Mutate color + textSize + text, commit, then single store.undo() reverts all 3 atomically
        store.color = Color(.sRGB, red: 0.15, green: 0.75, blue: 0.35, opacity: 1.0)
        store.applyLiveColor()
        store.textSize = 38
        store.applyLiveTextSize()
        canvas.syncInlineEditorLifecycle()
        if let ed = tf2.currentEditor() {
            ed.string = "CommittedEdit"
        } else {
            tf2.stringValue = "CommittedEdit"
        }

        canvas.commitInlineTextEditing()
        #expect(!store.isEditingInlineText)
        #expect(store.undoCountForTesting == undoCountBefore + 1)
        let committed = try #require(store.document.annotations.first(where: { $0.id == textAnn.id }))
        #expect(committed.text == "CommittedEdit")
        #expect(abs(committed.textSize - 38) < 0.01)
        #expect(abs(committed.color.green - 0.75) < 0.02)

        store.undo()
        let reverted = try #require(store.document.annotations.first(where: { $0.id == textAnn.id }))
        #expect(reverted.text == "Original")
        #expect(abs(reverted.textSize - 22) < 0.01)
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
        var rng = EditorWave3SplitMix64(seed: 0x3303_0003)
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
                if store.selectedID != targetID {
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
        var rng = EditorWave3SplitMix64(seed: 0x3304_0004)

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
        store.color = stdColor
        store.applyLiveColor()
        store.lineWidth = 5.5
        store.applyLiveLineWidth(isEditing: false)

        store.selectTool(.highlighter)
        store.color = Color(.sRGB, red: 1.0, green: 0.94, blue: 0.28, opacity: 1)
        store.applyLiveColor()
        store.lineWidth = 22.0
        store.applyLiveLineWidth(isEditing: false)

        store.selectTool(.text)
        store.textSize = 24.0
        store.applyLiveTextSize()
        store.textBackgroundEnabled = false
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
        #expect(abs(store.lineWidth - 9.0) < 0.01)
        store.selectTool(.arrow)
        #expect(abs(store.lineWidth - 5.5) < 0.01)
        #expect(abs(store.rgbaColor().red - 0.941) < 0.02)
        store.selectTool(.rectangle)
        #expect(abs(store.lineWidth - 5.5) < 0.01)
        #expect(abs(store.rgbaColor().red - 0.941) < 0.02)

        // 2. Selecting cyan 32pt highlighter then switching to .highlighter or .arrow restores clean presets
        store.selectAnnotation(id: cyanHighlighter.id)
        #expect(abs(store.lineWidth - 32.0) < 0.01)
        store.selectTool(.highlighter)
        #expect(abs(store.lineWidth - 22.0) < 0.01)
        #expect(abs(store.rgbaColor().red - 1.0) < 0.02)

        store.selectAnnotation(id: cyanHighlighter.id)
        store.selectTool(.arrow)
        #expect(abs(store.lineWidth - 5.5) < 0.01)
        #expect(abs(store.rgbaColor().red - 0.941) < 0.02)

        // 3. Selecting 48pt/bg=true text then switching tool restores text presets (24pt, bg=false)
        store.selectAnnotation(id: bigText.id)
        #expect(abs(store.textSize - 48.0) < 0.01)
        #expect(store.textBackgroundEnabled)
        store.selectTool(.text)
        #expect(abs(store.textSize - 24.0) < 0.01)
        #expect(!store.textBackgroundEnabled)
        #expect(abs(store.rgbaColor().red - 0.941) < 0.02)

        // 4. Deleting or undoing/redoing while an annotation is selected also restores presets
        store.selectAnnotation(id: greenRect.id)
        store.deleteSelected()
        #expect(abs(store.lineWidth - 5.5) < 0.01)
        #expect(abs(store.rgbaColor().red - 0.941) < 0.02)

        store.undo()
        store.selectAnnotation(id: bigText.id)
        store.undo()
        #expect(abs(store.textSize - 24.0) < 0.01)
        #expect(!store.textBackgroundEnabled)
        store.selectAnnotation(id: greenRect.id)
        store.redo()
        #expect(abs(store.lineWidth - 5.5) < 0.01)
    }

    // W3-T3-5 Property: Seeded random sequences of (selectAnnotation, mutateSelectedStyle, selectTool) never pollute tool presets
    @Test
    func property_toolPresetsNeverDriftUnderRandomSelectionAndToolSwitches() throws {
        var rng = EditorWave3SplitMix64(seed: 0x3305_0005)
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
        store.color = Color(.sRGB, red: 0.941, green: 0.267, blue: 0.220, opacity: 1)
        store.applyLiveColor()
        store.lineWidth = 5.5
        store.applyLiveLineWidth(isEditing: false)
        store.textSize = 24.0
        store.applyLiveTextSize()
        store.textBackgroundEnabled = false
        store.applyLiveTextBackground()

        store.selectTool(.highlighter)
        store.color = Color(.sRGB, red: 1.0, green: 0.94, blue: 0.28, opacity: 1)
        store.applyLiveColor()
        store.lineWidth = 22.0
        store.applyLiveLineWidth(isEditing: false)

        let ids = [rect.id, hi.id, txt.id]
        let tools: [EditorTool] = [.select, .rectangle, .ellipse, .arrow, .freehand, .highlighter, .text]

        for _ in 0..<150 {
            switch rng.nextInt(in: 0...2) {
            case 0:
                store.selectAnnotation(id: rng.pick(ids))
            case 1:
                if store.selectedID != nil {
                    store.color = Color(.sRGB, red: 0.05, green: 0.65, blue: 0.75, opacity: 1)
                    store.applyLiveColor()
                    store.lineWidth = rng.nextDouble(in: 12...18)
                    store.applyLiveLineWidth(isEditing: false)
                    store.textSize = 46.0
                    store.applyLiveTextSize()
                    store.textBackgroundEnabled = true
                    store.applyLiveTextBackground()
                }
            default:
                let nextTool = rng.pick(tools)
                store.selectTool(nextTool)
                if nextTool == .highlighter {
                    #expect(abs(store.lineWidth - 22.0) < 0.01)
                    #expect(abs(store.rgbaColor().red - 1.0) < 0.02)
                } else {
                    #expect(abs(store.lineWidth - 5.5) < 0.01)
                    #expect(abs(store.rgbaColor().red - 0.941) < 0.02)
                    #expect(abs(store.textSize - 24.0) < 0.01)
                    #expect(!store.textBackgroundEnabled)
                }
            }
        }
    }
    }
}
