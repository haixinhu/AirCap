import Accelerate
import CoreFoundationKit
import CoreGraphics
import Foundation
import os

extension ScrollingStitcher {
    // MARK: - Single-Pass Feature Extraction & Probe

    nonisolated func extractRGBA(from image: CGImage) throws -> Data {
        let w = image.width, h = image.height, bpr = w * 4
        var rgba = Data(count: bpr * h)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok = rgba.withUnsafeMutableBytes { outRaw -> Bool in
            guard let ctx = CGContext(data: outRaw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw ScrollingStitchError.invalidImage }
        return rgba
    }

    nonisolated func extractRGBASlice(from ptr: UnsafeRawPointer, isBGRA: Bool, width: Int, startRow: Int, rowCount: Int, bytesPerRow: Int) throws -> Data {
        guard rowCount > 0 else { return Data() }
        ScrollingBaselineProbe.record(.rgbaExtraction, isStart: true)
        defer { ScrollingBaselineProbe.record(.rgbaExtraction, isStart: false) }
        let tightBPR = width * 4, srcStart = ptr.advanced(by: startRow * bytesPerRow)
        if !isBGRA {
            if bytesPerRow == tightBPR { return Data(bytes: srcStart, count: rowCount * tightBPR) }
            var out = Data(count: rowCount * tightBPR)
            out.withUnsafeMutableBytes { outRaw in
                if let dst = outRaw.baseAddress {
                    for r in 0..<rowCount { memcpy(dst.advanced(by: r * tightBPR), srcStart.advanced(by: r * bytesPerRow), tightBPR) }
                }
            }
            return out
        }
        var out = Data(count: rowCount * tightBPR)
        let ok = out.withUnsafeMutableBytes { outRaw -> Bool in
            guard let dst = outRaw.baseAddress else { return false }
            var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: srcStart), height: vImagePixelCount(rowCount), width: vImagePixelCount(width), rowBytes: bytesPerRow)
            var dstBuf = vImage_Buffer(data: dst, height: vImagePixelCount(rowCount), width: vImagePixelCount(width), rowBytes: tightBPR)
            let map: [UInt8] = [2, 1, 0, 3]
            return vImagePermuteChannels_ARGB8888(&srcBuf, &dstBuf, map, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
        guard ok else { throw ScrollingStitchError.invalidImage }
        return out
    }

    @inline(__always)
    nonisolated func rawLuma(_ bytes: UnsafePointer<UInt8>, offset: Int, isBGRA: Bool) -> Int {
        let b0 = Int(bytes[offset]), b1 = Int(bytes[offset + 1]), b2 = Int(bytes[offset + 2])
        return isBGRA ? ((54 * b2 + 183 * b1 + 18 * b0) >> 8) : ((54 * b0 + 183 * b1 + 18 * b2) >> 8)
    }

    nonisolated func fillProbeGrid(ptr: UnsafeRawPointer, bytesPerRow: Int, geom: FrameGeometry, dst: inout [UInt8]) {
        let rows = Self.probeRows, cols = Self.probeCols
        if dst.count != rows * cols { dst = [UInt8](repeating: 0, count: rows * cols) }
        let stepY = max(1, geom.height / rows), stepX = max(1, geom.activeWidth / cols)
        let bytes = ptr.assumingMemoryBound(to: UInt8.self)
        for r in 0..<rows {
            let rowBase = min(geom.height - 1, r * stepY + stepY / 2) * bytesPerRow + geom.insetX * 4
            let dstBase = r * cols
            for c in 0..<cols { dst[dstBase + c] = bytes[rowBase + min(geom.activeWidth - 1, c * stepX + stepX / 2) * 4 + 1] }
        }
    }

    nonisolated func isProbeGridStationary(prev: [UInt8], cur: [UInt8]) -> Bool {
        let rows = Self.probeRows, cols = Self.probeCols
        guard prev.count == rows * cols, cur.count == rows * cols else { return false }
        var changedRows = 0, rowP85s = [Int](repeating: 0, count: rows)
        let p85Idx = min(cols - 1, Int(Double(cols - 1) * 0.85))
        for r in 0..<rows {
            let base = r * cols
            for c in 0..<cols { scratch.rowSamples[c] = abs(Int(prev[base + c]) - Int(cur[base + c])) }
            scratch.rowSamples[0..<cols].sort()
            let p85 = scratch.rowSamples[p85Idx]
            rowP85s[r] = p85
            if p85 > 3 { changedRows += 1 }
        }
        rowP85s.sort()
        return changedRows < 2 && rowP85s[min(rows - 1, Int(Double(rows) * 0.90))] <= 2
    }

    nonisolated func extractFeatures(ptr: UnsafeRawPointer, bytesPerRow: Int, isBGRA: Bool, geom: FrameGeometry) {
        let cols = Self.fullResCols
        if scratch.cachedFullResWidth != geom.width || scratch.cachedFullResInsetX != geom.insetX || scratch.cachedFullResActiveW != geom.activeWidth {
            scratch.fullResXByteOffsets = [Int](repeating: 0, count: cols)
            let colBandW = Double(geom.activeWidth) / 5.0
            for col in 0..<5 {
                let bandStart = Double(geom.insetX) + Double(col) * colBandW
                for s in 0..<12 {
                    let x = min(geom.width - 1, max(0, Int(bandStart + (Double(s) + 0.5) * colBandW / 12.0)))
                    scratch.fullResXByteOffsets[col * 12 + s] = x * 4
                }
            }
            scratch.cachedFullResWidth = geom.width
            scratch.cachedFullResInsetX = geom.insetX
            scratch.cachedFullResActiveW = geom.activeWidth
        }

        if scratch.cachedDS2W != geom.ds2W || scratch.cachedDS2InsetX != geom.insetX || scratch.cachedDS2ActiveW != geom.activeWidth {
            scratch.ds2XByteOffsets0 = [Int](repeating: 0, count: geom.ds2W)
            scratch.ds2XByteOffsets1 = [Int](repeating: 0, count: geom.ds2W)
            let scaleX = Double(geom.activeWidth) / Double(geom.ds2W)
            let maxX = geom.insetX + geom.activeWidth - 1
            for dx in 0..<geom.ds2W {
                let x0 = min(maxX, geom.insetX + Int(Double(dx) * scaleX))
                let x1 = min(maxX, geom.insetX + Int((Double(dx) + 0.5) * scaleX))
                scratch.ds2XByteOffsets0[dx] = x0 * 4
                scratch.ds2XByteOffsets1[dx] = x1 * 4
            }
            scratch.cachedDS2W = geom.ds2W
            scratch.cachedDS2InsetX = geom.insetX
            scratch.cachedDS2ActiveW = geom.activeWidth
        }

        let fullCount = geom.height * cols
        let ds2Count = geom.ds2W * geom.ds2H
        let ds4Count = geom.ds4W * geom.ds4H
        if scratch.curFullResSamples.count != fullCount { scratch.curFullResSamples = [UInt8](repeating: 0, count: fullCount) }
        if scratch.curDS2Luma.count != ds2Count { scratch.curDS2Luma = [UInt8](repeating: 0, count: ds2Count) }
        if scratch.curDS4Luma.count != ds4Count { scratch.curDS4Luma = [UInt8](repeating: 0, count: ds4Count) }

        let bytes = ptr.assumingMemoryBound(to: UInt8.self)
        scratch.fullResXByteOffsets.withUnsafeBufferPointer { xOffPtr in
            scratch.curFullResSamples.withUnsafeMutableBufferPointer { dstPtr in
                guard let xOffs = xOffPtr.baseAddress, let dst = dstPtr.baseAddress else { return }
                for y in 0..<geom.height {
                    let rowBase = y * bytesPerRow, dstRow = dst.advanced(by: y * cols)
                    for i in 0..<cols { dstRow[i] = UInt8(rawLuma(bytes, offset: rowBase + xOffs[i], isBGRA: isBGRA)) }
                }
            }
        }

        // Anti-aliased 2D ds2 luma (2x2 tap average per pixel)
        scratch.ds2XByteOffsets0.withUnsafeBufferPointer { off0Ptr in
            scratch.ds2XByteOffsets1.withUnsafeBufferPointer { off1Ptr in
                scratch.curDS2Luma.withUnsafeMutableBufferPointer { ds2Ptr in
                    guard let off0 = off0Ptr.baseAddress, let off1 = off1Ptr.baseAddress, let ds2 = ds2Ptr.baseAddress else { return }
                    for dy in 0..<geom.ds2H {
                        let y0 = min(geom.height - 1, dy * geom.vScale2)
                        let y1 = min(geom.height - 1, y0 + geom.vScale2 - 1)
                        let rowBase0 = y0 * bytesPerRow, rowBase1 = y1 * bytesPerRow
                        let dstRow = ds2.advanced(by: dy * geom.ds2W)
                        for dx in 0..<geom.ds2W {
                            let l0 = rawLuma(bytes, offset: rowBase0 + off0[dx], isBGRA: isBGRA)
                            let l1 = rawLuma(bytes, offset: rowBase1 + off1[dx], isBGRA: isBGRA)
                            dstRow[dx] = UInt8((l0 + l1) >> 1)
                        }
                    }
                }
            }
        }

        // True 2x2 box-averaged ds4 luma + 5-col 1D gradient energies (no row-skipping aliasing)
        scratch.curDS2Luma.withUnsafeBufferPointer { ds2Buf in
            scratch.curDS4Luma.withUnsafeMutableBufferPointer { ds4Buf in
                guard let ds2 = ds2Buf.baseAddress, let ds4 = ds4Buf.baseAddress else { return }
                let ds2W = geom.ds2W, ds2H = geom.ds2H, ds4W = geom.ds4W, ds4H = geom.ds4H
                for y4 in 0..<ds4H {
                    let y2a = min(ds2H - 1, y4 * geom.vScale4)
                    let y2b = min(ds2H - 1, y2a + geom.vScale4 - 1)
                    let rowA = ds2.advanced(by: y2a * ds2W), rowB = ds2.advanced(by: y2b * ds2W)
                    let outRow = ds4.advanced(by: y4 * ds4W)
                    for x4 in 0..<ds4W {
                        let x2a = min(ds2W - 1, x4 * 2), x2b = min(ds2W - 1, x2a + 1)
                        outRow[x4] = UInt8((Int(rowA[x2a]) + Int(rowA[x2b]) + Int(rowB[x2a]) + Int(rowB[x2b])) >> 2)
                    }
                }

                let colW = max(3, ds4W / 5)
                for col in 0..<5 {
                    if scratch.curCol4Energies[col].count != ds4H {
                        scratch.curCol4Energies[col] = [Float](repeating: 0, count: ds4H)
                    } else {
                        scratch.curCol4Energies[col][0] = 0
                        if ds4H > 1 { scratch.curCol4Energies[col][ds4H - 1] = 0 }
                    }
                    let xBegin = max(1, col * colW)
                    let xEnd = col == 4 ? (ds4W - 1) : min(ds4W - 1, (col + 1) * colW)
                    guard xEnd > xBegin else { continue }
                    let invW = 1.0 / Float(xEnd - xBegin)
                    scratch.curCol4Energies[col].withUnsafeMutableBufferPointer { outBuf in
                        guard let out = outBuf.baseAddress else { return }
                        for y in 1..<(ds4H - 1) {
                            let row = y * ds4W, prevRow = (y - 1) * ds4W, nextRow = (y + 1) * ds4W
                            var sum = 0
                            for x in xBegin..<xEnd {
                                sum += abs(Int(ds4[row + x + 1]) - Int(ds4[row + x - 1])) + abs(Int(ds4[nextRow + x]) - Int(ds4[prevRow + x]))
                            }
                            out[y] = Float(sum) * invW
                        }
                    }
                }
            }
        }
    }

    @inline(__always)
    nonisolated func rowP85Diff(prevSamples: [UInt8], curSamples: [UInt8], y: Int) -> Int {
        let base = y * Self.fullResCols
        var count = 0, c = 0
        while c < Self.fullResCols {
            scratch.rowSamples[count] = abs(Int(prevSamples[base + c]) - Int(curSamples[base + c]))
            count += 1
            c += 2
        }
        scratch.rowSamples[0..<count].sort()
        return scratch.rowSamples[min(count - 1, Int(Double(count - 1) * 0.85))]
    }

    nonisolated func isSparseRowsStationary(prevSamples: [UInt8], curSamples: [UInt8], height: Int) -> Bool {
        let stepY = max(1, height / min(height, 128))
        var sampleCount = 0, changedRows = 0, y = 0
        while y < height && sampleCount < 128 {
            let p85 = rowP85Diff(prevSamples: prevSamples, curSamples: curSamples, y: y)
            scratch.sparseRowDiffs[sampleCount] = p85
            if p85 > 4 { changedRows += 1 }
            sampleCount += 1
            y += stepY
        }
        guard sampleCount > 0 else { return false }
        scratch.sparseRowDiffs[0..<sampleCount].sort()
        return changedRows < max(3, sampleCount / 35) && scratch.sparseRowDiffs[min(sampleCount - 1, Int(Double(sampleCount) * 0.90))] <= 2
    }

    @inline(__always)
    nonisolated func rowEdgeStaticDiff(prevSamples: [UInt8], curSamples: [UInt8], y: Int) -> Int {
        let base = y * Self.fullResCols
        var count = 0, c = 0
        while c < Self.fullResCols {
            scratch.rowSamples[count] = abs(Int(prevSamples[base + c]) - Int(curSamples[base + c]))
            count += 1
            c += 2
        }
        scratch.rowSamples[0..<count].sort()
        return scratch.rowSamples[max(0, count - 2)]
    }

    nonisolated func detectOpaqueSafeBand(prevSamples: [UInt8], curSamples: [UInt8], height: Int) -> (top: Int, bottom: Int) {
        let maxTrim = Int(Double(height) * 0.25)
        var top = 0
        while top < maxTrim, rowEdgeStaticDiff(prevSamples: prevSamples, curSamples: curSamples, y: top) <= 2 { top += 1 }
        if top < 12 || computeLumaStdDev(samples: curSamples, height: height, yStart: 0, yEnd: top) < 4.5 { top = 0 }
        var bottom = height
        while bottom > height - maxTrim, rowEdgeStaticDiff(prevSamples: prevSamples, curSamples: curSamples, y: bottom - 1) <= 2 { bottom -= 1 }
        if height - bottom < 12 || computeLumaStdDev(samples: curSamples, height: height, yStart: bottom, yEnd: height) < 4.5 { bottom = height }
        return (top, bottom)
    }

    nonisolated func hasSufficientTexture(samples: [UInt8], height: Int, yStart: Int, yEnd: Int) -> Bool {
        if computeLumaStdDev(samples: samples, height: height, yStart: yStart, yEnd: yEnd) >= config.minTextureStdDev {
            return true
        }
        let cs = max(0, yStart), ce = min(height, yEnd)
        guard ce > cs else { return false }
        let stepY = max(1, (ce - cs) / 48), maxCount = 50 * 4
        scratch.ensureFloatCapacity(maxCount)
        let threshold = config.minTextureStdDev * 1.15
        for col in 0..<5 {
            let colOffset = col * 12
            var count = 0, y = cs
            while y < ce && count < maxCount {
                let base = y * Self.fullResCols + colOffset
                scratch.vecA[count] = Float(samples[base])
                scratch.vecA[count + 1] = Float(samples[base + 4])
                scratch.vecA[count + 2] = Float(samples[base + 8])
                count += 3
                y += stepY
            }
            guard count >= 6 else { continue }
            let n = vDSP_Length(count)
            var mean: Float = 0, sumSq: Float = 0
            vDSP_meanv(scratch.vecA, 1, &mean, n)
            var neg = -mean
            vDSP_vsadd(scratch.vecA, 1, &neg, &scratch.centeredA, 1, n)
            vDSP_svesq(scratch.centeredA, 1, &sumSq, n)
            if sqrt(Double(sumSq) / Double(count)) >= threshold { return true }
        }
        return false
    }

    nonisolated func computeLumaStdDev(samples: [UInt8], height: Int, yStart: Int, yEnd: Int) -> Double {
        let cs = max(0, yStart), ce = min(height, yEnd)
        guard ce > cs else { return 0 }
        let stepY = max(1, (ce - cs) / 48), maxCount = 50 * 32
        scratch.ensureFloatCapacity(maxCount)
        var count = 0, y = cs
        while y < ce && count < maxCount {
            let base = y * Self.fullResCols
            var c = 0
            while c < Self.fullResCols && count < maxCount {
                scratch.vecA[count] = Float(samples[base + c])
                count += 1
                c += 2
            }
            y += stepY
        }
        guard count > 0 else { return 0 }
        let n = vDSP_Length(count)
        var mean: Float = 0, sumSq: Float = 0
        vDSP_meanv(scratch.vecA, 1, &mean, n)
        var neg = -mean
        vDSP_vsadd(scratch.vecA, 1, &neg, &scratch.centeredA, 1, n)
        vDSP_svesq(scratch.centeredA, 1, &sumSq, n)
        return sqrt(Double(sumSq) / Double(count))
    }

    // MARK: - Coarse-to-Fine Registration + Pixel Verification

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
        // Refine confirmed translucent edge boundaries using p75 (O(1) from already-sorted rowSamples)
        // so narrow (<50% width) bars/text right at the glass edge don't leak past the median check.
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
