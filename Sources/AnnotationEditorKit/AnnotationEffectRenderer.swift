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

    struct ExteriorEdgeColors {
        let top: (r: Double, g: Double, b: Double)
        let bottom: (r: Double, g: Double, b: Double)
        let left: (r: Double, g: Double, b: Double)
        let right: (r: Double, g: Double, b: Double)
        let median: (r: Double, g: Double, b: Double)
        let luminance: Double
        let isLinear: Bool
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

        let csName = image.colorSpace?.name
        let rawPixelInfo: (ptr: UnsafePointer<UInt8>, bpr: Int, isBGRA: Bool, data: CFData)? = {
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

        let float16PixelInfo: (ptr: UnsafeRawPointer, bpr: Int, isPremultiplied: Bool, isLinear: Bool, data: CFData)? = {
            guard rawPixelInfo == nil,
                  image.bitsPerComponent == 16,
                  image.bitsPerPixel == 64,
                  image.bitmapInfo.contains(.floatComponents),
                  image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder16Little else {
                return nil
            }
            let alpha = image.alphaInfo
            guard alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast,
                  let data = image.dataProvider?.data,
                  let ptr = CFDataGetBytePtr(data),
                  imgH > 0, imgW > 0 else {
                return nil
            }
            let bpr = image.bytesPerRow
            let needed = (imgH - 1) * bpr + imgW * 8
            guard CFDataGetLength(data) >= needed else { return nil }
            let isLinear = (csName == CGColorSpace.extendedLinearDisplayP3 || csName == CGColorSpace.extendedLinearSRGB)
            return (UnsafeRawPointer(ptr), bpr, alpha == .premultipliedLast, isLinear, data)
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
            if let f16 = float16PixelInfo {
                let rawPtr = f16.ptr
                let bpr = f16.bpr
                let isPremul = f16.isPremultiplied
                @inline(__always)
                func loadChannel(_ base: Int, _ c: Int) -> Double {
                    let bits = rawPtr.loadUnaligned(fromByteOffset: base &+ c &* 2, as: UInt16.self)
                    let v = Double(Float(Float16(bitPattern: bits)))
                    return v.isFinite ? max(0.0, v) : 0.0
                }
                for (px, py) in coords where isStrictlyExterior(px, py) {
                    let off = py &* bpr &+ px &* 8
                    var r = loadChannel(off, 0)
                    var g = loadChannel(off, 1)
                    var b = loadChannel(off, 2)
                    if isPremul {
                        let a = loadChannel(off, 3)
                        if a > 0.001, a < 0.999 {
                            let invA = 1.0 / a
                            r *= invA
                            g *= invA
                            b *= invA
                        }
                    }
                    result.append((r, g, b))
                }
                _ = f16.data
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
        let hasSamples = !allSamples.isEmpty
        let med = medianColor(allSamples) ?? fallback
        let isLinear = hasSamples && (float16PixelInfo?.isLinear ?? false)
        let lum = isLinear
            ? (0.2126 * med.r + 0.7152 * med.g + 0.0722 * med.b)
            : PixelColorSampler.relativeLuminance(red: med.r, green: med.g, blue: med.b)
        return ExteriorEdgeColors(
            top: medianColor(topSamples) ?? med,
            bottom: medianColor(botSamples) ?? med,
            left: medianColor(leftSamples) ?? med,
            right: medianColor(rightSamples) ?? med,
            median: med,
            luminance: lum,
            isLinear: isLinear
        )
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
        let rawEdges = sampleExteriorEdgeColors(from: image, excluding: pixelRect)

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
        func convertColor(_ c: (r: Double, g: Double, b: Double)) -> (r: Double, g: Double, b: Double) {
            if isHDR && !rawEdges.isLinear {
                return (srgbToLinear(c.r), srgbToLinear(c.g), srgbToLinear(c.b))
            }
            if !isHDR && rawEdges.isLinear {
                return (linearToSrgb(c.r), linearToSrgb(c.g), linearToSrgb(c.b))
            }
            return c
        }

        let top = convertColor(rawEdges.top)
        let bottom = convertColor(rawEdges.bottom)
        let left = convertColor(rawEdges.left)
        let right = convertColor(rawEdges.right)
        let lum = rawEdges.luminance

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
        let cr = min((style == .cleanMatte ? 6.0 : 5.0) * effectiveScale, min(Double(outW), Double(outH)) * 0.26)
        let hx = Double(outW) * 0.5
        let hy = Double(outH) * 0.5
        let innerX = hx - cr
        let innerY = hy - cr

        @inline(__always)
        func cornerMask(_ x: Int, _ y: Int) -> Double {
            guard cr > 0.5 else { return 1.0 }
            let dx = abs(Double(x) + 0.5 - hx) - innerX
            let dy = abs(Double(y) + 0.5 - hy) - innerY
            guard dx > 0.0 && dy > 0.0 else { return 1.0 }
            let dist = hypot(dx, dy) - cr
            return min(1.0, max(0.0, 0.5 - dist))
        }

        @inline(__always)
        func exteriorBilinear(_ u: Double, _ v: Double) -> (r: Double, g: Double, b: Double) {
            let hR = left.r * (1.0 - u) + right.r * u
            let hG = left.g * (1.0 - u) + right.g * u
            let hB = left.b * (1.0 - u) + right.b * u
            let vR = top.r * (1.0 - v) + bottom.r * v
            let vG = top.g * (1.0 - v) + bottom.g * v
            let vB = top.b * (1.0 - v) + bottom.b * v
            return ((hR + vR) * 0.5, (hG + vG) * 0.5, (hB + vB) * 0.5)
        }

        // Precompute style parameters
        let target: (r: Double, g: Double, b: Double) = {
            if !isHDR {
                if lum >= 0.45 { return (0.46, 0.48, 0.52) }
                if lum < 0.12 { return (0.34, 0.36, 0.40) }
                return (0.14, 0.15, 0.18)
            }
            if lum >= 0.45 {
                let base = 0.20 * max(1.0, lum * 0.65)
                return (base * 0.96, base * 1.0, base * 1.06)
            }
            if lum < 0.12 { return (0.095, 0.105, 0.130) }
            return (0.018, 0.020, 0.027)
        }()
        let matteMix = 0.16 + 0.66 * t
        let sheenAmp = isHDR ? max(0.02, lum * 0.04) : 0.035

        var tilePx = 1
        var tilesX = 1
        var mosaicTiles: [(r: Double, g: Double, b: Double)] = []
        if style == .syntheticMosaic {
            func hashUnit(_ seed: UInt64, _ x: Int, _ y: Int) -> Double {
                var z = seed
                    ^ (UInt64(x) &* 0x9E3779B97F4A7C15)
                    ^ (UInt64(y) &* 0xBF58476D1CE4E5B9)
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                z = z ^ (z >> 31)
                return Double(z & 0xFFFF) / 65535.0 - 0.5
            }
            tilePx = max(6, Int(((6.0 + 12.0 * t) * effectiveScale).rounded()))
            tilesX = (outW + tilePx - 1) / tilePx
            let tilesY = (outH + tilePx - 1) / tilePx
            let seed = nonce == 0 ? 1 : nonce
            let isLightSurface = lum >= 0.45
            let exteriorBlend = 0.78
            let targetNeutral: Double = isHDR
                ? (isLightSurface ? 0.78 * max(1.0, lum * 0.85) : 0.05)
                : (isLightSurface ? 0.90 : 0.24)
            let stepAmp: Double = isHDR ? max(0.025, lum * 0.045) : 0.032

            mosaicTiles.reserveCapacity(tilesX * tilesY)
            for ty in 0..<tilesY {
                let tv = tilesY > 1 ? Double(ty) / Double(tilesY - 1) : 0.5
                for tx in 0..<tilesX {
                    let tu = tilesX > 1 ? Double(tx) / Double(tilesX - 1) : 0.5
                    let ext = exteriorBilinear(tu, tv)
                    let baseR = ext.r * exteriorBlend + targetNeutral * (1.0 - exteriorBlend)
                    let baseG = ext.g * exteriorBlend + targetNeutral * (1.0 - exteriorBlend)
                    let baseB = ext.b * exteriorBlend + targetNeutral * (1.0 - exteriorBlend)
                    let rawJitter = hashUnit(seed, tx, ty) * 0.70 + hashUnit(seed ^ 0x517CC1B727220A95, tx / 2, ty / 2) * 0.30
                    let bucket = min(3, max(0, Int(((rawJitter + 0.5) * 4.0).rounded(.down))))
                    let delta = (Double(bucket) - 1.5) * stepAmp
                    mosaicTiles.append((max(0.0, baseR + delta), max(0.0, baseG + delta), max(0.0, baseB + delta)))
                }
            }
        }

        let invW = outW > 1 ? 1.0 / Double(outW - 1) : 0.0
        let invH = outH > 1 ? 1.0 / Double(outH - 1) : 0.0

        @inline(__always)
        func interiorColor(x: Int, y: Int, u: Double, v: Double, ext: (r: Double, g: Double, b: Double)) -> (r: Double, g: Double, b: Double) {
            switch style {
            case .cleanMatte:
                let sheen = (0.5 - v) * sheenAmp
                return (
                    ext.r * (1.0 - matteMix) + target.r * matteMix + sheen,
                    ext.g * (1.0 - matteMix) + target.g * matteMix + sheen,
                    ext.b * (1.0 - matteMix) + target.b * matteMix + sheen
                )
            case .syntheticMosaic:
                return mosaicTiles[(y / tilePx) * tilesX + (x / tilePx)]
            }
        }

        if isHDR {
            let rowWords = ctx.bytesPerRow / 2
            let outWords = rawData.assumingMemoryBound(to: UInt16.self)
            let alphaBits = Float16(1.0).bitPattern
            for y in 0..<outH {
                let v = outH > 1 ? Double(y) * invH : 0.5
                let rowOff = y &* rowWords
                for x in 0..<outW {
                    let u = outW > 1 ? Double(x) * invW : 0.5
                    let ext = exteriorBilinear(u, v)
                    let pill = interiorColor(x: x, y: y, u: u, v: v, ext: ext)
                    let mask = cornerMask(x, y)
                    let r = max(0.0, ext.r * (1.0 - mask) + pill.r * mask)
                    let g = max(0.0, ext.g * (1.0 - mask) + pill.g * mask)
                    let b = max(0.0, ext.b * (1.0 - mask) + pill.b * mask)
                    let off = rowOff &+ x &* 4
                    outWords[off] = Float16(r).bitPattern
                    outWords[off &+ 1] = Float16(g).bitPattern
                    outWords[off &+ 2] = Float16(b).bitPattern
                    outWords[off &+ 3] = alphaBits
                }
            }
        } else {
            let bpr = ctx.bytesPerRow
            let outBytes = rawData.assumingMemoryBound(to: UInt8.self)
            for y in 0..<outH {
                let v = outH > 1 ? Double(y) * invH : 0.5
                let rowOff = y &* bpr
                for x in 0..<outW {
                    let u = outW > 1 ? Double(x) * invW : 0.5
                    let ext = exteriorBilinear(u, v)
                    let pill = interiorColor(x: x, y: y, u: u, v: v, ext: ext)
                    let mask = cornerMask(x, y)
                    let r = ext.r * (1.0 - mask) + pill.r * mask
                    let g = ext.g * (1.0 - mask) + pill.g * mask
                    let b = ext.b * (1.0 - mask) + pill.b * mask
                    let off = rowOff &+ x &* 4
                    outBytes[off] = UInt8(min(255.0, max(0.0, (r * 255.0).rounded())))
                    outBytes[off &+ 1] = UInt8(min(255.0, max(0.0, (g * 255.0).rounded())))
                    outBytes[off &+ 2] = UInt8(min(255.0, max(0.0, (b * 255.0).rounded())))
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
