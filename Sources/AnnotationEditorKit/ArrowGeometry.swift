import CoreGraphics
import Foundation

public struct TaperedArrowOutline: Sendable, Equatable {
    public let contour: [CGPoint]
    public let tip: CGPoint
    public let leftWing: CGPoint
    public let rightWing: CGPoint
    public let neckPoint: CGPoint

    public init(contour: [CGPoint], tip: CGPoint, leftWing: CGPoint, rightWing: CGPoint, neckPoint: CGPoint) {
        self.contour = contour
        self.tip = tip
        self.leftWing = leftWing
        self.rightWing = rightWing
        self.neckPoint = neckPoint
    }
}

public struct OpenChevronArrowGeometry: Sendable, Equatable {
    public let shaftPoints: [CGPoint]
    public let shaftControlPoint: CGPoint?
    public let shaftEnd: CGPoint
    public let leftWing: CGPoint
    public let rightWing: CGPoint
    public let tip: CGPoint

    public init(
        shaftPoints: [CGPoint],
        shaftControlPoint: CGPoint? = nil,
        shaftEnd: CGPoint? = nil,
        leftWing: CGPoint,
        rightWing: CGPoint,
        tip: CGPoint
    ) {
        self.shaftPoints = shaftPoints
        self.shaftControlPoint = shaftControlPoint
        self.shaftEnd = shaftEnd ?? shaftPoints.last ?? tip
        self.leftWing = leftWing
        self.rightWing = rightWing
        self.tip = tip
    }
}

public enum ArrowGeometry {
    public static func head(
        start: CGPoint,
        end: CGPoint,
        length: Double = 18,
        angle: Double = Double.pi / 6
    ) -> (left: CGPoint, right: CGPoint)? {
        let dx = end.x - start.x
        let dy = end.y - start.y
        guard hypot(dx, dy) > 0.001 else { return nil }
        let theta = atan2(dy, dx)
        return (
            CGPoint(
                x: end.x - length * cos(theta - angle),
                y: end.y - length * sin(theta - angle)
            ),
            CGPoint(
                x: end.x - length * cos(theta + angle),
                y: end.y - length * sin(theta + angle)
            )
        )
    }

    private static func resolvedControlPoint(start: CGPoint, controlPoint: CGPoint?, end: CGPoint) -> CGPoint {
        controlPoint ?? CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5)
    }

    public static func evaluate(start: CGPoint, controlPoint: CGPoint?, end: CGPoint, t: Double) -> CGPoint {
        let cp = resolvedControlPoint(start: start, controlPoint: controlPoint, end: end)
        let u = 1.0 - t
        return CGPoint(
            x: u * u * start.x + 2.0 * u * t * cp.x + t * t * end.x,
            y: u * u * start.y + 2.0 * u * t * cp.y + t * t * end.y
        )
    }

    public static func tangent(start: CGPoint, controlPoint: CGPoint?, end: CGPoint, t: Double) -> CGVector {
        let cp = resolvedControlPoint(start: start, controlPoint: controlPoint, end: end)
        let u = 1.0 - t
        let dx = 2.0 * u * (cp.x - start.x) + 2.0 * t * (end.x - cp.x)
        let dy = 2.0 * u * (cp.y - start.y) + 2.0 * t * (end.y - cp.y)
        if hypot(dx, dy) > 1e-6 {
            return CGVector(dx: dx, dy: dy)
        }
        return CGVector(dx: end.x - start.x, dy: end.y - start.y)
    }

    public static func curveMidpoint(start: CGPoint, controlPoint: CGPoint?, end: CGPoint) -> CGPoint {
        evaluate(start: start, controlPoint: controlPoint, end: end, t: 0.5)
    }

    public static func controlPoint(forMidpoint midpoint: CGPoint, start: CGPoint, end: CGPoint) -> CGPoint {
        CGPoint(
            x: 2.0 * midpoint.x - 0.5 * (start.x + end.x),
            y: 2.0 * midpoint.y - 0.5 * (start.y + end.y)
        )
    }

    public static func bezierBounds(start: CGPoint, controlPoint: CGPoint?, end: CGPoint) -> CGRect {
        guard let cp = controlPoint else {
            return CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
        }
        var minX = min(start.x, end.x)
        var maxX = max(start.x, end.x)
        var minY = min(start.y, end.y)
        var maxY = max(start.y, end.y)

        let denomX = start.x - 2.0 * cp.x + end.x
        if abs(denomX) > 1e-9 {
            let tx = (start.x - cp.x) / denomX
            if tx > 0.0 && tx < 1.0 {
                let x = evaluate(start: start, controlPoint: cp, end: end, t: tx).x
                minX = min(minX, x)
                maxX = max(maxX, x)
            }
        }
        let denomY = start.y - 2.0 * cp.y + end.y
        if abs(denomY) > 1e-9 {
            let ty = (start.y - cp.y) / denomY
            if ty > 0.0 && ty < 1.0 {
                let y = evaluate(start: start, controlPoint: cp, end: end, t: ty).y
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public static func sampleCurve(start: CGPoint, controlPoint: CGPoint?, end: CGPoint, steps: Int = 24) -> [CGPoint] {
        let count = max(2, steps)
        return (0...count).map { idx in
            let t = Double(idx) / Double(count)
            return evaluate(start: start, controlPoint: controlPoint, end: end, t: t)
        }
    }

    public static func subcurve(
        start: CGPoint,
        controlPoint: CGPoint,
        end: CGPoint,
        t0: Double,
        t1: Double
    ) -> (start: CGPoint, controlPoint: CGPoint, end: CGPoint) {
        let a = max(0.0, min(1.0, t0))
        let b = max(a, min(1.0, t1))
        let p0 = evaluate(start: start, controlPoint: controlPoint, end: end, t: a)
        let p2 = evaluate(start: start, controlPoint: controlPoint, end: end, t: b)
        let q0 = CGPoint(x: start.x + (controlPoint.x - start.x) * a, y: start.y + (controlPoint.y - start.y) * a)
        let q1 = CGPoint(x: controlPoint.x + (end.x - controlPoint.x) * a, y: controlPoint.y + (end.y - controlPoint.y) * a)
        let p1 = CGPoint(x: q0.x + (q1.x - q0.x) * b, y: q0.y + (q1.y - q0.y) * b)
        return (p0, p1, p2)
    }

    public static func openChevronGeometry(
        start: CGPoint,
        controlPoint: CGPoint?,
        end: CGPoint,
        lineWidth: Double,
        samples: Int = 28
    ) -> OpenChevronArrowGeometry? {
        let shaft = controlPoint != nil
            ? sampleCurve(start: start, controlPoint: controlPoint, end: end, steps: samples)
            : [start, end]
        var totalLength = 0.0
        for (a, b) in zip(shaft, shaft.dropFirst()) {
            totalLength += hypot(b.x - a.x, b.y - a.y)
        }
        guard totalLength >= 1.0 else { return nil }

        let w = max(1.0, lineWidth)
        let wingLength = min(totalLength * 0.36, max(11.0, w * 2.5))
        let tipTangent = tangent(start: start, controlPoint: controlPoint, end: end, t: 1.0)
        let tLen = hypot(tipTangent.dx, tipTangent.dy)
        guard tLen > 1e-6 else { return nil }
        let theta = atan2(tipTangent.dy, tipTangent.dx)
        let wingAngle = 0.80 // ~45.8 deg crisp CleanShot X open chevron
        let recess = min(totalLength * 0.22, w * 0.48)

        let shaftControlPoint: CGPoint?
        let shaftEnd: CGPoint
        if let controlPoint {
            // Split curved shaft via de Casteljau so tangent at shaftEnd stays collinear with the tip wings
            let denseCount = max(16, samples)
            var tVals: [Double] = []
            var cumLens: [Double] = []
            tVals.reserveCapacity(denseCount + 1)
            cumLens.reserveCapacity(denseCount + 1)
            var prevPt = start
            var arcTotal = 0.0
            for idx in 0...denseCount {
                let t = Double(idx) / Double(denseCount)
                let pt = evaluate(start: start, controlPoint: controlPoint, end: end, t: t)
                if idx > 0 { arcTotal += hypot(pt.x - prevPt.x, pt.y - prevPt.y) }
                tVals.append(t)
                cumLens.append(arcTotal)
                prevPt = pt
            }
            let targetLen = max(0.5, arcTotal - recess)
            let tEnd = max(0.05, min(0.995, parameter(atArcLength: targetLen, tValues: tVals, cumLengths: cumLens)))
            let sub = subcurve(start: start, controlPoint: controlPoint, end: end, t0: 0.0, t1: tEnd)
            shaftControlPoint = sub.controlPoint
            shaftEnd = sub.end
        } else {
            shaftControlPoint = nil
            shaftEnd = CGPoint(
                x: end.x - recess * cos(theta),
                y: end.y - recess * sin(theta)
            )
        }

        let leftWing = CGPoint(
            x: end.x - wingLength * cos(theta - wingAngle),
            y: end.y - wingLength * sin(theta - wingAngle)
        )
        let rightWing = CGPoint(
            x: end.x - wingLength * cos(theta + wingAngle),
            y: end.y - wingLength * sin(theta + wingAngle)
        )
        return OpenChevronArrowGeometry(
            shaftPoints: shaft,
            shaftControlPoint: shaftControlPoint,
            shaftEnd: shaftEnd,
            leftWing: leftWing,
            rightWing: rightWing,
            tip: end
        )
    }

    public static func taperedOutline(
        start: CGPoint,
        controlPoint: CGPoint?,
        end: CGPoint,
        lineWidth: Double,
        samples: Int = 32
    ) -> TaperedArrowOutline? {
        let denseCount = max(16, samples * 2)
        var tValues: [Double] = []
        var cumLengths: [Double] = []
        tValues.reserveCapacity(denseCount + 1)
        cumLengths.reserveCapacity(denseCount + 1)

        var prev = start
        var totalLength = 0.0
        for idx in 0...denseCount {
            let t = Double(idx) / Double(denseCount)
            let pt = evaluate(start: start, controlPoint: controlPoint, end: end, t: t)
            if idx > 0 {
                totalLength += hypot(pt.x - prev.x, pt.y - prev.y)
            }
            tValues.append(t)
            cumLengths.append(totalLength)
            prev = pt
        }
        guard totalLength >= 1.0 else { return nil }

        let w = max(1.0, lineWidth)
        let headLength = min(totalLength * 0.40, max(14.0, w * 3.4 + 6.0))
        let headHalfWidth = headLength * 0.50
        let neckHalfWidth = min(headHalfWidth * 0.44, max(2.2, w * 0.66))
        let tailHalfWidth = min(neckHalfWidth * 0.62, max(1.1, w * 0.34))

        let baseS = max(0.0, totalLength - headLength)
        let neckS = max(0.0, totalLength - headLength * 0.72)
        let baseT = parameter(atArcLength: baseS, tValues: tValues, cumLengths: cumLengths)
        let neckT = parameter(atArcLength: neckS, tValues: tValues, cumLengths: cumLengths)

        let basePoint = evaluate(start: start, controlPoint: controlPoint, end: end, t: baseT)
        let neckPoint = evaluate(start: start, controlPoint: controlPoint, end: end, t: neckT)

        let rawHeadDir = CGVector(dx: end.x - basePoint.x, dy: end.y - basePoint.y)
        let headLen = hypot(rawHeadDir.dx, rawHeadDir.dy)
        let fallbackDir = CGVector(dx: end.x - start.x, dy: end.y - start.y)
        let fallbackLen = hypot(fallbackDir.dx, fallbackDir.dy)
        let unitHeadDir: CGVector
        if headLen > 1e-6 {
            unitHeadDir = CGVector(dx: rawHeadDir.dx / headLen, dy: rawHeadDir.dy / headLen)
        } else if fallbackLen > 1e-6 {
            unitHeadDir = CGVector(dx: fallbackDir.dx / fallbackLen, dy: fallbackDir.dy / fallbackLen)
        } else {
            return nil
        }
        let headPerp = CGVector(dx: -unitHeadDir.dy, dy: unitHeadDir.dx)

        let leftWing = CGPoint(x: basePoint.x + headPerp.dx * headHalfWidth, y: basePoint.y + headPerp.dy * headHalfWidth)
        let rightWing = CGPoint(x: basePoint.x - headPerp.dx * headHalfWidth, y: basePoint.y - headPerp.dy * headHalfWidth)

        let shaftSteps = max(8, samples)
        var leftRail: [CGPoint] = []
        var rightRail: [CGPoint] = []
        leftRail.reserveCapacity(shaftSteps + 1)
        rightRail.reserveCapacity(shaftSteps + 1)

        var startTangent = unitTangent(start: start, controlPoint: controlPoint, end: end, t: 0, fallback: unitHeadDir)
        for k in 0...shaftSteps {
            let u = Double(k) / Double(shaftSteps)
            let s = neckS * u
            let tk = parameter(atArcLength: s, tValues: tValues, cumLengths: cumLengths)
            let pk = evaluate(start: start, controlPoint: controlPoint, end: end, t: tk)
            let tan = unitTangent(start: start, controlPoint: controlPoint, end: end, t: tk, fallback: unitHeadDir)
            if k == 0 { startTangent = tan }
            let n = CGVector(dx: -tan.dy, dy: tan.dx)
            let rk = tailHalfWidth + (neckHalfWidth - tailHalfWidth) * pow(u, 0.85)
            leftRail.append(CGPoint(x: pk.x + n.dx * rk, y: pk.y + n.dy * rk))
            rightRail.append(CGPoint(x: pk.x - n.dx * rk, y: pk.y - n.dy * rk))
        }

        let startNormal = CGVector(dx: -startTangent.dy, dy: startTangent.dx)
        let tailCap: [CGPoint] = [Double.pi * 0.25, Double.pi * 0.5, Double.pi * 0.75].map { phi in
            CGPoint(
                x: start.x + (-cos(phi) * startNormal.dx - sin(phi) * startTangent.dx) * tailHalfWidth,
                y: start.y + (-cos(phi) * startNormal.dy - sin(phi) * startTangent.dy) * tailHalfWidth
            )
        }

        var contour: [CGPoint] = []
        contour.reserveCapacity(leftRail.count + rightRail.count + tailCap.count + 3)
        contour.append(contentsOf: leftRail)
        contour.append(leftWing)
        contour.append(end)
        contour.append(rightWing)
        contour.append(contentsOf: rightRail.reversed())
        contour.append(contentsOf: tailCap)

        return TaperedArrowOutline(
            contour: contour,
            tip: end,
            leftWing: leftWing,
            rightWing: rightWing,
            neckPoint: neckPoint
        )
    }

    public static func taperedBrushContour(
        start: CGPoint,
        controlPoint: CGPoint?,
        end: CGPoint,
        centerHalfWidth: Double,
        endHalfWidth: Double,
        samples: Int = 20
    ) -> [CGPoint]? {
        let chord = hypot(end.x - start.x, end.y - start.y)
        guard chord >= 1.0 else { return nil }
        let steps = max(8, samples)
        let fallbackDir = CGVector(dx: (end.x - start.x) / chord, dy: (end.y - start.y) / chord)

        var leftRail: [CGPoint] = []
        var rightRail: [CGPoint] = []
        leftRail.reserveCapacity(steps + 1)
        rightRail.reserveCapacity(steps + 1)

        var startTan = fallbackDir
        var endTan = fallbackDir

        for k in 0...steps {
            let u = Double(k) / Double(steps)
            let p = evaluate(start: start, controlPoint: controlPoint, end: end, t: u)
            let tan = unitTangent(start: start, controlPoint: controlPoint, end: end, t: u, fallback: fallbackDir)
            if k == 0 { startTan = tan }
            if k == steps { endTan = tan }
            let n = CGVector(dx: -tan.dy, dy: tan.dx)
            let hw = endHalfWidth + (centerHalfWidth - endHalfWidth) * pow(sin(Double.pi * u), 0.75)
            leftRail.append(CGPoint(x: p.x + n.dx * hw, y: p.y + n.dy * hw))
            rightRail.append(CGPoint(x: p.x - n.dx * hw, y: p.y - n.dy * hw))
        }

        let endNorm = CGVector(dx: -endTan.dy, dy: endTan.dx)
        let endCap: [CGPoint] = [Double.pi * 0.25, Double.pi * 0.5, Double.pi * 0.75].map { phi in
            CGPoint(
                x: end.x + (cos(phi) * endNorm.dx + sin(phi) * endTan.dx) * endHalfWidth,
                y: end.y + (cos(phi) * endNorm.dy + sin(phi) * endTan.dy) * endHalfWidth
            )
        }
        let startNorm = CGVector(dx: -startTan.dy, dy: startTan.dx)
        let startCap: [CGPoint] = [Double.pi * 0.25, Double.pi * 0.5, Double.pi * 0.75].map { phi in
            CGPoint(
                x: start.x + (-cos(phi) * startNorm.dx - sin(phi) * startTan.dx) * endHalfWidth,
                y: start.y + (-cos(phi) * startNorm.dy - sin(phi) * startTan.dy) * endHalfWidth
            )
        }

        var contour: [CGPoint] = []
        contour.reserveCapacity(leftRail.count + rightRail.count + endCap.count + startCap.count)
        contour.append(contentsOf: leftRail)
        contour.append(contentsOf: endCap)
        contour.append(contentsOf: rightRail.reversed())
        contour.append(contentsOf: startCap)
        return contour
    }

    private static func parameter(atArcLength target: Double, tValues: [Double], cumLengths: [Double]) -> Double {
        guard let lastLen = cumLengths.last, lastLen > 0 else { return 0 }
        if target <= 0 { return 0 }
        if target >= lastLen { return 1 }
        var low = 0
        var high = cumLengths.count - 1
        while low + 1 < high {
            let mid = (low + high) / 2
            if cumLengths[mid] <= target { low = mid } else { high = mid }
        }
        let span = cumLengths[high] - cumLengths[low]
        guard span > 1e-9 else { return tValues[low] }
        let frac = (target - cumLengths[low]) / span
        return tValues[low] + (tValues[high] - tValues[low]) * frac
    }

    private static func unitTangent(
        start: CGPoint,
        controlPoint: CGPoint?,
        end: CGPoint,
        t: Double,
        fallback: CGVector
    ) -> CGVector {
        let tan = tangent(start: start, controlPoint: controlPoint, end: end, t: t)
        let len = hypot(tan.dx, tan.dy)
        guard len > 1e-6 else { return fallback }
        return CGVector(dx: tan.dx / len, dy: tan.dy / len)
    }
}
