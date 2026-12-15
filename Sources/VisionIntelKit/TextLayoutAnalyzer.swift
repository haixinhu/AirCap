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
}

/// Deterministic 2D XY-Cut column & paragraph layout analyzer for OCR observations.
/// Separates horizontal bands and vertical whitespace gutters in O(N log N) time
/// so translation cards and multi-line text highlighters never cross column boundaries.
public enum TextLayoutAnalyzer {
    public static func analyze(observations: [OCRTextObservation]) -> DocumentTextLayout {
        let valid = observations.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !valid.isEmpty else {
            return DocumentTextLayout(columns: [], blocks: [])
        }

        let sortedHeights = valid.map { $0.normalizedRect.height }.sorted()
        let medianLineHeight = max(0.012, sortedHeights[sortedHeights.count / 2])
        let minGutterWidth = max(0.024, min(0.08, medianLineHeight * 1.4))
        let minBandGap = max(0.032, medianLineHeight * 2.2)

        let regions = recursiveXYCut(
            valid,
            minGutterWidth: minGutterWidth,
            minBandGap: minBandGap,
            depth: 0
        )

        let columns: [DetectedTextColumn] = regions.compactMap { group in
            guard let bounds = boundingBox(of: group) else { return nil }
            let ordered = sortReadingOrder(group)
            return DetectedTextColumn(bounds: bounds, observations: ordered)
        }
        .sorted { a, b in
            if abs(a.bounds.minX - b.bounds.minX) > 0.04 {
                return a.bounds.minX < b.bounds.minX
            }
            return a.bounds.minY < b.bounds.minY
        }

        var blocks: [OCRTextBlock] = []
        for column in columns {
            let colBlocks = clusterWithinColumn(
                column.observations,
                columnMinX: Double(column.bounds.minX),
                columnMaxX: Double(column.bounds.maxX)
            )
            blocks.append(contentsOf: colBlocks)
        }
        return DocumentTextLayout(columns: columns, blocks: blocks)
    }

    public static func clusterParagraphBlocks(from observations: [OCRTextObservation]) -> [OCRTextBlock] {
        analyze(observations: observations).blocks
    }

    private static func recursiveXYCut(
        _ items: [OCRTextObservation],
        minGutterWidth: Double,
        minBandGap: Double,
        depth: Int
    ) -> [[OCRTextObservation]] {
        guard items.count > 1, depth < 4 else { return [items] }

        if let xSlices = splitByVerticalGutters(items, minGutterWidth: minGutterWidth) {
            return xSlices.flatMap {
                recursiveXYCut(
                    $0,
                    minGutterWidth: minGutterWidth,
                    minBandGap: minBandGap,
                    depth: depth + 1
                )
            }
        }
        // Only split horizontally if a horizontal band itself can be further split into columns
        if let ySlices = splitByHorizontalBands(items, minVerticalGap: minBandGap),
           ySlices.contains(where: { splitByVerticalGutters($0, minGutterWidth: minGutterWidth) != nil }) {
            return ySlices.flatMap {
                recursiveXYCut(
                    $0,
                    minGutterWidth: minGutterWidth,
                    minBandGap: minBandGap,
                    depth: depth + 1
                )
            }
        }
        return [items]
    }

    private static func splitByVerticalGutters(
        _ items: [OCRTextObservation],
        minGutterWidth: Double
    ) -> [[OCRTextObservation]]? {
        guard let overall = boundingBox(of: items), overall.width > minGutterWidth * 2 else { return nil }
        let bins = 200
        var occupied = [Bool](repeating: false, count: bins)
        let originX = Double(overall.minX)
        let spanX = max(1e-5, Double(overall.width))

        for item in items {
            let startBin = max(0, min(bins - 1, Int(floor((Double(item.normalizedRect.minX) - originX) / spanX * Double(bins)))))
            let endBin = max(startBin, min(bins - 1, Int(ceil((Double(item.normalizedRect.maxX) - originX) / spanX * Double(bins))) - 1))
            for b in startBin...endBin {
                occupied[b] = true
            }
        }

        let binWidth = spanX / Double(bins)
        let minEmptyBins = max(2, Int(ceil(minGutterWidth / binWidth)))
        var splitXs: [Double] = []
        var emptyRunStart: Int?

        for b in 0..<bins {
            if !occupied[b] {
                if emptyRunStart == nil { emptyRunStart = b }
            } else if let start = emptyRunStart {
                if b - start >= minEmptyBins && start > 0 {
                    let midBin = Double(start + b) * 0.5
                    splitXs.append(originX + midBin * binWidth)
                }
                emptyRunStart = nil
            }
        }
        guard !splitXs.isEmpty else { return nil }

        var buckets = [[OCRTextObservation]](repeating: [], count: splitXs.count + 1)
        for item in items {
            let mx = Double(item.normalizedRect.midX)
            let bucketIdx = splitXs.firstIndex(where: { mx < $0 }) ?? splitXs.count
            buckets[bucketIdx].append(item)
        }
        let nonEmpty = buckets.filter { !$0.isEmpty }
        return nonEmpty.count >= 2 ? nonEmpty : nil
    }

    private static func splitByHorizontalBands(
        _ items: [OCRTextObservation],
        minVerticalGap: Double
    ) -> [[OCRTextObservation]]? {
        let sortedByY = items.sorted { $0.normalizedRect.minY < $1.normalizedRect.minY }
        var bands: [[OCRTextObservation]] = []
        var currentBand: [OCRTextObservation] = [sortedByY[0]]
        var currentMaxY = Double(sortedByY[0].normalizedRect.maxY)

        for item in sortedByY.dropFirst() {
            if Double(item.normalizedRect.minY) - currentMaxY >= minVerticalGap {
                bands.append(currentBand)
                currentBand = [item]
                currentMaxY = Double(item.normalizedRect.maxY)
            } else {
                currentBand.append(item)
                currentMaxY = max(currentMaxY, Double(item.normalizedRect.maxY))
            }
        }
        bands.append(currentBand)
        return bands.count >= 2 ? bands : nil
    }

    private static func sortReadingOrder(_ items: [OCRTextObservation]) -> [OCRTextObservation] {
        let byY = items.sorted { a, b in
            if a.normalizedRect.minY != b.normalizedRect.minY { return a.normalizedRect.minY < b.normalizedRect.minY }
            if a.normalizedRect.minX != b.normalizedRect.minX { return a.normalizedRect.minX < b.normalizedRect.minX }
            if a.normalizedRect.height != b.normalizedRect.height { return a.normalizedRect.height < b.normalizedRect.height }
            return a.normalizedRect.width != b.normalizedRect.width ? (a.normalizedRect.width < b.normalizedRect.width) : (a.text < b.text)
        }
        guard !byY.isEmpty else { return [] }
        var sorted: [OCRTextObservation] = []
        sorted.reserveCapacity(byY.count)
        var row: [OCRTextObservation] = [byY[0]]
        var anchorMinY = byY[0].normalizedRect.minY
        var anchorH = byY[0].normalizedRect.height
        for obs in byY.dropFirst() {
            if obs.normalizedRect.minY - anchorMinY <= min(obs.normalizedRect.height, anchorH) * 0.5 {
                row.append(obs)
            } else {
                sorted.append(contentsOf: row.sorted { $0.normalizedRect.minX < $1.normalizedRect.minX })
                row = [obs]
                anchorMinY = obs.normalizedRect.minY
                anchorH = obs.normalizedRect.height
            }
        }
        sorted.append(contentsOf: row.sorted { $0.normalizedRect.minX < $1.normalizedRect.minX })
        return sorted
    }

    private static func clusterWithinColumn(
        _ sorted: [OCRTextObservation],
        columnMinX: Double,
        columnMaxX: Double
    ) -> [OCRTextBlock] {
        // Compute intrinsic inter-line vertical gap within this column so 1.2x compact UI
        // and 1.65x prose line-heights both merge cleanly into coherent paragraphs.
        var candidateGaps: [Double] = []
        for idx in 1..<sorted.count {
            let prev = sorted[idx - 1].normalizedRect
            let cur = sorted[idx].normalizedRect
            let minH = max(0.0001, min(prev.height, cur.height))
            let maxH = max(prev.height, cur.height)
            guard maxH / minH <= 1.22 else { continue }
            let horizOverlap = min(cur.maxX, prev.maxX) > max(cur.minX, prev.minX)
            let vGap = cur.minY - prev.maxY
            if horizOverlap && vGap > 0 && vGap <= maxH * 2.1 {
                candidateGaps.append(vGap)
            }
        }
        let sortedGaps = candidateGaps.sorted()
        let medianGap: Double? = sortedGaps.isEmpty ? nil : sortedGaps[sortedGaps.count / 2]

        var groups: [(items: [OCRTextObservation], rect: CGRect)] = []
        for obs in sorted {
            if let idx = groups.indices.reversed().first(where: {
                shouldMerge(obs, into: groups[$0].items, groupRect: groups[$0].rect, medianInterLineGap: medianGap)
            }) {
                groups[idx].items.append(obs)
                groups[idx].rect = groups[idx].rect.union(obs.normalizedRect)
            } else {
                groups.append(([obs], obs.normalizedRect))
            }
        }
        return groups.map {
            OCRTextBlock(
                sourceText: OCRTextFormatter.mergeNewlines($0.items.map(\.text).joined(separator: "\n")),
                normalizedRect: $0.rect,
                lineCount: $0.items.count,
                columnNormalizedMinX: columnMinX,
                columnNormalizedMaxX: columnMaxX,
                lineRects: $0.items.map(\.normalizedRect)
            )
        }
    }

    private static func shouldMerge(
        _ c: OCRTextObservation,
        into group: [OCRTextObservation],
        groupRect: CGRect,
        medianInterLineGap: Double?
    ) -> Bool {
        guard let prev = group.last else { return false }
        let cr = c.normalizedRect
        let pr = prev.normalizedRect
        if OCRTextFormatter.isListItemStart(c.text.trimmingCharacters(in: .whitespaces)) {
            return false
        }
        let minH = max(0.0001, min(cr.height, pr.height))
        let maxH = max(cr.height, pr.height)
        guard maxH / minH <= 1.22 else { return false }

        if min(cr.maxY, pr.maxY) - max(cr.minY, pr.minY) > minH * 0.5 {
            let gap = cr.minX - pr.maxX
            return gap >= -minH * 0.5 && gap <= maxH * 1.25
        }
        if cr.minX - groupRect.maxX > maxH * 1.25 || groupRect.minX - cr.maxX > maxH * 1.25 {
            return false
        }

        let prevTrimmed = prev.text.trimmingCharacters(in: .whitespaces)
        let firstTrimmed = group[0].text.trimmingCharacters(in: .whitespaces)
        let isHangingIndent = cr.minX >= groupRect.minX - maxH * 0.35
            && cr.minX <= groupRect.minX + maxH * 2.8
        let alignedX = isHangingIndent
            || abs(cr.minX - pr.minX) <= maxH * 0.9
            || abs(cr.midX - pr.midX) <= maxH * 0.9
            || abs(cr.maxX - pr.maxX) <= maxH * 0.9
        guard alignedX else { return false }

        let vGap = cr.minY - pr.maxY
        let isOrphanTail = cr.width < pr.width * 0.68 && cr.width < groupRect.width * 0.68
        if isOrphanTail && vGap >= -minH * 0.48 && vGap <= max(maxH * 1.42, (medianInterLineGap ?? maxH) * 1.45) {
            return min(cr.maxX, groupRect.maxX) > max(cr.minX, groupRect.minX)
        }

        if group.count == 1
            && pr.width < cr.width * 0.62
            && abs(cr.minX - pr.minX) > maxH * 1.1
            && !OCRTextFormatter.isListItemStart(firstTrimmed) {
            return false
        }
        if let last = prevTrimmed.last,
           "。.!?！？".contains(last),
           pr.width < groupRect.width * 0.68 {
            return false
        }

        let maxAllowedVGap = max(maxH * 1.32, (medianInterLineGap ?? maxH) * 1.38)
        return vGap >= -minH * 0.48
            && vGap <= maxAllowedVGap
            && min(cr.maxX, groupRect.maxX) > max(cr.minX, groupRect.minX)
    }

    private static func boundingBox(of items: [OCRTextObservation]) -> CGRect? {
        guard let first = items.first else { return nil }
        return items.dropFirst().reduce(first.normalizedRect) { $0.union($1.normalizedRect) }
    }
}
