import CoreGraphics
import Foundation

public enum RecognizedFreehandShape: Sendable, Equatable {
    case line(start: CGPoint, end: CGPoint)
}

public struct FreehandRecognitionResult: Sendable, Equatable {
    public let shape: RecognizedFreehandShape
    public let mergedPreviousStroke: Bool

    public init(shape: RecognizedFreehandShape, mergedPreviousStroke: Bool = false) {
        self.shape = shape
        self.mergedPreviousStroke = mergedPreviousStroke
    }
}

public enum FreehandShapeRecognizer {
    public static func recognize(points: [CGPoint]) -> FreehandRecognitionResult? {
        guard points.count >= 4, let first = points.first, let last = points.last else {
            return nil
        }
        let totalArc = arcLength(of: points)
        let chord = hypot(last.x - first.x, last.y - first.y)
        guard totalArc >= 18.0, chord >= 16.0, chord / totalArc >= 0.94 else {
            return nil
        }
        let maxPerp = maxPerpendicularDistance(points: points, from: first, to: last)
        guard maxPerp <= max(6.0, chord * 0.065) else {
            return nil
        }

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
        return FreehandRecognitionResult(shape: .line(start: s, end: e), mergedPreviousStroke: false)
    }

    private static func arcLength(of points: [CGPoint]) -> Double {
        guard points.count >= 2 else { return 0 }
        var total = 0.0
        for i in 1..<points.count {
            total += hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)
        }
        return total
    }

    private static func maxPerpendicularDistance(points: [CGPoint], from a: CGPoint, to b: CGPoint) -> Double {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 1e-6 else { return 0 }
        var maxD = 0.0
        for p in points {
            let d = abs((p.x - a.x) * dy - (p.y - a.y) * dx) / len
            if d > maxD {
                maxD = d
            }
        }
        return maxD
    }
}
