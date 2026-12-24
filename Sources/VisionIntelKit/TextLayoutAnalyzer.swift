import CoreFoundationKit
import CoreGraphics
import Foundation

public struct DetectedTextColumn: Sendable, Equatable {
    public let bounds: CGRect
    public let observations: [OCRTextObservation]

    public init(bounds: CGRect, observations: [OCRTextObservation]) {
        self.bounds = bounds
        self.observations = observations
    }
}

public struct DocumentTextLayout: Sendable, Equatable {
    public let columns: [DetectedTextColumn]
    public let blocks: [OCRTextBlock]

    public init(columns: [DetectedTextColumn], blocks: [OCRTextBlock]) {
        self.columns = columns
        self.blocks = blocks
    }

    public var orderedPlainText: String {
        blocks
            .map { $0.sourceText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }
}

/// Deterministic fallback layout analyzer used when Apple's document engine is unavailable
/// or tests inject raw `OCRTextObservation` arrays.
public enum TextLayoutAnalyzer {
    public static func analyze(observations: [OCRTextObservation]) -> DocumentTextLayout {
        let sorted = observations
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isLowConfidenceSingleGlyphNoise($0) }
            .sorted(by: canonicalLess)
        guard !sorted.isEmpty else {
            return DocumentTextLayout(columns: [], blocks: [])
        }

        let rows = coalesceRows(sorted)
        guard !rows.isEmpty else {
            return DocumentTextLayout(columns: [], blocks: [])
        }

        let heights = rows.map { $0.normalizedRect.height }.sorted()
        let medianLineHeight = max(0.012, heights[heights.count / 2])
        let minGutterWidth = max(0.024, min(0.08, medianLineHeight * 1.4))

        let columnGroups = splitColumnsByXGutter(rows, minGutterWidth: minGutterWidth)
        let columns: [DetectedTextColumn] = columnGroups.compactMap { group in
            let ordered = group.sorted(by: canonicalLess)
            guard let bounds = boundingBox(of: ordered.map(\.normalizedRect)) else { return nil }
            return DetectedTextColumn(bounds: bounds, observations: ordered)
        }
        .sorted { a, b in
            if abs(a.bounds.minX - b.bounds.minX) > 0.04 { return a.bounds.minX < b.bounds.minX }
            return a.bounds.minY < b.bounds.minY
        }

        var rawBlocks: [OCRTextBlock] = []
        for column in columns {
            rawBlocks.append(contentsOf: clusterWithinColumn(
                column.observations,
                columnMinX: Double(column.bounds.minX),
                columnMaxX: Double(column.bounds.maxX)
            ))
        }

        let allLineHeights = rawBlocks.flatMap { block -> [Double] in
            let rects = block.lineRects.isEmpty ? [block.normalizedRect] : block.lineRects
            return rects.map { normalizedEmHeight(text: block.sourceText, rawHeight: $0.height) }
        }
        .sorted()
        let globalMedianH = allLineHeights.isEmpty ? medianLineHeight : allLineHeights[allLineHeights.count / 2]

        let classified = rawBlocks.map { block -> OCRTextBlock in
            let lineHeights = (block.lineRects.isEmpty ? [block.normalizedRect] : block.lineRects)
                .map { normalizedEmHeight(text: block.sourceText, rawHeight: $0.height) }
                .sorted()
            let blockH = lineHeights.isEmpty
                ? normalizedEmHeight(text: block.sourceText, rawHeight: block.normalizedRect.height)
                : lineHeights[lineHeights.count / 2]
            let role: OCRTextBlockRole
            if block.lineCount <= 2 && blockH >= globalMedianH * 1.32 {
                role = .heading
            } else if blockH <= globalMedianH * 0.74 {
                role = .caption
            } else {
                role = .body
            }
            return OCRTextBlock(
                id: block.id,
                sourceText: block.sourceText,
                normalizedRect: block.normalizedRect,
                lineCount: block.lineCount,
                sourceObservationCount: block.sourceObservationCount,
                columnNormalizedMinX: block.columnNormalizedMinX,
                columnNormalizedMaxX: block.columnNormalizedMaxX,
                lineRects: block.lineRects,
                role: role
            )
        }
        return DocumentTextLayout(columns: columns, blocks: classified)
    }

    public static func clusterParagraphBlocks(from observations: [OCRTextObservation]) -> [OCRTextBlock] {
        analyze(observations: observations).blocks
    }

    public static func normalizedEmHeight(text: String, rawHeight: Double) -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, rawHeight > 0 else { return rawHeight }
        if PixelColorSampler.containsHan(trimmed) {
            return rawHeight / 0.90
        }
        var hasAscender = false
        var hasDescender = false
        for ch in trimmed {
            if ch.isASCII {
                if ("A"..."Z").contains(ch) || ("0"..."9").contains(ch) || "bdfhklt".contains(ch) {
                    hasAscender = true
                }
                if "gjpqy".contains(ch) {
                    hasDescender = true
                }
            }
        }
        let spanFactor: Double
        switch (hasAscender, hasDescender) {
        case (true, true): spanFactor = 0.94
        case (true, false): spanFactor = 0.74
        case (false, true): spanFactor = 0.72
        case (false, false): spanFactor = 0.56
        }
        return rawHeight / spanFactor
    }

    private static func coalesceRows(_ sorted: [OCRTextObservation]) -> [OCRTextObservation] {
        var rowGroups: [(anchor: CGRect, items: [OCRTextObservation])] = []
        for obs in sorted {
            let r = obs.normalizedRect
            var matchedIndex: Int?
            for idx in rowGroups.indices {
                let a = rowGroups[idx].anchor
                let overlapY = min(a.maxY, r.maxY) - max(a.minY, r.minY)
                let minH = min(a.height, r.height)
                if overlapY >= minH * 0.45 {
                    matchedIndex = idx
                    break
                }
            }
            if let idx = matchedIndex {
                rowGroups[idx].items.append(obs)
            } else {
                rowGroups.append((anchor: r, items: [obs]))
            }
        }

        var mergedRows: [OCRTextObservation] = []
        for group in rowGroups {
            let ordered = group.items.sorted(by: horizontalLess)
            var current = ordered[0]
            for next in ordered.dropFirst() {
                let cr = current.normalizedRect
                let nr = next.normalizedRect
                let minH = max(0.0001, min(cr.height, nr.height))
                let gapX = nr.minX - cr.maxX
                if gapX >= -minH * 0.35 && gapX <= max(minH * 1.6, 0.02) {
                    let countA = Float(current.mergedSourceCount)
                    let countB = Float(next.mergedSourceCount)
                    var combined = OCRTextObservation(
                        text: joinRowText(current.text, next.text),
                        normalizedRect: cr.union(nr),
                        tokens: current.tokens + next.tokens,
                        confidence: (current.confidence * countA + next.confidence * countB) / (countA + countB)
                    )
                    combined.mergedSourceCount = current.mergedSourceCount + next.mergedSourceCount
                    current = combined
                } else {
                    mergedRows.append(current)
                    current = next
                }
            }
            mergedRows.append(current)
        }
        return mergedRows.sorted(by: canonicalLess)
    }

    private static func splitColumnsByXGutter(
        _ rows: [OCRTextObservation],
        minGutterWidth: Double
    ) -> [[OCRTextObservation]] {
        let intervals = rows
            .map { (minX: Double($0.normalizedRect.minX), maxX: Double($0.normalizedRect.maxX)) }
            .sorted { $0.minX != $1.minX ? $0.minX < $1.minX : $0.maxX < $1.maxX }
        var mergedBands: [(minX: Double, maxX: Double)] = []
        for span in intervals {
            if let last = mergedBands.last, span.minX - last.maxX < minGutterWidth {
                mergedBands[mergedBands.count - 1].maxX = max(last.maxX, span.maxX)
            } else {
                mergedBands.append(span)
            }
        }
        guard mergedBands.count > 1 else { return [rows] }

        var buckets = Array(repeating: [OCRTextObservation](), count: mergedBands.count)
        for row in rows {
            let midX = Double(row.normalizedRect.midX)
            let bucketIdx = mergedBands.firstIndex { midX <= $0.maxX } ?? (mergedBands.count - 1)
            buckets[bucketIdx].append(row)
        }
        return buckets.filter { !$0.isEmpty }
    }

    private static func clusterWithinColumn(
        _ items: [OCRTextObservation],
        columnMinX: Double,
        columnMaxX: Double
    ) -> [OCRTextBlock] {
        guard !items.isEmpty else { return [] }
        var groups: [[OCRTextObservation]] = [[items[0]]]
        for curr in items.dropFirst() {
            let prev = groups[groups.count - 1].last!
            let pr = prev.normalizedRect
            let cr = curr.normalizedRect
            let maxH = max(pr.height, cr.height)
            let minH = max(0.0001, min(pr.height, cr.height))
            let vGap = cr.minY - pr.maxY
            let shouldBreak = vGap > maxH * 1.25
                || (maxH / minH) > 1.35
                || OCRTextFormatter.isListItemStart(curr.text)
                || abs(cr.minX - pr.minX) > maxH * 1.5
            if shouldBreak {
                groups.append([curr])
            } else {
                groups[groups.count - 1].append(curr)
            }
        }

        var blocks: [OCRTextBlock] = groups.compactMap { lines in
            let rects = lines.map(\.normalizedRect)
            guard let bounds = boundingBox(of: rects) else { return nil }
            let text = OCRTextFormatter.mergeNewlines(lines.map(\.text).joined(separator: "\n"))
            let sourceCount = lines.reduce(0) { $0 + $1.mergedSourceCount }
            return OCRTextBlock(
                sourceText: text,
                normalizedRect: bounds,
                lineCount: lines.count,
                sourceObservationCount: sourceCount,
                columnNormalizedMinX: columnMinX,
                columnNormalizedMaxX: columnMaxX,
                lineRects: rects
            )
        }

        // Guarantee consecutive blocks in a column never overlap vertically.
        if blocks.count > 1 {
            for idx in 1..<blocks.count {
                let prev = blocks[idx - 1]
                let curr = blocks[idx]
                let pr = prev.normalizedRect
                let cr = curr.normalizedRect
                let inter = pr.intersection(cr)
                guard !inter.isNull, inter.width > 0, inter.height > 0 else { continue }
                let splitY = max(pr.minY, min(pr.maxY, (pr.maxY + cr.minY) * 0.5))
                let clampedPrev = CGRect(x: pr.minX, y: pr.minY, width: pr.width, height: max(0, splitY - pr.minY))
                let newCurrMinY = max(splitY, cr.minY)
                let clampedCurr = CGRect(x: cr.minX, y: newCurrMinY, width: cr.width, height: max(0, cr.maxY - newCurrMinY))
                blocks[idx - 1] = OCRTextBlock(
                    id: prev.id, sourceText: prev.sourceText, normalizedRect: clampedPrev,
                    lineCount: prev.lineCount, sourceObservationCount: prev.sourceObservationCount,
                    columnNormalizedMinX: prev.columnNormalizedMinX, columnNormalizedMaxX: prev.columnNormalizedMaxX,
                    lineRects: prev.lineRects, role: prev.role
                )
                blocks[idx] = OCRTextBlock(
                    id: curr.id, sourceText: curr.sourceText, normalizedRect: clampedCurr,
                    lineCount: curr.lineCount, sourceObservationCount: curr.sourceObservationCount,
                    columnNormalizedMinX: curr.columnNormalizedMinX, columnNormalizedMaxX: curr.columnNormalizedMaxX,
                    lineRects: curr.lineRects, role: curr.role
                )
            }
        }
        return blocks
    }

    private static func isLowConfidenceSingleGlyphNoise(_ obs: OCRTextObservation) -> Bool {
        let trimmed = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 1, let scalar = trimmed.unicodeScalars.first else { return false }
        if PixelColorSampler.isHanScalar(scalar)
            || CharacterSet.decimalDigits.contains(scalar)
            || "•·●◦▪-*".unicodeScalars.contains(scalar) {
            return false
        }
        return obs.confidence < 0.55
    }

    private static func joinRowText(_ left: String, _ right: String) -> String {
        let l = left.trimmingCharacters(in: .whitespaces)
        let r = right.trimmingCharacters(in: .whitespaces)
        guard !l.isEmpty else { return r }
        guard !r.isEmpty else { return l }
        let lastHan = l.unicodeScalars.last.map(PixelColorSampler.isHanScalar) ?? false
        let firstHan = r.unicodeScalars.first.map(PixelColorSampler.isHanScalar) ?? false
        return (lastHan && firstHan) ? (l + r) : (l + " " + r)
    }

    private static func boundingBox(of rects: [CGRect]) -> CGRect? {
        guard let first = rects.first else { return nil }
        return rects.dropFirst().reduce(first) { $0.union($1) }
    }

    private static func canonicalLess(_ a: OCRTextObservation, _ b: OCRTextObservation) -> Bool {
        let ar = a.normalizedRect, br = b.normalizedRect
        if ar.minY != br.minY { return ar.minY < br.minY }
        if ar.minX != br.minX { return ar.minX < br.minX }
        if ar.width != br.width { return ar.width < br.width }
        if ar.height != br.height { return ar.height < br.height }
        if a.text != b.text { return a.text < b.text }
        return a.confidence < b.confidence
    }

    private static func horizontalLess(_ a: OCRTextObservation, _ b: OCRTextObservation) -> Bool {
        let ar = a.normalizedRect, br = b.normalizedRect
        if ar.minX != br.minX { return ar.minX < br.minX }
        return canonicalLess(a, b)
    }
}
