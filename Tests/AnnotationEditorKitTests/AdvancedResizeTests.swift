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
    #expect(resized.points == [.zero, CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 200)])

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
    #expect(textResized.textSize == 45)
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
    let actualMid = ArrowGeometry.curveMidpoint(start: bent.annotation.start, controlPoint: bent.annotation.controlPoint, end: bent.annotation.end)
    #expect(abs(actualMid.x - 105) < 0.01 && abs(actualMid.y - 30) < 0.01)

    let endpointShifted = AnnotationResizeGeometry.moveArrowEndpoint(bent.annotation, isStart: false, to: CGPoint(x: 200, y: 100))
    #expect(endpointShifted.controlPoint != nil)

    let snapped = AnnotationResizeGeometry.moveArrowMidpoint(bent.annotation, to: CGPoint(x: 105, y: 76), snapThreshold: 6.0)
    #expect(snapped.snappedStraight)
    #expect(snapped.annotation.controlPoint == nil)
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
    #expect(abs(zeroMove.textSize - pill.textSize) < 0.001)

    let draggedSE = CGPoint(x: visualSE.x + 20, y: visualSE.y + 20)
    let grown = AnnotationResizeGeometry.resizeFromVisualPoint(pill, handle: .southEast, to: draggedSE)
    #expect(abs(grown.bounds.width - (pill.bounds.width + 20)) < 0.001)
    #expect(abs(grown.bounds.height - (pill.bounds.height + 20)) < 0.001)
    #expect(abs(grown.textSize - 36.0) < 0.01)

    // Resizing from original snapshot stays reversible after clamping to min size
    let clamped = AnnotationResizeGeometry.resizeFromVisualPoint(pill, handle: .southEast, to: CGPoint(x: 100, y: 100))
    #expect(clamped.textSize == 8.0)
    let restored = AnnotationResizeGeometry.resizeFromVisualPoint(pill, handle: .southEast, to: visualSE)
    #expect(abs(restored.textSize - pill.textSize) < 0.001)
}
