import Accelerate
import AppKit
import CoreFoundationKit
import CoreImage
import Foundation
import ImageProcessingKit
import Metal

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
        let cacheNonce: UInt64 = style == .syntheticMosaic ? annotation.redactionNonce : 0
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
                switch style {
                case .syntheticMosaic:
                    makeSyntheticMosaicRedactionImage(
                        for: document.image,
                        pixelRect: pixelRect,
                        scale: scale,
                        intensity: clampedIntensity,
                        nonce: annotation.redactionNonce
                    )
                case .aestheticBlur:
                    makeIrreversibleBlurImage(for: document.image, pixelRect: pixelRect, scale: scale, intensity: clampedIntensity)
                }
            }
        ) else { return nil }
        return (pixelRect, outputImage)
    }

    /// Reads ONLY pixels strictly outside `[floor(minX)-1, ceil(maxX)+1) × [floor(minY)-1, ceil(maxY)+1)`.
    /// Never crops or samples any interior pixel of the redacted region.
    static func sampleExteriorBorderColor(
        from image: CGImage,
        excluding pixelRect: CGRect
    ) -> (r: Double, g: Double, b: Double, luminance: Double) {
        let imgW = image.width
        let imgH = image.height
        let guardMinX = Int(floor(pixelRect.minX)) - 1
        let guardMinY = Int(floor(pixelRect.minY)) - 1
        let guardMaxX = Int(ceil(pixelRect.maxX)) + 1
        let guardMaxY = Int(ceil(pixelRect.maxY)) + 1

        func isStrictlyExterior(_ px: Int, _ py: Int) -> Bool {
            guard px >= 0, px < imgW, py >= 0, py < imgH else { return false }
            let insideGuard = px >= guardMinX && px < guardMaxX && py >= guardMinY && py < guardMaxY
            return !insideGuard
        }

        let startX = max(0, min(imgW - 1, Int(floor(pixelRect.minX))))
        let endX = max(startX, min(imgW - 1, Int(ceil(pixelRect.maxX)) - 1))
        let startY = max(0, min(imgH - 1, Int(floor(pixelRect.minY))))
        let endY = max(startY, min(imgH - 1, Int(ceil(pixelRect.maxY)) - 1))

        let horizontalSteps = 6
        let verticalSteps = 6
        var coords: [(Int, Int)] = []
        coords.reserveCapacity(48)

        for i in 0..<horizontalSteps {
            let t = Double(i) / Double(horizontalSteps - 1)
            let px = Int((Double(startX) + t * Double(endX - startX)).rounded())
            for offset in [2, 4] {
                let topY = Int(floor(pixelRect.minY)) - offset
                let botY = Int(ceil(pixelRect.maxY)) - 1 + offset
                if isStrictlyExterior(px, topY) { coords.append((px, topY)) }
                if isStrictlyExterior(px, botY) { coords.append((px, botY)) }
            }
        }
        for i in 0..<verticalSteps {
            let t = Double(i) / Double(verticalSteps - 1)
            let py = Int((Double(startY) + t * Double(endY - startY)).rounded())
            for offset in [2, 4] {
                let leftX = Int(floor(pixelRect.minX)) - offset
                let rightX = Int(ceil(pixelRect.maxX)) - 1 + offset
                if isStrictlyExterior(leftX, py) { coords.append((leftX, py)) }
                if isStrictlyExterior(rightX, py) { coords.append((rightX, py)) }
            }
        }

        var reds: [Double] = []
        var greens: [Double] = []
        var blues: [Double] = []
        reds.reserveCapacity(coords.count)
        greens.reserveCapacity(coords.count)
        blues.reserveCapacity(coords.count)

        for (px, py) in coords where isStrictlyExterior(px, py) {
            if let sample = PixelColorSampler.sample(from: image, pixelX: px, pixelY: py) {
                reds.append(Double(sample.red) / 255.0)
                greens.append(Double(sample.green) / 255.0)
                blues.append(Double(sample.blue) / 255.0)
            }
        }

        guard !reds.isEmpty else {
            return (r: 0.16, g: 0.17, b: 0.20, luminance: 0.024)
        }
        func median(_ values: inout [Double]) -> Double {
            values.sort()
            let mid = values.count / 2
            return values.count.isMultiple(of: 2) ? (values[mid - 1] + values[mid]) * 0.5 : values[mid]
        }
        let mr = median(&reds)
        let mg = median(&greens)
        let mb = median(&blues)
        let lum = PixelColorSampler.relativeLuminance(red: mr, green: mg, blue: mb)
        return (r: mr, g: mg, b: mb, luminance: lum)
    }

    struct ExteriorEdgeColors {
        let top: (r: Double, g: Double, b: Double)
        let bottom: (r: Double, g: Double, b: Double)
        let left: (r: Double, g: Double, b: Double)
        let right: (r: Double, g: Double, b: Double)
        let median: (r: Double, g: Double, b: Double)
        let luminance: Double
    }

    static func sampleExteriorEdgeColors(
        from image: CGImage,
        excluding pixelRect: CGRect
    ) -> ExteriorEdgeColors {
        let imgW = image.width
        let imgH = image.height
        let guardMinX = Int(floor(pixelRect.minX)) - 1
        let guardMinY = Int(floor(pixelRect.minY)) - 1
        let guardMaxX = Int(ceil(pixelRect.maxX)) + 1
        let guardMaxY = Int(ceil(pixelRect.maxY)) + 1

        func isStrictlyExterior(_ px: Int, _ py: Int) -> Bool {
            guard px >= 0, px < imgW, py >= 0, py < imgH else { return false }
            let insideGuard = px >= guardMinX && px < guardMaxX && py >= guardMinY && py < guardMaxY
            return !insideGuard
        }

        let startX = max(0, min(imgW - 1, Int(floor(pixelRect.minX))))
        let endX = max(startX, min(imgW - 1, Int(ceil(pixelRect.maxX)) - 1))
        let startY = max(0, min(imgH - 1, Int(floor(pixelRect.minY))))
        let endY = max(startY, min(imgH - 1, Int(ceil(pixelRect.maxY)) - 1))

        let rawPixelInfo: (ptr: UnsafePointer<UInt8>, bpr: Int, isBGRA: Bool, data: CFData)? = {
            let csName = image.colorSpace?.name
            guard image.bitsPerComponent == 8,
                  image.bitsPerPixel == 32,
                  csName == CGColorSpace.sRGB || csName == CGColorSpace.displayP3 else {
                return nil
            }
            let order = image.bitmapInfo.intersection(.byteOrderMask)
            let alpha = image.alphaInfo
            let isBGRA = (order == .byteOrder32Little) && (alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst)
            let isRGBA = (order.isEmpty || order == .byteOrder32Big) && (alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast)
            guard isBGRA || isRGBA,
                  let data = image.dataProvider?.data,
                  let ptr = CFDataGetBytePtr(data),
                  imgH > 0, imgW > 0 else {
                return nil
            }
            let bpr = image.bytesPerRow
            let needed = (imgH - 1) * bpr + imgW * 4
            guard CFDataGetLength(data) >= needed else { return nil }
            return (ptr, bpr, isBGRA, data)
        }()

        func samplePoints(_ coords: [(Int, Int)]) -> [(r: Double, g: Double, b: Double)] {
            var result: [(r: Double, g: Double, b: Double)] = []
            result.reserveCapacity(coords.count)
            if let raw = rawPixelInfo {
                let ptr = raw.ptr
                let bpr = raw.bpr
                let isBGRA = raw.isBGRA
                for (px, py) in coords where isStrictlyExterior(px, py) {
                    let off = py &* bpr &+ px &* 4
                    if isBGRA {
                        result.append((Double(ptr[off + 2]) / 255.0, Double(ptr[off + 1]) / 255.0, Double(ptr[off]) / 255.0))
                    } else {
                        result.append((Double(ptr[off]) / 255.0, Double(ptr[off + 1]) / 255.0, Double(ptr[off + 2]) / 255.0))
                    }
                }
                _ = raw.data
                return result
            }
            for (px, py) in coords where isStrictlyExterior(px, py) {
                if let sample = PixelColorSampler.sample(from: image, pixelX: px, pixelY: py) {
                    result.append((Double(sample.red) / 255.0, Double(sample.green) / 255.0, Double(sample.blue) / 255.0))
                }
            }
            return result
        }

        func medianColor(_ list: [(r: Double, g: Double, b: Double)]) -> (r: Double, g: Double, b: Double)? {
            guard !list.isEmpty else { return nil }
            func med(_ values: inout [Double]) -> Double {
                values.sort()
                let mid = values.count / 2
                return values.count.isMultiple(of: 2) ? (values[mid - 1] + values[mid]) * 0.5 : values[mid]
            }
            var rs = list.map(\.r)
            var gs = list.map(\.g)
            var bs = list.map(\.b)
            return (med(&rs), med(&gs), med(&bs))
        }

        let horizontalSteps = 6
        let verticalSteps = 6
        var topCoords: [(Int, Int)] = []
        var botCoords: [(Int, Int)] = []
        var leftCoords: [(Int, Int)] = []
        var rightCoords: [(Int, Int)] = []
        topCoords.reserveCapacity(horizontalSteps * 2)
        botCoords.reserveCapacity(horizontalSteps * 2)
        leftCoords.reserveCapacity(verticalSteps * 2)
        rightCoords.reserveCapacity(verticalSteps * 2)

        for i in 0..<horizontalSteps {
            let t = Double(i) / Double(horizontalSteps - 1)
            let px = Int((Double(startX) + t * Double(endX - startX)).rounded())
            for offset in [2, 4] {
                topCoords.append((px, Int(floor(pixelRect.minY)) - offset))
                botCoords.append((px, Int(ceil(pixelRect.maxY)) - 1 + offset))
            }
        }
        for i in 0..<verticalSteps {
            let t = Double(i) / Double(verticalSteps - 1)
            let py = Int((Double(startY) + t * Double(endY - startY)).rounded())
            for offset in [2, 4] {
                leftCoords.append((Int(floor(pixelRect.minX)) - offset, py))
                rightCoords.append((Int(ceil(pixelRect.maxX)) - 1 + offset, py))
            }
        }

        let topSamples = samplePoints(topCoords)
        let botSamples = samplePoints(botCoords)
        let leftSamples = samplePoints(leftCoords)
        let rightSamples = samplePoints(rightCoords)
        let allSamples = topSamples + botSamples + leftSamples + rightSamples
        let fallback = (r: 0.16, g: 0.17, b: 0.20)
        let med = medianColor(allSamples) ?? fallback
        let lum = PixelColorSampler.relativeLuminance(red: med.r, green: med.g, blue: med.b)
        return ExteriorEdgeColors(
            top: medianColor(topSamples) ?? med,
            bottom: medianColor(botSamples) ?? med,
            left: medianColor(leftSamples) ?? med,
            right: medianColor(rightSamples) ?? med,
            median: med,
            luminance: lum
        )
    }

    static func redactionBaseMatteColor(
        exterior: (r: Double, g: Double, b: Double, luminance: Double)
    ) -> (r: Double, g: Double, b: Double) {
        if exterior.luminance >= 0.45 {
            return (
                r: 0.82 * 0.11 + 0.18 * exterior.r,
                g: 0.82 * 0.12 + 0.18 * exterior.g,
                b: 0.82 * 0.14 + 0.18 * exterior.b
            )
        }
        return (
            r: 0.80 * 0.24 + 0.20 * exterior.r,
            g: 0.80 * 0.25 + 0.20 * exterior.g,
            b: 0.80 * 0.29 + 0.20 * exterior.b
        )
    }

    static func makeSyntheticMosaicRedactionImage(
        for image: CGImage,
        pixelRect: CGRect,
        scale: Double,
        intensity: Double,
        nonce: UInt64
    ) -> CGImage? {
        let outW = max(1, Int(pixelRect.width.rounded()))
        let outH = max(1, Int(pixelRect.height.rounded()))
        let edges = sampleExteriorEdgeColors(from: image, excluding: pixelRect)
        let isLightSurface = edges.luminance >= 0.45
        let clampedIntensity = min(2.5, max(0.25, intensity))
        let t = min(1.0, max(0.0, (clampedIntensity - 0.25) / 1.95))
        let tilePx = max(6, Int(((6.0 + 12.0 * t) * max(1.0, scale)).rounded()))
        let colorSpace = resolvedOutputColorSpace(for: image)
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        func hashUnit(_ seed: UInt64, _ x: Int, _ y: Int) -> Double {
            var z = seed
                ^ (UInt64(x) &* 0x9E3779B97F4A7C15)
                ^ (UInt64(y) &* 0xBF58476D1CE4E5B9)
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            z = z ^ (z >> 31)
            return Double(z & 0xFFFF) / 65535.0 - 0.5
        }

        // Paint entire backing rect with smooth exterior background so even rounded corners leak 0 bytes.
        ctx.setFillColor(red: edges.median.r, green: edges.median.g, blue: edges.median.b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))

        let fullRect = CGRect(x: 0, y: 0, width: outW, height: outH)
        let cr = min(4.0 * max(1.0, scale), min(Double(outW), Double(outH)) * 0.25)
        let clipPath = CGPath(roundedRect: fullRect, cornerWidth: cr, cornerHeight: cr, transform: nil)
        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()

        let seed = nonce == 0 ? 1 : nonce
        let tilesX = (outW + tilePx - 1) / tilePx
        let tilesY = (outH + tilePx - 1) / tilePx
        // Refined CleanShot X-style contextual monochromatic mosaic (never harsh charcoal or RGB snow).
        let targetNeutral: Double = isLightSurface ? 0.90 : 0.23
        let exteriorBlend: Double = 0.55

        var tilePixels = [UInt8](repeating: 255, count: tilesX * tilesY * 4)
        for ty in 0..<tilesY {
            let v = tilesY > 1 ? Double(ty) / Double(tilesY - 1) : 0.5
            let rawRow = (tilesY - 1 - ty) * tilesX * 4
            for tx in 0..<tilesX {
                let u = tilesX > 1 ? Double(tx) / Double(tilesX - 1) : 0.5
                // Bilinear blend from strictly exterior edges (CGContext Y=0 is bottom).
                let hR = edges.left.r * (1.0 - u) + edges.right.r * u
                let hG = edges.left.g * (1.0 - u) + edges.right.g * u
                let hB = edges.left.b * (1.0 - u) + edges.right.b * u
                let vR = edges.bottom.r * (1.0 - v) + edges.top.r * v
                let vG = edges.bottom.g * (1.0 - v) + edges.top.g * v
                let vB = edges.bottom.b * (1.0 - v) + edges.top.b * v
                let extR = (hR + vR) * 0.5
                let extG = (hG + vG) * 0.5
                let extB = (hB + vB) * 0.5

                let baseR = extR * exteriorBlend + targetNeutral * (1.0 - exteriorBlend)
                let baseG = extG * exteriorBlend + targetNeutral * (1.0 - exteriorBlend)
                let baseB = extB * exteriorBlend + targetNeutral * (1.0 - exteriorBlend)

                // Coherent monochromatic luminance variation (70% fine + 30% coarse 2x2 neighborhood).
                let fine = hashUnit(seed, tx, ty)
                let coarse = hashUnit(seed ^ 0x517CC1B727220A95, tx / 2, ty / 2)
                let jitter = (fine * 0.70 + coarse * 0.30) * 0.11

                let off = rawRow + tx * 4
                tilePixels[off] = UInt8(min(255.0, max(0.0, ((baseR + jitter) * 255.0).rounded())))
                tilePixels[off + 1] = UInt8(min(255.0, max(0.0, ((baseG + jitter) * 255.0).rounded())))
                tilePixels[off + 2] = UInt8(min(255.0, max(0.0, ((baseB + jitter) * 255.0).rounded())))
            }
        }
        if let tileProvider = CGDataProvider(data: Data(tilePixels) as CFData),
           let tileImage = CGImage(
               width: tilesX,
               height: tilesY,
               bitsPerComponent: 8,
               bitsPerPixel: 32,
               bytesPerRow: tilesX * 4,
               space: colorSpace,
               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
               provider: tileProvider,
               decode: nil,
               shouldInterpolate: false,
               intent: .defaultIntent
           ) {
            ctx.interpolationQuality = .none
            ctx.draw(tileImage, in: CGRect(x: 0, y: 0, width: tilesX * tilePx, height: tilesY * tilePx))
        }
        ctx.restoreGState()

        // Hairline inner contour for crisp integration on light and dark surfaces.
        let lineW = max(0.5, 0.5 * max(1.0, scale))
        let insetRect = fullRect.insetBy(dx: lineW * 0.5, dy: lineW * 0.5)
        if insetRect.width > 2, insetRect.height > 2 {
            let innerCR = max(0, cr - lineW * 0.5)
            ctx.saveGState()
            ctx.addPath(CGPath(roundedRect: insetRect, cornerWidth: innerCR, cornerHeight: innerCR, transform: nil))
            ctx.setStrokeColor(
                isLightSurface
                    ? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06)
                    : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)
            )
            ctx.setLineWidth(lineW)
            ctx.strokePath()
            ctx.restoreGState()
        }
        return ctx.makeImage()
    }

    static func makeIrreversibleBlurImageFloat16(
        for image: CGImage,
        crop: CGImage,
        pixelRect: CGRect,
        scale: Double,
        intensity: Double
    ) -> CGImage? {
        let effectiveScale = max(1.0, scale)
        let clampedIntensity = min(2.5, max(0.25, intensity))
        let t = min(1.0, max(0.0, (clampedIntensity - 0.25) / 1.95))
        let blockSize = (3.8 * pow(22.0 / 3.8, t)) * effectiveScale
        let downW = max(1, Int((pixelRect.width / blockSize).rounded(.down)))
        let downH = max(1, Int((pixelRect.height / blockSize).rounded(.down)))

        guard let downCtx = BitmapContextFactory.makeContext(
            width: downW,
            height: downH,
            precision: .hdrFloat16
        ), let downPtr = downCtx.data else { return nil }
        downCtx.interpolationQuality = .high
        downCtx.draw(crop, in: CGRect(x: 0, y: 0, width: downW, height: downH))

        let regionSeed: UInt64 =
            UInt64(bitPattern: Int64(Int(pixelRect.minX.rounded()))) &* 0x9E3779B97F4A7C15 ^
            UInt64(bitPattern: Int64(Int(pixelRect.minY.rounded()))) &* 0xBF58476D1CE4E5B9 ^
            UInt64(downW &<< 16 | downH) &* 0x94D049BB133111EB ^
            UInt64(Int((clampedIntensity * 20).rounded()))

        let downWords = downPtr.assumingMemoryBound(to: UInt16.self)
        for y in 0..<downH {
            for x in 0..<downW {
                var z = regionSeed ^ (UInt64(y &* downW &+ x) &* 0x9E3779B97F4A7C15)
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                z = z ^ (z >> 31)
                let baseIdx = (y * downW + x) * 4
                let aRaw = Float(Float16(bitPattern: downWords[baseIdx + 3]))
                let a = aRaw.isFinite ? max(0.0, min(1.0, aRaw)) : 0.0
                for c in 0..<3 {
                    let delta = (Float(Int((z >> (c * 8)) % 21) - 10) / 255.0) * a
                    let vRaw = Float(Float16(bitPattern: downWords[baseIdx + c]))
                    let v = vRaw.isFinite ? max(0.0, vRaw + delta) : 0.0
                    downWords[baseIdx + c] = Float16(v).bitPattern
                }
            }
        }
        guard let downImage = downCtx.makeImage() else { return nil }

        let radius = min(96.0 * effectiveScale, (3.2 * pow(42.0 / 3.2, t)) * effectiveScale)
        let workW = min(max(1, Int(pixelRect.width.rounded())), max(downW * 2, 1))
        let workH = min(max(1, Int(pixelRect.height.rounded())), max(downH * 2, 1))
        guard let workCtx = BitmapContextFactory.makeContext(
            width: workW,
            height: workH,
            precision: .hdrFloat16
        ), let workPtr = workCtx.data else { return nil }
        workCtx.interpolationQuality = .high
        workCtx.draw(downImage, in: CGRect(x: 0, y: 0, width: workW, height: workH))

        let pixelCount = workW * workH
        var bufA = [SIMD4<Float>](repeating: .zero, count: pixelCount)
        let workWords = workPtr.assumingMemoryBound(to: UInt16.self)
        for i in 0..<pixelCount {
            let off = i &* 4
            let r = Float(Float16(bitPattern: workWords[off]))
            let g = Float(Float16(bitPattern: workWords[off &+ 1]))
            let b = Float(Float16(bitPattern: workWords[off &+ 2]))
            let a = Float(Float16(bitPattern: workWords[off &+ 3]))
            bufA[i] = SIMD4<Float>(
                r.isFinite ? max(0.0, r) : 0.0,
                g.isFinite ? max(0.0, g) : 0.0,
                b.isFinite ? max(0.0, b) : 0.0,
                a.isFinite ? max(0.0, min(1.0, a)) : 0.0
            )
        }

        func boxRadius(sigma: Double, dim: Int) -> Int {
            let k = max(1, Int(floor(sigma * 1.8799712 + 0.5)))
            let odd = k.isMultiple(of: 2) ? (k + 1) : k
            let maxOdd = max(1, (dim * 2) | 1)
            return min(odd, maxOdd) / 2
        }
        let rx = boxRadius(sigma: radius * (Double(workW) / max(1.0, pixelRect.width)), dim: workW)
        let ry = boxRadius(sigma: radius * (Double(workH) / max(1.0, pixelRect.height)), dim: workH)

        if rx >= 1 || ry >= 1 {
            var bufB = [SIMD4<Float>](repeating: .zero, count: pixelCount)
            func boxPassH(_ src: [SIMD4<Float>], _ dst: inout [SIMD4<Float>], radius r: Int) {
                guard r >= 1 else { dst = src; return }
                let inv = 1.0 / Float(2 * r + 1)
                let zero = SIMD4<Float>.zero
                for y in 0..<workH {
                    let rowBase = y &* workW
                    var sum = zero
                    for k in (-r)...r {
                        sum += src[rowBase &+ min(workW - 1, max(0, k))]
                    }
                    dst[rowBase] = pointwiseMax(zero, sum * inv)
                    for x in 1..<workW {
                        let rem = min(workW - 1, max(0, x - 1 - r))
                        let add = min(workW - 1, max(0, x + r))
                        sum += src[rowBase &+ add] - src[rowBase &+ rem]
                        dst[rowBase &+ x] = pointwiseMax(zero, sum * inv)
                    }
                }
            }
            func boxPassV(_ src: [SIMD4<Float>], _ dst: inout [SIMD4<Float>], radius r: Int) {
                guard r >= 1 else { dst = src; return }
                let inv = 1.0 / Float(2 * r + 1)
                let zero = SIMD4<Float>.zero
                for x in 0..<workW {
                    var sum = zero
                    for k in (-r)...r {
                        sum += src[min(workH - 1, max(0, k)) &* workW &+ x]
                    }
                    dst[x] = pointwiseMax(zero, sum * inv)
                    for y in 1..<workH {
                        let rem = min(workH - 1, max(0, y - 1 - r))
                        let add = min(workH - 1, max(0, y + r))
                        sum += src[add &* workW &+ x] - src[rem &* workW &+ x]
                        dst[y &* workW &+ x] = pointwiseMax(zero, sum * inv)
                    }
                }
            }
            for _ in 0..<3 {
                boxPassH(bufA, &bufB, radius: rx)
                boxPassV(bufB, &bufA, radius: ry)
            }
        }

        let bpr = workW * 8
        let byteCount = bpr * workH
        let outBuf = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        let outWords = outBuf.assumingMemoryBound(to: UInt16.self)
        for i in 0..<pixelCount {
            let v = bufA[i]
            let off = i &* 4
            outWords[off] = Float16(max(0.0, v.x)).bitPattern
            outWords[off &+ 1] = Float16(max(0.0, v.y)).bitPattern
            outWords[off &+ 2] = Float16(max(0.0, v.z)).bitPattern
            outWords[off &+ 3] = Float16(max(0.0, min(1.0, v.w))).bitPattern
        }

        guard let provider = CGDataProvider(
            dataInfo: outBuf,
            data: outBuf,
            size: byteCount,
            releaseData: { info, _, _ in info?.deallocate() }
        ) else {
            outBuf.deallocate()
            return nil
        }
        let f16Info = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue
        )
        guard let result = CGImage(
            width: workW,
            height: workH,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: bpr,
            space: BitmapContextFactory.extendedLinearDisplayP3,
            bitmapInfo: f16Info,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }
        return image.contentHeadroom > 1.001
            ? BitmapContextFactory.attachingHeadroom(image.contentHeadroom, to: result)
            : result
    }

    static func makeIrreversibleBlurImage(for image: CGImage, pixelRect: CGRect, scale: Double, intensity: Double) -> CGImage? {
        guard let crop = image.cropping(to: pixelRect) else { return nil }
        if BitmapContextFactory.resolvedPrecision(for: image) == .hdrFloat16 {
            return makeIrreversibleBlurImageFloat16(
                for: image,
                crop: crop,
                pixelRect: pixelRect,
                scale: scale,
                intensity: intensity
            )
        }
        let effectiveScale = max(1.0, scale)
        let clampedIntensity = min(2.5, max(0.25, intensity))
        let t = min(1.0, max(0.0, (clampedIntensity - 0.25) / 1.95))
        let blockSize = (3.8 * pow(22.0 / 3.8, t)) * effectiveScale
        let downW = max(1, Int((pixelRect.width / blockSize).rounded(.down)))
        let downH = max(1, Int((pixelRect.height / blockSize).rounded(.down)))

        var downPixels = [UInt8](repeating: 0, count: downW * downH * 4)
        let colorSpace = (image.colorSpace?.model == .rgb ? image.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        guard let downCtx = CGContext(
            data: &downPixels,
            width: downW,
            height: downH,
            bitsPerComponent: 8,
            bytesPerRow: downW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        downCtx.interpolationQuality = .high
        downCtx.draw(crop, in: CGRect(x: 0, y: 0, width: downW, height: downH))

        let regionSeed: UInt64 =
            UInt64(bitPattern: Int64(Int(pixelRect.minX.rounded()))) &* 0x9E3779B97F4A7C15 ^
            UInt64(bitPattern: Int64(Int(pixelRect.minY.rounded()))) &* 0xBF58476D1CE4E5B9 ^
            UInt64(downW &<< 16 | downH) &* 0x94D049BB133111EB ^
            UInt64(Int((clampedIntensity * 20).rounded()))

        for y in 0..<downH {
            for x in 0..<downW {
                var z = regionSeed ^ (UInt64(y &* downW &+ x) &* 0x9E3779B97F4A7C15)
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                z = z ^ (z >> 31)
                let baseIdx = (y * downW + x) * 4
                let a = Int(downPixels[baseIdx + 3])
                for c in 0..<3 {
                    let delta = Int((z >> (c * 8)) % 21) - 10
                    let v = Int(downPixels[baseIdx + c]) + delta
                    downPixels[baseIdx + c] = UInt8(min(a, max(0, v)))
                }
            }
        }
        guard let downImage = downCtx.makeImage() else { return nil }

        let radius = min(96.0 * effectiveScale, (3.2 * pow(42.0 / 3.2, t)) * effectiveScale)
        let workW = min(max(1, Int(pixelRect.width.rounded())), max(downW * 2, 1))
        let workH = min(max(1, Int(pixelRect.height.rounded())), max(downH * 2, 1))
        let bpr = workW * 4
        let byteCount = bpr * workH
        let bufA = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        let drewWork: Bool = {
            guard let workCtx = CGContext(
                data: bufA,
                width: workW,
                height: workH,
                bitsPerComponent: 8,
                bytesPerRow: bpr,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            workCtx.interpolationQuality = .high
            workCtx.draw(downImage, in: CGRect(x: 0, y: 0, width: workW, height: workH))
            return true
        }()
        guard drewWork else {
            bufA.deallocate()
            return nil
        }

        func boxKernelSize(sigma: Double, dim: Int) -> UInt32 {
            var k = max(1, Int(floor(sigma * 1.8799712 + 0.5)))
            if k.isMultiple(of: 2) { k += 1 }
            let maxOdd = max(1, (dim * 2) | 1)
            return UInt32(min(k, maxOdd))
        }
        let sigmaX = radius * (Double(workW) / max(1.0, pixelRect.width))
        let sigmaY = radius * (Double(workH) / max(1.0, pixelRect.height))
        let kx = boxKernelSize(sigma: sigmaX, dim: workW)
        let ky = boxKernelSize(sigma: sigmaY, dim: workH)

        let finalBuf: UnsafeMutableRawPointer
        if kx >= 3 || ky >= 3 {
            let bufB = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
            var vA = vImage_Buffer(data: bufA, height: vImagePixelCount(workH), width: vImagePixelCount(workW), rowBytes: bpr)
            var vB = vImage_Buffer(data: bufB, height: vImagePixelCount(workH), width: vImagePixelCount(workW), rowBytes: bpr)
            let flags = vImage_Flags(kvImageEdgeExtend)
            let tempSize = vImageBoxConvolve_ARGB8888(&vA, &vB, nil, 0, 0, ky, kx, nil, vImage_Flags(kvImageGetTempBufferSize | kvImageEdgeExtend))
            let tempBuf: UnsafeMutableRawPointer? = tempSize > 0 ? UnsafeMutableRawPointer.allocate(byteCount: tempSize, alignment: 64) : nil
            defer { tempBuf?.deallocate() }
            vImageBoxConvolve_ARGB8888(&vA, &vB, tempBuf, 0, 0, ky, kx, nil, flags)
            vImageBoxConvolve_ARGB8888(&vB, &vA, tempBuf, 0, 0, ky, kx, nil, flags)
            vImageBoxConvolve_ARGB8888(&vA, &vB, tempBuf, 0, 0, ky, kx, nil, flags)
            bufA.deallocate()
            finalBuf = bufB
        } else {
            finalBuf = bufA
        }

        guard let provider = CGDataProvider(
            dataInfo: finalBuf,
            data: finalBuf,
            size: byteCount,
            releaseData: { info, _, _ in info?.deallocate() }
        ) else {
            finalBuf.deallocate()
            return nil
        }
        return CGImage(
            width: workW,
            height: workH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bpr,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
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
