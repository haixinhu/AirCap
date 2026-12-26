import Accelerate
import CoreFoundationKit
import Foundation

extension ScrollingStitcher {
    // MARK: - Coarse-to-Fine Registration + vDSP Correlation Kernels

    nonisolated func registerAgainstAnchor(anchor: AnchorFrame, geom: FrameGeometry, safeTop: Int, safeBottom: Int, hintDeltaY: Int? = nil) -> RegistrationResult {
        ScrollingBaselineProbe.record(.registration, isStart: true)
        defer { ScrollingBaselineProbe.record(.registration, isStart: false) }
        let coarseStart = ContinuousClock.now
        let safeH = safeBottom - safeTop
        let safeTop4 = safeTop / geom.vScaleTotal4
        let safeBottom4 = min(geom.ds4H, (safeBottom + geom.vScaleTotal4 - 1) / geom.vScaleTotal4)
        let safeH4 = safeBottom4 - safeTop4
        guard safeH4 >= 12 else {
            return RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: 0)
        }

        let maxDown4 = max(4, Int(Double(safeH4) * 0.86))
        let maxUp4 = config.allowBidirectional ? max(4, Int(Double(safeH4) * 0.86)) : max(4, Int(Double(safeH4) * 0.30))
        let minOverlap4 = max(6, safeH4 / 8)
        scratch.ensureFloatCapacity(safeH4)

        var coarseScores: [(shift4: Int, score: Double)] = []
        coarseScores.reserveCapacity(maxDown4 + maxUp4 + 1)
        var colVotes: [Double] = []
        colVotes.reserveCapacity(5)

        for shift in (-maxUp4)...maxDown4 {
            let overlapLen = safeH4 - abs(shift)
            guard overlapLen >= minOverlap4 else { continue }
            let pStart = safeTop4 + (shift >= 0 ? shift : 0)
            let cStart = safeTop4 + (shift >= 0 ? 0 : -shift)
            colVotes.removeAll(keepingCapacity: true)
            for col in 0..<5 {
                if let ncc = normalizedCorrelation1D(anchor.col4Energies[col], startA: pStart, scratch.curCol4Energies[col], startB: cStart, length: overlapLen) {
                    colVotes.append(ncc)
                }
            }
            if !colVotes.isEmpty {
                colVotes.sort(by: >)
                let keep = max(1, Int(ceil(Double(colVotes.count) * 0.6)))
                let rawScore = colVotes.prefix(keep).reduce(0, +) / Double(keep)
                let overlapWeight = 0.85 + 0.15 * min(1.0, Double(overlapLen) / Double(max(1, safeH4 / 4)))
                coarseScores.append((shift, rawScore * overlapWeight))
            }
        }

        let sortedCoarse = coarseScores.sorted(by: { $0.score > $1.score })
        let bestCoarseScore = sortedCoarse.first?.score ?? 0
        var distinctPeaks4: [Int] = []
        for candidate in sortedCoarse {
            if distinctPeaks4.count >= 8 {
                guard distinctPeaks4.count < 16,
                      candidate.score >= 0.80,
                      candidate.score >= bestCoarseScore - 0.12 else { break }
            }
            if !distinctPeaks4.contains(where: { abs($0 - candidate.shift4) <= 2 }) {
                distinctPeaks4.append(candidate.shift4)
                if distinctPeaks4.count == 16 { break }
            }
        }
        if let hint = hintDeltaY, abs(hint) > 2 {
            let hint4 = Int((Double(hint) / Double(geom.vScaleTotal4)).rounded())
            if hint4 >= -maxUp4 && hint4 <= maxDown4 && (safeH4 - abs(hint4)) >= minOverlap4,
               !distinctPeaks4.contains(where: { abs($0 - hint4) <= 2 }) {
                distinctPeaks4.append(hint4)
            }
        }

        let safeTop2 = safeTop / geom.vScale2
        let safeBottom2 = min(geom.ds2H, (safeBottom + geom.vScale2 - 1) / geom.vScale2)
        let safeH2 = safeBottom2 - safeTop2
        let col2Width = max(4, geom.ds2W / 5)
        let minSep2 = max(8, 24 / geom.vScale2)

        var ds2Candidates: [(shiftDS: Int, score: Double)] = []
        ds2Candidates.reserveCapacity(distinctPeaks4.count * 3)
        for shift4 in distinctPeaks4 {
            let center2 = shift4 * geom.vScale4
            for shift2 in (center2 - 1)...(center2 + 1) {
                guard safeH2 - abs(shift2) >= max(8, safeH2 / 8) else { continue }
                let znccScore = multiColumnZNCC2D(
                    prevDS: anchor.ds2Luma, curDS: scratch.curDS2Luma,
                    width: geom.ds2W, safeTop2: safeTop2, safeH2: safeH2,
                    shiftY: shift2, columnCount: 5, colWidth: col2Width
                )
                ds2Candidates.append((shift2, znccScore))
            }
        }

        let maxPeaks2 = 4
        var topPeaks2: [(shiftDS: Int, score: Double)] = []
        for cand in ds2Candidates.sorted(by: { $0.score > $1.score }) {
            if !topPeaks2.contains(where: { abs($0.shiftDS - cand.shiftDS) < minSep2 }) {
                topPeaks2.append(cand)
                if topPeaks2.count == maxPeaks2 { break }
            }
        }

        let coarseElapsed = coarseStart.duration(to: .now)
        let coarseMs = Double(coarseElapsed.components.seconds) * 1000.0 + Double(coarseElapsed.components.attoseconds) / 1e15
        guard !topPeaks2.isEmpty else {
            return RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: coarseMs)
        }

        let topPeakIsExtremeJump = abs(topPeaks2[0].shiftDS * geom.vScale2) > Int(Double(safeH) * 0.75)
        let isAmbiguousAtDS2 = topPeakIsExtremeJump || (topPeaks2.count >= 2 && (topPeaks2[0].score < 0.90 || topPeaks2[0].score - topPeaks2[1].score <= 0.08))
        var peaksToRefine = isAmbiguousAtDS2 ? Array(topPeaks2.prefix(4)) : Array(topPeaks2.prefix(1))
        if let hint = hintDeltaY, abs(hint) > 2 {
            let hint2 = Int((Double(hint) / Double(geom.vScale2)).rounded())
            if (safeH2 - abs(hint2)) >= max(8, safeH2 / 8),
               !peaksToRefine.contains(where: { abs($0.shiftDS - hint2) < minSep2 }) {
                peaksToRefine.append((hint2, -1.0))
            }
        }

        struct RefinedPeak {
            let deltaY: Int
            let zncc, p25MAD, p60MAD, p85MAD: Double
            let fullColMeanMAD, inlierFraction, inlierZNCC: Double
            let inlierCount: Int
            let inlierFullColMAD: Double
            let outlierBandCount: Int
            let textInlierFraction: Double
        }
        var refinedPeaks: [RefinedPeak] = []
        refinedPeaks.reserveCapacity(peaksToRefine.count)
        var lastComputedResidualsDelta: Int?

        for peak2 in peaksToRefine {
            let centerFull = peak2.shiftDS * geom.vScale2
            var bestDelta = centerFull, bestScore = -1.0
            for delta in (centerFull - 2)...(centerFull + 2) {
                guard safeH - abs(delta) >= max(16, safeH / 8) else { continue }
                let score = multiColumnZNCCFullRes(prevSamples: anchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: safeTop, safeHeight: safeH, deltaY: delta, activeWidth: geom.activeWidth)
                if score > bestScore {
                    bestScore = score
                    bestDelta = delta
                }
            }
            if bestScore > -0.5 {
                computeAlignedRowMADs(prevSamples: anchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: safeTop, safeBottom: safeBottom, deltaY: bestDelta, out: &scratch.alignedResiduals)
                lastComputedResidualsDelta = bestDelta
                let (p25, p60, p85) = percentileMADs(scratch.alignedResiduals)
                let stats = computeFullColMeanMADAndInliers(
                    prevSamples: anchor.fullResSamples,
                    curSamples: scratch.curFullResSamples,
                    safeTop: safeTop,
                    safeBottom: safeBottom,
                    deltaY: bestDelta,
                    p60MAD: p60,
                    fullResZNCC: max(0, min(1, bestScore))
                )
                refinedPeaks.append(RefinedPeak(
                    deltaY: bestDelta,
                    zncc: max(0, min(1, bestScore)),
                    p25MAD: p25,
                    p60MAD: p60,
                    p85MAD: p85,
                    fullColMeanMAD: stats.fullColMeanMAD,
                    inlierFraction: stats.inlierFraction,
                    inlierZNCC: stats.inlierZNCC,
                    inlierCount: stats.inlierCount,
                    inlierFullColMAD: stats.inlierFullColMAD,
                    outlierBandCount: stats.outlierBandCount,
                    textInlierFraction: stats.textInlierFraction
                ))
            }
        }

        guard !refinedPeaks.isEmpty else {
            return RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: coarseMs)
        }

        let normalMaxStep = Int(Double(safeH) * 0.78)
        func peakTier(_ p: RefinedPeak) -> Int {
            let isClean = p.p60MAD <= config.maxAlignedPixelMAD || (p.zncc >= 0.97 && p.p25MAD <= 4.0)
            if isClean && ((abs(p.deltaY) <= normalMaxStep && p.fullColMeanMAD <= 0.25 && p.zncc >= 0.99) || (p.fullColMeanMAD <= 0.10 && p.zncc >= 0.995)) {
                return 4
            }
            if p.inlierFraction >= 0.40 && p.inlierCount >= 64 && p.inlierZNCC >= 0.99 && p.inlierFullColMAD <= 0.20 && p.p25MAD <= 2.5 && p.outlierBandCount <= 2 && p.textInlierFraction >= 0.50 {
                return 3
            }
            if isClean {
                return 2
            }
            if p.inlierFraction >= 0.40 && p.inlierCount >= 64 && p.inlierZNCC >= 0.96 && p.inlierFullColMAD <= 1.2 && p.p25MAD <= 2.5 && p.outlierBandCount <= 2 && p.textInlierFraction >= 0.45 {
                return 1
            }
            return 0
        }
        let sortedRefined = refinedPeaks.sorted { lhs, rhs in
            let lTier = peakTier(lhs)
            let rTier = peakTier(rhs)
            if lTier != rTier { return lTier > rTier }
            if lTier == 3 || lTier == 1 {
                if abs(lhs.inlierFullColMAD - rhs.inlierFullColMAD) > 0.15 { return lhs.inlierFullColMAD < rhs.inlierFullColMAD }
                if abs(lhs.inlierZNCC - rhs.inlierZNCC) > 0.005 { return lhs.inlierZNCC > rhs.inlierZNCC }
                if lhs.inlierCount != rhs.inlierCount { return lhs.inlierCount > rhs.inlierCount }
                return lhs.zncc > rhs.zncc
            }
            if abs(lhs.zncc - rhs.zncc) > 0.015 { return lhs.zncc > rhs.zncc }
            if abs(lhs.p85MAD - rhs.p85MAD) > 1.5 { return lhs.p85MAD < rhs.p85MAD }
            if abs(lhs.fullColMeanMAD - rhs.fullColMeanMAD) > 0.35 { return lhs.fullColMeanMAD < rhs.fullColMeanMAD }
            return lhs.p60MAD < rhs.p60MAD
        }

        let best = sortedRefined[0]
        let second = sortedRefined.dropFirst().first

        func makeResult(_ peak: RefinedPeak, isAmbiguous: Bool = false) -> RegistrationResult {
            let alternative = peak.deltaY == best.deltaY ? second : best
            let secondZNCC = alternative?.zncc ?? -1
            let margin = alternative.map { max(0, peak.zncc - $0.zncc) } ?? 1
            return RegistrationResult(
                deltaY: peak.deltaY,
                confidence: peak.zncc,
                p25AlignedMAD: peak.p25MAD,
                p60AlignedMAD: peak.p60MAD,
                isAmbiguousPeriodic: isAmbiguous,
                residualsReadyForDeltaY: lastComputedResidualsDelta == peak.deltaY,
                coarseSearchMs: coarseMs,
                p85AlignedMAD: peak.p85MAD,
                secondPeakZNCC: secondZNCC,
                peakZNCCMargin: margin,
                fullColMeanMAD: peak.fullColMeanMAD,
                secondPeakFullColMeanMAD: alternative?.fullColMeanMAD ?? 999,
                inlierFraction: peak.inlierFraction,
                secondPeakInlierFraction: alternative?.inlierFraction ?? 0,
                inlierZNCC: peak.inlierZNCC,
                inlierCount: peak.inlierCount,
                inlierFullColMAD: peak.inlierFullColMAD,
                secondPeakInlierZNCC: alternative?.inlierZNCC ?? -1,
                secondPeakInlierFullColMAD: alternative?.inlierFullColMAD ?? 999,
                outlierBandCount: peak.outlierBandCount,
                textInlierFraction: peak.textInlierFraction,
                secondPeakTextInlierFraction: alternative?.textInlierFraction ?? 0,
                secondPeakInlierCount: alternative?.inlierCount ?? 0
            )
        }

        if let second,
           abs(best.deltaY - second.deltaY) >= 10,
           best.zncc >= 0.96, second.zncc >= 0.96, best.p85MAD <= 2.5, second.p85MAD <= 2.5,
           abs(best.zncc - second.zncc) < 0.008, abs(best.p85MAD - second.p85MAD) < 0.6,
           abs(best.fullColMeanMAD - second.fullColMeanMAD) < 0.35 {
            if abs(best.deltaY) <= 2 { return makeResult(best) }
            if abs(second.deltaY) <= 2 { return makeResult(second) }
            return makeResult(best, isAmbiguous: true)
        }
        return makeResult(best)
    }

    nonisolated func verifyZeroShiftDirect(anchor: AnchorFrame, safeTop: Int, safeBottom: Int) -> (confidence: Double, p60MAD: Double) {
        let safeH = safeBottom - safeTop
        guard safeH >= 16 else { return (0, 999) }
        let zncc = multiColumnZNCCFullRes(prevSamples: anchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: safeTop, safeHeight: safeH, deltaY: 0, activeWidth: 400)
        computeAlignedRowMADs(prevSamples: anchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: safeTop, safeBottom: safeBottom, deltaY: 0, out: &scratch.alignedResiduals)
        return (max(0, min(1, zncc)), percentileMADs(scratch.alignedResiduals).p60)
    }

    nonisolated func normalizedCorrelation1D(_ a: [Float], startA: Int, _ b: [Float], startB: Int, length: Int) -> Double? {
        guard length > 4, startA + length <= a.count, startB + length <= b.count else { return nil }
        scratch.ensureFloatCapacity(length)
        return a.withUnsafeBufferPointer { ptrA in
            b.withUnsafeBufferPointer { ptrB in
                guard let baseA = ptrA.baseAddress?.advanced(by: startA), let baseB = ptrB.baseAddress?.advanced(by: startB) else { return nil }
                let len = vDSP_Length(length)
                var meanA: Float = 0, meanB: Float = 0, sqA: Float = 0, sqB: Float = 0, dot: Float = 0
                vDSP_meanv(baseA, 1, &meanA, len)
                vDSP_meanv(baseB, 1, &meanB, len)
                var negA = -meanA, negB = -meanB
                vDSP_vsadd(baseA, 1, &negA, &scratch.centeredA, 1, len)
                vDSP_vsadd(baseB, 1, &negB, &scratch.centeredB, 1, len)
                vDSP_svesq(scratch.centeredA, 1, &sqA, len)
                vDSP_svesq(scratch.centeredB, 1, &sqB, len)
                let denom = sqrt(Double(sqA) * Double(sqB))
                guard denom > 1e-3 else { return nil }
                vDSP_dotpr(scratch.centeredA, 1, scratch.centeredB, 1, &dot, len)
                return Double(dot) / denom
            }
        }
    }

    nonisolated func multiColumnZNCC2D(
        prevDS: [UInt8], curDS: [UInt8], width: Int,
        safeTop2: Int, safeH2: Int, shiftY: Int, columnCount: Int, colWidth: Int
    ) -> Double {
        let overlapH = safeH2 - abs(shiftY)
        guard overlapH >= 8 else { return -1 }
        let pRowStart = safeTop2 + (shiftY >= 0 ? shiftY : 0)
        let cRowStart = safeTop2 + (shiftY >= 0 ? 0 : -shiftY)

        var colScores: [Double] = []
        colScores.reserveCapacity(columnCount)
        let strideX = max(2, colWidth / 10)
        let strideY = overlapH > 260 ? 2 : 1
        let sampledCols = (colWidth + strideX - 1) / strideX
        let sampledRows = (overlapH + strideY - 1) / strideY
        let n = sampledRows * sampledCols
        scratch.ensureFloatCapacity(n)

        prevDS.withUnsafeBufferPointer { prevBuf in
            curDS.withUnsafeBufferPointer { curBuf in
                guard let prevBase = prevBuf.baseAddress, let curBase = curBuf.baseAddress else { return }
                for col in 0..<columnCount {
                    let x0 = col * colWidth
                    let cw = min(colWidth, width - x0)
                    guard cw >= 2 else { continue }
                    var idx = 0
                    scratch.vecA.withUnsafeMutableBufferPointer { vecABuf in
                        scratch.vecB.withUnsafeMutableBufferPointer { vecBBuf in
                            guard let vA = vecABuf.baseAddress, let vB = vecBBuf.baseAddress else { return }
                            var y = 0
                            while y < overlapH {
                                let pBase = (pRowStart + y) * width + x0
                                let cBase = (cRowStart + y) * width + x0
                                var x = 0
                                while x < cw && idx < n {
                                    vA[idx] = Float(prevBase[pBase + x])
                                    vB[idx] = Float(curBase[cBase + x])
                                    idx += 1
                                    x += strideX
                                }
                                y += strideY
                            }
                        }
                    }
                    if idx >= 8, let zncc = vectorZNCCScratch(count: idx, minStdDev: 2.5) { colScores.append(zncc) }
                }
            }
        }
        guard !colScores.isEmpty else { return -1 }
        colScores.sort(by: >)
        let keep = max(1, Int(ceil(Double(colScores.count) * 0.6)))
        return 0.85 * (colScores.prefix(keep).reduce(0, +) / Double(keep)) + 0.15 * (colScores.reduce(0, +) / Double(colScores.count))
    }

    nonisolated func multiColumnZNCCFullRes(prevSamples: [UInt8], curSamples: [UInt8], safeTop: Int, safeHeight: Int, deltaY: Int, activeWidth: Int) -> Double {
        let overlapH = safeHeight - abs(deltaY)
        guard overlapH >= 8 else { return -1 }
        let pRowStart = safeTop + (deltaY >= 0 ? deltaY : 0)
        let cRowStart = safeTop + (deltaY >= 0 ? 0 : -deltaY)
        scratch.ensureFloatCapacity(overlapH * 6)

        var colScores: [Double] = []
        colScores.reserveCapacity(5)

        prevSamples.withUnsafeBufferPointer { prevPtr in
            curSamples.withUnsafeBufferPointer { curPtr in
                guard let prevBasePtr = prevPtr.baseAddress, let curBasePtr = curPtr.baseAddress else { return }
                for col in 0..<5 {
                    let colOffset = col * 12
                    var idx = 0
                    scratch.vecA.withUnsafeMutableBufferPointer { vABuf in
                        scratch.vecB.withUnsafeMutableBufferPointer { vBBuf in
                            guard let vA = vABuf.baseAddress, let vB = vBBuf.baseAddress else { return }
                            for y in 0..<overlapH {
                                let pRow = prevBasePtr.advanced(by: (pRowStart + y) * Self.fullResCols + colOffset)
                                let cRow = curBasePtr.advanced(by: (cRowStart + y) * Self.fullResCols + colOffset)
                                vA[idx] = Float(pRow[0])
                                vB[idx] = Float(cRow[0])
                                vA[idx + 1] = Float(pRow[2])
                                vB[idx + 1] = Float(cRow[2])
                                vA[idx + 2] = Float(pRow[4])
                                vB[idx + 2] = Float(cRow[4])
                                vA[idx + 3] = Float(pRow[6])
                                vB[idx + 3] = Float(cRow[6])
                                vA[idx + 4] = Float(pRow[8])
                                vB[idx + 4] = Float(cRow[8])
                                vA[idx + 5] = Float(pRow[10])
                                vB[idx + 5] = Float(cRow[10])
                                idx += 6
                            }
                        }
                    }
                    if idx >= 8, let zncc = vectorZNCCScratch(count: idx, minStdDev: 2.5) { colScores.append(zncc) }
                }
            }
        }
        guard !colScores.isEmpty else { return -1 }
        if colScores.count == 1 && activeWidth >= 200 {
            return colScores[0] >= 0.88 ? colScores[0] : -1
        }
        colScores.sort(by: >)
        let keep = max(1, Int(ceil(Double(colScores.count) * 0.6)))
        return 0.85 * (colScores.prefix(keep).reduce(0, +) / Double(keep)) + 0.15 * (colScores.reduce(0, +) / Double(colScores.count))
    }

    nonisolated func vectorZNCCScratch(count: Int, minStdDev: Double) -> Double? {
        let n = vDSP_Length(count)
        guard n >= 8 else { return nil }
        var meanA: Float = 0, meanB: Float = 0, sqA: Float = 0, sqB: Float = 0, dot: Float = 0
        vDSP_meanv(scratch.vecA, 1, &meanA, n)
        vDSP_meanv(scratch.vecB, 1, &meanB, n)
        var negA = -meanA, negB = -meanB
        vDSP_vsadd(scratch.vecA, 1, &negA, &scratch.centeredA, 1, n)
        vDSP_vsadd(scratch.vecB, 1, &negB, &scratch.centeredB, 1, n)
        vDSP_svesq(scratch.centeredA, 1, &sqA, n)
        vDSP_svesq(scratch.centeredB, 1, &sqB, n)
        guard sqrt(Double(sqA) / Double(count)) >= minStdDev, sqrt(Double(sqB) / Double(count)) >= minStdDev else { return nil }
        vDSP_dotpr(scratch.centeredA, 1, scratch.centeredB, 1, &dot, n)
        return Double(dot) / sqrt(Double(sqA) * Double(sqB))
    }
}
