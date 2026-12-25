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
        let clampedIntensity = min(2.5, max(0.25, annotation.blurIntensity))
        let style = annotation.blurStyle
        let precision = BitmapContextFactory.resolvedPrecision(for: document.image)
        let cacheNonce: UInt64 = annotation.redactionNonce
        guard let outputImage = SharedRenderResources.cachedBlurImage(
            for: document.image,
            fingerprint: imageFingerprint,
            pixelRect: pixelRect,
            scale: scale,
            intensity: clampedIntensity,
            blurStyle: style,
            redactionNonce: cacheNonce,
            precision: precision,
            produce: {
                makeZeroLeakRedactionImage(
                    for: document.image,
                    pixelRect: pixelRect,
                    scale: scale,
                    intensity: clampedIntensity,
                    style: style,
                    nonce: annotation.redactionNonce
                )
            }
        ) else { return nil }
        return (pixelRect, outputImage)
    }

    private struct BlockMedianResult {
        let tiles: [(r: Double, g: Double, b: Double)]
        let isMultiColorPhoto: Bool
        let isLinear: Bool
    }

    private static func computeBlockMedianColors(
        from image: CGImage,
        pixelRect: CGRect,
        cols: Int,
        rows: Int
    ) -> BlockMedianResult {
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

        func detectMultiColorPhoto(isLinear: Bool) -> Bool {
            guard tiles.count >= 2 else { return false }
            var maxBlockSpread = 0.0
            var maxTileLuma = 1.0
            if isLinear {
                for tile in tiles {
                    let tl = 0.2126 * tile.r + 0.7152 * tile.g + 0.0722 * tile.b
                    if tl > maxTileLuma { maxTileLuma = tl }
                }
            }
            for i in 0..<tiles.count {
                for j in (i + 1)..<tiles.count {
                    let d = max(
                        abs(tiles[i].r - tiles[j].r),
                        max(abs(tiles[i].g - tiles[j].g), abs(tiles[i].b - tiles[j].b))
                    )
                    if d > maxBlockSpread { maxBlockSpread = d }
                }
            }
            return (maxBlockSpread / maxTileLuma) >= 0.22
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
                return BlockMedianResult(tiles: tiles, isMultiColorPhoto: detectMultiColorPhoto(isLinear: false), isLinear: false)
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
                return BlockMedianResult(tiles: tiles, isMultiColorPhoto: detectMultiColorPhoto(isLinear: isLinear), isLinear: isLinear)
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
            return BlockMedianResult(tiles: tiles, isMultiColorPhoto: detectMultiColorPhoto(isLinear: false), isLinear: false)
        }

        return BlockMedianResult(tiles: Array(repeating: fallback, count: cols * rows), isMultiColorPhoto: false, isLinear: false)
    }

    static func makeZeroLeakRedactionImage(
        for image: CGImage,
        pixelRect: CGRect,
        scale: Double,
        intensity: Double,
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

        let clampedIntensity = min(2.5, max(0.25, intensity))
        let t = min(1.0, max(0.0, (clampedIntensity - 0.25) / 1.95))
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
        func smoothNoise(_ seed: UInt64, _ x: Double, _ y: Double) -> Double {
            let ix = Int(floor(x))
            let iy = Int(floor(y))
            var fx = x - Double(ix)
            var fy = y - Double(iy)
            fx = fx * fx * (3.0 - 2.0 * fx)
            fy = fy * fy * (3.0 - 2.0 * fy)
            let n00 = hash2D(seed, ix, iy)
            let n10 = hash2D(seed, ix + 1, iy)
            let n01 = hash2D(seed, ix, iy + 1)
            let n11 = hash2D(seed, ix + 1, iy + 1)
            return (n00 * (1.0 - fx) + n10 * fx) * (1.0 - fy) + (n01 * (1.0 - fx) + n11 * fx) * fy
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

        // Pure bg-derived contrast tone: reads ZERO sparse secret pixels (0.000 bits from text ink/color/existence).
        @inline(__always)
        func derivedContrastTone(for bg: (r: Double, g: Double, b: Double)) -> (r: Double, g: Double, b: Double) {
            let lum = 0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b
            let chroma = max(bg.r, max(bg.g, bg.b)) - min(bg.r, min(bg.g, bg.b))
            if isHDR {
                let scaleNorm = max(1.0, lum)
                let achromatic = max(0.0, min(1.0, 1.0 - (chroma / scaleNorm) / 0.24))
                if lum < 0.04 && achromatic > 0.3 {
                    let lift = 0.10 * achromatic
                    return (bg.r + lift, bg.g + lift, bg.b + lift)
                } else if lum > 0.30 && achromatic > 0.3 {
                    return (bg.r * 0.52, bg.g * 0.52, bg.b * 0.52)
                } else {
                    return (bg.r * 0.62, bg.g * 0.62, bg.b * 0.62)
                }
            }
            let achromatic = max(0.0, min(1.0, 1.0 - chroma / 0.24))
            if lum < 0.22 && achromatic > 0.3 {
                let lift = 0.36 * achromatic
                return (min(1.0, bg.r + lift), min(1.0, bg.g + lift), min(1.0, bg.b + lift))
            } else if lum > 0.58 && achromatic > 0.3 {
                return (bg.r * 0.56, bg.g * 0.56, bg.b * 0.56)
            } else {
                return (bg.r * 0.64, bg.g * 0.64, bg.b * 0.64)
            }
        }

        // Shared text-invariant coarse block-median grid (floor guarantees >= safeBasePx on non-compact regions
        // and crisp 2x2 quadrants on compact square avatars).
        let displayTilePx: Int = style == .syntheticMosaic
            ? max(8, Int(((8.0 + 28.0 * t) * effectiveScale).rounded()))
            : 0
        let safeBasePx = style == .syntheticMosaic
            ? max(30.0 * effectiveScale, Double(displayTilePx))
            : 30.0 * effectiveScale
        let logW = Double(outW) / effectiveScale
        let logH = Double(outH) / effectiveScale
        let minDim = min(logW, logH)
        let maxDim = max(logW, logH)
        let isCompactSquare = (minDim >= 32.0 && maxDim / max(1.0, minDim) <= 1.65)
        var cols = max(1, Int(floor(Double(outW) / safeBasePx)))
        var rows = max(1, Int(floor(Double(outH) / safeBasePx)))
        if isCompactSquare {
            cols = max(2, cols)
            rows = max(2, rows)
        }

        let sampled = computeBlockMedianColors(
            from: image,
            pixelRect: pixelRect,
            cols: cols,
            rows: rows
        )
        let grid: [(r: Double, g: Double, b: Double)] = sampled.tiles.map {
            convertColor($0, sourceLinear: sampled.isLinear)
        }
        let invOutW = 1.0 / Double(outW)
        let invOutH = 1.0 / Double(outH)

        if style == .syntheticMosaic {
            func buildCenteredEdges(length: Int, step: Int) -> [Int] {
                guard length > step else { return [0, length] }
                let minSliver = max(4, step / 3)
                let half = Double(length) * 0.5
                var interior: [Int] = []
                var k = 0
                while true {
                    let delta = (Double(k) + 0.5) * Double(step)
                    let left = Int((half - delta).rounded())
                    let right = Int((half + delta).rounded())
                    if left < minSliver && right > length - minSliver { break }
                    if left >= minSliver { interior.append(left) }
                    if right <= length - minSliver { interior.append(right) }
                    k += 1
                }
                interior.sort()
                var edges = [0]
                for e in interior where e > (edges.last ?? 0) && e < length {
                    edges.append(e)
                }
                edges.append(length)
                return edges
            }

            let xEdges = buildCenteredEdges(length: outW, step: displayTilePx)
            let yEdges = buildCenteredEdges(length: outH, step: displayTilePx)
            let seed = nonce == 0 ? 1 : nonce

            @inline(__always)
            func shadeMosaicTile(u: Double, v: Double, xi: Int, yi: Int) -> (r: Double, g: Double, b: Double) {
                let bg = sampled.isMultiColorPhoto
                    ? sampleNearest(grid, cols: cols, rows: rows, u: u, v: v)
                    : sampleBilinear(grid, cols: cols, rows: rows, u: u, v: v)
                let h = hash2D(seed, xi, yi)
                if sampled.isMultiColorPhoto {
                    let bLum = isHDR
                        ? (0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b)
                        : PixelColorSampler.relativeLuminance(red: bg.r, green: bg.g, blue: bg.b)
                    if !isHDR {
                        if bLum < 0.06 {
                            let delta = h * 0.042
                            return (
                                max(0.0, bg.r * 0.90 + 0.06 + delta),
                                max(0.0, bg.g * 0.90 + 0.06 + delta),
                                max(0.0, bg.b * 0.90 + 0.06 + delta)
                            )
                        } else {
                            let factor = 0.96 * (1.0 + h * 0.06)
                            return (bg.r * factor, bg.g * factor, bg.b * factor)
                        }
                    } else {
                        if bLum < 0.015 {
                            let delta = h * 0.010
                            return (
                                max(0.0, bg.r * 0.90 + 0.015 + delta),
                                max(0.0, bg.g * 0.90 + 0.015 + delta),
                                max(0.0, bg.b * 0.90 + 0.015 + delta)
                            )
                        } else {
                            let factor = 0.95 * (1.0 + h * 0.06)
                            return (max(0.0, bg.r * factor), max(0.0, bg.g * factor), max(0.0, bg.b * factor))
                        }
                    }
                }
                let ink = derivedContrastTone(for: bg)
                let mix = 0.28 + 0.18 * h
                return (
                    max(0.0, bg.r * (1.0 - mix) + ink.r * mix),
                    max(0.0, bg.g * (1.0 - mix) + ink.g * mix),
                    max(0.0, bg.b * (1.0 - mix) + ink.b * mix)
                )
            }

            if isHDR {
                let rowWords = ctx.bytesPerRow / 2
                let outWords = rawData.assumingMemoryBound(to: UInt16.self)
                let alphaBits = Float16(1.0).bitPattern
                for yi in 0..<(yEdges.count - 1) {
                    let y0 = yEdges[yi], y1 = yEdges[yi + 1]
                    let v = (Double(y0 + y1) * 0.5) * invOutH
                    for xi in 0..<(xEdges.count - 1) {
                        let x0 = xEdges[xi], x1 = xEdges[xi + 1]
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
                for yi in 0..<(yEdges.count - 1) {
                    let y0 = yEdges[yi], y1 = yEdges[yi + 1]
                    let v = (Double(y0 + y1) * 0.5) * invOutH
                    for xi in 0..<(xEdges.count - 1) {
                        let x0 = xEdges[xi], x1 = xEdges[xi + 1]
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

        // .cleanMatte (磨砂模糊): separable Gaussian-smoothed coarse median field + pure bg-derived optical frosted clouds.
        let sigma = 0.25 + 2.60 * pow(t, 1.8)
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

        var tmp = grid
        for y in 0..<rows {
            let rowBase = y * cols
            for x in 0..<cols {
                var sr = 0.0, sg = 0.0, sb = 0.0
                for k in (-rad)...rad {
                    let sx = min(cols - 1, max(0, x + k))
                    let w = weights[k + rad]
                    let c = grid[rowBase + sx]
                    sr += c.r * w; sg += c.g * w; sb += c.b * w
                }
                tmp[rowBase + x] = (sr, sg, sb)
            }
        }
        var smooth = tmp
        for y in 0..<rows {
            for x in 0..<cols {
                var sr = 0.0, sg = 0.0, sb = 0.0
                for k in (-rad)...rad {
                    let sy = min(rows - 1, max(0, y + k))
                    let w = weights[k + rad]
                    let c = tmp[sy * cols + x]
                    sr += c.r * w; sg += c.g * w; sb += c.b * w
                }
                smooth[y * cols + x] = (sr, sg, sb)
            }
        }

        let cloudScalePt = 6.0 + 28.0 * t
        let cloudFreq = 1.0 / (cloudScalePt * effectiveScale)
        let cloudAmp = max(0.08, 0.62 * pow(1.0 - t, 1.35))
        let veilBase = 0.08 + 0.16 * t
        let grainStep = max(1, Int(effectiveScale.rounded()))
        let grainSeed: UInt64 = 0xA5A5_1F1F_7E3D_9C2B
        let grainAmp = 0.010 * t
        let seed: UInt64 = (nonce == 0) ? 0x2468_ACE1_1357_9BDF : nonce
        let seed2 = seed ^ 0x517CC1B727220A95

        if isHDR {
            let rowWords = ctx.bytesPerRow / 2
            let outWords = rawData.assumingMemoryBound(to: UInt16.self)
            let alphaBits = Float16(1.0).bitPattern
            for y in 0..<outH {
                let rowOff = y &* rowWords
                let gy = y / grainStep
                let v = (Double(y) + 0.5) * invOutH
                let bandY = 0.65 + 0.35 * sin(min(1.0, max(0.0, v)) * .pi)
                let pyCloud = Double(y) * cloudFreq * 1.45
                for x in 0..<outW {
                    let u = (Double(x) + 0.5) * invOutW
                    let bg = sampleBilinear(smooth, cols: cols, rows: rows, u: u, v: v)
                    let cLum = 0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b
                    let scaleNorm = max(1.0, cLum)
                    let sheen = (0.5 - v) * max(0.008, cLum * 0.018)
                    let grain = grainAmp > 0 ? hash2D(grainSeed, x / grainStep, gy) * grainAmp : 0.0
                    var r = bg.r, g = bg.g, b = bg.b

                    if !sampled.isMultiColorPhoto {
                        let ink = derivedContrastTone(for: bg)
                        let bandX = 0.80 + 0.20 * sin(min(1.0, max(0.0, u)) * .pi)
                        let pxCloud = Double(x) * cloudFreq
                        let n = 0.72 * smoothNoise(seed, pxCloud, pyCloud)
                            + 0.28 * smoothNoise(seed2, pxCloud * 2.1 + 13.7, pyCloud * 2.1 - 7.3)
                        let alpha = max(0.0, min(0.60, (veilBase + (0.45 + 0.55 * n) * cloudAmp * 0.65) * bandY * bandX))
                        r = r * (1.0 - alpha) + ink.r * alpha
                        g = g * (1.0 - alpha) + ink.g * alpha
                        b = b * (1.0 - alpha) + ink.b * alpha
                    }

                    let lift = sheen + grain * scaleNorm
                    let off = rowOff &+ x &* 4
                    outWords[off] = Float16(max(0.0, r + lift)).bitPattern
                    outWords[off &+ 1] = Float16(max(0.0, g + lift)).bitPattern
                    outWords[off &+ 2] = Float16(max(0.0, b + lift)).bitPattern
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
                let bandY = 0.65 + 0.35 * sin(min(1.0, max(0.0, v)) * .pi)
                let sheen = (0.5 - v) * 0.014
                let pyCloud = Double(y) * cloudFreq * 1.45
                for x in 0..<outW {
                    let u = (Double(x) + 0.5) * invOutW
                    let bg = sampleBilinear(smooth, cols: cols, rows: rows, u: u, v: v)
                    let grain = grainAmp > 0 ? hash2D(grainSeed, x / grainStep, gy) * grainAmp : 0.0
                    var r = bg.r, g = bg.g, b = bg.b

                    if !sampled.isMultiColorPhoto {
                        let ink = derivedContrastTone(for: bg)
                        let bandX = 0.80 + 0.20 * sin(min(1.0, max(0.0, u)) * .pi)
                        let pxCloud = Double(x) * cloudFreq
                        let n = 0.72 * smoothNoise(seed, pxCloud, pyCloud)
                            + 0.28 * smoothNoise(seed2, pxCloud * 2.1 + 13.7, pyCloud * 2.1 - 7.3)
                        let alpha = max(0.0, min(0.60, (veilBase + (0.45 + 0.55 * n) * cloudAmp * 0.65) * bandY * bandX))
                        r = r * (1.0 - alpha) + ink.r * alpha
                        g = g * (1.0 - alpha) + ink.g * alpha
                        b = b * (1.0 - alpha) + ink.b * alpha
                    }

                    let lift = sheen + grain
                    let off = rowOff &+ x &* 4
                    outBytes[off] = UInt8(min(255.0, max(0.0, ((r + lift) * 255.0).rounded())))
                    outBytes[off &+ 1] = UInt8(min(255.0, max(0.0, ((g + lift) * 255.0).rounded())))
                    outBytes[off &+ 2] = UInt8(min(255.0, max(0.0, ((b + lift) * 255.0).rounded())))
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
