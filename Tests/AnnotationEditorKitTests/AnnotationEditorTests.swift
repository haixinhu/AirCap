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
