import CoreGraphics
import Foundation

public enum RecognizedFreehandShape: Sendable, Equatable {
    case line(start: CGPoint, end: CGPoint)
    case rectangle(rect: CGRect)
    case circle(rect: CGRect)
    case ellipse(rect: CGRect)
    case checkmark(points: [CGPoint])
    case cross(firstStroke: [CGPoint], secondStroke: [CGPoint])
}

public struct FreehandRecognitionResult: Sendable, Equatable {
    public let shape: RecognizedFreehandShape
    public let mergedPreviousStroke: Bool

    public init(shape: RecognizedFreehandShape, mergedPreviousStroke: Bool) {
        self.shape = shape
        self.mergedPreviousStroke = mergedPreviousStroke
    }
}

public enum FreehandShapeRecognizer {
    public static func recognize(points: [CGPoint], previousStroke: [CGPoint]? = nil) -> FreehandRecognitionResult? {
        guard points.count >= 4 else { return nil }
        let totalArc = arcLength(of: points)
        let bbox = boundingBox(of: points)
        guard totalArc >= 18.0, max(bbox.width, bbox.height) >= 14.0 else { return nil }

        // 1. Natural 2-stroke Cross (✕)
        if let previousStroke, previousStroke.count >= 2,
           let firstSeg = lineEndpoints(previousStroke),
           let secondSeg = lineEndpoints(points),
           let cross = makeSymmetricCross(first: firstSeg, second: secondSeg) {
            return FreehandRecognitionResult(
                shape: .cross(firstStroke: cross.0, secondStroke: cross.1),
                mergedPreviousStroke: true
            )
        }

        let resampled = resample(points, step: max(2.0, totalArc / 60.0))
        guard resampled.count >= 4 else { return nil }

        // 2. Straight Line (with horizontal/vertical auto-level)
        if let line = recognizeLine(points: points, arcLength: totalArc) {
            return FreehandRecognitionResult(shape: line, mergedPreviousStroke: false)
        }

        // 3. Closed Shapes: Rectangle, Circle, Ellipse
        if let closed = recognizeClosedShape(resampled: resampled, rawPoints: points, arcLength: totalArc, bbox: bbox) {
            return FreehandRecognitionResult(shape: closed, mergedPreviousStroke: false)
        }

        // 4. Checkmark (✓)
        if let check = recognizeCheckmark(resampled: resampled, bbox: bbox) {
            return FreehandRecognitionResult(shape: check, mergedPreviousStroke: false)
        }

        // 5. 1-stroke self-intersecting Cross (✕) fallback
        if let singleCross = recognizeSingleStrokeCross(points: points, arcLength: totalArc, bbox: bbox) {
            return FreehandRecognitionResult(
                shape: .cross(firstStroke: singleCross.0, secondStroke: singleCross.1),
                mergedPreviousStroke: false
            )
        }

        return nil
    }

    // MARK: - Line & 2-Stroke Cross

    private static func lineEndpoints(_ pts: [CGPoint]) -> (CGPoint, CGPoint)? {
        guard pts.count >= 2, let first = pts.first, let last = pts.last else { return nil }
        let arc = arcLength(of: pts)
        let chord = hypot(last.x - first.x, last.y - first.y)
        guard chord >= 16.0, arc > 0, chord / arc >= 0.90 else { return nil }
        let maxPerp = maxPerpendicularDistance(points: pts, from: first, to: last)
        guard maxPerp <= max(7.0, chord * 0.08) else { return nil }
        return (first, last)
    }

    private static func recognizeLine(points: [CGPoint], arcLength: Double) -> RecognizedFreehandShape? {
        guard let first = points.first, let last = points.last else { return nil }
        let chord = hypot(last.x - first.x, last.y - first.y)
        guard chord >= 16.0, arcLength > 0, chord / arcLength >= 0.94 else { return nil }
        let maxPerp = maxPerpendicularDistance(points: points, from: first, to: last)
        guard maxPerp <= max(6.0, chord * 0.065) else { return nil }

        var s = first
        var e = last
        let dx = e.x - s.x
        let dy = e.y - s.y
        let levelAngle = 5.0 * Double.pi / 180.0
        if abs(atan2(abs(dy), abs(dx))) <= levelAngle {
            let midY = (s.y + e.y) * 0.5
            s.y = midY
            e.y = midY
        } else if abs(atan2(abs(dx), abs(dy))) <= levelAngle {
            let midX = (s.x + e.x) * 0.5
            s.x = midX
            e.x = midX
        }
        return .line(start: s, end: e)
    }

    private static func makeSymmetricCross(
        first: (CGPoint, CGPoint),
        second: (CGPoint, CGPoint)
    ) -> ([CGPoint], [CGPoint])? {
        let l1 = hypot(first.1.x - first.0.x, first.1.y - first.0.y)
        let l2 = hypot(second.1.x - second.0.x, second.1.y - second.0.y)
        guard l1 >= 16.0, l2 >= 16.0, min(l1, l2) / max(l1, l2) >= 0.45 else { return nil }
        guard let hit = segmentIntersection(first.0, first.1, second.0, second.1),
              hit.t >= 0.18, hit.t <= 0.82,
              hit.u >= 0.18, hit.u <= 0.82 else { return nil }

        let a1 = atan2(first.1.y - first.0.y, first.1.x - first.0.x)
        let a2 = atan2(second.1.y - second.0.y, second.1.x - second.0.x)
        let acute = acuteAngleBetween(a1, a2)
        guard acute >= 38.0 * Double.pi / 180.0 else { return nil }

        let c = hit.point
        let r = (l1 + l2) / 4.0

        let axisTol = 15.0 * Double.pi / 180.0
        let a1Horiz = acuteAngleBetween(a1, 0) <= axisTol
        let a1Vert = acuteAngleBetween(a1, Double.pi / 2) <= axisTol
        let a2Horiz = acuteAngleBetween(a2, 0) <= axisTol
        let a2Vert = acuteAngleBetween(a2, Double.pi / 2) <= axisTol
        let isPlus = (a1Horiz && a2Vert) || (a1Vert && a2Horiz)

        if !isPlus {
            let s = r * cos(Double.pi / 4)
            return (
                [CGPoint(x: c.x - s, y: c.y - s), CGPoint(x: c.x + s, y: c.y + s)],
                [CGPoint(x: c.x + s, y: c.y - s), CGPoint(x: c.x - s, y: c.y + s)]
            )
        }

        // Intentional '+': orthogonal equal-length arms centered at intersection
        let dir1 = CGVector(dx: cos(a1), dy: sin(a1))
        var dir2 = CGVector(dx: -dir1.dy, dy: dir1.dx)
        if dir2.dx * cos(a2) + dir2.dy * sin(a2) < 0 {
            dir2 = CGVector(dx: -dir2.dx, dy: -dir2.dy)
        }
        return (
            [CGPoint(x: c.x - dir1.dx * r, y: c.y - dir1.dy * r), CGPoint(x: c.x + dir1.dx * r, y: c.y + dir1.dy * r)],
            [CGPoint(x: c.x - dir2.dx * r, y: c.y - dir2.dy * r), CGPoint(x: c.x + dir2.dx * r, y: c.y + dir2.dy * r)]
        )
    }

    // MARK: - Closed Shapes (Rectangle, Circle, Ellipse)

    private static func recognizeClosedShape(
        resampled: [CGPoint],
        rawPoints: [CGPoint],
        arcLength: Double,
        bbox: CGRect
    ) -> RecognizedFreehandShape? {
        let rawW = bbox.width, rawH = bbox.height
        let rawDiag = hypot(rawW, rawH)
        guard rawW >= 16.0, rawH >= 16.0, rawDiag >= 24.0 else { return nil }
        guard arcLength >= 1.20 * (rawW + rawH), arcLength <= 2.95 * (rawW + rawH) else { return nil }

        guard let first = resampled.first, let last = resampled.last else { return nil }
        let endDist = hypot(last.x - first.x, last.y - first.y)
        let endClosed = endDist <= max(28.0, rawDiag * 0.34)

        let headLimit = max(2, Int(Double(resampled.count) * 0.28))
        let tailStart = max(headLimit, resampled.count - headLimit)
        var minOverlapDist = Double.greatestFiniteMagnitude
        var bestI = 0
        var bestJ = resampled.count - 1
        let minLoopPoints = max(6, resampled.count / 2)
        for i in 0..<headLimit {
            for j in tailStart..<resampled.count where (j - i) >= minLoopPoints {
                let d = hypot(resampled[i].x - resampled[j].x, resampled[i].y - resampled[j].y)
                if d < minOverlapDist {
                    minOverlapDist = d
                    bestI = i
                    bestJ = j
                }
            }
        }
        let overlapClosed = minOverlapDist <= max(18.0, rawDiag * 0.22)
        guard endClosed || overlapClosed else { return nil }

        let loop: [CGPoint]
        if overlapClosed && (endDist > max(18.0, rawDiag * 0.22) || minOverlapDist < endDist * 0.65) {
            loop = Array(resampled[bestI...bestJ])
        } else {
            loop = resampled
        }
        guard loop.count >= 4 else { return nil }

        let loopBox = boundingBox(of: loop)
        let w = loopBox.width, h = loopBox.height
        guard w >= 16.0, h >= 16.0 else { return nil }
        let cx = loopBox.midX, cy = loopBox.midY
        let minSide = min(w, h)

        let axisMetrics = closedShapeMetrics(loop: loop, angle: 0)
        if let axisMetrics, isRectangleMetrics(axisMetrics) {
            return .rectangle(rect: loopBox)
        }

        if let pcaAngle = principalAxisAngle(of: loop),
           let pcaMetrics = closedShapeMetrics(loop: loop, angle: -pcaAngle),
           isRectangleMetrics(pcaMetrics) {
            return .rectangle(rect: loopBox)
        }

        if let m = axisMetrics,
           m.meanL2Err <= 0.16,
           m.p90L2Err <= 0.28,
           m.areaRatio >= 0.54,
           m.quadMask == 0b1111,
           m.meanL2Err <= m.meanLInfErr * 1.05 {
            if minSide / max(w, h) >= 0.85 {
                let d = (w + h) * 0.5
                let square = CGRect(x: cx - d * 0.5, y: cy - d * 0.5, width: d, height: d)
                return .circle(rect: square)
            }
            return .ellipse(rect: loopBox)
        }

        return nil
    }

    private struct ClosedShapeMetrics {
        let areaRatio: Double
        let meanLInfErr: Double
        let p90LInfErr: Double
        let meanL2Err: Double
        let p90L2Err: Double
        let quadMask: Int
        let cornerHits: Int
        let allEdgesCovered: Bool
    }

    private static func isRectangleMetrics(_ m: ClosedShapeMetrics) -> Bool {
        m.areaRatio >= 0.68
            && m.allEdgesCovered
            && m.quadMask == 0b1111
            && m.meanLInfErr <= 0.16
            && m.p90LInfErr <= 0.30
            && (m.meanLInfErr < m.meanL2Err || (m.cornerHits >= 3 && m.meanLInfErr <= m.meanL2Err * 1.15))
            && (m.cornerHits >= 3 || m.areaRatio >= 0.80)
    }

    private static func closedShapeMetrics(loop: [CGPoint], angle: Double) -> ClosedShapeMetrics? {
        let transformed: [CGPoint]
        if abs(angle) < 1e-6 {
            transformed = loop
        } else {
            let cosA = cos(angle), sinA = sin(angle)
            transformed = loop.map { CGPoint(x: $0.x * cosA - $0.y * sinA, y: $0.x * sinA + $0.y * cosA) }
        }
        let box = boundingBox(of: transformed)
        let w = box.width, h = box.height
        guard w >= 12.0, h >= 12.0 else { return nil }
        let cx = box.midX, cy = box.midY
        let rx = max(1.0, w * 0.5), ry = max(1.0, h * 0.5)
        let areaRatio = abs(signedPolygonArea(transformed)) / max(1.0, w * h)
        guard areaRatio >= 0.54 else { return nil }

        var lInfErrs: [Double] = []
        var l2Errs: [Double] = []
        lInfErrs.reserveCapacity(transformed.count)
        l2Errs.reserveCapacity(transformed.count)
        var nearLeft = false, nearRight = false, nearTop = false, nearBottom = false
        var quadMask = 0, cornerMask = 0

        for p in transformed {
            let u = (p.x - cx) / rx
            let v = (p.y - cy) / ry
            if u <= -0.75 { nearLeft = true }
            if u >= 0.75 { nearRight = true }
            if v <= -0.75 { nearTop = true }
            if v >= 0.75 { nearBottom = true }

            lInfErrs.append(abs(max(abs(u), abs(v)) - 1.0))
            l2Errs.append(abs(hypot(u, v) - 1.0))

            let qBit = (u >= 0 ? 1 : 0) | (v >= 0 ? 2 : 0)
            quadMask |= (1 << qBit)
            if abs(u) >= 0.72 && abs(v) >= 0.72 {
                cornerMask |= (1 << qBit)
            }
        }

        let meanLInf = lInfErrs.reduce(0, +) / Double(lInfErrs.count)
        let meanL2 = l2Errs.reduce(0, +) / Double(l2Errs.count)
        let p90Idx = min(transformed.count - 1, Int(Double(transformed.count) * 0.90))
        return ClosedShapeMetrics(
            areaRatio: areaRatio,
            meanLInfErr: meanLInf,
            p90LInfErr: lInfErrs.sorted()[p90Idx],
            meanL2Err: meanL2,
            p90L2Err: l2Errs.sorted()[p90Idx],
            quadMask: quadMask,
            cornerHits: cornerMask.nonzeroBitCount,
            allEdgesCovered: nearLeft && nearRight && nearTop && nearBottom
        )
    }

    private static func principalAxisAngle(of points: [CGPoint]) -> Double? {
        guard points.count >= 4 else { return nil }
        let n = Double(points.count)
        let mx = points.reduce(0.0) { $0 + $1.x } / n
        let my = points.reduce(0.0) { $0 + $1.y } / n
        var cxx = 0.0, cyy = 0.0, cxy = 0.0
        for p in points {
            let dx = p.x - mx, dy = p.y - my
            cxx += dx * dx; cyy += dy * dy; cxy += dx * dy
        }
        let trace = cxx + cyy
        guard trace > 1e-6 else { return nil }
        let diff = cxx - cyy
        let disc = hypot(diff, 2.0 * cxy)
        guard disc / trace > 0.15 else { return nil }
        return 0.5 * atan2(2.0 * cxy, diff)
    }

    // MARK: - Checkmark (✓)

    private static func recognizeCheckmark(resampled: [CGPoint], bbox: CGRect) -> RecognizedFreehandShape? {
        guard resampled.count >= 6, let p0 = resampled.first, let p2 = resampled.last else { return nil }
        let diag = hypot(bbox.width, bbox.height)
        guard hypot(p2.x - p0.x, p2.y - p0.y) >= diag * 0.35 else { return nil }

        let low = max(1, Int(Double(resampled.count) * 0.10))
        let high = min(resampled.count - 2, Int(Double(resampled.count) * 0.75))
        guard low <= high else { return nil }

        var bestIdx = -1
        var bestDist = -1.0
        for idx in low...high {
            let d = perpendicularDistance(resampled[idx], from: p0, to: p2)
            if d > bestDist {
                bestDist = d
                bestIdx = idx
            }
        }
        guard bestIdx > 0, bestIdx < resampled.count - 1 else { return nil }
        let v = resampled[bestIdx]
        guard v.y > p0.y && v.y > p2.y else { return nil }

        let firstSeg = Array(resampled[0...bestIdx])
        let secondSeg = Array(resampled[bestIdx..<resampled.count])
        let l1 = hypot(v.x - p0.x, v.y - p0.y)
        let l2 = hypot(p2.x - v.x, p2.y - v.y)
        guard l1 >= 8.0, l2 >= 16.0, l2 >= l1 * 1.15, l2 <= l1 * 6.0 else { return nil }

        let arc1 = arcLength(of: firstSeg), arc2 = arcLength(of: secondSeg)
        guard arc1 > 0, arc2 > 0, l1 / arc1 >= 0.88, l2 / arc2 >= 0.88 else { return nil }
        guard maxPerpendicularDistance(points: firstSeg, from: p0, to: v) <= max(6.0, l1 * 0.14),
              maxPerpendicularDistance(points: secondSeg, from: v, to: p2) <= max(6.0, l2 * 0.14) else { return nil }

        let arm1 = CGVector(dx: v.x - p0.x, dy: v.y - p0.y)
        let arm2 = CGVector(dx: p2.x - v.x, dy: p2.y - v.y)
        guard arm1.dy > 0, arm2.dy < 0, arm2.dx > 0 else { return nil }

        let deg = 180.0 / Double.pi
        let downRightAngle = atan2(arm1.dy, arm1.dx) * deg
        let upRightAngle = atan2(-arm2.dy, arm2.dx) * deg
        guard downRightAngle >= 20.0, downRightAngle <= 110.0,
              upRightAngle >= 20.0, upRightAngle <= 80.0 else { return nil }

        let back1 = CGVector(dx: -arm1.dx, dy: -arm1.dy)
        let cosValley = max(-1.0, min(1.0, (back1.dx * arm2.dx + back1.dy * arm2.dy) / (l1 * l2)))
        let valleyAngle = acos(cosValley) * deg
        guard valleyAngle >= 38.0, valleyAngle <= 120.0 else { return nil }

        return .checkmark(points: [p0, v, p2])
    }

    // MARK: - 1-Stroke Cross (✕ fallback)

    private static func recognizeSingleStrokeCross(
        points: [CGPoint],
        arcLength: Double,
        bbox: CGRect
    ) -> ([CGPoint], [CGPoint])? {
        let diag = hypot(bbox.width, bbox.height)
        let simplified = douglasPeucker(points, epsilon: max(6.0, diag * 0.08))
        guard (4...6).contains(simplified.count) else { return nil }
        let s0 = (simplified[0], simplified[1])
        let s1 = (simplified[simplified.count - 2], simplified[simplified.count - 1])
        let l1 = hypot(s0.1.x - s0.0.x, s0.1.y - s0.0.y)
        let l2 = hypot(s1.1.x - s1.0.x, s1.1.y - s1.0.y)
        guard (l1 + l2) >= arcLength * 0.52 else { return nil }
        return makeSymmetricCross(first: s0, second: s1)
    }

    // MARK: - Geometric Helpers

    private static func arcLength(of points: [CGPoint]) -> Double {
        guard points.count >= 2 else { return 0 }
        var total = 0.0
        for idx in 1..<points.count {
            total += hypot(points[idx].x - points[idx - 1].x, points[idx].y - points[idx - 1].y)
        }
        return total
    }

    private static func boundingBox(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func resample(_ points: [CGPoint], step: Double) -> [CGPoint] {
        guard points.count >= 2, step > 0 else { return points }
        var result: [CGPoint] = [points[0]]
        var carry = 0.0
        var prev = points[0]
        for pt in points.dropFirst() {
            var segLen = hypot(pt.x - prev.x, pt.y - prev.y)
            while carry + segLen >= step, segLen > 1e-9 {
                let remain = step - carry
                let t = remain / segLen
                let next = CGPoint(x: prev.x + t * (pt.x - prev.x), y: prev.y + t * (pt.y - prev.y))
                result.append(next)
                prev = next
                segLen = hypot(pt.x - prev.x, pt.y - prev.y)
                carry = 0.0
            }
            carry += segLen
            prev = pt
        }
        if let last = points.last, let resLast = result.last, hypot(last.x - resLast.x, last.y - resLast.y) > 0.5 {
            result.append(last)
        }
        return result
    }

    private static func perpendicularDistance(_ p: CGPoint, from a: CGPoint, to b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 1e-9 else { return hypot(p.x - a.x, p.y - a.y) }
        return abs((p.x - a.x) * dy - (p.y - a.y) * dx) / len
    }

    private static func maxPerpendicularDistance(points: [CGPoint], from a: CGPoint, to b: CGPoint) -> Double {
        var maxDist = 0.0
        for p in points {
            maxDist = max(maxDist, perpendicularDistance(p, from: a, to: b))
        }
        return maxDist
    }

    private static func douglasPeucker(_ points: [CGPoint], epsilon: Double) -> [CGPoint] {
        guard points.count >= 3 else { return points }
        let first = points[0], last = points[points.count - 1]
        var maxDist = -1.0
        var splitIndex = 0
        for idx in 1..<(points.count - 1) {
            let d = perpendicularDistance(points[idx], from: first, to: last)
            if d > maxDist {
                maxDist = d
                splitIndex = idx
            }
        }
        if maxDist > epsilon {
            let left = douglasPeucker(Array(points[0...splitIndex]), epsilon: epsilon)
            let right = douglasPeucker(Array(points[splitIndex..<points.count]), epsilon: epsilon)
            return Array(left.dropLast()) + right
        }
        return [first, last]
    }

    private static func signedPolygonArea(_ points: [CGPoint]) -> Double {
        guard points.count >= 3 else { return 0 }
        var sum = 0.0
        for idx in points.indices {
            let a = points[idx]
            let b = points[(idx + 1) % points.count]
            sum += a.x * b.y - b.x * a.y
        }
        return sum * 0.5
    }

    private static func segmentIntersection(
        _ p1: CGPoint, _ p2: CGPoint,
        _ p3: CGPoint, _ p4: CGPoint
    ) -> (point: CGPoint, t: Double, u: Double)? {
        let rx = p2.x - p1.x, ry = p2.y - p1.y
        let sx = p4.x - p3.x, sy = p4.y - p3.y
        let denom = rx * sy - ry * sx
        guard abs(denom) > 1e-9 else { return nil }
        let qpx = p3.x - p1.x, qpy = p3.y - p1.y
        let t = (qpx * sy - qpy * sx) / denom
        let u = (qpx * ry - qpy * rx) / denom
        return (CGPoint(x: p1.x + t * rx, y: p1.y + t * ry), t, u)
    }

    private static func acuteAngleBetween(_ a1: Double, _ a2: Double) -> Double {
        var diff = abs(a1 - a2).truncatingRemainder(dividingBy: Double.pi)
        if diff > Double.pi * 0.5 { diff = Double.pi - diff }
        return diff
    }
}
