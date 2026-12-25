import AppKit
import CoreFoundationKit
import CoreImage
import Foundation
import ImageProcessingKit

extension AnnotationRenderer {
    static func blurPixelRectAndImage(
        for annotation: Annotation,
        document: AnnotationDocument,
        imageFingerprint: CGImageContentFingerprint? = nil
    ) -> (CGRect, CGImage)? {
        let padding = document.backdrop?.padding ?? 0
        let baseBounds = annotation.bounds.offsetBy(dx: -padding, dy: -padding)
        let scale = document.scale
        let minX = max(0, floor(baseBounds.minX * scale))
        let minY = max(0, floor(baseBounds.minY * scale))
        let maxX = min(Double(document.image.width), ceil(baseBounds.maxX * scale))
        let maxY = min(Double(document.image.height), ceil(baseBounds.maxY * scale))
        let pixelRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard pixelRect.width > 0, pixelRect.height > 0 else { return nil }
        let style = annotation.blurStyle
        let precision = BitmapContextFactory.resolvedPrecision(for: document.image)
        let cacheNonce: UInt64 = style == .syntheticMosaic ? annotation.redactionNonce : 0
        guard let outputImage = SharedRenderResources.cachedBlurImage(
            for: document.image,
            fingerprint: imageFingerprint,
            pixelRect: pixelRect,
            scale: scale,
            blurStyle: style,
            redactionNonce: cacheNonce,
            precision: precision,
            produce: {
                makeZeroLeakRedactionImage(
                    for: document.image,
                    pixelRect: pixelRect,
                    scale: scale,
                    style: style,
                    nonce: annotation.redactionNonce
                )
            }
        ) else { return nil }
        return (pixelRect, outputImage)
    }

    private static func computeBlockMedianColors(
        from image: CGImage,
        pixelRect: CGRect,
        cols: Int,
        rows: Int
    ) -> (tiles: [(r: Double, g: Double, b: Double)], isLinear: Bool) {
        let outW = max(1, Int(pixelRect.width.rounded()))
        let outH = max(1, Int(pixelRect.height.rounded()))
        let imgW = image.width
        let imgH = image.height
        let baseX = Int(floor(pixelRect.minX))
        let baseY = Int(floor(pixelRect.minY))
        let fallback = (r: 0.16, g: 0.17, b: 0.20)
        var tiles: [(r: Double, g: Double, b: Double)] = []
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

        // Fast Path A: 8-bit RGB 32-bpp RGBA/BGRA (single-pass block medians; zero sparse pixel reads)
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

        // Fast Path B: 16-bit Float16 HDR (single-pass subsampled block medians; zero sparse pixel reads)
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
                var rs: [Double] = []
                var gs: [Double] = []
                var bs: [Double] = []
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
                            let cellW = max(1, x1 - x0)
                            let cellH = max(1, y1 - y0)
                            let step = max(1, Int(sqrt(Double(cellW * cellH) / 256.0).rounded(.up)))
                            var py = y0
                            while py < y1 {
                                let rowOff = py &* bpr
                                var px = x0
                                while px < x1 {
                                    let off = rowOff &+ px &* 8
                                    var r = loadChannel(off, 0)
                                    var g = loadChannel(off, 1)
                                    var b = loadChannel(off, 2)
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

        // Fallback Path C: render crop into an 8-bit sRGB RGBA context and run single-pass histogram median.
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        if let crop = image.cropping(to: pixelRect),
           let scratch = CGContext(
               data: nil,
               width: outW,
               height: outH,
               bitsPerComponent: 8,
               bytesPerRow: outW * 4,
               space: srgb,
               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           ),
           let scratchData = scratch.data {
            scratch.draw(crop, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            fillHistogramMedians(
                ptr: scratchData.assumingMemoryBound(to: UInt8.self),
                bpr: scratch.bytesPerRow,
                isBGRA: false,
                originX: 0,
                originY: 0,
                srcW: outW,
                srcH: outH
            )
            return (tiles, false)
        }

        return (Array(repeating: fallback, count: cols * rows), false)
    }

    private static func computeFlatSurfaceGrid(
        from image: CGImage,
        pixelRect: CGRect,
        scale: Double,
        cols: Int,
        rows: Int
    ) -> (colors: [(r: Double, g: Double, b: Double)], isFlat: [Bool], isLinear: Bool) {
        let outW = max(1, Int(pixelRect.width.rounded()))
        let outH = max(1, Int(pixelRect.height.rounded()))
        let imgW = image.width
        let imgH = image.height
        let baseX = Int(floor(pixelRect.minX))
        let baseY = Int(floor(pixelRect.minY))
        let count = cols * rows
        let flatRadPx = max(2, Int((3.0 * max(1.0, scale)).rounded()))
        let offsets = [-flatRadPx, -flatRadPx / 2, 0, flatRadPx / 2, flatRadPx]

        var colors = [(r: Double, g: Double, b: Double)](repeating: (0.16, 0.17, 0.20), count: count)
        var isFlat = [Bool](repeating: false, count: count)

        func fill8Bit(
            ptr: UnsafePointer<UInt8>,
            bpr: Int,
            isBGRA: Bool,
            originX: Int,
            originY: Int,
            srcW: Int,
            srcH: Int
        ) {
            let rMinX = max(0, originX)
            let rMaxX = min(srcW - 1, originX + outW - 1)
            let rMinY = max(0, originY)
            let rMaxY = min(srcH - 1, originY + outH - 1)
            guard rMinX <= rMaxX, rMinY <= rMaxY else { return }
            let rIdx = isBGRA ? 2 : 0
            let bIdx = isBGRA ? 0 : 2
            for gy in 0..<rows {
                let cy = min(rMaxY, max(rMinY, originY + Int(((Double(gy) + 0.5) / Double(rows)) * Double(outH))))
                for gx in 0..<cols {
                    let cx = min(rMaxX, max(rMinX, originX + Int(((Double(gx) + 0.5) / Double(cols)) * Double(outW))))
                    let cOff = cy &* bpr &+ cx &* 4
                    let idx = gy * cols + gx
                    colors[idx] = (
                        Double(ptr[cOff &+ rIdx]) / 255.0,
                        Double(ptr[cOff &+ 1]) / 255.0,
                        Double(ptr[cOff &+ bIdx]) / 255.0
                    )
                    var minR = 255, maxR = 0
                    var minG = 255, maxG = 0
                    var minB = 255, maxB = 0
                    for dy in offsets {
                        let py = min(rMaxY, max(rMinY, cy + dy))
                        let rowOff = py &* bpr
                        for dx in offsets {
                            let px = min(rMaxX, max(rMinX, cx + dx))
                            let off = rowOff &+ px &* 4
                            let r = Int(ptr[off &+ rIdx])
                            let g = Int(ptr[off &+ 1])
                            let b = Int(ptr[off &+ bIdx])
                            if r < minR { minR = r }; if r > maxR { maxR = r }
                            if g < minG { minG = g }; if g > maxG { maxG = g }
                            if b < minB { minB = b }; if b > maxB { maxB = b }
                        }
                    }
                    isFlat[idx] = max(maxR - minR, max(maxG - minG, maxB - minB)) <= 10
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
                fill8Bit(ptr: ptr, bpr: image.bytesPerRow, isBGRA: isBGRA, originX: baseX, originY: baseY, srcW: imgW, srcH: imgH)
                _ = data
                return (colors, isFlat, false)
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
                let rMinX = max(0, baseX)
                let rMaxX = min(imgW - 1, baseX + outW - 1)
                let rMinY = max(0, baseY)
                let rMaxY = min(imgH - 1, baseY + outH - 1)
                @inline(__always)
                func loadRGB(_ py: Int, _ px: Int) -> (r: Double, g: Double, b: Double) {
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
                            var minR = center.r, maxR = center.r
                            var minG = center.g, maxG = center.g
                            var minB = center.b, maxB = center.b
                            for dy in offsets {
                                let py = min(rMaxY, max(rMinY, cy + dy))
                                for dx in offsets {
                                    let px = min(rMaxX, max(rMinX, cx + dx))
                                    let c = loadRGB(py, px)
                                    if c.r < minR { minR = c.r }; if c.r > maxR { maxR = c.r }
                                    if c.g < minG { minG = c.g }; if c.g > maxG { maxG = c.g }
                                    if c.b < minB { minB = c.b }; if c.b > maxB { maxB = c.b }
                                }
                            }
                            let localMax = max(maxR, max(maxG, maxB))
                            let span = max(maxR - minR, max(maxG - minG, maxB - minB))
                            isFlat[idx] = span <= max(0.035, 0.05 * localMax)
                        }
                    }
                }
                _ = data
                return (colors, isFlat, isLinear)
            }
        }

        // Fallback Path C: render crop into an 8-bit sRGB RGBA context
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        if let crop = image.cropping(to: pixelRect),
           let scratch = CGContext(
               data: nil,
               width: outW,
               height: outH,
               bitsPerComponent: 8,
               bytesPerRow: outW * 4,
               space: srgb,
               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           ),
           let scratchData = scratch.data {
            scratch.draw(crop, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            fill8Bit(
                ptr: scratchData.assumingMemoryBound(to: UInt8.self),
                bpr: scratch.bytesPerRow,
                isBGRA: false,
                originX: 0,
                originY: 0,
                srcW: outW,
                srcH: outH
            )
        }
        return (colors, isFlat, false)
    }

    static func makeZeroLeakRedactionImage(
        for image: CGImage,
        pixelRect: CGRect,
        scale: Double,
        style: BlurStyle,
        nonce: UInt64
    ) -> CGImage? {
        let outW = max(1, Int(pixelRect.width.rounded()))
        let outH = max(1, Int(pixelRect.height.rounded()))
        let precision = BitmapContextFactory.resolvedPrecision(for: image)
        let isHDR = (precision == .hdrFloat16)

        @inline(__always)
        func srgbToLinear(_ c: Double) -> Double {
            let v = max(0.0, c)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        @inline(__always)
        func linearToSrgb(_ c: Double) -> Double {
            let v = min(1.0, max(0.0, c))
            return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1.0 / 2.4) - 0.055
        }
        func convertColor(_ c: (r: Double, g: Double, b: Double), sourceLinear: Bool) -> (r: Double, g: Double, b: Double) {
            if isHDR && !sourceLinear {
                return (srgbToLinear(c.r), srgbToLinear(c.g), srgbToLinear(c.b))
            }
            if !isHDR && sourceLinear {
                return (linearToSrgb(c.r), linearToSrgb(c.g), linearToSrgb(c.b))
            }
            return c
        }

        let colorSpace = isHDR ? BitmapContextFactory.extendedLinearDisplayP3 : resolvedOutputColorSpace(for: image)
        guard let ctx = BitmapContextFactory.makeContext(
            width: outW,
            height: outH,
            precision: precision,
            colorSpace: colorSpace,
            alphaInfo: .premultipliedLast
        ), let rawData = ctx.data else { return nil }

        let effectiveScale = max(1.0, scale)

        @inline(__always)
        func hash2D(_ seed: UInt64, _ x: Int, _ y: Int) -> Double {
            var z = seed
                ^ (UInt64(bitPattern: Int64(x)) &* 0x9E3779B97F4A7C15)
                ^ (UInt64(bitPattern: Int64(y)) &* 0xBF58476D1CE4E5B9)
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            z = z ^ (z >> 31)
            return (Double(z & 0xFFFF) / 65535.0) * 2.0 - 1.0
        }

        @inline(__always)
        func sampleBilinear(
            _ field: [(r: Double, g: Double, b: Double)],
            cols: Int,
            rows: Int,
            u: Double,
            v: Double
        ) -> (r: Double, g: Double, b: Double) {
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
        func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
            let u = min(1.0, max(0.0, (x - e0) / (e1 - e0)))
            return u * u * (3.0 - 2.0 * u)
        }

        @inline(__always)
        func sampleNearest(
            _ field: [(r: Double, g: Double, b: Double)],
            cols: Int,
            rows: Int,
            u: Double,
            v: Double
        ) -> (r: Double, g: Double, b: Double) {
            let x = min(cols - 1, max(0, Int(floor(u * Double(cols)))))
            let y = min(rows - 1, max(0, Int(floor(v * Double(rows)))))
            return field[y * cols + x]
        }

        func separableGaussian(
            _ field: [(r: Double, g: Double, b: Double)],
            cols: Int,
            rows: Int,
            sigma: Double
        ) -> [(r: Double, g: Double, b: Double)] {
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

        // Shared text-invariant coarse block-median grid (floor guarantees >= 30pt on non-compact regions
        // and crisp 2x2 quadrants on compact square avatars).
        let logW = Double(outW) / effectiveScale
        let logH = Double(outH) / effectiveScale
        let minDim = min(logW, logH)
        let maxDim = max(logW, logH)
        let isCompactSquare = (minDim >= 32.0 && maxDim / max(1.0, minDim) <= 1.65)
        let safeBasePx = 30.0 * effectiveScale
        var cols = max(1, Int(floor(Double(outW) / safeBasePx)))
        var rows = max(1, Int(floor(Double(outH) / safeBasePx)))
        if isCompactSquare {
            cols = max(2, cols)
            rows = max(2, rows)
        }

        let invOutW = 1.0 / Double(outW)
        let invOutH = 1.0 / Double(outH)

        if style == .syntheticMosaic {
            let sampled = computeBlockMedianColors(
                from: image,
                pixelRect: pixelRect,
                cols: cols,
                rows: rows
            )
            let grid: [(r: Double, g: Double, b: Double)] = sampled.tiles.map {
                convertColor($0, sourceLinear: sampled.isLinear)
            }
            // Uniform even+odd chunky mosaic grid (zero 1x1 collapse on avatars, zero odd-only slivers).
            let targetTilePt = min(32.0, max(12.0, minDim * 0.52))
            let mosaicCols = max(logW >= 24.0 ? 2 : 1, Int((logW / targetTilePt).rounded()))
            let mosaicRows = max(logH >= 24.0 ? 2 : 1, Int((logH / targetTilePt).rounded()))
            let seed = nonce == 0 ? 1 : nonce

            // Pure C-infinity zero-cliff mosaic: smoothstep rail pull/push with zero luminance inversion.
            @inline(__always)
            func shadeMosaicTile(u: Double, v: Double, xi: Int, yi: Int) -> (r: Double, g: Double, b: Double) {
                let bg = sampleNearest(grid, cols: cols, rows: rows, u: u, v: v)
                let h = hash2D(seed, xi, yi)
                let lum = 0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b
                if isHDR {
                    let hiPull = smoothstep(0.55, 1.0, lum)
                    let loPush = smoothstep(0.03, 0.0, lum)
                    let scaleFactor = 1.0 - 0.08 * hiPull + h * (0.068 + 0.015 * hiPull)
                    let neutralLift = (0.014 + h * 0.009) * loPush
                    return (
                        max(0.0, bg.r * scaleFactor + neutralLift),
                        max(0.0, bg.g * scaleFactor + neutralLift),
                        max(0.0, bg.b * scaleFactor + neutralLift)
                    )
                }
                let hiPull = smoothstep(0.72, 1.0, lum)
                let loPush = smoothstep(0.18, 0.0, lum)
                let scaleFactor = 1.0 - 0.10 * hiPull + h * (0.068 + 0.018 * hiPull)
                let neutralLift = (0.055 + h * 0.035) * loPush
                return (
                    max(0.0, bg.r * scaleFactor + neutralLift),
                    max(0.0, bg.g * scaleFactor + neutralLift),
                    max(0.0, bg.b * scaleFactor + neutralLift)
                )
            }

            if isHDR {
                let rowWords = ctx.bytesPerRow / 2
                let outWords = rawData.assumingMemoryBound(to: UInt16.self)
                let alphaBits = Float16(1.0).bitPattern
                for yi in 0..<mosaicRows {
                    let y0 = (yi * outH) / mosaicRows
                    let y1 = ((yi + 1) * outH) / mosaicRows
                    let v = (Double(y0 + y1) * 0.5) * invOutH
                    for xi in 0..<mosaicCols {
                        let x0 = (xi * outW) / mosaicCols
                        let x1 = ((xi + 1) * outW) / mosaicCols
                        let u = (Double(x0 + x1) * 0.5) * invOutW
                        let c = shadeMosaicTile(u: u, v: v, xi: xi, yi: yi)
                        let rBits = Float16(max(0.0, c.r)).bitPattern
                        let gBits = Float16(max(0.0, c.g)).bitPattern
                        let bBits = Float16(max(0.0, c.b)).bitPattern
                        for y in y0..<y1 {
                            let rowOff = y &* rowWords
                            for x in x0..<x1 {
                                let off = rowOff &+ x &* 4
                                outWords[off] = rBits
                                outWords[off &+ 1] = gBits
                                outWords[off &+ 2] = bBits
                                outWords[off &+ 3] = alphaBits
                            }
                        }
                    }
                }
            } else {
                let bpr = ctx.bytesPerRow
                let outBytes = rawData.assumingMemoryBound(to: UInt8.self)
                for yi in 0..<mosaicRows {
                    let y0 = (yi * outH) / mosaicRows
                    let y1 = ((yi + 1) * outH) / mosaicRows
                    let v = (Double(y0 + y1) * 0.5) * invOutH
                    for xi in 0..<mosaicCols {
                        let x0 = (xi * outW) / mosaicCols
                        let x1 = ((xi + 1) * outW) / mosaicCols
                        let u = (Double(x0 + x1) * 0.5) * invOutW
                        let c = shadeMosaicTile(u: u, v: v, xi: xi, yi: yi)
                        let rByte = UInt8(min(255.0, max(0.0, (c.r * 255.0).rounded())))
                        let gByte = UInt8(min(255.0, max(0.0, (c.g * 255.0).rounded())))
                        let bByte = UInt8(min(255.0, max(0.0, (c.b * 255.0).rounded())))
                        for y in y0..<y1 {
                            let rowOff = y &* bpr
                            for x in x0..<x1 {
                                let off = rowOff &+ x &* 4
                                outBytes[off] = rByte
                                outBytes[off &+ 1] = gByte
                                outBytes[off &+ 2] = bByte
                                outBytes[off &+ 3] = 255
                            }
                        }
                    }
                }
            }

            let headroom: Float? = (isHDR && image.contentHeadroom > 1.001) ? image.contentHeadroom : nil
            return BitmapContextFactory.makeCGImage(from: ctx, headroom: headroom)
        }

        // .cleanMatte (无痕抹除, F1): Flat-Surface 4-Cardinal Consensus + crisp 1.5pt anti-alias + subtle micro-grain.
        // Zero cross-boundary neon smear, zero synthetic clouds, zero vertical border sheen.
        let stepPt = max(2.0, max(logW, logH) / 400.0)
        let stepPx = max(2, Int((stepPt * effectiveScale).rounded()))
        let fCols = max(1, Int(ceil(Double(outW) / Double(stepPx))))
        let fRows = max(1, Int(ceil(Double(outH) / Double(stepPx))))
        let cellCount = fCols * fRows

        let flatSample = computeFlatSurfaceGrid(
            from: image,
            pixelRect: pixelRect,
            scale: effectiveScale,
            cols: fCols,
            rows: fRows
        )
        let cellColors: [(r: Double, g: Double, b: Double)] = flatSample.colors.map {
            convertColor($0, sourceLinear: flatSample.isLinear)
        }
        var isFlat = flatSample.isFlat

        @inline(__always)
        func normDistSq(_ a: (r: Double, g: Double, b: Double), _ b: (r: Double, g: Double, b: Double)) -> Double {
            let dr = a.r - b.r, dg = a.g - b.g, db = a.b - b.b
            let d2 = dr * dr + dg * dg + db * db
            if isHDR {
                let lumA = 0.2126 * a.r + 0.7152 * a.g + 0.0722 * a.b
                let lumB = 0.2126 * b.r + 0.7152 * b.g + 0.0722 * b.b
                let denom = max(1.0, max(lumA, lumB))
                return d2 / (denom * denom)
            }
            return d2
        }

        // Connected-component macro-surface filter: keep only 4-connected same-color flat regions
        // covering >= 8% of the redaction box (min 12 cells). Rejects QR code finder squares,
        // giant bold glyph interiors, badges, and logos while preserving real UI backgrounds/bubbles.
        let minCompCells = max(12, Int((Double(cellCount) * 0.08).rounded()))
        var visited = [Bool](repeating: false, count: cellCount)
        var queue: [Int] = []
        var comp: [Int] = []
        queue.reserveCapacity(cellCount)
        comp.reserveCapacity(cellCount)
        var flatCount = 0
        for i in 0..<cellCount where isFlat[i] && !visited[i] {
            queue.removeAll(keepingCapacity: true)
            comp.removeAll(keepingCapacity: true)
            visited[i] = true
            queue.append(i)
            var head = 0
            while head < queue.count {
                let cur = queue[head]
                head += 1
                comp.append(cur)
                let cx = cur % fCols
                let cy = cur / fCols
                let c0 = cellColors[cur]
                if cx > 0 {
                    let nb = cur - 1
                    if isFlat[nb] && !visited[nb] && normDistSq(c0, cellColors[nb]) < 0.006 {
                        visited[nb] = true; queue.append(nb)
                    }
                }
                if cx + 1 < fCols {
                    let nb = cur + 1
                    if isFlat[nb] && !visited[nb] && normDistSq(c0, cellColors[nb]) < 0.006 {
                        visited[nb] = true; queue.append(nb)
                    }
                }
                if cy > 0 {
                    let nb = cur - fCols
                    if isFlat[nb] && !visited[nb] && normDistSq(c0, cellColors[nb]) < 0.006 {
                        visited[nb] = true; queue.append(nb)
                    }
                }
                if cy + 1 < fRows {
                    let nb = cur + fCols
                    if isFlat[nb] && !visited[nb] && normDistSq(c0, cellColors[nb]) < 0.006 {
                        visited[nb] = true; queue.append(nb)
                    }
                }
            }
            if comp.count < minCompCells {
                for idx in comp { isFlat[idx] = false }
            } else {
                flatCount += comp.count
            }
        }

        var cachedFallback: [(r: Double, g: Double, b: Double)]?
        func coarseFallbackField() -> [(r: Double, g: Double, b: Double)] {
            if let existing = cachedFallback { return existing }
            let sampled = computeBlockMedianColors(
                from: image,
                pixelRect: pixelRect,
                cols: cols,
                rows: rows
            )
            let converted = sampled.tiles.map {
                convertColor($0, sourceLinear: sampled.isLinear)
            }
            let smoothed = separableGaussian(converted, cols: cols, rows: rows, sigma: 0.75)
            cachedFallback = smoothed
            return smoothed
        }
        let flatRatio = Double(flatCount) / Double(max(1, cellCount))
        var filled = [(r: Double, g: Double, b: Double)](repeating: (0.0, 0.0, 0.0), count: cellCount)

        if flatRatio >= 0.08 {
            let inf = 1_000_000
            var leftIdx = [Int](repeating: -1, count: cellCount), leftDist = [Int](repeating: inf, count: cellCount)
            var rightIdx = [Int](repeating: -1, count: cellCount), rightDist = [Int](repeating: inf, count: cellCount)
            var upIdx = [Int](repeating: -1, count: cellCount), upDist = [Int](repeating: inf, count: cellCount)
            var downIdx = [Int](repeating: -1, count: cellCount), downDist = [Int](repeating: inf, count: cellCount)

            for y in 0..<fRows {
                let rb = y * fCols
                var last = -1, d = inf
                for x in 0..<fCols {
                    let i = rb + x
                    if isFlat[i] { last = i; d = 0 } else if last >= 0 { d += 1 }
                    leftIdx[i] = last; leftDist[i] = d
                }
                last = -1; d = inf
                for x in stride(from: fCols - 1, through: 0, by: -1) {
                    let i = rb + x
                    if isFlat[i] { last = i; d = 0 } else if last >= 0 { d += 1 }
                    rightIdx[i] = last; rightDist[i] = d
                }
            }
            for x in 0..<fCols {
                var last = -1, d = inf
                for y in 0..<fRows {
                    let i = y * fCols + x
                    if isFlat[i] { last = i; d = 0 } else if last >= 0 { d += 1 }
                    upIdx[i] = last; upDist[i] = d
                }
                last = -1; d = inf
                for y in stride(from: fRows - 1, through: 0, by: -1) {
                    let i = y * fCols + x
                    if isFlat[i] { last = i; d = 0 } else if last >= 0 { d += 1 }
                    downIdx[i] = last; downDist[i] = d
                }
            }

            let photoBlend = smoothstep(0.08, 0.25, flatRatio)
            let invVoteDenom = 1.0 / (2.0 * 0.06 * 0.06)
            for y in 0..<fRows {
                let v = (Double(y) + 0.5) / Double(fRows)
                for x in 0..<fCols {
                    let u = (Double(x) + 0.5) / Double(fCols)
                    let i = y * fCols + x
                    var recon: (r: Double, g: Double, b: Double)
                    var minD: Double
                    var hasRecon = true
                    if isFlat[i] {
                        recon = cellColors[i]
                        minD = 0.0
                    } else if upIdx[i] >= 0, downIdx[i] >= 0, normDistSq(cellColors[upIdx[i]], cellColors[downIdx[i]]) < 0.005 {
                        let uc = cellColors[upIdx[i]], dc = cellColors[downIdx[i]]
                        recon = ((uc.r + dc.r) * 0.5, (uc.g + dc.g) * 0.5, (uc.b + dc.b) * 0.5)
                        minD = Double(min(min(upDist[i], downDist[i]), min(leftDist[i], rightDist[i])))
                    } else if leftIdx[i] >= 0, rightIdx[i] >= 0, normDistSq(cellColors[leftIdx[i]], cellColors[rightIdx[i]]) < 0.005 {
                        let lc = cellColors[leftIdx[i]], rc = cellColors[rightIdx[i]]
                        recon = ((lc.r + rc.r) * 0.5, (lc.g + rc.g) * 0.5, (lc.b + rc.b) * 0.5)
                        minD = Double(min(min(upDist[i], downDist[i]), min(leftDist[i], rightDist[i])))
                    } else {
                        var cands: [(c: (r: Double, g: Double, b: Double), d: Int)] = []
                        cands.reserveCapacity(4)
                        if upIdx[i] >= 0 { cands.append((cellColors[upIdx[i]], upDist[i])) }
                        if downIdx[i] >= 0 { cands.append((cellColors[downIdx[i]], downDist[i])) }
                        if leftIdx[i] >= 0 { cands.append((cellColors[leftIdx[i]], leftDist[i])) }
                        if rightIdx[i] >= 0 { cands.append((cellColors[rightIdx[i]], rightDist[i])) }
                        if !cands.isEmpty {
                            var bestScore = -1.0
                            var bestC = cands[0].c
                            var bestMinDist = cands[0].d
                            for a in 0..<cands.count {
                                var votes = 0.0
                                for b in 0..<cands.count where a != b {
                                    votes += exp(-normDistSq(cands[a].c, cands[b].c) * invVoteDenom)
                                }
                                let score = votes + 0.05 / (1.0 + Double(cands[a].d))
                                if score > bestScore {
                                    bestScore = score
                                    bestC = cands[a].c
                                }
                                if cands[a].d < bestMinDist { bestMinDist = cands[a].d }
                            }
                            recon = bestC
                            minD = Double(bestMinDist)
                        } else {
                            recon = (0.0, 0.0, 0.0)
                            minD = 999.0
                            hasRecon = false
                        }
                    }
                    let localConf = hasRecon ? photoBlend * (1.0 - smoothstep(14.0, 26.0, minD)) : 0.0
                    if localConf >= 0.9999 {
                        filled[i] = recon
                    } else {
                        let fbC = sampleBilinear(coarseFallbackField(), cols: cols, rows: rows, u: u, v: v)
                        filled[i] = (
                            recon.r * localConf + fbC.r * (1.0 - localConf),
                            recon.g * localConf + fbC.g * (1.0 - localConf),
                            recon.b * localConf + fbC.b * (1.0 - localConf)
                        )
                    }
                }
            }
        } else {
            let coarseFallback = coarseFallbackField()
            for y in 0..<fRows {
                let v = (Double(y) + 0.5) / Double(fRows)
                for x in 0..<fCols {
                    let u = (Double(x) + 0.5) / Double(fCols)
                    filled[y * fCols + x] = sampleBilinear(coarseFallback, cols: cols, rows: rows, u: u, v: v)
                }
            }
        }

        let smooth = separableGaussian(filled, cols: fCols, rows: fRows, sigma: 1.5 / stepPt)

        let grainStep = max(1, Int(effectiveScale.rounded()))
        let grainSeed: UInt64 = 0xA5A5_1F1F_7E3D_9C2B
        let grainAmp = 0.004

        if isHDR {
            let rowWords = ctx.bytesPerRow / 2
            let outWords = rawData.assumingMemoryBound(to: UInt16.self)
            let alphaBits = Float16(1.0).bitPattern
            for y in 0..<outH {
                let rowOff = y &* rowWords
                let gy = y / grainStep
                let v = (Double(y) + 0.5) * invOutH
                for x in 0..<outW {
                    let u = (Double(x) + 0.5) * invOutW
                    let bg = sampleBilinear(smooth, cols: fCols, rows: fRows, u: u, v: v)
                    let cLum = 0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b
                    let scaleNorm = max(1.0, cLum)
                    let lift = hash2D(grainSeed, x / grainStep, gy) * grainAmp * scaleNorm
                    let off = rowOff &+ x &* 4
                    outWords[off] = Float16(max(0.0, bg.r + lift)).bitPattern
                    outWords[off &+ 1] = Float16(max(0.0, bg.g + lift)).bitPattern
                    outWords[off &+ 2] = Float16(max(0.0, bg.b + lift)).bitPattern
                    outWords[off &+ 3] = alphaBits
                }
            }
        } else {
            let bpr = ctx.bytesPerRow
            let outBytes = rawData.assumingMemoryBound(to: UInt8.self)
            for y in 0..<outH {
                let rowOff = y &* bpr
                let gy = y / grainStep
                let v = (Double(y) + 0.5) * invOutH
                for x in 0..<outW {
                    let u = (Double(x) + 0.5) * invOutW
                    let bg = sampleBilinear(smooth, cols: fCols, rows: fRows, u: u, v: v)
                    let lift = hash2D(grainSeed, x / grainStep, gy) * grainAmp
                    let off = rowOff &+ x &* 4
                    outBytes[off] = UInt8(min(255.0, max(0.0, ((bg.r + lift) * 255.0).rounded())))
                    outBytes[off &+ 1] = UInt8(min(255.0, max(0.0, ((bg.g + lift) * 255.0).rounded())))
                    outBytes[off &+ 2] = UInt8(min(255.0, max(0.0, ((bg.b + lift) * 255.0).rounded())))
                    outBytes[off &+ 3] = 255
                }
            }
        }

        let headroom: Float? = (isHDR && image.contentHeadroom > 1.001) ? image.contentHeadroom : nil
        return BitmapContextFactory.makeCGImage(from: ctx, headroom: headroom)
    }

    static func drawBlur(
        _ annotation: Annotation,
        document: AnnotationDocument,
        imageFingerprint: CGImageContentFingerprint? = nil,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let padding = document.backdrop?.padding ?? 0
        let scale = document.scale
        guard let (pixelRect, outputImage) = blurPixelRectAndImage(for: annotation, document: document, imageFingerprint: imageFingerprint) else { return }
        let drawRect = CGRect(x: pixelRect.minX / scale + padding, y: pixelRect.minY / scale + padding, width: pixelRect.width / scale, height: pixelRect.height / scale)
        drawCGImage(outputImage, in: appRect(drawRect, canvasRect: canvasRect, zoom: zoom), cg: cg)
    }

    public struct MagnifierSamplingMetrics: Sendable, Equatable {
        public let sourcePixelRect: CGRect
        public let effectiveRetinaRatio: Double
        public let usesMetalLanczosUpscale: Bool

        public init(sourcePixelRect: CGRect, effectiveRetinaRatio: Double, usesMetalLanczosUpscale: Bool) {
            self.sourcePixelRect = sourcePixelRect
            self.effectiveRetinaRatio = effectiveRetinaRatio
            self.usesMetalLanczosUpscale = usesMetalLanczosUpscale
        }
    }

    public static func magnifierSamplingMetrics(
        for annotation: Annotation,
        document: AnnotationDocument,
        zoom: Double
    ) -> MagnifierSamplingMetrics {
        let padding = document.backdrop?.padding ?? 0
        let baseCenter = CGPoint(x: annotation.bounds.midX - padding, y: annotation.bounds.midY - padding)
        let m = max(1.5, min(4.0, annotation.magnification))
        let halfSrcW = (annotation.bounds.width / m) / 2.0
        let halfSrcH = (annotation.bounds.height / m) / 2.0
        let srcDocRect = CGRect(x: baseCenter.x - halfSrcW, y: baseCenter.y - halfSrcH, width: halfSrcW * 2.0, height: halfSrcH * 2.0)

        let scale = max(1.0, document.scale)
        let imgW = Double(document.image.width), imgH = Double(document.image.height)
        let cropMinX = max(0, Int(floor(srcDocRect.minX * scale)))
        let cropMinY = max(0, Int(floor(srcDocRect.minY * scale)))
        let cropMaxX = min(Int(imgW), Int(ceil(srcDocRect.maxX * scale)))
        let cropMaxY = min(Int(imgH), Int(ceil(srcDocRect.maxY * scale)))
        let sourcePixelRect = CGRect(x: cropMinX, y: cropMinY, width: max(0, cropMaxX - cropMinX), height: max(0, cropMaxY - cropMinY))
        let effectiveRetinaRatio = (zoom * m) / scale
        return MagnifierSamplingMetrics(
            sourcePixelRect: sourcePixelRect,
            effectiveRetinaRatio: effectiveRetinaRatio,
            usesMetalLanczosUpscale: effectiveRetinaRatio > 1.01
        )
    }

    static func drawMagnifier(
        _ annotation: Annotation,
        document: AnnotationDocument,
        activeBlurs: [Annotation],
        imageFingerprint: CGImageContentFingerprint?,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
        guard rect.width >= 8, rect.height >= 8 else { return }
        let padding = document.backdrop?.padding ?? 0
        let baseCenter = CGPoint(x: annotation.bounds.midX - padding, y: annotation.bounds.midY - padding)
        let m = max(1.5, min(4.0, annotation.magnification))
        let metrics = magnifierSamplingMetrics(for: annotation, document: document, zoom: zoom)
        let cropPixelRect = metrics.sourcePixelRect
        let scale = max(1.0, document.scale)

        let cr = min(14.0 * zoom, min(rect.width, rect.height) * 0.25)
        let lensPath: CGPath = annotation.effectShape == .oval
            ? CGPath(ellipseIn: rect, transform: nil)
            : CGPath(roundedRect: rect, cornerWidth: cr, cornerHeight: cr, transform: nil)

        let shadowInset = max(0.75, 0.75 * zoom)
        let shadowRect = rect.insetBy(dx: shadowInset, dy: shadowInset)
        let shadowRadius = max(0, cr - shadowInset)
        let shadowPath: CGPath = annotation.effectShape == .oval
            ? CGPath(ellipseIn: shadowRect, transform: nil)
            : CGPath(roundedRect: shadowRect, cornerWidth: shadowRadius, cornerHeight: shadowRadius, transform: nil)

        withShadow(cg: cg, blur: max(6, 16.0 * zoom), offsetY: -4.0 * zoom, opacity: 0.20) {
            cg.addPath(shadowPath)
            cg.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            cg.fillPath()
        }
        withShadow(cg: cg, blur: max(2, 3.5 * zoom), offsetY: -1.0 * zoom, opacity: 0.24) {
            cg.addPath(shadowPath)
            cg.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            cg.fillPath()
        }

        cg.saveGState()
        cg.addPath(lensPath)
        cg.clip()

        let magWidth = document.baseCanvasSize.width * zoom * m
        let magHeight = document.baseCanvasSize.height * zoom * m
        let imgX = rect.midX - baseCenter.x * zoom * m
        let imgY = rect.midY - (document.baseCanvasSize.height - baseCenter.y) * zoom * m
        let magRect = CGRect(x: imgX, y: imgY, width: magWidth, height: magHeight)
        if !magRect.contains(rect) {
            cg.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 0.15))
            cg.fill(rect)
        }

        if cropPixelRect.width >= 1, cropPixelRect.height >= 1,
           let localCrop = document.image.cropping(to: cropPixelRect) {
            let precision = BitmapContextFactory.resolvedPrecision(for: document.image)
            // Composite only intersecting blur stickers into this small local patch (O(lensArea), zero full-image allocation)
            var patchImage: CGImage = localCrop
            let intersectingBlurs = activeBlurs.compactMap { blur -> (CGRect, CGImage)? in
                guard let result = blurPixelRectAndImage(for: blur, document: document, imageFingerprint: imageFingerprint),
                      result.0.intersects(cropPixelRect) else { return nil }
                return result
            }
            if !intersectingBlurs.isEmpty {
                let cs = precision == .hdrFloat16
                    ? BitmapContextFactory.extendedLinearDisplayP3
                    : resolvedOutputColorSpace(for: document.image)
                let pw = Int(cropPixelRect.width)
                let ph = Int(cropPixelRect.height)
                if let ctx = BitmapContextFactory.makeContext(width: pw, height: ph, precision: precision, colorSpace: cs) {
                    ctx.interpolationQuality = .high
                    ctx.draw(localCrop, in: CGRect(x: 0, y: 0, width: pw, height: ph))
                    for (blurPxRect, blurImg) in intersectingBlurs {
                        let relX = blurPxRect.minX - cropPixelRect.minX
                        let relYTop = blurPxRect.minY - cropPixelRect.minY
                        let flippedY = Double(ph) - (relYTop + blurPxRect.height)
                        ctx.draw(blurImg, in: CGRect(x: relX, y: flippedY, width: blurPxRect.width, height: blurPxRect.height))
                    }
                    let hr: Float? = (precision == .hdrFloat16 && document.image.contentHeadroom > 1.001) ? document.image.contentHeadroom : nil
                    if let sanitized = BitmapContextFactory.makeCGImage(from: ctx, headroom: hr) { patchImage = sanitized }
                }
            }

            if metrics.usesMetalLanczosUpscale, cropPixelRect.width >= 2, cropPixelRect.height >= 2 {
                let lanczosScale = min(4.0, max(1.05, metrics.effectiveRetinaRatio))
                if let lanczos = CIFilter(name: "CILanczosScaleTransform") {
                    lanczos.setValue(CIImage(cgImage: patchImage), forKey: kCIInputImageKey)
                    lanczos.setValue(lanczosScale, forKey: kCIInputScaleKey)
                    lanczos.setValue(1.0, forKey: kCIInputAspectRatioKey)
                    if var upscaled = lanczos.outputImage {
                        if let sharpen = CIFilter(name: "CISharpenLuminance") {
                            sharpen.setValue(upscaled.clampedToExtent(), forKey: kCIInputImageKey)
                            sharpen.setValue(0.25, forKey: kCIInputSharpnessKey)
                            sharpen.setValue(1.0, forKey: kCIInputRadiusKey)
                            if let crisp = sharpen.outputImage?.cropped(to: upscaled.extent) {
                                upscaled = crisp
                            }
                        }
                        if let cgUpscaled = SharedRenderResources.createCGImage(upscaled, from: upscaled.extent, precision: precision) {
                            patchImage = cgUpscaled
                        }
                    }
                }
            }

            let drawLeft = rect.midX + (cropPixelRect.minX / scale - baseCenter.x) * zoom * m
            let drawBottom = rect.midY + (baseCenter.y - cropPixelRect.maxY / scale) * zoom * m
            let drawRect = CGRect(x: drawLeft, y: drawBottom, width: (cropPixelRect.width / scale) * zoom * m, height: (cropPixelRect.height / scale) * zoom * m)
            drawCGImage(patchImage, in: drawRect, cg: cg)
        }

        let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let glossColors: [CGColor] = [
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.20),
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.04),
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0),
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0),
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07)
        ]
        if let gloss = CGGradient(colorsSpace: srgbSpace, colors: glossColors as CFArray, locations: [0.0, 0.28, 0.44, 0.88, 1.0]) {
            let radians = -55.0 * .pi / 180.0
            let dx = cos(radians) * rect.width * 0.5
            let dy = sin(radians) * rect.height * 0.5
            let center = CGPoint(x: rect.midX, y: rect.midY)
            cg.drawLinearGradient(
                gloss,
                start: CGPoint(x: center.x - dx, y: center.y - dy),
                end: CGPoint(x: center.x + dx, y: center.y + dy),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        cg.addPath(lensPath)
        cg.setStrokeColor(CGColor(srgbRed: 0.85, green: 0.85, blue: 0.85, alpha: 0.24))
        cg.setLineWidth(max(1.0, 1.25 * zoom))
        cg.strokePath()
        cg.restoreGState()

        cg.saveGState()
        cg.addPath(lensPath)
        cg.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.20))
        cg.setLineWidth(max(0.5, 0.65 * zoom))
        cg.strokePath()
        cg.restoreGState()
    }

}
