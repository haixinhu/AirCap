import CoreGraphics
import Foundation
import Testing
@testable import AnnotationEditorKit

private func makeLinePoints(from start: CGPoint, to end: CGPoint, steps: Int = 24, jitterAmplitude: Double = 0.0) -> [CGPoint] {
    (0...steps).map { idx in
        let t = Double(idx) / Double(steps)
        let wobble = jitterAmplitude == 0 ? 0 : sin(t * Double.pi * 3.0) * jitterAmplitude
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = max(1.0, hypot(dx, dy))
        let nx = -dy / len
        let ny = dx / len
        return CGPoint(
            x: start.x + dx * t + nx * wobble,
            y: start.y + dy * t + ny * wobble
        )
    }
}

private func makeEllipsePoints(center: CGPoint, rx: Double, ry: Double, steps: Int = 48, wobble: Double = 0.0) -> [CGPoint] {
    (0...steps).map { idx in
        let theta = (Double(idx) / Double(steps)) * 2.0 * Double.pi
        let rScale = 1.0 + (wobble == 0 ? 0 : sin(theta * 3.0) * wobble)
        return CGPoint(
            x: center.x + cos(theta) * rx * rScale,
            y: center.y + sin(theta) * ry * rScale
        )
    }
}

private func makeRectanglePoints(rect: CGRect, stepsPerEdge: Int = 12, jitter: Double = 0.0) -> [CGPoint] {
    let corners = [
        CGPoint(x: rect.minX, y: rect.minY),
        CGPoint(x: rect.maxX, y: rect.minY),
        CGPoint(x: rect.maxX, y: rect.maxY),
        CGPoint(x: rect.minX, y: rect.maxY),
        CGPoint(x: rect.minX, y: rect.minY)
    ]
    var pts: [CGPoint] = []
    for edge in 0..<4 {
        let seg = makeLinePoints(from: corners[edge], to: corners[edge + 1], steps: stepsPerEdge, jitterAmplitude: jitter)
        if edge > 0 {
            pts.append(contentsOf: seg.dropFirst())
        } else {
            pts.append(contentsOf: seg)
        }
    }
    return pts
}

@Test
func recognizesStraightAndAutoLeveledLinesOnly() throws {
    let diagonal = makeLinePoints(from: CGPoint(x: 20, y: 20), to: CGPoint(x: 180, y: 120), jitterAmplitude: 1.5)
    let resDiag = try #require(FreehandShapeRecognizer.recognize(points: diagonal))
    #expect(!resDiag.mergedPreviousStroke)
    if case .line(let s, let e) = resDiag.shape {
        #expect(hypot(s.x - 20, s.y - 20) < 2)
        #expect(hypot(e.x - 180, e.y - 120) < 2)
    }

    let nearHoriz = makeLinePoints(from: CGPoint(x: 10, y: 100), to: CGPoint(x: 210, y: 106), jitterAmplitude: 0.8)
    let resH = try #require(FreehandShapeRecognizer.recognize(points: nearHoriz))
    if case .line(let s, let e) = resH.shape {
        #expect(abs(s.y - e.y) < 1e-6)
        #expect(abs(s.y - 103.0) < 1e-6)
    }

    let nearVert = makeLinePoints(from: CGPoint(x: 100, y: 10), to: CGPoint(x: 105, y: 210), jitterAmplitude: 0.8)
    let resV = try #require(FreehandShapeRecognizer.recognize(points: nearVert))
    if case .line(let s, let e) = resV.shape {
        #expect(abs(s.x - e.x) < 1e-6)
        #expect(abs(s.x - 102.5) < 1e-6)
    }
}

@Test
func ignoresNonLineShapesCheckmarksAndScribbles() {
    let rectPts = makeRectanglePoints(rect: CGRect(x: 40, y: 50, width: 160, height: 100), jitter: 1.5)
    #expect(FreehandShapeRecognizer.recognize(points: rectPts) == nil)

    let circlePts = makeEllipsePoints(center: CGPoint(x: 150, y: 150), rx: 60, ry: 56, wobble: 0.03)
    #expect(FreehandShapeRecognizer.recognize(points: circlePts) == nil)

    let ellipsePts = makeEllipsePoints(center: CGPoint(x: 180, y: 120), rx: 90, ry: 45, wobble: 0.03)
    #expect(FreehandShapeRecognizer.recognize(points: ellipsePts) == nil)

    let checkPts = makeLinePoints(from: CGPoint(x: 40, y: 80), to: CGPoint(x: 75, y: 120), steps: 12, jitterAmplitude: 1.0)
        + makeLinePoints(from: CGPoint(x: 75, y: 120), to: CGPoint(x: 155, y: 35), steps: 20, jitterAmplitude: 1.0).dropFirst()
    #expect(FreehandShapeRecognizer.recognize(points: checkPts) == nil)

    let scribble = (0...40).map { idx -> CGPoint in
        CGPoint(x: 20.0 + Double(idx) * 5.0, y: 100.0 + sin(Double(idx) * 0.9) * 35.0)
    }
    #expect(FreehandShapeRecognizer.recognize(points: scribble) == nil)

    let dot = [CGPoint(x: 10, y: 10), CGPoint(x: 11, y: 11), CGPoint(x: 12, y: 11), CGPoint(x: 12, y: 12)]
    #expect(FreehandShapeRecognizer.recognize(points: dot) == nil)
}
