import CoreGraphics
import Foundation

public struct TextLineLayout: Sendable, Equatable {
    public let rect: CGRect
    public let columnIndex: Int
    public let tokens: [CGRect]

    public init(rect: CGRect, columnIndex: Int = 0, tokens: [CGRect] = []) {
        self.rect = rect
        self.columnIndex = columnIndex
        self.tokens = tokens
    }
}

public struct HighlighterStrokeResult: Sendable, Equatable {
    public let points: [CGPoint]
    public let start: CGPoint
    public let end: CGPoint
    public let lineWidth: Double
    public let style: FreehandStrokeStyle
    public let isTextSnapped: Bool
    public let highlightRects: [CGRect]

    public init(
        points: [CGPoint],
        start: CGPoint,
        end: CGPoint,
        lineWidth: Double,
        style: FreehandStrokeStyle,
        isTextSnapped: Bool,
        highlightRects: [CGRect] = []
    ) {
        self.points = points
        self.start = start
        self.end = end
        self.lineWidth = lineWidth
        self.style = style
        self.isTextSnapped = isTextSnapped
        self.highlightRects = highlightRects
    }
}

public enum HighlighterTextSnapper {
    public static func resolveStroke(
        start: CGPoint,
        current: CGPoint,
        rawPoints: [CGPoint],
        textLineRects: [CGRect],
        fallbackLineWidth: Double,
        lockStraight: Bool,
        forceFreehand: Bool = false
    ) -> HighlighterStrokeResult {
        let lines = textLineRects.map { TextLineLayout(rect: $0, columnIndex: 0, tokens: []) }
        return resolveStroke(
            start: start,
            current: current,
            rawPoints: rawPoints,
            textLines: lines,
            fallbackLineWidth: fallbackLineWidth,
            lockStraight: lockStraight,
            forceFreehand: forceFreehand
        )
    }

    public static func resolveStroke(
        start: CGPoint,
        current: CGPoint,
        rawPoints: [CGPoint],
        textLines: [TextLineLayout],
        fallbackLineWidth: Double,
        lockStraight: Bool,
        forceFreehand: Bool = false
    ) -> HighlighterStrokeResult {
        let clampedFallback = clampHighlighterWidth(fallbackLineWidth)
        if !forceFreehand, let startMatch = matchingLine(for: start, in: textLines) {
            let colLines = textLines
                .filter { $0.columnIndex == startMatch.columnIndex && $0.rect.width > 1 && $0.rect.height > 1 }
                .sorted { $0.rect.midY < $1.rect.midY }

            let endMatch = matchingLine(for: current, in: colLines)
            if let endMatch, abs(endMatch.rect.midY - startMatch.rect.midY) > max(startMatch.rect.height, endMatch.rect.height) * 0.55 {
                let rects = buildMultiLineRects(
                    startPoint: start,
                    endPoint: current,
                    startLine: startMatch,
                    endLine: endMatch,
                    columnLines: colLines
                )
                if !rects.isEmpty {
                    let smartWidth = clampHighlighterWidth(startMatch.rect.height * 1.12)
                    return HighlighterStrokeResult(
                        points: [start, current],
                        start: start,
                        end: current,
                        lineWidth: smartWidth,
                        style: .crispPolyline,
                        isTextSnapped: true,
                        highlightRects: rects
                    )
                }
            }

            let matchedLine = startMatch.rect
            let smartWidth = clampHighlighterWidth(matchedLine.height * 1.12)
            let horizontalTolerance = max(matchedLine.height * 0.9, 22.0)
            let isHorizontalSweep = abs(current.y - start.y) <= horizontalTolerance || lockStraight
            if isHorizontalSweep {
                let (minX, maxX) = snappedHorizontalSpan(
                    from: start.x,
                    to: current.x,
                    in: startMatch
                )
                let padY = verticalPadding(for: matchedLine, in: colLines)
                let singleRect = CGRect(
                    x: minX,
                    y: matchedLine.minY - padY,
                    width: max(4.0, maxX - minX),
                    height: matchedLine.height + padY * 2.0
                )
                let snappedStart = CGPoint(x: start.x <= current.x ? minX : maxX, y: matchedLine.midY)
                let snappedEnd = CGPoint(x: start.x <= current.x ? maxX : minX, y: matchedLine.midY)
                return HighlighterStrokeResult(
                    points: [snappedStart, snappedEnd],
                    start: snappedStart,
                    end: snappedEnd,
                    lineWidth: smartWidth,
                    style: .crispPolyline,
                    isTextSnapped: true,
                    highlightRects: [singleRect]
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

    private static func buildMultiLineRects(
        startPoint: CGPoint,
        endPoint: CGPoint,
        startLine: TextLineLayout,
        endLine: TextLineLayout,
        columnLines: [TextLineLayout]
    ) -> [CGRect] {
        let forward = startLine.rect.midY <= endLine.rect.midY
        let topLine = forward ? startLine : endLine
        let botLine = forward ? endLine : startLine
        let topAnchorX = forward ? startPoint.x : endPoint.x
        let botAnchorX = forward ? endPoint.x : startPoint.x

        let minY = topLine.rect.midY - 1.0
        let maxY = botLine.rect.midY + 1.0
        let spanned = columnLines.filter { $0.rect.midY >= minY && $0.rect.midY <= maxY }
        guard !spanned.isEmpty else { return [] }

        return spanned.enumerated().map { idx, line in
            let padX = max(2.0, line.rect.height * 0.14)
            let padY = verticalPadding(for: line.rect, in: columnLines)
            let leftX: Double
            let rightX: Double
            if idx == 0 {
                leftX = snappedEdgeX(for: topAnchorX, in: line, isLeading: true, fallbackPad: padX)
                rightX = line.rect.maxX + padX
            } else if idx == spanned.count - 1 {
                leftX = line.rect.minX - padX
                rightX = snappedEdgeX(for: botAnchorX, in: line, isLeading: false, fallbackPad: padX)
            } else {
                leftX = line.rect.minX - padX
                rightX = line.rect.maxX + padX
            }
            let clampedLeft = min(leftX, line.rect.maxX)
            let clampedRight = max(clampedLeft + 4.0, rightX)
            return CGRect(
                x: clampedLeft,
                y: line.rect.minY - padY,
                width: clampedRight - clampedLeft,
                height: line.rect.height + padY * 2.0
            )
        }
    }

    private static func snappedHorizontalSpan(
        from startX: Double,
        to endX: Double,
        in line: TextLineLayout
    ) -> (Double, Double) {
        let rawMinX = min(startX, endX)
        let rawMaxX = max(startX, endX)
        let padX = max(2.0, line.rect.height * 0.14)
        let left = snappedEdgeX(for: rawMinX, in: line, isLeading: true, fallbackPad: padX)
        let right = snappedEdgeX(for: rawMaxX, in: line, isLeading: false, fallbackPad: padX)
        return (min(left, right), max(left + 4.0, right))
    }

    private static func snappedEdgeX(
        for x: Double,
        in line: TextLineLayout,
        isLeading: Bool,
        fallbackPad: Double
    ) -> Double {
        if !line.tokens.isEmpty {
            if let hit = line.tokens.first(where: { x >= $0.minX - 4.0 && x <= $0.maxX + 4.0 }) {
                return isLeading ? (hit.minX - 2.0) : (hit.maxX + 2.0)
            }
        }
        return clampX(x, to: line.rect, pad: fallbackPad)
    }

    private static func verticalPadding(for lineRect: CGRect, in columnLines: [TextLineLayout]) -> Double {
        let ideal = max(1.0, min(2.5, lineRect.height * 0.12))
        var maxSafe = ideal
        for other in columnLines where abs(other.rect.midY - lineRect.midY) > 1.0 {
            let gap: Double
            if other.rect.minY >= lineRect.maxY {
                gap = other.rect.minY - lineRect.maxY
            } else if lineRect.minY >= other.rect.maxY {
                gap = lineRect.minY - other.rect.maxY
            } else {
                continue
            }
            if gap > 0 {
                maxSafe = min(maxSafe, gap * 0.38)
            }
        }
        return max(0.5, maxSafe)
    }

    private static func matchingLine(for point: CGPoint, in lines: [TextLineLayout]) -> TextLineLayout? {
        var best: TextLineLayout?
        var bestScore = Double.greatestFiniteMagnitude
        for line in lines where line.rect.width > 1 && line.rect.height > 1 {
            let yPad = max(line.rect.height * 0.4, 8.0)
            let xPad = max(line.rect.height * 0.5, 10.0)
            let expanded = line.rect.insetBy(dx: -xPad, dy: -yPad)
            guard expanded.contains(point) else { continue }
            let distY = abs(point.y - line.rect.midY)
            if distY < bestScore {
                bestScore = distY
                best = line
            }
        }
        return best
    }

    private static func clampX(_ x: Double, to lineRect: CGRect, pad: Double) -> Double {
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
