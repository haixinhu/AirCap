import CoreGraphics
import Testing
@testable import AnnotationEditorKit

@Test
func southEastResizeExpandsRectangle() {
    let annotation = Annotation(
        kind: .rectangle,
        start: CGPoint(x: 10, y: 20),
        end: CGPoint(x: 110, y: 120)
    )
    let resized = AnnotationResizeGeometry.resize(
        annotation,
        handle: .southEast,
        to: CGPoint(x: 160, y: 180)
    )
    #expect(resized.start == CGPoint(x: 10, y: 20))
    #expect(resized.end == CGPoint(x: 160, y: 180))
    #expect(resized.bounds.size == CGSize(width: 150, height: 160))
}

@Test
func resizeScalesFreehandPointsAndTextSize() {
    let path = Annotation(
        kind: .freehand,
        start: .zero,
        end: CGPoint(x: 100, y: 100),
        points: [.zero, CGPoint(x: 50, y: 50), CGPoint(x: 100, y: 100)]
    )
    let resized = AnnotationResizeGeometry.resize(
        path,
        handle: .southEast,
        to: CGPoint(x: 200, y: 200)
    )
    #expect(resized.payload == .freehand(points: [.zero, CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 200)], style: .smooth, extraStrokes: []))

    let text = Annotation(
        kind: .text,
        start: CGPoint(x: 10, y: 10),
        end: CGPoint(x: 110, y: 50),
        text: "test",
        textSize: 20
    )
    let textResized = AnnotationResizeGeometry.resize(
        text,
        handle: .southEast,
        to: CGPoint(x: 110, y: 100)
    )
    #expect(textResized.payload == .text(text: "test", size: 45, background: nil, boxWidth: nil))
}

@Test
func resizeEnforcesMinimumShapeSize() {
    let annotation = Annotation(
        kind: .rectangle,
        start: CGPoint(x: 10, y: 10),
        end: CGPoint(x: 110, y: 110)
    )
    let resized = AnnotationResizeGeometry.resize(
        annotation,
        handle: .southEast,
        to: CGPoint(x: 11, y: 11)
    )
    #expect(resized.bounds.width == 4 && resized.bounds.height == 4)
}

@Test
func arrowResizePreservesDirectionAndEndpointDragWorks() {
    let arrow = Annotation(
        kind: .arrow,
        start: CGPoint(x: 10, y: 100),
        end: CGPoint(x: 100, y: 10)
    )
    let resized = AnnotationResizeGeometry.resize(
        arrow,
        handle: .northEast,
        to: CGPoint(x: 140, y: 5)
    )
    #expect(resized.start.x < resized.end.x)
    #expect(resized.start.y > resized.end.y)
    #expect(resized.end == CGPoint(x: 140, y: 5))

    let movedEnd = AnnotationResizeGeometry.moveArrowEndpoint(
        arrow,
        isStart: false,
        to: CGPoint(x: 200, y: 50)
    )
    #expect(movedEnd.start == CGPoint(x: 10, y: 100))
    #expect(movedEnd.end == CGPoint(x: 200, y: 50))

    // Bending via midpoint sets controlPoint so curve midpoint matches target, and snaps straight near chord
    let bent = AnnotationResizeGeometry.moveArrowMidpoint(movedEnd, to: CGPoint(x: 105, y: 30))
    #expect(!bent.snappedStraight)
    guard case .arrow(let bentControlPoint, _) = bent.annotation.payload else {
        Issue.record("Expected arrow payload")
        return
    }
    let actualMid = ArrowGeometry.curveMidpoint(start: bent.annotation.start, controlPoint: bentControlPoint, end: bent.annotation.end)
    #expect(abs(actualMid.x - 105) < 0.01 && abs(actualMid.y - 30) < 0.01)

    let endpointShifted = AnnotationResizeGeometry.moveArrowEndpoint(bent.annotation, isStart: false, to: CGPoint(x: 200, y: 100))
    guard case .arrow(let endpointControlPoint, _) = endpointShifted.payload else {
        Issue.record("Expected arrow payload")
        return
    }
    #expect(endpointControlPoint != nil)

    let snapped = AnnotationResizeGeometry.moveArrowMidpoint(bent.annotation, to: CGPoint(x: 105, y: 76), snapThreshold: 6.0)
    #expect(snapped.snappedStraight)
    #expect(snapped.annotation.payload == .arrow(controlPoint: nil, style: .tapered))
}

@Test
func fittedTextBoundsGivesEnoughHeightForMultilineChinese() {
    let bounds = AnnotationRenderer.fittedTextBounds(
        text: "高级\n编辑器\n第三行",
        textSize: 24,
        origin: CGPoint(x: 30, y: 30),
        maxWidth: 300
    )
    #expect(bounds.height >= 72)
    #expect(bounds.width >= 60)
}

@Test
func textPillResizeFromVisualHandleHasZeroPaddingJump() {
    let pill = Annotation(
        kind: .text,
        start: CGPoint(x: 100, y: 100),
        end: CGPoint(x: 220, y: 140),
        text: "底衬文字",
        textSize: 24,
        textBackground: .red
    )
    let visualSE = CGPoint(x: pill.visualBounds.maxX, y: pill.visualBounds.maxY)
    let zeroMove = AnnotationResizeGeometry.resizeFromVisualPoint(pill, handle: .southEast, to: visualSE)
    #expect(abs(zeroMove.bounds.width - pill.bounds.width) < 0.001)
    #expect(abs(zeroMove.bounds.height - pill.bounds.height) < 0.001)
    #expect(zeroMove.payload == pill.payload)

    let draggedSE = CGPoint(x: visualSE.x + 20, y: visualSE.y + 20)
    let grown = AnnotationResizeGeometry.resizeFromVisualPoint(pill, handle: .southEast, to: draggedSE)
    #expect(abs(grown.bounds.width - (pill.bounds.width + 20)) < 0.001)
    #expect(abs(grown.bounds.height - (pill.bounds.height + 20)) < 0.001)
    #expect(grown.payload == .text(text: "底衬文字", size: 36.0, background: .red, boxWidth: nil))

    // Resizing from original snapshot stays reversible after clamping to min size
    let clamped = AnnotationResizeGeometry.resizeFromVisualPoint(pill, handle: .southEast, to: CGPoint(x: 100, y: 100))
    #expect(clamped.payload == .text(text: "底衬文字", size: 8.0, background: .red, boxWidth: nil))
    let restored = AnnotationResizeGeometry.resizeFromVisualPoint(pill, handle: .southEast, to: visualSE)
    #expect(restored.payload == pill.payload)
}

@Test
func curvedArrowResizeHandlesNegativeWidthAndHeightWhilePreservingAnchor() throws {
    let curved = Annotation(
        kind: .arrow,
        start: CGPoint(x: 40, y: 140),
        end: CGPoint(x: 240, y: 140),
        controlPoint: CGPoint(x: 140, y: 40)
    )
    let orig = curved.bounds

    // 0px drag on corners preserves exact geometry
    let zeroNW = AnnotationResizeGeometry.resize(curved, handle: .northWest, to: CGPoint(x: orig.minX, y: orig.minY))
    #expect(abs(zeroNW.start.x - curved.start.x) < 1e-6)
    #expect(abs(zeroNW.start.y - curved.start.y) < 1e-6)
    #expect(abs(zeroNW.end.x - curved.end.x) < 1e-6)
    #expect(abs(zeroNW.end.y - curved.end.y) < 1e-6)
    guard case .arrow(let zeroControlPoint, _) = zeroNW.payload else {
        Issue.record("Expected arrow payload")
        return
    }
    #expect(abs((zeroControlPoint?.x ?? 0) - 140) < 1e-6)
    #expect(abs((zeroControlPoint?.y ?? 0) - 40) < 1e-6)

    let zeroSE = AnnotationResizeGeometry.resize(curved, handle: .southEast, to: CGPoint(x: orig.maxX, y: orig.maxY))
    #expect(abs(zeroSE.bounds.width - orig.width) < 1e-6)
    #expect(abs(zeroSE.bounds.height - orig.height) < 1e-6)

    // Dragging .east past orig.minX clamps width >= 4, anchors minX, and preserves valid outline
    let eastOvershot = AnnotationResizeGeometry.resize(curved, handle: .east, to: CGPoint(x: orig.minX - 50, y: orig.midY))
    #expect(abs(eastOvershot.bounds.minX - orig.minX) < 1e-6)
    #expect(eastOvershot.bounds.width >= 4.0)
    guard case .arrow(let eastControlPoint, _) = eastOvershot.payload else {
        Issue.record("Expected arrow payload")
        return
    }
    #expect(eastControlPoint != nil)
    #expect(ArrowGeometry.taperedOutline(start: eastOvershot.start, controlPoint: eastControlPoint, end: eastOvershot.end, lineWidth: 4) != nil)

    // Dragging .west past orig.maxX clamps width >= 4 and anchors maxX
    let westOvershot = AnnotationResizeGeometry.resize(curved, handle: .west, to: CGPoint(x: orig.maxX + 50, y: orig.midY))
    #expect(abs(westOvershot.bounds.maxX - orig.maxX) < 1e-6)
    #expect(westOvershot.bounds.width >= 4.0)

    // Dragging .south past orig.minY clamps height >= 4 and anchors minY
    let southOvershot = AnnotationResizeGeometry.resize(curved, handle: .south, to: CGPoint(x: orig.midX, y: orig.minY - 50))
    #expect(abs(southOvershot.bounds.minY - orig.minY) < 1e-6)
    #expect(southOvershot.bounds.height >= 4.0)

    // Dragging .north past orig.maxY clamps height >= 4 and anchors maxY
    let northOvershot = AnnotationResizeGeometry.resize(curved, handle: .north, to: CGPoint(x: orig.midX, y: orig.maxY + 50))
    #expect(abs(northOvershot.bounds.maxY - orig.maxY) < 1e-6)
    #expect(northOvershot.bounds.height >= 4.0)

    // Dragging .northWest past (orig.maxX, orig.maxY) preserves both maxX and maxY
    let nwOvershot = AnnotationResizeGeometry.resize(curved, handle: .northWest, to: CGPoint(x: orig.maxX + 30, y: orig.maxY + 30))
    #expect(abs(nwOvershot.bounds.maxX - orig.maxX) < 1e-6)
    #expect(abs(nwOvershot.bounds.maxY - orig.maxY) < 1e-6)
    #expect(nwOvershot.bounds.width >= 4.0)
    #expect(nwOvershot.bounds.height >= 4.0)

    // Straight arrow overshot on .west preserves maxX without jumping
    let straight = Annotation(kind: .arrow, start: CGPoint(x: 40, y: 100), end: CGPoint(x: 200, y: 140))
    let straightWestOvershot = AnnotationResizeGeometry.resize(straight, handle: .west, to: CGPoint(x: 250, y: 120))
    #expect(abs(straightWestOvershot.bounds.maxX - 200) < 1e-6)
}

@Test
func horizontalStraightArrowCrossesOppositeEdgeWithoutCollapsingOrFlipping() {
    let arrow = Annotation(kind: .arrow, start: CGPoint(x: 40, y: 100), end: CGPoint(x: 140, y: 100))
    let crossed = AnnotationResizeGeometry.resize(arrow, handle: .east, to: CGPoint(x: 0, y: 100))

    #expect(crossed.bounds.width == 4)
    #expect(crossed.bounds.minX == 40)
    #expect(crossed.bounds.maxX == 44)
    #expect(crossed.start.x < crossed.end.x)
    #expect(crossed.start.y == crossed.end.y)

    let restored = AnnotationResizeGeometry.resize(crossed, handle: .east, to: CGPoint(x: 160, y: 100))
    #expect(restored.end.x == 160)
    #expect(restored.start.x < restored.end.x)
}

@Test
func verticalStraightArrowCrossesOppositeEdgeWithoutCollapsingOrFlipping() {
    let arrow = Annotation(kind: .arrow, start: CGPoint(x: 100, y: 40), end: CGPoint(x: 100, y: 140))
    let crossed = AnnotationResizeGeometry.resize(arrow, handle: .south, to: CGPoint(x: 100, y: 0))

    #expect(crossed.bounds.height == 4)
    #expect(crossed.bounds.minY == 40)
    #expect(crossed.bounds.maxY == 44)
    #expect(crossed.start.y < crossed.end.y)
    #expect(crossed.start.x == crossed.end.x)

    let restored = AnnotationResizeGeometry.resize(crossed, handle: .south, to: CGPoint(x: 100, y: 160))
    #expect(restored.end.y == 160)
    #expect(restored.start.y < restored.end.y)
}

@Test
func diagonalStraightArrowCrossesBothEdgesWithoutCollapsingOrFlipping() {
    let arrow = Annotation(kind: .arrow, start: CGPoint(x: 40, y: 100), end: CGPoint(x: 140, y: 40))
    let crossed = AnnotationResizeGeometry.resize(arrow, handle: .southEast, to: CGPoint(x: 0, y: 0))

    #expect(crossed.bounds.width == 4)
    #expect(crossed.bounds.height == 4)
    #expect(crossed.bounds.minX == 40)
    #expect(crossed.bounds.minY == 40)
    #expect(crossed.start.x < crossed.end.x)
    #expect(crossed.start.y > crossed.end.y)

    let restored = AnnotationResizeGeometry.resize(crossed, handle: .southEast, to: CGPoint(x: 160, y: 60))
    #expect(restored.end.x == 160)
    #expect(restored.start.x < restored.end.x)
    #expect(restored.start.y > restored.end.y)
}

@Test
func straightArrowCrossingPreservesWestAndNorthAnchorsWithoutFlipping() {
    let horizontal = Annotation(kind: .arrow, start: CGPoint(x: 40, y: 100), end: CGPoint(x: 140, y: 100))
    let westCrossed = AnnotationResizeGeometry.resize(horizontal, handle: .west, to: CGPoint(x: 200, y: 100))
    #expect(westCrossed.bounds.minX == 136)
    #expect(westCrossed.bounds.maxX == 140)
    #expect(westCrossed.start.x < westCrossed.end.x)

    let vertical = Annotation(kind: .arrow, start: CGPoint(x: 100, y: 40), end: CGPoint(x: 100, y: 140))
    let northCrossed = AnnotationResizeGeometry.resize(vertical, handle: .north, to: CGPoint(x: 100, y: 200))
    #expect(northCrossed.bounds.minY == 136)
    #expect(northCrossed.bounds.maxY == 140)
    #expect(northCrossed.start.y < northCrossed.end.y)

    let diagonal = Annotation(kind: .arrow, start: CGPoint(x: 40, y: 100), end: CGPoint(x: 140, y: 40))
    let northWestCrossed = AnnotationResizeGeometry.resize(diagonal, handle: .northWest, to: CGPoint(x: 200, y: 200))
    #expect(northWestCrossed.bounds.maxX == 140)
    #expect(northWestCrossed.bounds.maxY == 100)
    #expect(northWestCrossed.start.x < northWestCrossed.end.x)
    #expect(northWestCrossed.start.y > northWestCrossed.end.y)
}

@Test("Degenerate snapped line resize, text width reflow, and true 2-pass dual shadow ambient proof")
func degenerateSnappedLineResizeAndTextWidthReflowAndDualShadowAmbientProof() throws {
    let hLine = Annotation(
        kind: .freehand,
        start: CGPoint(x: 100, y: 200),
        end: CGPoint(x: 300, y: 200),
        points: [CGPoint(x: 100, y: 200), CGPoint(x: 300, y: 200)],
        freehandStyle: .crispPolyline
    )
    let eastResized = AnnotationResizeGeometry.resize(hLine, handle: .east, to: CGPoint(x: 400, y: 200))
    let southResized = AnnotationResizeGeometry.resize(hLine, handle: .south, to: CGPoint(x: 200, y: 250))
    guard case .freehand(let southPoints, _, _) = southResized.payload else {
        Issue.record("Expected freehand payload")
        return
    }
    let ptMaxY = southPoints.map(\.y).max() ?? -1
    let diverge = abs(southResized.bounds.maxY - ptMaxY)
    #expect(eastResized.bounds.height == 0)
    #expect(eastResized.bounds.width == 300)
    #expect(diverge == 0)
    #expect(southResized.start.y == 250 && southResized.end.y == 250)

    let vLine = Annotation(
        kind: .freehand,
        start: CGPoint(x: 150, y: 80),
        end: CGPoint(x: 150, y: 280),
        points: [CGPoint(x: 150, y: 80), CGPoint(x: 150, y: 280)],
        freehandStyle: .crispPolyline
    )
    let vSouth = AnnotationResizeGeometry.resize(vLine, handle: .south, to: CGPoint(x: 150, y: 360))
    let vEast = AnnotationResizeGeometry.resize(vLine, handle: .east, to: CGPoint(x: 210, y: 180))
    #expect(vSouth.bounds.width == 0 && vSouth.bounds.height == 280)
    guard case .freehand(let eastPoints, _, _) = vEast.payload else {
        Issue.record("Expected freehand payload")
        return
    }
    #expect(abs(vEast.bounds.maxX - (eastPoints.map(\.x).max() ?? -1)) == 0)

    let longText = Annotation(
        kind: .text,
        start: CGPoint(x: 50, y: 50),
        end: CGPoint(x: 370, y: 84),
        text: "这是一段需要自动换行的长文本测试内容用于验证宽度拖拽重排",
        textSize: 20
    )
    let narrowText = AnnotationResizeGeometry.resize(longText, handle: .east, to: CGPoint(x: 160, y: 67))
    #expect(abs(narrowText.bounds.width - 110.0) < 0.01)
    #expect(narrowText.bounds.height > 60.0)
    guard case .text(_, let narrowSize, _, _) = narrowText.payload else {
        Issue.record("Expected text payload")
        return
    }
    #expect(narrowSize == 20.0)

    let narrowWest = AnnotationResizeGeometry.resize(longText, handle: .west, to: CGPoint(x: 260, y: 67))
    #expect(abs(narrowWest.bounds.maxX - 370.0) < 0.01)
    #expect(narrowWest.bounds.height > 60.0)
    #expect(narrowWest.payload == .text(text: "这是一段需要自动换行的长文本测试内容用于验证宽度拖拽重排", size: 20.0, background: nil, boxWidth: nil))

    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = try #require(CGContext(
        data: nil, width: 300, height: 180, bitsPerComponent: 8, bytesPerRow: 300 * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 180))
    let pill = Annotation(
        kind: .text,
        start: CGPoint(x: 80, y: 60),
        end: CGPoint(x: 220, y: 94),
        color: RGBAColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 1),
        text: "SHADOW",
        textSize: 20,
        textBackground: RGBAColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 1)
    )
    AnnotationRenderer.drawTextAnnotation(pill, canvasRect: CGRect(x: 0, y: 0, width: 300, height: 180), cg: ctx, zoom: 1.0)
    let img = try #require(ctx.makeImage())
    let ptr = try #require(CFDataGetBytePtr(try #require(img.dataProvider?.data)))
    let sampleY = Int((pill.visualBounds.maxY + 7.0).rounded())
    let off = sampleY * img.bytesPerRow + 150 * 4
    let drop = 255 - Int(ptr[off])
    #expect(drop > 0)

    print(String(format: "[root-cause-after] hline_east_height=%.2f hline_south_bounds_vs_pts_diverge=%.2f text_east_width=%.1f height=%.1f textSize=%.1f dual_shadow_7pt_luma_drop=%d",
                 eastResized.bounds.height, diverge, narrowText.bounds.width, narrowText.bounds.height, narrowSize, drop))
}
