import CoreGraphics
import Foundation
import ImageProcessingKit
import Testing
@testable import AnnotationEditorKit

@Test
func arrowHitTestUsesSegmentDistanceNotJustBounds() {
    let arrow = Annotation(
        kind: .arrow,
        start: CGPoint(x: 0, y: 0),
        end: CGPoint(x: 100, y: 100)
    )
    #expect(arrow.hitTest(CGPoint(x: 50, y: 50)))
    #expect(!arrow.hitTest(CGPoint(x: 90, y: 0)))
    #expect(arrow.hitTest(CGPoint(x: 50, y: 54)))
}

@Test
func fourRotationsRestoreCanvasAndAnnotationCoordinates() throws {
    let context = CGContext(
        data: nil,
        width: 200,
        height: 100,
        bitsPerComponent: 8,
        bytesPerRow: 800,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let image = try #require(context?.makeImage())
    let start = CGPoint(x: 10, y: 20)
    let end = CGPoint(x: 30, y: 40)
    var document = AnnotationDocument(
        image: image,
        scale: 1,
        annotations: [Annotation(kind: .arrow, start: start, end: end)]
    )

    for _ in 0..<4 {
        try document.rotateClockwise()
    }

    #expect(document.canvasSize == CGSize(width: 200, height: 100))
    #expect(document.annotations[0].start == start)
    #expect(document.annotations[0].end == end)
}

@Test
func invalidCropLeavesDocumentUntouchedAndCropRemovesOutsideAnnotations() throws {
    let context = CGContext(
        data: nil,
        width: 200,
        height: 100,
        bitsPerComponent: 8,
        bytesPerRow: 800,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let image = try #require(context?.makeImage())
    var document = AnnotationDocument(
        image: image,
        scale: 1,
        annotations: [
            Annotation(kind: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 20, y: 20)),
            Annotation(kind: .rectangle, start: CGPoint(x: 150, y: 70), end: CGPoint(x: 180, y: 90))
        ]
    )

    #expect(throws: AnnotationDocumentError.invalidCrop) {
        try document.crop(to: CGRect(x: -10, y: 0, width: 50, height: 50))
    }
    #expect(document.annotations.count == 2)
    #expect(document.image === image)

    try document.crop(to: CGRect(x: 0, y: 0, width: 100, height: 100))
    #expect(document.annotations.count == 1)
    #expect(document.annotations[0].bounds == CGRect(x: 10, y: 10, width: 10, height: 10))
}

@Test
func rectangleAndEllipseHitTestTargetBordersWithoutBlockingInterior() {
    let rect = Annotation(
        kind: .rectangle,
        start: CGPoint(x: 0, y: 0),
        end: CGPoint(x: 100, y: 100),
        lineWidth: 4
    )
    #expect(rect.hitTest(CGPoint(x: 50, y: 0)))
    #expect(rect.hitTest(CGPoint(x: 100, y: 50)))
    #expect(!rect.hitTest(CGPoint(x: 50, y: 50)))

    let ellipse = Annotation(
        kind: .ellipse,
        start: CGPoint(x: 0, y: 0),
        end: CGPoint(x: 100, y: 100),
        lineWidth: 4
    )
    #expect(ellipse.hitTest(CGPoint(x: 50, y: 0)))
    #expect(!ellipse.hitTest(CGPoint(x: 50, y: 50)))
}

@Test
func cropClipsFreehandAndArrowsAndDropsOutsideStrokes() throws {
    let context = CGContext(
        data: nil,
        width: 200,
        height: 200,
        bitsPerComponent: 8,
        bytesPerRow: 800,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let image = try #require(context?.makeImage())

    let partialFreehand = Annotation(
        kind: .freehand,
        start: CGPoint(x: 10, y: 80),
        end: CGPoint(x: 120, y: 80),
        points: [CGPoint(x: 10, y: 80), CGPoint(x: 80, y: 80), CGPoint(x: 120, y: 80)]
    )
    let outsideFreehand = Annotation(
        kind: .freehand,
        start: CGPoint(x: 10, y: 10),
        end: CGPoint(x: 30, y: 30),
        points: [CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 30)]
    )
    // Diagonal arrow whose AABB (10..150, 10..150) overlaps crop (50..150, 50..150),
    // but the segment itself (10,150)->(150,10) ... wait: (10,150)->(150,10) passes through (80,80)!
    // Use (10,140)->(40,110)? No, AABB must intersect (50..150,50..150): (10,140)->(60,10) passes near (35,75) -> check:
    // Segment (10, 40) -> (140, 10) has AABB (10..140, 10..40) which doesn't intersect y>=50.
    // Segment (10, 80) -> (80, 10): at x=50, y=40 (<50); at y=50, x=40 (<50)! So it NEVER enters (50..150, 50..150) even though AABB is (10..80, 10..80)!
    let missArrow = Annotation(
        kind: .arrow,
        start: CGPoint(x: 10, y: 80),
        end: CGPoint(x: 80, y: 10)
    )
    let intersectingArrow = Annotation(
        kind: .arrow,
        start: CGPoint(x: 20, y: 100),
        end: CGPoint(x: 180, y: 100)
    )

    var document = AnnotationDocument(
        image: image,
        scale: 1,
        annotations: [partialFreehand, outsideFreehand, missArrow, intersectingArrow]
    )

    let cropRect = CGRect(x: 50, y: 50, width: 100, height: 100)
    try document.crop(to: cropRect)

    // Only the clipped freehand and clipped intersecting arrow should remain
    #expect(document.annotations.count == 2)
    let keptFreehand = try #require(document.annotations.first { $0.kind == .freehand })
    guard case .freehand(let points, _, _) = keptFreehand.payload else {
        Issue.record("Expected freehand payload")
        return
    }
    #expect(!points.isEmpty)
    for pt in points {
        #expect(pt.x >= -0.001 && pt.x <= 100.001)
        #expect(pt.y >= -0.001 && pt.y <= 100.001)
    }
    #expect(abs(points[0].x - 0) < 0.01)
    #expect(abs(points[0].y - 30) < 0.01)

    let keptArrow = try #require(document.annotations.first { $0.kind == .arrow })
    #expect(abs(keptArrow.start.x - 0) < 0.01)
    #expect(abs(keptArrow.end.x - 100) < 0.01)
}

@Test
func cropWithBackdropAlignsAnnotationsAndClipsRenderedPadding() async throws {
    let context = CGContext(
        data: nil,
        width: 200,
        height: 200,
        bitsPerComponent: 8,
        bytesPerRow: 800,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    context?.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context?.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
    let image = try #require(context?.makeImage())

    let padding = 30.0
    let redStroke = Annotation(
        kind: .freehand,
        start: CGPoint(x: padding + 10, y: padding + 100),
        end: CGPoint(x: padding + 190, y: padding + 100),
        color: RGBAColor(red: 1, green: 0, blue: 0, alpha: 1),
        lineWidth: 10,
        points: [CGPoint(x: padding + 10, y: padding + 100), CGPoint(x: padding + 190, y: padding + 100)]
    )
    var document = AnnotationDocument(
        image: image,
        scale: 1,
        annotations: [redStroke],
        backdrop: BackdropConfig(
            padding: padding,
            topColor: BackdropColor(red: 0, green: 0, blue: 1),
            bottomColor: BackdropColor(red: 0, green: 0, blue: 1)
        )
    )

    // Crop the inner image from (50, 50) size (100, 100), expressed in canvas coordinates (+padding)
    try document.crop(to: CGRect(x: padding + 50, y: padding + 50, width: 100, height: 100))
    #expect(document.baseCanvasSize == CGSize(width: 100, height: 100))
    let kept = try #require(document.annotations.first)
    // Should be aligned inside the backdrop-padded canvas: x in [padding, padding + 100]
    guard case .freehand(let points, _, _) = kept.payload else {
        Issue.record("Expected freehand payload")
        return
    }
    #expect(abs(points[0].x - padding) < 0.01)
    #expect(abs(points[1].x - (padding + 100)) < 0.01)

    // Render with backdrop and verify padding pixel at (5, 80) has zero red from the stroke (stays blue)
    let rendered = try await AnnotationRenderer.renderOffscreen(document: document)
    let data = try #require(rendered.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    let bpr = rendered.bytesPerRow
    let marginOffset = 80 * bpr + 5 * 4
    #expect(bytes[marginOffset] < 40)
    #expect(bytes[marginOffset + 2] > 200)
}

@Test
func rotateClockwiseRollsBackAtomicallyWhenUncroppedSourceRotationFails() throws {
    let context = CGContext(
        data: nil,
        width: 240,
        height: 160,
        bitsPerComponent: 8,
        bytesPerRow: 240 * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let sourceImage = try #require(context?.makeImage())
    var doc = AnnotationDocument(image: sourceImage, scale: 1)
    try doc.crop(to: CGRect(x: 40, y: 20, width: 120, height: 80))
    doc.annotations.append(
        Annotation(kind: .rectangle, start: CGPoint(x: 10, y: 15), end: CGPoint(x: 60, y: 45))
    )

    let beforeImage = doc.image
    let beforeSourceImage = try #require(doc.uncroppedSource?.image)
    let beforeOrigin = try #require(doc.uncroppedSource?.cropOriginInSource)
    let beforeAnnotations = doc.annotations

    // 1. Failure on primary image rotation leaves document untouched
    #expect(throws: AnnotationDocumentError.renderingFailed) {
        try doc.rotateClockwise { _ in nil }
    }
    #expect(doc.image === beforeImage)
    #expect(doc.uncroppedSource?.image === beforeSourceImage)
    #expect(doc.uncroppedSource?.cropOriginInSource == beforeOrigin)
    #expect(doc.annotations == beforeAnnotations)

    // 2. Primary image succeeds (call #1) but uncroppedSource fails (call #2) -> full atomic rollback
    var callCount = 0
    #expect(throws: AnnotationDocumentError.renderingFailed) {
        try doc.rotateClockwise { img in
            callCount += 1
            if callCount == 1 {
                return img
            }
            return nil
        }
    }
    #expect(callCount == 2)
    #expect(doc.image === beforeImage)
    #expect(doc.uncroppedSource?.image === beforeSourceImage)
    #expect(doc.uncroppedSource?.cropOriginInSource == beforeOrigin)
    #expect(doc.annotations == beforeAnnotations)
}
