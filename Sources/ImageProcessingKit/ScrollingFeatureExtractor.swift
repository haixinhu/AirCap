import Accelerate
import CoreFoundationKit
import CoreGraphics
import Foundation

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
}
