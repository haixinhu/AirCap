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
