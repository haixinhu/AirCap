import Accelerate
import Foundation

extension ScrollingStitcher {
    // MARK: - Translucent Liquid Glass Header/Footer Gate & Pixel MAD

    nonisolated func computeFullColMeanMADAndInliers(
        prevSamples: [UInt8],
        curSamples: [UInt8],
        safeTop: Int,
        safeBottom: Int,
        deltaY: Int,
        p60MAD: Double,
        fullResZNCC: Double
    ) -> (fullColMeanMAD: Double, inlierCount: Int, inlierFraction: Double, inlierZNCC: Double, inlierFullColMAD: Double, outlierBandCount: Int, textInlierFraction: Double) {
        let overlap = (safeBottom - safeTop) - abs(deltaY)
        guard overlap > 0, scratch.alignedResiduals.count == overlap else {
            return (999, 0, 0, -1, 999, 999, 0)
        }
        let pRowStart = safeTop + (deltaY >= 0 ? deltaY : 0)
        let cRowStart = safeTop + (deltaY >= 0 ? 0 : -deltaY)

        var totalDiff = 0
        var inlierTotalDiff = 0
        var inlierOffsets: [Int] = []
        inlierOffsets.reserveCapacity(overlap)
        var outlierBandCount = 0
        var inOutlierBand = false
        var inlierGap = 0
        var textInlierRows = 0
        var textOutlierRows = 0
        prevSamples.withUnsafeBufferPointer { prevPtr in
            curSamples.withUnsafeBufferPointer { curPtr in
                guard let pBasePtr = prevPtr.baseAddress, let cBasePtr = curPtr.baseAddress else { return }
                for rowOffset in 0..<overlap {
                    let pRow = pBasePtr.advanced(by: (pRowStart + rowOffset) * Self.fullResCols)
                    let cRow = cBasePtr.advanced(by: (cRowStart + rowOffset) * Self.fullResCols)
                    var rowDiff = 0
                    var transitions = 0
                    for c in 0..<Self.fullResCols {
                        rowDiff += abs(Int(pRow[c]) - Int(cRow[c]))
                        if c > 0 && abs(Int(pRow[c]) - Int(pRow[c - 1])) >= 25 {
                            transitions += 1
                        }
                    }
                    totalDiff += rowDiff
                    let isExactRow = Double(rowDiff) / Double(Self.fullResCols) <= 1.5
                    if isExactRow {
                        inlierOffsets.append(rowOffset)
                        inlierTotalDiff += rowDiff
                        if inOutlierBand {
                            inlierGap += 1
                            if inlierGap > 16 {
                                inOutlierBand = false
                                inlierGap = 0
                            }
                        }
                        if transitions >= 4 { textInlierRows += 1 }
                    } else {
                        if !inOutlierBand {
                            outlierBandCount += 1
                            inOutlierBand = true
                        }
                        inlierGap = 0
                        if transitions >= 4 { textOutlierRows += 1 }
                    }
                }
            }
        }
        let fullColMeanMAD = Double(totalDiff) / Double(max(1, overlap * Self.fullResCols))
        let inlierCount = inlierOffsets.count
        let inlierFraction = Double(inlierCount) / Double(max(1, overlap))
        let inlierFullColMAD = inlierCount == 0 ? 999.0 : Double(inlierTotalDiff) / Double(inlierCount * Self.fullResCols)
        let textTotal = textInlierRows + textOutlierRows
        let textInlierFraction = textTotal >= 8 ? Double(textInlierRows) / Double(textTotal) : 1.0

        var inlierZNCC = -1.0
        if p60MAD <= config.maxAlignedPixelMAD && fullColMeanMAD <= 0.25 && fullResZNCC >= 0.99 {
            inlierZNCC = fullResZNCC
        } else if inlierFraction >= 0.38 && inlierCount >= 32 {
            scratch.ensureFloatCapacity(inlierCount * 6)
            var colScores: [Double] = []
            colScores.reserveCapacity(5)
            prevSamples.withUnsafeBufferPointer { prevPtr in
                curSamples.withUnsafeBufferPointer { curPtr in
                    guard let pBasePtr = prevPtr.baseAddress, let cBasePtr = curPtr.baseAddress else { return }
                    for col in 0..<5 {
                        let colOffset = col * 12
                        var idx = 0
                        scratch.vecA.withUnsafeMutableBufferPointer { vABuf in
                            scratch.vecB.withUnsafeMutableBufferPointer { vBBuf in
                                guard let vA = vABuf.baseAddress, let vB = vBBuf.baseAddress else { return }
                                for rowOffset in inlierOffsets {
                                    let pRow = pBasePtr.advanced(by: (pRowStart + rowOffset) * Self.fullResCols + colOffset)
                                    let cRow = cBasePtr.advanced(by: (cRowStart + rowOffset) * Self.fullResCols + colOffset)
                                    vA[idx] = Float(pRow[0]); vB[idx] = Float(cRow[0])
                                    vA[idx + 1] = Float(pRow[2]); vB[idx + 1] = Float(cRow[2])
                                    vA[idx + 2] = Float(pRow[4]); vB[idx + 2] = Float(cRow[4])
                                    vA[idx + 3] = Float(pRow[6]); vB[idx + 3] = Float(cRow[6])
                                    vA[idx + 4] = Float(pRow[8]); vB[idx + 4] = Float(cRow[8])
                                    vA[idx + 5] = Float(pRow[10]); vB[idx + 5] = Float(cRow[10])
                                    idx += 6
                                }
                            }
                        }
                        if idx >= 8, let zncc = vectorZNCCScratch(count: idx, minStdDev: 5.0) {
                            colScores.append(zncc)
                        }
                    }
                }
            }
            if colScores.count >= 2 {
                colScores.sort(by: >)
                let keep = max(1, Int(ceil(Double(colScores.count) * 0.6)))
                inlierZNCC = 0.85 * (colScores.prefix(keep).reduce(0, +) / Double(keep))
                    + 0.15 * (colScores.reduce(0, +) / Double(colScores.count))
            }
        }
        return (fullColMeanMAD, inlierCount, inlierFraction, inlierZNCC, inlierFullColMAD, outlierBandCount, textInlierFraction)
    }

    nonisolated func computeAlignedRowMADs(prevSamples: [UInt8], curSamples: [UInt8], safeTop: Int, safeBottom: Int, deltaY: Int, out: inout [(curRow: Int, mad: Double, p75: Double)]) {
        out.removeAll(keepingCapacity: true)
        let overlap = (safeBottom - safeTop) - abs(deltaY)
        guard overlap > 0 else { return }
        let pRowStart = safeTop + (deltaY >= 0 ? deltaY : 0), cRowStart = safeTop + (deltaY >= 0 ? 0 : -deltaY)

        prevSamples.withUnsafeBufferPointer { prevPtr in
            curSamples.withUnsafeBufferPointer { curPtr in
                guard let pBasePtr = prevPtr.baseAddress, let cBasePtr = curPtr.baseAddress else { return }
                for rowOffset in 0..<overlap {
                    let pRow = pBasePtr.advanced(by: (pRowStart + rowOffset) * Self.fullResCols)
                    let cRow = cBasePtr.advanced(by: (cRowStart + rowOffset) * Self.fullResCols)
                    var count = 0, c = 0
                    while c < Self.fullResCols {
                        scratch.rowSamples[count] = abs(Int(pRow[c]) - Int(cRow[c]))
                        count += 1
                        c += 2
                    }
                    scratch.rowSamples[0..<count].sort()
                    out.append((
                        cRowStart + rowOffset,
                        Double(scratch.rowSamples[count / 2]),
                        Double(scratch.rowSamples[(count * 3) / 4])
                    ))
                }
            }
        }
    }

    nonisolated func percentileMADs(_ residuals: [(curRow: Int, mad: Double, p75: Double)]) -> (p25: Double, p60: Double, p85: Double) {
        guard !residuals.isEmpty else { return (999, 999, 999) }
        let sorted = residuals.map(\.mad).sorted()
        return (sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.25))],
                sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.60))],
                sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.85))])
    }

    nonisolated func scanTranslucentEdgeElevations(
        alignedResiduals: [(curRow: Int, mad: Double, p75: Double)],
        maxGlassMargin: Int
    ) -> (topElevated: Int, bottomElevated: Int) {
        let scanLimit = min(maxGlassMargin, alignedResiduals.count)
        var topElevated = 0, topGap = 0
        for (idx, entry) in alignedResiduals.prefix(maxGlassMargin).enumerated() {
            if entry.mad > 3.0 {
                topElevated = idx + 1
                topGap = 0
            } else {
                topGap += 1
                if topElevated == 0 && topGap >= 20 { break }
                if topElevated > 0 && topGap > 24 { break }
            }
        }
        var bottomElevated = 0, bottomGap = 0
        for (idx, entry) in alignedResiduals.suffix(maxGlassMargin).reversed().enumerated() {
            if entry.mad > 3.0 {
                bottomElevated = idx + 1
                bottomGap = 0
            } else {
                bottomGap += 1
                if bottomElevated == 0 && bottomGap >= 20 { break }
                if bottomElevated > 0 && bottomGap > 24 { break }
            }
        }
        if topElevated >= 12 {
            var idx = topElevated
            var gap = 0
            while idx < scanLimit {
                if alignedResiduals[idx].p75 > 3.0 {
                    topElevated = idx + 1
                    gap = 0
                } else {
                    gap += 1
                    if gap > 16 { break }
                }
                idx += 1
            }
        }
        if bottomElevated >= 12 {
            var idx = bottomElevated
            var gap = 0
            while idx < scanLimit {
                if alignedResiduals[alignedResiduals.count - 1 - idx].p75 > 3.0 {
                    bottomElevated = idx + 1
                    gap = 0
                } else {
                    gap += 1
                    if gap > 16 { break }
                }
                idx += 1
            }
        }
        return (topElevated, bottomElevated)
    }

    nonisolated func detectCandidateTranslucentEdgeBands(
        alignedResiduals: [(curRow: Int, mad: Double, p75: Double)],
        safeTop: Int,
        safeBottom: Int,
        height: Int
    ) -> (top: Int, bottom: Int) {
        guard !alignedResiduals.isEmpty else { return (safeTop, safeBottom) }
        let maxGlassMargin = Int(Double(height) * 0.25)
        let (topElevated, bottomElevated) = scanTranslucentEdgeElevations(
            alignedResiduals: alignedResiduals,
            maxGlassMargin: maxGlassMargin
        )
        var outTop = safeTop
        var outBottom = safeBottom
        if topElevated >= 12 { outTop = min(maxGlassMargin, max(outTop, safeTop + topElevated)) }
        if bottomElevated >= 12 { outBottom = max(height - maxGlassMargin, min(outBottom, safeBottom - bottomElevated)) }
        let minSafeH = max(48, Int(Double(height) * 0.50))
        if outBottom - outTop < minSafeH {
            return (safeTop, safeBottom)
        }
        return (outTop, outBottom)
    }

    nonisolated func updateTranslucentPersistenceGate(
        alignedResiduals: [(curRow: Int, mad: Double, p75: Double)], safeTop: Int, safeBottom: Int, height: Int,
        prevPersistentTop: Int, prevPersistentBottom: Int, topStreak: Int, bottomStreak: Int
    ) -> (top: Int, bottom: Int, nextTopStreak: Int, nextBottomStreak: Int) {
        guard !alignedResiduals.isEmpty else { return (max(safeTop, prevPersistentTop), min(safeBottom, prevPersistentBottom), 0, 0) }
        let maxGlassMargin = Int(Double(height) * 0.25)
        let (topElevated, bottomElevated) = scanTranslucentEdgeElevations(
            alignedResiduals: alignedResiduals,
            maxGlassMargin: maxGlassMargin
        )
        let nextTopStreak = topElevated >= 12 ? topStreak + 1 : 0
        let nextBottomStreak = bottomElevated >= 12 ? bottomStreak + 1 : 0
        var outTop = max(safeTop, prevPersistentTop), outBottom = min(safeBottom, prevPersistentBottom)
        if nextTopStreak >= 2 { outTop = min(maxGlassMargin, max(outTop, safeTop + topElevated)) }
        if nextBottomStreak >= 2 { outBottom = max(height - maxGlassMargin, min(outBottom, safeBottom - bottomElevated)) }
        let minSafeH = max(48, Int(Double(height) * 0.50))
        if outBottom - outTop < minSafeH {
            outTop = max(safeTop, prevPersistentTop)
            outBottom = min(safeBottom, prevPersistentBottom)
        }
        return (outTop, outBottom, nextTopStreak, nextBottomStreak)
    }
}
