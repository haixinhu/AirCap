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
                ?? matchingEndLineByY(for: current, referenceHeight: startMatch.rect.height, in: colLines)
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

        let sortedH = spanned.map(\.rect.height).sorted()
        let medianH = max(4.0, sortedH[sortedH.count / 2])
        let canonH = medianH * 1.22
        let padX = max(2.5, medianH * 0.16)

        // Dominant-cluster left rail (resistant to 1-line OCR left outliers) & interior right rail
        let railMinX = canonicalLeftRail(for: spanned, tolerance: canonH * 0.45)
        let interiorLines = spanned.count > 1 ? Array(spanned.dropLast()) : spanned
        let railMaxX = interiorLines.map(\.rect.maxX).max() ?? spanned[0].rect.maxX

        var normalized = spanned.enumerated().map { idx, line -> CGRect in
            let rawLeft: Double
            let rawRight: Double
            if idx == 0 {
                if topAnchorX <= line.rect.minX + padX * 1.5 {
                    rawLeft = abs(line.rect.minX - railMinX) <= canonH * 0.45 ? railMinX - padX : line.rect.minX - padX
                } else {
                    rawLeft = snappedEdgeX(for: topAnchorX, in: line, isLeading: true, fallbackPad: padX)
                }
                if spanned.count > 1 && railMaxX - line.rect.maxX <= canonH * 0.50 {
                    rawRight = railMaxX + padX
                } else {
                    rawRight = line.rect.maxX + padX
                }
            } else if idx == spanned.count - 1 {
                rawLeft = abs(line.rect.minX - railMinX) <= canonH * 0.45 ? railMinX - padX : line.rect.minX - padX
                if botAnchorX >= line.rect.maxX - 2.0 {
                    rawRight = line.rect.maxX + padX
                } else {
                    rawRight = snappedEdgeX(for: botAnchorX, in: line, isLeading: false, fallbackPad: padX)
                }
            } else {
                rawLeft = abs(line.rect.minX - railMinX) <= canonH * 0.45 ? railMinX - padX : line.rect.minX - padX
                rawRight = (railMaxX - line.rect.maxX <= canonH * 0.50) ? (railMaxX + padX) : (line.rect.maxX + padX)
            }
            let clampedLeft = min(rawLeft, line.rect.maxX)
            let clampedRight = max(clampedLeft + 4.0, rawRight)
            let halfH = canonH * 0.5
            return CGRect(
                x: clampedLeft,
                y: line.rect.midY - halfH,
                width: clampedRight - clampedLeft,
                height: canonH
            )
        }

        // Normalize inter-line seams: compact prose fuses flush (0pt gap); wide spacing preserves clean uniform gap.
        for idx in 0..<(spanned.count - 1) {
            let rawGap = spanned[idx + 1].rect.minY - spanned[idx].rect.maxY
            if rawGap <= medianH * 0.48 {
                let seamY = (spanned[idx].rect.maxY + spanned[idx + 1].rect.minY) * 0.5
                let curTop = min(normalized[idx].minY, seamY - 4.0)
                normalized[idx] = CGRect(
                    x: normalized[idx].minX,
                    y: curTop,
                    width: normalized[idx].width,
                    height: seamY - curTop
                )
                let nextBottom = max(normalized[idx + 1].maxY, seamY + 4.0)
                normalized[idx + 1] = CGRect(
                    x: normalized[idx + 1].minX,
                    y: seamY,
                    width: normalized[idx + 1].width,
                    height: nextBottom - seamY
                )
            } else if normalized[idx].maxY >= normalized[idx + 1].minY {
                let safeGap = max(1.0, rawGap * 0.35)
                let midGap = (spanned[idx].rect.maxY + spanned[idx + 1].rect.minY) * 0.5
                let curMaxY = midGap - safeGap * 0.5
                let nextMinY = midGap + safeGap * 0.5
                normalized[idx].size.height = max(4.0, curMaxY - normalized[idx].minY)
                let nextEnd = normalized[idx + 1].maxY
                normalized[idx + 1].origin.y = nextMinY
                normalized[idx + 1].size.height = max(4.0, nextEnd - nextMinY)
            }
        }
        return normalized
    }

    private static func canonicalLeftRail(for lines: [TextLineLayout], tolerance: Double) -> Double {
        let xs = lines.map { Double($0.rect.minX) }.sorted()
        guard !xs.isEmpty else { return 0 }
        var bestCluster: [Double] = [xs[0]]
        for anchor in xs {
            let members = xs.filter { abs($0 - anchor) <= tolerance }
            if members.count > bestCluster.count {
                bestCluster = members
            }
        }
        return bestCluster[bestCluster.count / 2]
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
            let yPad = max(line.rect.height * 0.45, 8.0)
            let leftPad = max(line.rect.height * 0.9, 16.0)
            let rightPad = max(line.rect.height * 0.6, 12.0)
            let expanded = CGRect(
                x: line.rect.minX - leftPad,
                y: line.rect.minY - yPad,
                width: line.rect.width + leftPad + rightPad,
                height: line.rect.height + yPad * 2.0
            )
            guard expanded.contains(point) else { continue }
            let distY = abs(point.y - line.rect.midY)
            if distY < bestScore {
                bestScore = distY
                best = line
            }
        }
        return best
    }

    private static func matchingEndLineByY(
        for point: CGPoint,
        referenceHeight: Double,
        in colLines: [TextLineLayout]
    ) -> TextLineLayout? {
        guard let first = colLines.first, let last = colLines.last else { return nil }
        let colMinX = colLines.map(\.rect.minX).min() ?? first.rect.minX
        let colMaxX = colLines.map(\.rect.maxX).max() ?? last.rect.maxX
        let leftAllow = max(referenceHeight * 2.5, 48.0)
        let rightAllow = max(referenceHeight * 4.5, 110.0)
        guard point.x >= colMinX - leftAllow && point.x <= colMaxX + rightAllow else { return nil }

        let yEdgeAllow = max(referenceHeight * 2.2, 40.0)
        guard point.y >= first.rect.minY - yEdgeAllow && point.y <= last.rect.maxY + yEdgeAllow else {
            return nil
        }
        if point.y >= last.rect.minY {
            return last
        }
        if point.y <= first.rect.maxY {
            return first
        }
        return colLines.min { abs($0.rect.midY - point.y) < abs($1.rect.midY - point.y) }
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

    public static func highlightRectsOverlapOrTouch(_ a: [CGRect], _ b: [CGRect]) -> Bool {
        for ra in a where !ra.isNull && !ra.isEmpty {
            for rb in b where !rb.isNull && !rb.isEmpty {
                let minH = max(1.0, min(ra.height, rb.height))
                let overlapY = min(ra.maxY, rb.maxY) - max(ra.minY, rb.minY)
                guard overlapY >= minH * 0.55 else { continue }
                if rb.minX <= ra.maxX + 4.0 && ra.minX <= rb.maxX + 4.0 {
                    return true
                }
            }
        }
        return false
    }

    public static func mergeHighlightRects(_ rects: [CGRect]) -> [CGRect] {
        let valid = rects.filter { !$0.isNull && !$0.isEmpty }.sorted {
            if abs($0.minY - $1.minY) > 1.0 {
                return $0.minY < $1.minY
            }
            return $0.minX < $1.minX
        }
        var merged: [CGRect] = []
        for rect in valid {
            var current = rect
            var didMerge = true
            while didMerge {
                didMerge = false
                for idx in merged.indices {
                    let existing = merged[idx]
                    let minH = max(1.0, min(existing.height, current.height))
                    let overlapY = min(existing.maxY, current.maxY) - max(existing.minY, current.minY)
                    if overlapY >= minH * 0.55 && current.minX <= existing.maxX + 4.0 && existing.minX <= current.maxX + 4.0 {
                        current = existing.union(current)
                        merged.remove(at: idx)
                        didMerge = true
                        break
                    }
                }
            }
            merged.append(current)
        }
        return merged.sorted {
            if abs($0.minY - $1.minY) > 1.0 {
                return $0.minY < $1.minY
            }
            return $0.minX < $1.minX
        }
    }
}
