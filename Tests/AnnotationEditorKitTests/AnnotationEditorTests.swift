import CoreGraphics
import Testing
@testable import AnnotationEditorKit

private func testImage(width: Int, height: Int) throws -> CGImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    return try #require(context?.makeImage())
}

@Test
func arrowHeadIsSymmetricAndRejectsZeroLength() throws {
    let head = try #require(ArrowGeometry.head(
        start: CGPoint(x: 0, y: 0),
        end: CGPoint(x: 100, y: 0),
        length: 20
    ))
    #expect(abs(head.left.y + head.right.y) < 0.0001)
    #expect(head.left.y > 0 && head.right.y < 0)
    #expect(ArrowGeometry.head(start: .zero, end: .zero) == nil)
}

@Test
func rotationKeepsAnnotationEditableInNewCanvas() throws {
    var document = AnnotationDocument(
        image: try testImage(width: 200, height: 100),
        scale: 1,
        annotations: [Annotation(
            kind: .arrow,
            start: CGPoint(x: 10, y: 20),
            end: CGPoint(x: 30, y: 40)
        )]
    )
    try document.rotateClockwise()
    #expect(document.canvasSize == CGSize(width: 100, height: 200))
    #expect(document.annotations[0].start == CGPoint(x: 80, y: 10))
    #expect(document.annotations[0].end == CGPoint(x: 60, y: 30))
}

@Test
func cropTranslatesAnnotationsAndRenderedExportHasPixels() throws {
    var document = AnnotationDocument(
        image: try testImage(width: 200, height: 100),
        scale: 1,
        annotations: [Annotation(
            kind: .rectangle,
            start: CGPoint(x: 60, y: 35),
            end: CGPoint(x: 80, y: 55)
        )]
    )
    try document.crop(to: CGRect(x: 50, y: 25, width: 100, height: 50))
    #expect(document.canvasSize == CGSize(width: 100, height: 50))
    #expect(document.annotations[0].start == CGPoint(x: 10, y: 10))
    let rendered = try #require(AnnotationRenderer.render(document: document))
    #expect(rendered.width == 100 && rendered.height == 50)
}

@Test
func cropIsNonDestructivePreservesPostCropAnnotationsSurvivesRotationAndSupportsReset() throws {
    var doc = AnnotationDocument(image: try testImage(width: 400, height: 300), scale: 1)
    #expect(!doc.canResetCrop)

    try doc.crop(to: CGRect(x: 80, y: 60, width: 200, height: 140))
    #expect(doc.canResetCrop)
    #expect(doc.baseCanvasSize == CGSize(width: 200, height: 140))

    let postCropAnn = Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 30), end: CGPoint(x: 60, y: 70))
    doc.annotations.append(postCropAnn)

    doc.resetCrop()
    #expect(!doc.canResetCrop)
    #expect(doc.baseCanvasSize == CGSize(width: 400, height: 300))
    #expect(doc.annotations.count == 1)
    #expect(abs(doc.annotations[0].start.x - 100) < 1e-6)
    #expect(abs(doc.annotations[0].start.y - 90) < 1e-6)

    // Crop -> Rotate clockwise 90° -> Reset crop restores full rotated 300x400 image
    try doc.crop(to: CGRect(x: 80, y: 60, width: 200, height: 140))
    try doc.rotateClockwise()
    #expect(doc.canResetCrop)
    #expect(doc.baseCanvasSize == CGSize(width: 140, height: 200))
    doc.resetCrop()
    #expect(!doc.canResetCrop)
    #expect(doc.baseCanvasSize == CGSize(width: 300, height: 400))
}

@Test
func taperedBezierArrowOutlineAndCurvedBoundsHitTestAndTransforms() throws {
    let start = CGPoint(x: 20, y: 100)
    let end = CGPoint(x: 220, y: 100)
    let cp = CGPoint(x: 120, y: 20)

    let straightOutline = try #require(ArrowGeometry.taperedOutline(start: start, controlPoint: nil, end: end, lineWidth: 5))
    let curvedOutline = try #require(ArrowGeometry.taperedOutline(start: start, controlPoint: cp, end: end, lineWidth: 5))
    #expect(straightOutline.contour.count > 10)
    #expect(curvedOutline.contour.count > 10)
    #expect(ArrowGeometry.taperedOutline(start: start, controlPoint: nil, end: start, lineWidth: 5) == nil)

    // Tail width is strictly narrower than arrowhead wings
    let wingSpan = hypot(curvedOutline.leftWing.x - curvedOutline.rightWing.x, curvedOutline.leftWing.y - curvedOutline.rightWing.y)
    let tailSpan = hypot(curvedOutline.contour[0].x - curvedOutline.contour[curvedOutline.contour.count - 4].x, curvedOutline.contour[0].y - curvedOutline.contour[curvedOutline.contour.count - 4].y)
    #expect(wingSpan > tailSpan * 2.0)

    let curvedArrow = Annotation(kind: .arrow, start: start, end: end, controlPoint: cp)
    // Bezier midpoint at t=0.5 is (120, 60), well above straight chord y=100
    #expect(curvedArrow.bounds.minY <= 60.5)
    #expect(curvedArrow.hitTest(CGPoint(x: 120, y: 60)))
    #expect(!curvedArrow.hitTest(CGPoint(x: 120, y: 100)))

    var translated = curvedArrow.duplicated()
    translated.translate(by: CGVector(dx: 10, dy: 15))
    #expect(translated.controlPoint == CGPoint(x: 130, y: 35))

    // 4x rotation restores curved arrow controlPoint and multi-stroke freehand extraStrokes
    let cross = Annotation(
        kind: .freehand,
        start: CGPoint(x: 40, y: 40),
        end: CGPoint(x: 90, y: 90),
        points: [CGPoint(x: 40, y: 40), CGPoint(x: 90, y: 90)],
        extraStrokes: [[CGPoint(x: 90, y: 40), CGPoint(x: 40, y: 90)]]
    )
    var doc = AnnotationDocument(image: try testImage(width: 260, height: 180), scale: 1, annotations: [curvedArrow, cross])
    for _ in 0..<4 { try doc.rotateClockwise() }
    #expect(doc.annotations[0].controlPoint == cp)
    #expect(doc.annotations[1].extraStrokes == cross.extraStrokes)

    // Crop & resetCrop preserve curved arrow and multi-stroke freehand
    try doc.crop(to: CGRect(x: 10, y: 10, width: 220, height: 150))
    #expect(doc.annotations.count == 2)
    #expect(doc.annotations[0].controlPoint != nil)
    #expect(doc.annotations[1].extraStrokes.count == 1)
    doc.resetCrop()
    #expect(doc.annotations.count == 2)
}

@Test
func horizontalZeroHeightFreehandLineRendersVisiblePixels() throws {
    let img = try testImage(width: 120, height: 80)
    let line = Annotation(
        kind: .freehand,
        start: CGPoint(x: 20, y: 40),
        end: CGPoint(x: 100, y: 40),
        color: RGBAColor(red: 1, green: 0, blue: 0, alpha: 1),
        lineWidth: 5,
        points: [CGPoint(x: 20, y: 40), CGPoint(x: 100, y: 40)]
    )
    let doc = AnnotationDocument(image: img, scale: 1, annotations: [line])
    let rendered = try #require(AnnotationRenderer.render(document: doc))
    let data = try #require(rendered.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    let offset = 40 * rendered.bytesPerRow + 60 * 4
    #expect(bytes[offset] > 180)
    #expect(bytes[offset + 1] < 40)
}
