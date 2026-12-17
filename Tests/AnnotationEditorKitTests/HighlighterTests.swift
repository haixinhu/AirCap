import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import AnnotationEditorKit

private func makeWhiteTextImage(width: Int, height: Int) throws -> CGImage {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw AnnotationRenderError.renderingFailed
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    NSColor.black.setFill()
    NSRect(x: 70, y: height / 2 - 8, width: 60, height: 16).fill()
    ctx.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    guard let cg = rep.cgImage else {
        throw AnnotationRenderError.renderingFailed
    }
    return cg
}

@Test
func highlighterTextSnapperAdaptsToMatchedLineHeightAndCenter() {
    let lines = [
        CGRect(x: 40, y: 80, width: 240, height: 24),
        CGRect(x: 40, y: 160, width: 180, height: 14)
    ]

    // 1. Horizontal sweep over line 1 locks Y to midY and adapts thickness to ~24 * 1.12
    let snapped = HighlighterTextSnapper.resolveStroke(
        start: CGPoint(x: 44, y: 95),
        current: CGPoint(x: 200, y: 89),
        rawPoints: [CGPoint(x: 44, y: 95), CGPoint(x: 200, y: 89)],
        textLineRects: lines,
        fallbackLineWidth: 22,
        lockStraight: false
    )
    #expect(snapped.isTextSnapped)
    #expect(snapped.style == .crispPolyline)
    #expect(abs(snapped.start.y - 92.0) < 1e-6)
    #expect(abs(snapped.end.y - 92.0) < 1e-6)
    #expect(abs(snapped.lineWidth - 24.0 * 1.12) < 1e-6)

    // 2. Misses all lines -> uses fallback width and smooth freehand when unlocked
    let free = HighlighterTextSnapper.resolveStroke(
        start: CGPoint(x: 20, y: 20),
        current: CGPoint(x: 90, y: 45),
        rawPoints: [CGPoint(x: 20, y: 20), CGPoint(x: 55, y: 38), CGPoint(x: 90, y: 45)],
        textLineRects: lines,
        fallbackLineWidth: 20,
        lockStraight: false
    )
    #expect(!free.isTextSnapped)
    #expect(free.style == .smooth)
    #expect(abs(free.lineWidth - 20.0) < 1e-6)

    // 3. Locked straight when no text line matched
    let locked = HighlighterTextSnapper.resolveStroke(
        start: CGPoint(x: 20, y: 20),
        current: CGPoint(x: 120, y: 34),
        rawPoints: [CGPoint(x: 20, y: 20), CGPoint(x: 120, y: 34)],
        textLineRects: lines,
        fallbackLineWidth: 22,
        lockStraight: true
    )
    #expect(locked.style == .crispPolyline)
    #expect(abs(locked.end.y - 20.0) < 1e-6)
}

@Test
func highlighterRendersWithMultiplyPreservingBlackInkAndSittingUnderShapes() async throws {
    let base = try makeWhiteTextImage(width: 240, height: 120)
    let yellow = RGBAColor(red: 1.0, green: 0.90, blue: 0.0, alpha: 1.0)
    let blue = RGBAColor(red: 0.18, green: 0.56, blue: 0.98, alpha: 1.0)

    let highlight = Annotation(
        kind: .highlighter,
        start: CGPoint(x: 30, y: 60),
        end: CGPoint(x: 190, y: 60),
        color: yellow,
        lineWidth: 28,
        points: [CGPoint(x: 30, y: 60), CGPoint(x: 190, y: 60)],
        freehandStyle: .crispPolyline
    )
    let filledRectDrawnEarlier = Annotation(
        kind: .rectangle,
        start: CGPoint(x: 140, y: 45),
        end: CGPoint(x: 180, y: 75),
        color: blue,
        isFilled: true
    )
    let doc = AnnotationDocument(image: base, scale: 1, annotations: [filledRectDrawnEarlier, highlight])
    let rendered = try await AnnotationRenderer.renderOffscreen(document: doc)
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    let bpr = rendered.bytesPerRow

    // 1. White background under highlight (x=45, y=60) becomes tinted yellow (blue channel drops noticeably, red stays high)
    let bgOff = 60 * bpr + 45 * 4
    #expect(bytes[bgOff] > 230)
    #expect(bytes[bgOff + 1] > 215)
    #expect(bytes[bgOff + 2] < 190)

    // 2. Black ink bar under highlight (x=100, y=60) stays deep black (< 25) thanks to .multiply blend
    let inkOff = 60 * bpr + 100 * 4
    #expect(bytes[inkOff] < 25 && bytes[inkOff + 1] < 25 && bytes[inkOff + 2] < 25)

    // 3. Semantic Z-order: filled blue rectangle (Z=2b) still renders above highlighter (Z=2a) at (160, 60)
    let rectOff = 60 * bpr + 160 * 4
    #expect(bytes[rectOff + 2] > bytes[rectOff] + 80)
}

@Test
func wordTokenAndColumnBoundedMultiLineHighlighterSnapsCleanlyWithoutMergingLineGaps() async throws {
    let col0Line1Tokens = [
        CGRect(x: 40, y: 100, width: 48, height: 18),  // "Rowan"
        CGRect(x: 94, y: 100, width: 42, height: 18),  // "Bhatt"
        CGRect(x: 142, y: 100, width: 64, height: 18), // "exported"
        CGRect(x: 212, y: 100, width: 28, height: 18)  // "Q3"
    ]
    let lines = [
        TextLineLayout(rect: CGRect(x: 40, y: 100, width: 200, height: 18), columnIndex: 0, tokens: col0Line1Tokens),
        TextLineLayout(rect: CGRect(x: 40, y: 128, width: 88, height: 18), columnIndex: 0, tokens: [
            CGRect(x: 40, y: 128, width: 48, height: 18),
            CGRect(x: 92, y: 128, width: 36, height: 18)
        ]),
        // Right sidebar line at same Y as line 1 & 2, in column 1 -> must never be touched
        TextLineLayout(rect: CGRect(x: 320, y: 100, width: 140, height: 18), columnIndex: 1, tokens: [])
    ]

    // 1. Word-token snap on single line: drag mid-"exported" (170, 109) to mid-"Q3" (226, 109)
    let wordSnap = HighlighterTextSnapper.resolveStroke(
        start: CGPoint(x: 170, y: 109),
        current: CGPoint(x: 226, y: 109),
        rawPoints: [CGPoint(x: 170, y: 109), CGPoint(x: 226, y: 109)],
        textLines: lines,
        fallbackLineWidth: 22,
        lockStraight: false
    )
    #expect(wordSnap.isTextSnapped)
    #expect(wordSnap.highlightRects.count == 1)
    #expect(wordSnap.highlightRects[0].minX <= 142)
    #expect(wordSnap.highlightRects[0].maxX >= 240)

    // 2. Column-bounded multi-line forward drag: line 1 -> line 2 in column 0
    let multi = HighlighterTextSnapper.resolveStroke(
        start: CGPoint(x: 46, y: 109),
        current: CGPoint(x: 118, y: 137),
        rawPoints: [CGPoint(x: 46, y: 109), CGPoint(x: 118, y: 137)],
        textLines: lines,
        fallbackLineWidth: 22,
        lockStraight: false
    )
    #expect(multi.isTextSnapped)
    #expect(multi.highlightRects.count == 2)
    #expect(multi.highlightRects[0].maxX <= 246) // never bleeds into column 1 (x=320)
    #expect(multi.highlightRects[1].maxX >= 120 && multi.highlightRects[1].maxX <= 136)
    #expect(multi.highlightRects[0].maxY < multi.highlightRects[1].minY) // clean gap preserved

    // 3. Reverse drag (line 2 -> line 1) produces same 2 ordered rects
    let reverse = HighlighterTextSnapper.resolveStroke(
        start: CGPoint(x: 118, y: 137),
        current: CGPoint(x: 46, y: 109),
        rawPoints: [CGPoint(x: 118, y: 137), CGPoint(x: 46, y: 109)],
        textLines: lines,
        fallbackLineWidth: 22,
        lockStraight: false
    )
    #expect(reverse.highlightRects.count == 2)
    #expect(reverse.highlightRects[0].maxY < reverse.highlightRects[1].minY)

    // 4. Pixel render check: both lines yellow-tinted, inter-line gap stays pure white (> 250)
    let base = try makeWhiteTextImage(width: 300, height: 200)
    let ann = Annotation(
        kind: .highlighter,
        start: CGPoint(x: 40, y: 100),
        end: CGPoint(x: 240, y: 146),
        color: RGBAColor(red: 1.0, green: 0.92, blue: 0.22, alpha: 1.0),
        lineWidth: 20,
        highlightRects: multi.highlightRects
    )
    let doc = AnnotationDocument(image: base, scale: 1, annotations: [ann])
    let rendered = try await AnnotationRenderer.renderOffscreen(document: doc)
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    let bpr = rendered.bytesPerRow

    let line1Off = 109 * bpr + 160 * 4
    let gapOff = 123 * bpr + 80 * 4
    let line2Off = 137 * bpr + 80 * 4
    #expect(bytes[line1Off] > 235 && bytes[line1Off + 2] < 210)
    #expect(bytes[line2Off] > 235 && bytes[line2Off + 2] < 210)
    #expect(bytes[gapOff] > 250 && bytes[gapOff + 1] > 250 && bytes[gapOff + 2] > 250)
}

@Test
func highlighterOverBlurDoesNotLeakUnblurredPixelsAndPreservesBlackText() async throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = try #require(CGContext(
        data: nil,
        width: 240,
        height: 120,
        bitsPerComponent: 8,
        bytesPerRow: 240 * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 120))
    // High-contrast vertical stripes in left region (x = 20..80) that will be blurred
    for x in stride(from: 20, to: 80, by: 4) {
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: x, y: 20, width: 2, height: 80))
    }
    // Crisp black text bar on right (x = 130..170)
    ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 130, y: 45, width: 40, height: 30))
    let base = try #require(ctx.makeImage())

    let blur = Annotation(kind: .blur, start: CGPoint(x: 15, y: 15), end: CGPoint(x: 85, y: 105), blurIntensity: 1.6)
    let highlight = Annotation(
        kind: .highlighter,
        start: CGPoint(x: 20, y: 60),
        end: CGPoint(x: 210, y: 60),
        color: RGBAColor(red: 1.0, green: 0.94, blue: 0.28, alpha: 1.0),
        lineWidth: 24,
        points: [CGPoint(x: 20, y: 60), CGPoint(x: 210, y: 60)]
    )
    let doc = AnnotationDocument(image: base, scale: 1, annotations: [blur, highlight])
    let rendered = try await AnnotationRenderer.renderOffscreen(document: doc)
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    let bpr = rendered.bytesPerRow

    // 1. Black text ink inside highlight stays jet black (< 20)
    let inkOff = 60 * bpr + 150 * 4
    #expect(bytes[inkOff] < 20 && bytes[inkOff + 1] < 20 && bytes[inkOff + 2] < 20)

    // 2. White paper inside highlight turns luminous yellow
    let bgOff = 60 * bpr + 195 * 4
    #expect(bytes[bgOff] > 240 && bytes[bgOff + 1] > 230 && bytes[bgOff + 2] < 170)

    // 3. Blur+highlighter overlap does NOT leak pure unblurred black/white stripes (no pixel at (20..76) is pure 0,0,0)
    var hasPureBlackStripe = false
    for x in stride(from: 22, to: 74, by: 4) {
        let off = 60 * bpr + x * 4
        if bytes[off] < 10 && bytes[off + 1] < 10 && bytes[off + 2] < 10 {
            hasPureBlackStripe = true
            break
        }
    }
    #expect(!hasPureBlackStripe)
}

@Test
func layerMaskedDrawVectorOverlaySeparatesBlursHighlightersAndForegroundForGPUCompositing() throws {
    let base = try makeWhiteTextImage(width: 240, height: 120)
    let highlight = Annotation(
        kind: .highlighter,
        start: CGPoint(x: 15, y: 60),
        end: CGPoint(x: 145, y: 60),
        color: RGBAColor(red: 1.0, green: 0.94, blue: 0.28, alpha: 1.0),
        lineWidth: 22,
        points: [CGPoint(x: 15, y: 60), CGPoint(x: 145, y: 60)]
    )
    let rect = Annotation(kind: .rectangle, start: CGPoint(x: 160, y: 30), end: CGPoint(x: 210, y: 90), isFilled: true)
    let doc = AnnotationDocument(image: base, scale: 1, annotations: [highlight, rect])

    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let canvasRect = CGRect(x: 0, y: 0, width: 240, height: 120)

    let hiCtx = try #require(CGContext(
        data: nil, width: 240, height: 120, bitsPerComponent: 8, bytesPerRow: 240 * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    AnnotationRenderer.drawVectorOverlay(
        document: doc, in: canvasRect, cg: hiCtx, zoom: 1.0, selectedID: nil,
        layers: [.lightHighlighters], rawHighlighterFill: true
    )
    let hiImg = try #require(hiCtx.makeImage())
    let hiBytes = try #require(CFDataGetBytePtr(try #require(hiImg.dataProvider?.data)))
    #expect(hiBytes[60 * hiImg.bytesPerRow + 60 * 4 + 3] > 100)
    #expect(hiBytes[60 * hiImg.bytesPerRow + 185 * 4 + 3] == 0)

    let fgCtx = try #require(CGContext(
        data: nil, width: 240, height: 120, bitsPerComponent: 8, bytesPerRow: 240 * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    AnnotationRenderer.drawVectorOverlay(
        document: doc, in: canvasRect, cg: fgCtx, zoom: 1.0, selectedID: nil,
        layers: [.foreground]
    )
    let fgImg = try #require(fgCtx.makeImage())
    let fgBytes = try #require(CFDataGetBytePtr(try #require(fgImg.dataProvider?.data)))
    #expect(fgBytes[60 * fgImg.bytesPerRow + 60 * 4 + 3] == 0)
    #expect(fgBytes[60 * fgImg.bytesPerRow + 185 * 4 + 3] > 200)
}

@Test
func multiLineDragPastShortLastLineCapturesShortLastLineForwardAndReverse() {
    let lines = [
        TextLineLayout(rect: CGRect(x: 40, y: 40, width: 220, height: 18), columnIndex: 0),
        TextLineLayout(rect: CGRect(x: 42, y: 62, width: 218, height: 18), columnIndex: 0),
        TextLineLayout(rect: CGRect(x: 39, y: 84, width: 34, height: 18), columnIndex: 0) // short 2-char "答复"
    ]
    let forward = HighlighterTextSnapper.resolveStroke(
        start: CGPoint(x: 42, y: 49),
        current: CGPoint(x: 245, y: 94), // cursor stops at bottom-right whitespace of bubble
        rawPoints: [CGPoint(x: 42, y: 49), CGPoint(x: 245, y: 94)],
        textLines: lines,
        fallbackLineWidth: 22,
        lockStraight: false
    )
    #expect(forward.isTextSnapped)
    #expect(forward.highlightRects.count == 3)
    #expect(forward.highlightRects[2].maxX >= 73.0)

    let reverse = HighlighterTextSnapper.resolveStroke(
        start: CGPoint(x: 68, y: 93),
        current: CGPoint(x: 42, y: 49),
        rawPoints: [CGPoint(x: 68, y: 93), CGPoint(x: 42, y: 49)],
        textLines: lines,
        fallbackLineWidth: 22,
        lockStraight: false
    )
    #expect(reverse.isTextSnapped)
    #expect(reverse.highlightRects.count == 3)
}

@Test
func compactParagraphAlignsLeftRailAndFusesIntoSingleSmoothContourWhileWideSpacingKeepsGap() async throws {
    let compactLines = [
        TextLineLayout(rect: CGRect(x: 40, y: 40, width: 180, height: 16), columnIndex: 0),
        TextLineLayout(rect: CGRect(x: 44, y: 60, width: 176, height: 21), columnIndex: 0), // 4px jitter + 5px height variance
        TextLineLayout(rect: CGRect(x: 41, y: 84, width: 64, height: 16), columnIndex: 0)
    ]
    let snapped = HighlighterTextSnapper.resolveStroke(
        start: CGPoint(x: 42, y: 48),
        current: CGPoint(x: 190, y: 92),
        rawPoints: [CGPoint(x: 42, y: 48), CGPoint(x: 190, y: 92)],
        textLines: compactLines,
        fallbackLineWidth: 20,
        lockStraight: false
    )
    #expect(snapped.highlightRects.count == 3)
    // Left rail aligned cleanly
    #expect(abs(snapped.highlightRects[0].minX - snapped.highlightRects[1].minX) < 0.01)
    #expect(abs(snapped.highlightRects[1].minX - snapped.highlightRects[2].minX) < 0.01)
    // Compact lines fuse into 1 continuous SelectionContourBuilder cluster
    #expect(SelectionContourBuilder.clusterCount(for: snapped.highlightRects) == 1)

    let base = try makeWhiteTextImage(width: 260, height: 140)
    let ann = Annotation(
        kind: .highlighter,
        start: snapped.start,
        end: snapped.end,
        color: RGBAColor(red: 1.0, green: 0.92, blue: 0.22, alpha: 1.0),
        lineWidth: snapped.lineWidth,
        highlightRects: snapped.highlightRects
    )
    let rendered = try await AnnotationRenderer.renderOffscreen(document: AnnotationDocument(image: base, scale: 1, annotations: [ann]))
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    // Inter-line seam between line 0 and line 1 (y ~ 58) is tinted yellow with zero white crack
    let seamY = Int(snapped.highlightRects[0].maxY)
    let off = seamY * rendered.bytesPerRow + 100 * 4
    #expect(bytes[off] > 235 && bytes[off + 2] < 210)
}

@Test
func outlierLeftLineDoesNotPullParagraphLeftRailAndGrazingOverlapStaysSeparate() {
    let lines = [
        TextLineLayout(rect: CGRect(x: 40, y: 40, width: 180, height: 18), columnIndex: 0),
        TextLineLayout(rect: CGRect(x: 30, y: 62, width: 190, height: 18), columnIndex: 0), // 10px left outlier
        TextLineLayout(rect: CGRect(x: 41, y: 84, width: 179, height: 18), columnIndex: 0),
        TextLineLayout(rect: CGRect(x: 40, y: 106, width: 180, height: 18), columnIndex: 0)
    ]
    let snapped = HighlighterTextSnapper.resolveStroke(
        start: CGPoint(x: 44, y: 49),
        current: CGPoint(x: 190, y: 115),
        rawPoints: [CGPoint(x: 44, y: 49), CGPoint(x: 190, y: 115)],
        textLines: lines,
        fallbackLineWidth: 22,
        lockStraight: false
    )
    #expect(snapped.highlightRects.count == 4)
    #expect(snapped.highlightRects[0].minX >= 36.0)
    #expect(snapped.highlightRects[2].minX >= 36.0)
    #expect(snapped.highlightRects[3].minX >= 36.0)

    // Grazing 2pt horizontal overlap stays as 2 separate clusters instead of creating a thin-neck spike
    let grazingRects = [
        CGRect(x: 160, y: 40, width: 60, height: 20),
        CGRect(x: 40, y: 60, width: 122, height: 20)
    ]
    #expect(SelectionContourBuilder.clusterCount(for: grazingRects) == 2)
}

// W2-T3-1 & W2-T3-2: Annotation.isPositionLocked & AnnotationRenderPlan foreground hit-test exclusion
@Test
func positionLockedContractAndBackgroundExclusionHitTesting() throws {
    let snappedRects = [CGRect(x: 40, y: 60, width: 140, height: 20)]
    let snapped = Annotation(
        kind: .highlighter,
        start: CGPoint(x: 40, y: 60),
        end: CGPoint(x: 180, y: 80),
        highlightRects: snappedRects
    )
    let freehandHighlighter = Annotation(
        kind: .highlighter,
        start: CGPoint(x: 40, y: 120),
        end: CGPoint(x: 180, y: 120),
        points: [CGPoint(x: 40, y: 120), CGPoint(x: 180, y: 120)]
    )
    let rect = Annotation(
        kind: .rectangle,
        start: CGPoint(x: 80, y: 50),
        end: CGPoint(x: 130, y: 90),
        isFilled: true
    )
    let blur = Annotation(kind: .blur, start: CGPoint(x: 200, y: 40), end: CGPoint(x: 260, y: 90))
    let spotlight = Annotation(kind: .spotlight, start: CGPoint(x: 200, y: 110), end: CGPoint(x: 260, y: 160))

    #expect(snapped.isPositionLocked)
    #expect(!freehandHighlighter.isPositionLocked)
    #expect(!rect.isPositionLocked)
    #expect(!blur.isPositionLocked)
    #expect(!spotlight.isPositionLocked)
    for kind in AnnotationKind.allCases where kind != .highlighter {
        let sample = Annotation(kind: kind, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 50, y: 50))
        #expect(!sample.isPositionLocked)
    }

    let doc = AnnotationDocument(
        image: try makeWhiteTextImage(width: 300, height: 200),
        scale: 1,
        annotations: [blur, spotlight, snapped, freehandHighlighter, rect]
    )

    // Uncovered snapped highlighter point (55, 70)
    #expect(doc.hitTestAnnotation(at: CGPoint(x: 55, y: 70))?.id == snapped.id)
    #expect(doc.hitTestForegroundAnnotation(at: CGPoint(x: 55, y: 70)) == nil)

    // Freehand highlighter point (100, 120)
    #expect(doc.hitTestAnnotation(at: CGPoint(x: 100, y: 120))?.id == freehandHighlighter.id)
    #expect(doc.hitTestForegroundAnnotation(at: CGPoint(x: 100, y: 120)) == nil)

    // Blur & spotlight points excluded by foreground hit-test
    #expect(doc.hitTestForegroundAnnotation(at: CGPoint(x: 230, y: 65)) == nil)
    #expect(doc.hitTestForegroundAnnotation(at: CGPoint(x: 230, y: 135)) == nil)

    // Foreground rectangle overlapping snapped highlighter at (105, 70) still hits
    #expect(doc.hitTestForegroundAnnotation(at: CGPoint(x: 105, y: 70))?.id == rect.id)
}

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

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }
}

// W2-T3-1 & W2-T3-2 Property: 150 seeded trials verifying isPositionLocked and foreground hit-test exclusion
@Test
func property_highlighterPositionLockAndForegroundHitTestExclusion() throws {
    let base = try makeWhiteTextImage(width: 400, height: 300)
    var rng = HighlighterSplitMix64(seed: 0x2301_0001)

    for _ in 0..<150 {
        let x = rng.nextDouble(in: 20...220)
        let y = rng.nextDouble(in: 20...180)
        let w = rng.nextDouble(in: 40...120)
        let h = rng.nextDouble(in: 14...28)
        let isSnapped = rng.nextBool()

        let highlighter = isSnapped
            ? Annotation(
                kind: .highlighter,
                start: CGPoint(x: x, y: y),
                end: CGPoint(x: x + w, y: y + h),
                highlightRects: [CGRect(x: x, y: y, width: w, height: h)]
            )
            : Annotation(
                kind: .highlighter,
                start: CGPoint(x: x, y: y + h / 2),
                end: CGPoint(x: x + w, y: y + h / 2),
                lineWidth: h,
                points: [CGPoint(x: x, y: y + h / 2), CGPoint(x: x + w, y: y + h / 2)]
            )
        #expect(highlighter.isPositionLocked == isSnapped)

        let doc = AnnotationDocument(image: base, scale: 1, annotations: [highlighter])
        let probe = CGPoint(x: x + w / 2, y: y + h / 2)
        #expect(doc.hitTestAnnotation(at: probe)?.id == highlighter.id)
        #expect(doc.hitTestForegroundAnnotation(at: probe) == nil)
    }
}

@Test
func sameColorOverlappingHighlightersAreIdempotentWhileDistinctColorsBlend() async throws {
    let base = try makeWhiteTextImage(width: 240, height: 120)
    let yellow = RGBAColor(red: 1.0, green: 0.945, blue: 0.463, alpha: 1.0)
    let rose = RGBAColor(red: 0.988, green: 0.761, blue: 0.843, alpha: 1.0)
    let rectA = CGRect(x: 30, y: 40, width: 120, height: 28)
    let rectB = CGRect(x: 70, y: 40, width: 120, height: 28)

    let single = Annotation(kind: .highlighter, start: CGPoint(x: 30, y: 54), end: CGPoint(x: 150, y: 54), color: yellow, highlightRects: [rectA])
    let overlapA = Annotation(kind: .highlighter, start: CGPoint(x: 30, y: 54), end: CGPoint(x: 150, y: 54), color: yellow, highlightRects: [rectA])
    let overlapB = Annotation(kind: .highlighter, start: CGPoint(x: 70, y: 54), end: CGPoint(x: 190, y: 54), color: yellow, highlightRects: [rectB])
    let distinctB = Annotation(kind: .highlighter, start: CGPoint(x: 70, y: 54), end: CGPoint(x: 190, y: 54), color: rose, highlightRects: [rectB])

    let singleImg = try await AnnotationRenderer.renderOffscreen(document: AnnotationDocument(image: base, scale: 1, annotations: [single]))
    let doubleImg = try await AnnotationRenderer.renderOffscreen(document: AnnotationDocument(image: base, scale: 1, annotations: [overlapA, overlapB]))
    let distinctImg = try await AnnotationRenderer.renderOffscreen(document: AnnotationDocument(image: base, scale: 1, annotations: [overlapA, distinctB]))

    let sBytes = try #require(CFDataGetBytePtr(try #require(singleImg.dataProvider?.data)))
    let dBytes = try #require(CFDataGetBytePtr(try #require(doubleImg.dataProvider?.data)))
    let mBytes = try #require(CFDataGetBytePtr(try #require(distinctImg.dataProvider?.data)))
    let offset = 45 * singleImg.bytesPerRow + 110 * 4

    #expect(abs(Int(sBytes[offset]) - Int(dBytes[offset])) <= 1)
    #expect(abs(Int(sBytes[offset + 1]) - Int(dBytes[offset + 1])) <= 1)
    #expect(abs(Int(sBytes[offset + 2]) - Int(dBytes[offset + 2])) <= 1)
    #expect(abs(Int(sBytes[offset + 1]) - Int(mBytes[offset + 1])) > 12)
}

@Test
func sameColorSnappedHighlightersMergeRectsDeterministically() {
    let merged = HighlighterTextSnapper.mergeHighlightRects([
        CGRect(x: 80, y: 40, width: 90, height: 20),
        CGRect(x: 30, y: 40, width: 60, height: 20),
        CGRect(x: 30, y: 72, width: 110, height: 20)
    ])
    #expect(merged.count == 2)
    #expect(abs(merged[0].minX - 30) < 1e-6)
    #expect(abs(merged[0].maxX - 170) < 1e-6)
    #expect(abs(merged[1].minY - 72) < 1e-6)

    #expect(HighlighterTextSnapper.highlightRectsOverlapOrTouch(
        [CGRect(x: 30, y: 40, width: 60, height: 20)],
        [CGRect(x: 80, y: 40, width: 90, height: 20)]
    ))
    #expect(!HighlighterTextSnapper.highlightRectsOverlapOrTouch(
        [CGRect(x: 30, y: 40, width: 40, height: 20)],
        [CGRect(x: 120, y: 40, width: 50, height: 20)]
    ))
}
