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
func recognizesStraightAndAutoLeveledLines() throws {
    let diagonal = makeLinePoints(from: CGPoint(x: 20, y: 20), to: CGPoint(x: 180, y: 120), jitterAmplitude: 1.5)
    let resDiag = try #require(FreehandShapeRecognizer.recognize(points: diagonal))
    #expect(!resDiag.mergedPreviousStroke)
    if case .line(let s, let e) = resDiag.shape {
        #expect(hypot(s.x - 20, s.y - 20) < 2)
        #expect(hypot(e.x - 180, e.y - 120) < 2)
    } else {
        Issue.record("Expected line, got \(resDiag.shape)")
    }

    // Near-horizontal (within ~2.5 deg) auto-levels y
    let nearHoriz = makeLinePoints(from: CGPoint(x: 10, y: 100), to: CGPoint(x: 210, y: 106), jitterAmplitude: 0.8)
    let resH = try #require(FreehandShapeRecognizer.recognize(points: nearHoriz))
    if case .line(let s, let e) = resH.shape {
        #expect(abs(s.y - e.y) < 1e-6)
        #expect(abs(s.y - 103.0) < 1e-6)
    } else {
        Issue.record("Expected horizontal auto-leveled line, got \(resH.shape)")
    }

    // Near-vertical (within ~2.5 deg) auto-levels x
    let nearVert = makeLinePoints(from: CGPoint(x: 100, y: 10), to: CGPoint(x: 105, y: 210), jitterAmplitude: 0.8)
    let resV = try #require(FreehandShapeRecognizer.recognize(points: nearVert))
    if case .line(let s, let e) = resV.shape {
        #expect(abs(s.x - e.x) < 1e-6)
        #expect(abs(s.x - 102.5) < 1e-6)
    } else {
        Issue.record("Expected vertical auto-leveled line, got \(resV.shape)")
    }
}

@Test
func recognizesRectangleCircleAndEllipse() throws {
    let rectPts = makeRectanglePoints(rect: CGRect(x: 40, y: 50, width: 160, height: 100), jitter: 1.5)
    let rectRes = try #require(FreehandShapeRecognizer.recognize(points: rectPts))
    if case .rectangle(let r) = rectRes.shape {
        #expect(abs(r.width - 160) < 8)
        #expect(abs(r.height - 100) < 8)
    } else {
        Issue.record("Expected rectangle, got \(rectRes.shape)")
    }

    let circlePts = makeEllipsePoints(center: CGPoint(x: 150, y: 150), rx: 60, ry: 56, wobble: 0.03)
    let circleRes = try #require(FreehandShapeRecognizer.recognize(points: circlePts))
    if case .circle(let r) = circleRes.shape {
        #expect(abs(r.width - r.height) < 1e-6)
        #expect(r.width >= 100 && r.width <= 130)
    } else {
        Issue.record("Expected circle, got \(circleRes.shape)")
    }

    let ellipsePts = makeEllipsePoints(center: CGPoint(x: 180, y: 120), rx: 90, ry: 45, wobble: 0.03)
    let ellipseRes = try #require(FreehandShapeRecognizer.recognize(points: ellipsePts))
    if case .ellipse(let r) = ellipseRes.shape {
        #expect(r.width > r.height * 1.6)
    } else {
        Issue.record("Expected ellipse, got \(ellipseRes.shape)")
    }
}

@Test
func recognizesCheckmarkAndCrossVariants() throws {
    // Checkmark (✓) in Y-down coordinates
    let p0 = CGPoint(x: 40, y: 80)
    let v = CGPoint(x: 75, y: 120)
    let p2 = CGPoint(x: 155, y: 35)
    let checkPts = makeLinePoints(from: p0, to: v, steps: 12, jitterAmplitude: 1.0)
        + makeLinePoints(from: v, to: p2, steps: 20, jitterAmplitude: 1.0).dropFirst()
    let checkRes = try #require(FreehandShapeRecognizer.recognize(points: checkPts))
    if case .checkmark(let pts) = checkRes.shape {
        #expect(pts.count == 3)
        #expect(pts[1].y > pts[0].y && pts[1].y > pts[2].y)
        #expect(pts[2].x > pts[1].x)
    } else {
        Issue.record("Expected checkmark, got \(checkRes.shape)")
    }

    // 2-stroke Cross (✕)
    let stroke1 = makeLinePoints(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 130, y: 130), jitterAmplitude: 1.0)
    let stroke2 = makeLinePoints(from: CGPoint(x: 130, y: 50), to: CGPoint(x: 50, y: 130), jitterAmplitude: 1.0)
    let cross2Res = try #require(FreehandShapeRecognizer.recognize(points: stroke2, previousStroke: stroke1))
    #expect(cross2Res.mergedPreviousStroke)
    if case .cross(let s1, let s2) = cross2Res.shape {
        #expect(s1.count == 2 && s2.count == 2)
    } else {
        Issue.record("Expected 2-stroke cross, got \(cross2Res.shape)")
    }

    // 1-stroke self-intersecting Cross (✕)
    let singleCross = makeLinePoints(from: CGPoint(x: 40, y: 40), to: CGPoint(x: 120, y: 120), steps: 12)
        + makeLinePoints(from: CGPoint(x: 120, y: 120), to: CGPoint(x: 120, y: 40), steps: 10).dropFirst()
        + makeLinePoints(from: CGPoint(x: 120, y: 40), to: CGPoint(x: 40, y: 120), steps: 12).dropFirst()
    let cross1Res = try #require(FreehandShapeRecognizer.recognize(points: singleCross))
    #expect(!cross1Res.mergedPreviousStroke)
    if case .cross(let s1, let s2) = cross1Res.shape {
        #expect(s1.count == 2 && s2.count == 2)
    } else {
        Issue.record("Expected 1-stroke cross, got \(cross1Res.shape)")
    }
}

@Test
func rejectsRandomScribbleAndTinyDot() {
    // Wavy scribble must NOT snap to a shape
    let scribble = (0...40).map { idx -> CGPoint in
        let x = 20.0 + Double(idx) * 5.0
        let y = 100.0 + sin(Double(idx) * 0.9) * 35.0
        return CGPoint(x: x, y: y)
    }
    #expect(FreehandShapeRecognizer.recognize(points: scribble) == nil)

    // Tiny tap/dot must NOT snap
    let dot = [CGPoint(x: 10, y: 10), CGPoint(x: 11, y: 11), CGPoint(x: 12, y: 11), CGPoint(x: 12, y: 12)]
    #expect(FreehandShapeRecognizer.recognize(points: dot) == nil)

    // Triangle must NOT falsely classify as rectangle or ellipse
    let tri = makeLinePoints(from: CGPoint(x: 100, y: 20), to: CGPoint(x: 180, y: 150), steps: 14)
        + makeLinePoints(from: CGPoint(x: 180, y: 150), to: CGPoint(x: 20, y: 150), steps: 14).dropFirst()
        + makeLinePoints(from: CGPoint(x: 20, y: 150), to: CGPoint(x: 100, y: 20), steps: 14).dropFirst()
    #expect(FreehandShapeRecognizer.recognize(points: tri) == nil)
}

@Test
func recognizesHumanDrawnRectanglesWithAspectTiltRoundedCornersAndOvershoot() throws {
    // 1. Wide/short text highlight box (320x48) with wobble
    let widePts = makeRectanglePoints(rect: CGRect(x: 20, y: 80, width: 320, height: 48), stepsPerEdge: 16, jitter: 2.5)
    let wideRes = try #require(FreehandShapeRecognizer.recognize(points: widePts))
    if case .rectangle(let r) = wideRes.shape {
        #expect(r.width > 290 && r.height < 65)
    } else {
        Issue.record("Expected wide rectangle, got \(wideRes.shape)")
    }

    // 2. Slightly tilted rectangle (~7 degrees)
    let cx = 160.0, cy = 120.0, rad = 7.0 * Double.pi / 180.0
    let baseRect = makeRectanglePoints(rect: CGRect(x: 60, y: 70, width: 200, height: 100), stepsPerEdge: 12, jitter: 1.5)
    let tilted = baseRect.map { pt -> CGPoint in
        let dx = pt.x - cx, dy = pt.y - cy
        return CGPoint(x: cx + dx * cos(rad) - dy * sin(rad), y: cy + dx * sin(rad) + dy * cos(rad))
    }
    let tiltedRes = try #require(FreehandShapeRecognizer.recognize(points: tilted))
    if case .rectangle = tiltedRes.shape {
        // Expected
    } else {
        Issue.record("Expected tilted rectangle, got \(tiltedRes.shape)")
    }

    // 3. Mid-edge started rectangle with 18px overshoot tail
    let pMidTop = CGPoint(x: 150, y: 40)
    let pTR = CGPoint(x: 240, y: 40)
    let pBR = CGPoint(x: 240, y: 140)
    let pBL = CGPoint(x: 60, y: 140)
    let pTL = CGPoint(x: 60, y: 40)
    let pOvershoot = CGPoint(x: 168, y: 44)
    let overshootRect = makeLinePoints(from: pMidTop, to: pTR, steps: 8)
        + makeLinePoints(from: pTR, to: pBR, steps: 10).dropFirst()
        + makeLinePoints(from: pBR, to: pBL, steps: 14).dropFirst()
        + makeLinePoints(from: pBL, to: pTL, steps: 10).dropFirst()
        + makeLinePoints(from: pTL, to: pOvershoot, steps: 10).dropFirst()
    let overshootRes = try #require(FreehandShapeRecognizer.recognize(points: overshootRect))
    if case .rectangle(let r) = overshootRes.shape {
        #expect(r.width >= 170 && r.height >= 90)
    } else {
        Issue.record("Expected overshoot rectangle, got \(overshootRes.shape)")
    }
}
