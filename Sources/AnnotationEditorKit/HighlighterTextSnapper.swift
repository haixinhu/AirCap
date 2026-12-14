import CoreGraphics
import Foundation

public struct HighlighterStrokeResult: Sendable, Equatable {
    public let points: [CGPoint]
    public let start: CGPoint
    public let end: CGPoint
    public let lineWidth: Double
    public let style: FreehandStrokeStyle
    public let isTextSnapped: Bool

    public init(
        points: [CGPoint],
        start: CGPoint,
        end: CGPoint,
        lineWidth: Double,
        style: FreehandStrokeStyle,
        isTextSnapped: Bool
    ) {
        self.points = points
        self.start = start
        self.end = end
        self.lineWidth = lineWidth
        self.style = style
        self.isTextSnapped = isTextSnapped
    }
}

public enum HighlighterTextSnapper {
    public static func resolveStroke(
        start: CGPoint,
        current: CGPoint,
        rawPoints: [CGPoint],
        textLineRects: [CGRect],
        fallbackLineWidth: Double,
        lockStraight: Bool
    ) -> HighlighterStrokeResult {
        let clampedFallback = clampHighlighterWidth(fallbackLineWidth)
        if let matchedLine = matchingLineRect(for: start, in: textLineRects) {
            let smartWidth = clampHighlighterWidth(matchedLine.height * 1.12)
            let horizontalTolerance = max(matchedLine.height * 0.9, 22.0)
            let isHorizontalSweep = abs(current.y - start.y) <= horizontalTolerance || lockStraight
            if isHorizontalSweep {
                let minX = min(start.x, current.x)
                let maxX = max(start.x, current.x)
                let snappedStartX = start.x <= current.x ? clampX(minX, to: matchedLine) : clampX(maxX, to: matchedLine)
                let snappedEndX = start.x <= current.x ? clampX(maxX, to: matchedLine) : clampX(minX, to: matchedLine)
                let snappedStart = CGPoint(x: snappedStartX, y: matchedLine.midY)
                let snappedEnd = CGPoint(x: snappedEndX, y: matchedLine.midY)
                return HighlighterStrokeResult(
                    points: [snappedStart, snappedEnd],
                    start: snappedStart,
                    end: snappedEnd,
                    lineWidth: smartWidth,
                    style: .crispPolyline,
                    isTextSnapped: true
                )
            }
            return HighlighterStrokeResult(
                points: rawPoints.isEmpty ? [start, current] : rawPoints,
                start: start,
                end: current,
                lineWidth: smartWidth,
                style: .smooth,
                isTextSnapped: false
            )
        }

        if lockStraight {
            let dx = current.x - start.x
            let dy = current.y - start.y
            let lockedEnd: CGPoint = abs(dx) >= abs(dy)
                ? CGPoint(x: current.x, y: start.y)
                : CGPoint(x: start.x, y: current.y)
            return HighlighterStrokeResult(
                points: [start, lockedEnd],
                start: start,
                end: lockedEnd,
                lineWidth: clampedFallback,
                style: .crispPolyline,
                isTextSnapped: false
            )
        }

        return HighlighterStrokeResult(
            points: rawPoints.isEmpty ? [start, current] : rawPoints,
            start: start,
            end: current,
            lineWidth: clampedFallback,
            style: .smooth,
            isTextSnapped: false
        )
    }

    public static func clampHighlighterWidth(_ width: Double) -> Double {
        min(72.0, max(10.0, width))
    }

    private static func matchingLineRect(for point: CGPoint, in rects: [CGRect]) -> CGRect? {
        var bestRect: CGRect?
        var bestScore = Double.greatestFiniteMagnitude
        for rect in rects where rect.width > 1 && rect.height > 1 {
            let yPad = max(rect.height * 0.4, 8.0)
            let xPad = max(rect.height * 0.5, 10.0)
            let expanded = rect.insetBy(dx: -xPad, dy: -yPad)
            guard expanded.contains(point) else { continue }
            let distY = abs(point.y - rect.midY)
            if distY < bestScore {
                bestScore = distY
                bestRect = rect
            }
        }
        return bestRect
    }

    private static func clampX(_ x: Double, to lineRect: CGRect) -> Double {
        let pad = max(2.0, lineRect.height * 0.15)
        let minAllowed = lineRect.minX - pad
        let maxAllowed = lineRect.maxX + pad
        if x >= minAllowed && x <= maxAllowed {
            if abs(x - lineRect.minX) <= pad * 1.4 {
                return lineRect.minX - 2.0
            }
            if abs(x - lineRect.maxX) <= pad * 1.4 {
                return lineRect.maxX + 2.0
            }
        }
        return x
    }
}
