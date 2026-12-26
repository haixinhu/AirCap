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
    #expect(translated.payload == .arrow(controlPoint: CGPoint(x: 130, y: 35), style: .tapered))

    // 4x rotation restores curved arrow controlPoint and multi-stroke freehand extraStrokes
    let cross = Annotation(
        kind: .freehand,
        start: CGPoint(x: 40, y: 40),
        end: CGPoint(x: 90, y: 90),
        points: [CGPoint(x: 40, y: 40), CGPoint(x: 90, y: 90)],
        extraStrokes: [[CGPoint(x: 90, y: 40), CGPoint(x: 40, y: 90)]]
    )
    let curvedPayload = curvedArrow.payload
    let crossPayload = cross.payload
    var doc = AnnotationDocument(image: try testImage(width: 260, height: 180), scale: 1, annotations: [curvedArrow, cross])
    for _ in 0..<4 { try doc.rotateClockwise() }
    #expect(doc.annotations[0].payload == curvedPayload)
    #expect(doc.annotations[1].payload == crossPayload)

    // Crop & resetCrop preserve curved arrow and multi-stroke freehand
    try doc.crop(to: CGRect(x: 10, y: 10, width: 220, height: 150))
    #expect(doc.annotations.count == 2)
    guard case .arrow(let croppedControlPoint, _) = doc.annotations[0].payload,
          case .freehand(_, _, let croppedExtraStrokes) = doc.annotations[1].payload else {
        Issue.record("Expected arrow and freehand payloads")
        return
    }
    #expect(croppedControlPoint != nil)
    #expect(croppedExtraStrokes.count == 1)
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

@Test
func annotationHistoryAccountsForRedoStackAndUncroppedSourceAcrossPushUndoRedo() throws {
    // 100x100 RGBA image = 40,000 bytes
    let imgBytes = 100 * 4 * 100
    let maxBytes = imgBytes * 3

    var history = AnnotationHistory(maxCount: 10, maxUniqueImageBytes: maxBytes, minRetainedCount: 2)

    // 1. uncroppedSource.image is accounted for (and deduplicated when shared)
    let srcA = try testImage(width: 100, height: 100)
    var croppedDocA = AnnotationDocument(image: srcA, scale: 1)
    try croppedDocA.crop(to: CGRect(x: 0, y: 0, width: 50, height: 50)) // cropped: 50x4*50 = 10,000 + srcA: 40,000 = 50,000

    let srcB = try testImage(width: 100, height: 100)
    var croppedDocB = AnnotationDocument(image: srcB, scale: 1)
    try croppedDocB.crop(to: CGRect(x: 0, y: 0, width: 50, height: 50)) // +50,000 = 100,000

    let srcC = try testImage(width: 100, height: 100)
    var croppedDocC = AnnotationDocument(image: srcC, scale: 1)
    try croppedDocC.crop(to: CGRect(x: 0, y: 0, width: 50, height: 50)) // +50,000 = 150,000 > 120,000

    history.push(croppedDocA)
    history.push(croppedDocB)
    #expect(history.undoCount == 2)
    #expect(history.estimatedUniqueImageBytes <= maxBytes)

    // Pushing a third cropped doc (total > 2 = minRetainedCount and > maxBytes) evicts oldest
    history.push(croppedDocC)
    #expect(history.undoCount == 2)
    #expect(history.estimatedUniqueImageBytes <= maxBytes)

    // 2. Undo trims across both undo and redo stacks while keeping immediate redo intact
    history.clear()
    let d1 = AnnotationDocument(image: try testImage(width: 100, height: 100), scale: 1)
    let d2 = AnnotationDocument(image: try testImage(width: 100, height: 100), scale: 1)
    let d3 = AnnotationDocument(image: try testImage(width: 100, height: 100), scale: 1)
    let currentDoc = AnnotationDocument(image: try testImage(width: 100, height: 100), scale: 1)

    history.push(d1)
    history.push(d2)
    history.push(d3) // 3 images = maxBytes

    let undoneOpt = history.undo(current: currentDoc)
    let undone = try #require(undoneOpt)
    #expect(undone.image === d3.image)
    #expect(history.canRedo)
    #expect(history.estimatedUniqueImageBytes <= maxBytes)
    #expect(history.undoCount + history.redoCount == 3)

    // Immediate redo still returns currentDoc
    let redoneOpt = history.redo(current: undone)
    let redone = try #require(redoneOpt)
    #expect(redone.image === currentDoc.image)
    #expect(history.canUndo)
    #expect(history.estimatedUniqueImageBytes <= maxBytes)
}

private func highContrastStripedImage(width: Int, height: Int) throws -> CGImage {
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    for x in stride(from: 0, to: width, by: 4) {
        ctx.setFillColor(.black)
        ctx.fill(CGRect(x: x, y: 0, width: 2, height: height))
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: x + 2, y: 0, width: 2, height: height))
    }
    return try #require(ctx.makeImage())
}

// W1-T3-1: resetCrop must restore outside & clipped pre-crop blur redactions without exposing sensitive pixels
@Test
func resetCropRestoresOutsideAndClippedBlurPrivacyRedactionsAndPixels() async throws {
    let base = try highContrastStripedImage(width: 240, height: 160)
    let outsideBlur = Annotation(
        kind: .blur,
        start: CGPoint(x: 10, y: 10),
        end: CGPoint(x: 70, y: 50)
    )
    let partialBlur = Annotation(
        kind: .blur,
        start: CGPoint(x: 60, y: 70),
        end: CGPoint(x: 140, y: 120)
    )
    var doc = AnnotationDocument(image: base, scale: 1, annotations: [outsideBlur, partialBlur])

    try doc.crop(to: CGRect(x: 80, y: 20, width: 140, height: 120))
    #expect(doc.annotations.count == 1)
    #expect(doc.annotations[0].id == partialBlur.id)

    doc.resetCrop()
    #expect(doc.canvasSize == CGSize(width: 240, height: 160))

    let restoredOutside = try #require(doc.annotations.first(where: { $0.id == outsideBlur.id }))
    let restoredPartial = try #require(doc.annotations.first(where: { $0.id == partialBlur.id }))
    #expect(abs(restoredOutside.bounds.minX - 10) < 1e-6)
    #expect(abs(restoredOutside.bounds.minY - 10) < 1e-6)
    #expect(abs(restoredOutside.bounds.width - 60) < 1e-6)
    #expect(abs(restoredOutside.bounds.height - 40) < 1e-6)
    #expect(abs(restoredPartial.bounds.minX - 60) < 1e-6)
    #expect(abs(restoredPartial.bounds.minY - 70) < 1e-6)
    #expect(abs(restoredPartial.bounds.width - 80) < 1e-6)
    #expect(abs(restoredPartial.bounds.height - 50) < 1e-6)

    AnnotationRenderer.clearRenderCaches()
    let rendered = try await AnnotationRenderer.renderOffscreen(document: doc)
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    let bpr = rendered.bytesPerRow

    // Both the previously dropped blur and the previously clipped left portion of partialBlur must stay blurred
    var maxOutsideDiff = 0
    for x in stride(from: 18, to: 62, by: 2) {
        let off1 = 30 * bpr + x * 4
        let off2 = 30 * bpr + (x + 2) * 4
        maxOutsideDiff = max(maxOutsideDiff, abs(Int(bytes[off1]) - Int(bytes[off2])))
    }
    #expect(maxOutsideDiff < 40)

    var maxClippedSliceDiff = 0
    for x in stride(from: 64, to: 76, by: 2) {
        let off1 = 95 * bpr + x * 4
        let off2 = 95 * bpr + (x + 2) * 4
        maxClippedSliceDiff = max(maxClippedSliceDiff, abs(Int(bytes[off1]) - Int(bytes[off2])))
    }
    #expect(maxClippedSliceDiff < 40)
}

// W1-T3-1: crop -> rotateClockwise -> resetCrop and nested crop1 -> crop2 -> resetCrop preserve blur + post-crop annotations
@Test
func resetCropAfterRotationAndNestedCropsPreservesBlurAndPostCropAnnotations() throws {
    let base = try testImage(width: 300, height: 200)
    let outsideBlur = Annotation(kind: .blur, start: CGPoint(x: 12, y: 12), end: CGPoint(x: 52, y: 52))
    let partialBlur = Annotation(kind: .blur, start: CGPoint(x: 70, y: 40), end: CGPoint(x: 130, y: 90))
    var doc = AnnotationDocument(image: base, scale: 1, annotations: [outsideBlur, partialBlur])

    // 1. crop -> rotateClockwise -> resetCrop
    try doc.crop(to: CGRect(x: 90, y: 30, width: 150, height: 120))
    try doc.rotateClockwise()
    let postRotateRect = Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 50, y: 50))
    doc.annotations.append(postRotateRect)
    doc.resetCrop()

    #expect(doc.baseCanvasSize == CGSize(width: 200, height: 300))
    #expect(doc.annotations.contains(where: { $0.id == outsideBlur.id }))
    #expect(doc.annotations.contains(where: { $0.id == partialBlur.id }))
    #expect(doc.annotations.contains(where: { $0.id == postRotateRect.id }))
    let rotatedOutside = try #require(doc.annotations.first(where: { $0.id == outsideBlur.id }))
    // Rotated 90 deg CW on 300x200 -> x = 200 - 52 = 148, y = 12
    #expect(abs(rotatedOutside.bounds.minX - 148) < 1e-6)
    #expect(abs(rotatedOutside.bounds.minY - 12) < 1e-6)
    #expect(abs(rotatedOutside.bounds.width - 40) < 1e-6)
    #expect(abs(rotatedOutside.bounds.height - 40) < 1e-6)

    // 2. nested crop1 -> crop2 -> resetCrop
    var nestedDoc = AnnotationDocument(image: base, scale: 1, annotations: [outsideBlur, partialBlur])
    try nestedDoc.crop(to: CGRect(x: 60, y: 20, width: 200, height: 150))
    let betweenCropRect = Annotation(kind: .rectangle, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 80, y: 80))
    nestedDoc.annotations.append(betweenCropRect)
    try nestedDoc.crop(to: CGRect(x: 30, y: 20, width: 120, height: 100))
    let postSecondCropRect = Annotation(kind: .rectangle, start: CGPoint(x: 15, y: 15), end: CGPoint(x: 35, y: 35))
    nestedDoc.annotations.append(postSecondCropRect)
    nestedDoc.resetCrop()

    #expect(nestedDoc.baseCanvasSize == CGSize(width: 300, height: 200))
    #expect(Set(nestedDoc.annotations.map(\.id)).count == nestedDoc.annotations.count)
    let nestedOutside = try #require(nestedDoc.annotations.first(where: { $0.id == outsideBlur.id }))
    let nestedPartial = try #require(nestedDoc.annotations.first(where: { $0.id == partialBlur.id }))
    #expect(nestedOutside.bounds == outsideBlur.bounds)
    #expect(nestedPartial.bounds == partialBlur.bounds)
    #expect(nestedDoc.annotations.contains(where: { $0.id == betweenCropRect.id }))
    #expect(nestedDoc.annotations.contains(where: { $0.id == postSecondCropRect.id }))
}
