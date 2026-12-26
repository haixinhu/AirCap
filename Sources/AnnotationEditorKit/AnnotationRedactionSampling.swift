import CoreGraphics
import Foundation

internal enum AnnotationRedactionSampling {
    typealias RGBTriplet = (r: Double, g: Double, b: Double)

    @inline(__always)
    static func srgbToLinear(_ c: Double) -> Double {
        let v = max(0.0, c)
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    @inline(__always)
    static func linearToSrgb(_ c: Double) -> Double {
        let v = min(1.0, max(0.0, c))
        return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1.0 / 2.4) - 0.055
    }

    static func convertColor(_ c: RGBTriplet, sourceLinear: Bool, targetHDR: Bool) -> RGBTriplet {
        if targetHDR && !sourceLinear {
            return (srgbToLinear(c.r), srgbToLinear(c.g), srgbToLinear(c.b))
        }
        if !targetHDR && sourceLinear {
            return (linearToSrgb(c.r), linearToSrgb(c.g), linearToSrgb(c.b))
        }
        return c
    }

    @inline(__always)
    static func hash2D(_ seed: UInt64, _ x: Int, _ y: Int) -> Double {
        var z = seed
            ^ (UInt64(bitPattern: Int64(x)) &* 0x9E3779B97F4A7C15)
            ^ (UInt64(bitPattern: Int64(y)) &* 0xBF58476D1CE4E5B9)
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        z = z ^ (z >> 31)
        return (Double(z & 0xFFFF) / 65535.0) * 2.0 - 1.0
    }

    @inline(__always)
    static func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        let u = min(1.0, max(0.0, (x - e0) / (e1 - e0)))
        return u * u * (3.0 - 2.0 * u)
    }

    @inline(__always)
    static func sampleBilinear(
        _ field: [RGBTriplet],
        cols: Int,
        rows: Int,
        u: Double,
        v: Double
    ) -> RGBTriplet {
        let gx = u * Double(cols) - 0.5
        let gy = v * Double(rows) - 0.5
        let x0 = min(cols - 1, max(0, Int(floor(gx))))
        let y0 = min(rows - 1, max(0, Int(floor(gy))))
        let x1 = min(cols - 1, x0 + 1)
        let y1 = min(rows - 1, y0 + 1)
        var fx = min(1.0, max(0.0, gx - Double(x0)))
        var fy = min(1.0, max(0.0, gy - Double(y0)))
        fx = fx * fx * (3.0 - 2.0 * fx)
        fy = fy * fy * (3.0 - 2.0 * fy)
        let c00 = field[y0 * cols + x0]
        let c10 = field[y0 * cols + x1]
        let c01 = field[y1 * cols + x0]
        let c11 = field[y1 * cols + x1]
        let r = (c00.r * (1.0 - fx) + c10.r * fx) * (1.0 - fy) + (c01.r * (1.0 - fx) + c11.r * fx) * fy
        let g = (c00.g * (1.0 - fx) + c10.g * fx) * (1.0 - fy) + (c01.g * (1.0 - fx) + c11.g * fx) * fy
        let b = (c00.b * (1.0 - fx) + c10.b * fx) * (1.0 - fy) + (c01.b * (1.0 - fx) + c11.b * fx) * fy
        return (r, g, b)
    }

    @inline(__always)
    static func sampleNearest(
        _ field: [RGBTriplet],
        cols: Int,
        rows: Int,
        u: Double,
        v: Double
    ) -> RGBTriplet {
        let x = min(cols - 1, max(0, Int(floor(u * Double(cols)))))
        let y = min(rows - 1, max(0, Int(floor(v * Double(rows)))))
        return field[y * cols + x]
    }

    static func separableGaussian(
        _ field: [RGBTriplet],
        cols: Int,
        rows: Int,
        sigma: Double
    ) -> [RGBTriplet] {
        guard sigma > 0.05 else { return field }
        let rad = max(1, Int(ceil(sigma * 2.5)))
        var weights: [Double] = []
        weights.reserveCapacity(rad * 2 + 1)
        var wSum = 0.0
        for k in (-rad)...rad {
            let w = exp(-0.5 * Double(k * k) / (sigma * sigma))
            weights.append(w)
            wSum += w
        }
        let invWSum = 1.0 / wSum
        for i in 0..<weights.count { weights[i] *= invWSum }

        var tmp = field
        for y in 0..<rows {
            let rowBase = y * cols
            for x in 0..<cols {
                var sr = 0.0, sg = 0.0, sb = 0.0
                for k in (-rad)...rad {
                    let sx = min(cols - 1, max(0, x + k))
                    let w = weights[k + rad]
                    let c = field[rowBase + sx]
                    sr += c.r * w; sg += c.g * w; sb += c.b * w
                }
                tmp[rowBase + x] = (sr, sg, sb)
            }
        }
        var out = tmp
        for y in 0..<rows {
            for x in 0..<cols {
                var sr = 0.0, sg = 0.0, sb = 0.0
                for k in (-rad)...rad {
                    let sy = min(rows - 1, max(0, y + k))
                    let w = weights[k + rad]
                    let c = tmp[sy * cols + x]
                    sr += c.r * w; sg += c.g * w; sb += c.b * w
                }
                out[y * cols + x] = (sr, sg, sb)
            }
        }
        return out
    }

    static func computeBlockMedianColors(
        from image: CGImage,
        pixelRect: CGRect,
        cols: Int,
        rows: Int
    ) -> (tiles: [RGBTriplet], isLinear: Bool) {
        let outW = max(1, Int(pixelRect.width.rounded()))
        let outH = max(1, Int(pixelRect.height.rounded()))
        let imgW = image.width
        let imgH = image.height
        let baseX = Int(floor(pixelRect.minX))
        let baseY = Int(floor(pixelRect.minY))
        let fallback: RGBTriplet = (r: 0.16, g: 0.17, b: 0.20)
        var tiles: [RGBTriplet] = []
        tiles.reserveCapacity(cols * rows)

        @inline(__always)
        func histogramMedian(_ hist: [Int], total: Int) -> Double {
            guard total > 0 else { return 0.0 }
            let target = total / 2
            var acc = 0
            for v in 0..<256 {
                acc &+= hist[v]
                if acc > target { return Double(v) / 255.0 }
            }
            return 1.0
        }

        func fillHistogramMedians(
            ptr: UnsafePointer<UInt8>,
            bpr: Int,
            isBGRA: Bool,
            originX: Int,
            originY: Int,
            srcW: Int,
            srcH: Int
        ) {
            var histR = [Int](repeating: 0, count: 256)
            var histG = [Int](repeating: 0, count: 256)
            var histB = [Int](repeating: 0, count: 256)
            for ty in 0..<rows {
                let y0 = max(0, originY + (ty * outH) / rows)
                let y1 = min(srcH, originY + ((ty + 1) * outH) / rows)
                for tx in 0..<cols {
                    let x0 = max(0, originX + (tx * outW) / cols)
                    let x1 = min(srcW, originX + ((tx + 1) * outW) / cols)
                    for i in 0..<256 { histR[i] = 0; histG[i] = 0; histB[i] = 0 }
                    var count = 0
                    if y0 < y1, x0 < x1 {
                        for py in y0..<y1 {
                            let rowOff = py &* bpr
                            for px in x0..<x1 {
                                let off = rowOff &+ px &* 4
                                if isBGRA {
                                    histB[Int(ptr[off])] &+= 1
                                    histG[Int(ptr[off &+ 1])] &+= 1
                                    histR[Int(ptr[off &+ 2])] &+= 1
                                } else {
                                    histR[Int(ptr[off])] &+= 1
                                    histG[Int(ptr[off &+ 1])] &+= 1
                                    histB[Int(ptr[off &+ 2])] &+= 1
                                }
                                count &+= 1
                            }
                        }
                    }
                    if count > 0 {
                        tiles.append((
                            histogramMedian(histR, total: count),
                            histogramMedian(histG, total: count),
                            histogramMedian(histB, total: count)
                        ))
                    } else {
                        tiles.append(fallback)
                    }
                }
            }
        }

        // Fast Path A: 8-bit RGB 32-bpp RGBA/BGRA
        if image.bitsPerComponent == 8,
           image.bitsPerPixel == 32,
           image.colorSpace?.model == .rgb,
           imgW > 0, imgH > 0 {
            let order = image.bitmapInfo.intersection(.byteOrderMask)
            let alpha = image.alphaInfo
            let isBGRA = (order == .byteOrder32Little) && (alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst)
            let isRGBA = (order.isEmpty || order == .byteOrder32Big) && (alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast)
            if (isBGRA || isRGBA),
               let data = image.dataProvider?.data,
               let ptr = CFDataGetBytePtr(data),
               CFDataGetLength(data) >= (imgH - 1) * image.bytesPerRow + imgW * 4 {
                fillHistogramMedians(ptr: ptr, bpr: image.bytesPerRow, isBGRA: isBGRA, originX: baseX, originY: baseY, srcW: imgW, srcH: imgH)
                _ = data
                return (tiles, false)
            }
        }

        // Fast Path B: 16-bit Float16 HDR
        if image.bitsPerComponent == 16,
           image.bitsPerPixel == 64,
           image.bitmapInfo.contains(.floatComponents),
           image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder16Little,
           imgW > 0, imgH > 0 {
            let alpha = image.alphaInfo
            if (alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast),
               let data = image.dataProvider?.data,
               let ptr = CFDataGetBytePtr(data),
               CFDataGetLength(data) >= (imgH - 1) * image.bytesPerRow + imgW * 8 {
                let rawPtr = UnsafeRawPointer(ptr)
                let bpr = image.bytesPerRow
                let isPremul = (alpha == .premultipliedLast)
                let csName = image.colorSpace?.name
                let isLinear = (csName == CGColorSpace.extendedLinearDisplayP3 || csName == CGColorSpace.extendedLinearSRGB)
                @inline(__always)
                func loadChannel(_ base: Int, _ c: Int) -> Double {
                    let bits = rawPtr.loadUnaligned(fromByteOffset: base &+ c &* 2, as: UInt16.self)
                    let v = Double(Float(Float16(bitPattern: bits)))
                    return v.isFinite ? max(0.0, v) : 0.0
                }
                var rs: [Double] = [], gs: [Double] = [], bs: [Double] = []
                for ty in 0..<rows {
                    let y0 = max(0, baseY + (ty * outH) / rows)
                    let y1 = min(imgH, baseY + ((ty + 1) * outH) / rows)
                    for tx in 0..<cols {
                        let x0 = max(0, baseX + (tx * outW) / cols)
                        let x1 = min(imgW, baseX + ((tx + 1) * outW) / cols)
                        rs.removeAll(keepingCapacity: true)
                        gs.removeAll(keepingCapacity: true)
                        bs.removeAll(keepingCapacity: true)
                        if y0 < y1, x0 < x1 {
                            let step = max(1, Int(sqrt(Double(max(1, x1 - x0) * max(1, y1 - y0)) / 256.0).rounded(.up)))
                            var py = y0
                            while py < y1 {
                                let rowOff = py &* bpr
                                var px = x0
                                while px < x1 {
                                    let off = rowOff &+ px &* 8
                                    var r = loadChannel(off, 0), g = loadChannel(off, 1), b = loadChannel(off, 2)
                                    if isPremul {
                                        let a = loadChannel(off, 3)
                                        if a > 0.001, a < 0.999 {
                                            let invA = 1.0 / a
                                            r *= invA; g *= invA; b *= invA
                                        }
                                    }
                                    rs.append(r); gs.append(g); bs.append(b)
                                    px &+= step
                                }
                                py &+= step
                            }
                        }
                        if !rs.isEmpty {
                            rs.sort(); gs.sort(); bs.sort()
                            let mid = rs.count / 2
                            tiles.append((rs[mid], gs[mid], bs[mid]))
                        } else {
                            tiles.append(fallback)
                        }
                    }
                }
                _ = data
                return (tiles, isLinear)
            }
        }

        // Fallback Path C: render crop into an 8-bit sRGB RGBA context
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        if let crop = image.cropping(to: pixelRect),
           let scratch = CGContext(
               data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: outW * 4,
               space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           ),
           let scratchData = scratch.data {
            scratch.draw(crop, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            fillHistogramMedians(
                ptr: scratchData.assumingMemoryBound(to: UInt8.self),
                bpr: scratch.bytesPerRow, isBGRA: false, originX: 0, originY: 0, srcW: outW, srcH: outH
            )
            return (tiles, false)
        }
        return (Array(repeating: fallback, count: cols * rows), false)
    }

    static func computeFlatSurfaceGrid(
        from image: CGImage,
        pixelRect: CGRect,
        scale: Double,
        cols: Int,
        rows: Int
    ) -> (colors: [RGBTriplet], isFlat: [Bool], isLinear: Bool) {
        let outW = max(1, Int(pixelRect.width.rounded()))
        let outH = max(1, Int(pixelRect.height.rounded()))
        let imgW = image.width
        let imgH = image.height
        let baseX = Int(floor(pixelRect.minX))
        let baseY = Int(floor(pixelRect.minY))
        let count = cols * rows
        let flatRadPx = max(2, Int((3.0 * max(1.0, scale)).rounded()))
        let stridePx = max(1, Int(max(1.0, scale).rounded()))
        var offsets: [Int] = []
        var offsetVal = -flatRadPx
        while offsetVal <= flatRadPx {
            offsets.append(offsetVal)
            offsetVal += stridePx
        }
        if offsets.last != flatRadPx { offsets.append(flatRadPx) }

        var colors = [RGBTriplet](repeating: (0.16, 0.17, 0.20), count: count)
        var isFlat = [Bool](repeating: false, count: count)

        func fill8Bit(ptr: UnsafePointer<UInt8>, bpr: Int, isBGRA: Bool, originX: Int, originY: Int, srcW: Int, srcH: Int) {
            let rMinX = max(0, originX), rMaxX = min(srcW - 1, originX + outW - 1)
            let rMinY = max(0, originY), rMaxY = min(srcH - 1, originY + outH - 1)
            guard rMinX <= rMaxX, rMinY <= rMaxY else { return }
            let rIdx = isBGRA ? 2 : 0
            let bIdx = isBGRA ? 0 : 2
            for gy in 0..<rows {
                let cy = min(rMaxY, max(rMinY, originY + Int(((Double(gy) + 0.5) / Double(rows)) * Double(outH))))
                for gx in 0..<cols {
                    let cx = min(rMaxX, max(rMinX, originX + Int(((Double(gx) + 0.5) / Double(cols)) * Double(outW))))
                    let cOff = cy &* bpr &+ cx &* 4
                    let idx = gy * cols + gx
                    colors[idx] = (Double(ptr[cOff &+ rIdx]) / 255.0, Double(ptr[cOff &+ 1]) / 255.0, Double(ptr[cOff &+ bIdx]) / 255.0)
                    var minR = 255, maxR = 0, minG = 255, maxG = 0, minB = 255, maxB = 0
                    for dy in offsets {
                        let rowOff = min(rMaxY, max(rMinY, cy + dy)) &* bpr
                        for dx in offsets {
                            let off = rowOff &+ min(rMaxX, max(rMinX, cx + dx)) &* 4
                            let r = Int(ptr[off &+ rIdx]), g = Int(ptr[off &+ 1]), b = Int(ptr[off &+ bIdx])
                            if r < minR { minR = r }; if r > maxR { maxR = r }
                            if g < minG { minG = g }; if g > maxG { maxG = g }
                            if b < minB { minB = b }; if b > maxB { maxB = b }
                        }
                    }
                    isFlat[idx] = max(maxR - minR, max(maxG - minG, maxB - minB)) <= 6
                }
            }
        }

        if image.bitsPerComponent == 8,
           image.bitsPerPixel == 32,
           image.colorSpace?.model == .rgb,
           imgW > 0, imgH > 0 {
            let order = image.bitmapInfo.intersection(.byteOrderMask)
            let alpha = image.alphaInfo
            let isBGRA = (order == .byteOrder32Little) && (alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst)
            let isRGBA = (order.isEmpty || order == .byteOrder32Big) && (alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast)
            if (isBGRA || isRGBA),
               let data = image.dataProvider?.data,
               let ptr = CFDataGetBytePtr(data),
               CFDataGetLength(data) >= (imgH - 1) * image.bytesPerRow + imgW * 4 {
                fill8Bit(ptr: ptr, bpr: image.bytesPerRow, isBGRA: isBGRA, originX: baseX, originY: baseY, srcW: imgW, srcH: imgH)
                _ = data
                return (colors, isFlat, false)
            }
        }

        if image.bitsPerComponent == 16,
           image.bitsPerPixel == 64,
           image.bitmapInfo.contains(.floatComponents),
           image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder16Little,
           imgW > 0, imgH > 0 {
            let alpha = image.alphaInfo
            if (alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast),
               let data = image.dataProvider?.data,
               let ptr = CFDataGetBytePtr(data),
               CFDataGetLength(data) >= (imgH - 1) * image.bytesPerRow + imgW * 8 {
                let rawPtr = UnsafeRawPointer(ptr)
                let bpr = image.bytesPerRow
                let isPremul = (alpha == .premultipliedLast)
                let csName = image.colorSpace?.name
                let isLinear = (csName == CGColorSpace.extendedLinearDisplayP3 || csName == CGColorSpace.extendedLinearSRGB)
                let rMinX = max(0, baseX), rMaxX = min(imgW - 1, baseX + outW - 1)
                let rMinY = max(0, baseY), rMaxY = min(imgH - 1, baseY + outH - 1)
                @inline(__always)
                func loadRGB(_ py: Int, _ px: Int) -> RGBTriplet {
                    let off = py &* bpr &+ px &* 8
                    @inline(__always)
                    func ch(_ c: Int) -> Double {
                        let bits = rawPtr.loadUnaligned(fromByteOffset: off &+ c &* 2, as: UInt16.self)
                        let v = Double(Float(Float16(bitPattern: bits)))
                        return v.isFinite ? max(0.0, v) : 0.0
                    }
                    var r = ch(0), g = ch(1), b = ch(2)
                    if isPremul {
                        let a = ch(3)
                        if a > 0.001, a < 0.999 {
                            let invA = 1.0 / a
                            r *= invA; g *= invA; b *= invA
                        }
                    }
                    return (r, g, b)
                }
                if rMinX <= rMaxX, rMinY <= rMaxY {
                    for gy in 0..<rows {
                        let cy = min(rMaxY, max(rMinY, baseY + Int(((Double(gy) + 0.5) / Double(rows)) * Double(outH))))
                        for gx in 0..<cols {
                            let cx = min(rMaxX, max(rMinX, baseX + Int(((Double(gx) + 0.5) / Double(cols)) * Double(outW))))
                            let idx = gy * cols + gx
                            let center = loadRGB(cy, cx)
                            colors[idx] = center
                            var minR = center.r, maxR = center.r, minG = center.g, maxG = center.g, minB = center.b, maxB = center.b
                            for dy in offsets {
                                let py = min(rMaxY, max(rMinY, cy + dy))
                                for dx in offsets {
                                    let c = loadRGB(py, min(rMaxX, max(rMinX, cx + dx)))
                                    if c.r < minR { minR = c.r }; if c.r > maxR { maxR = c.r }
                                    if c.g < minG { minG = c.g }; if c.g > maxG { maxG = c.g }
                                    if c.b < minB { minB = c.b }; if c.b > maxB { maxB = c.b }
                                }
                            }
                            let localMax = max(maxR, max(maxG, maxB))
                            let span = max(maxR - minR, max(maxG - minG, maxB - minB))
                            isFlat[idx] = span <= max(0.022, 0.035 * localMax)
                        }
                    }
                }
                _ = data
                return (colors, isFlat, isLinear)
            }
        }

        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        if let crop = image.cropping(to: pixelRect),
           let scratch = CGContext(
               data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: outW * 4,
               space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           ),
           let scratchData = scratch.data {
            scratch.draw(crop, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            fill8Bit(ptr: scratchData.assumingMemoryBound(to: UInt8.self), bpr: scratch.bytesPerRow, isBGRA: false, originX: 0, originY: 0, srcW: outW, srcH: outH)
        }
        return (colors, isFlat, false)
    }
}
