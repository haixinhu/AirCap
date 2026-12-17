import CoreFoundationKit
import CoreGraphics
import Foundation

public struct BlockSurfaceProfile: Sendable {
    public let startR, startG, startB: Double
    public let endR, endG, endB: Double
    public let isHorizontal: Bool
    public let isDark: Bool
    public let isComplex: Bool
    public let fgR, fgG, fgB: Double?
    public let isBoldSource: Bool
    public let freeLeftNormalized: Double
    public let freeRightNormalized: Double
    public let freeBottomNormalized: Double
    public let hasMeasuredFreeSpace: Bool
    public let bottomBlockedByPixelBorder: Bool
    public let sourceAlignment: TranslationTextAlignment
    public let tightInkRectNormalized: CGRect?

    public static let defaultLight = BlockSurfaceProfile(
        startR: 0.98, startG: 0.98, startB: 0.98,
        endR: 0.98, endG: 0.98, endB: 0.98,
        isHorizontal: true, isDark: false, isComplex: false,
        fgR: nil, fgG: nil, fgB: nil, isBoldSource: false,
        freeLeftNormalized: 0.0, freeRightNormalized: 1.0, freeBottomNormalized: 1.0,
        hasMeasuredFreeSpace: false, bottomBlockedByPixelBorder: false,
        sourceAlignment: .left,
        tightInkRectNormalized: nil
    )
}

extension TranslationOverlayRenderer {
    private struct DirectSurfaceBuffer {
        let data: CFData
        let ptr: UnsafePointer<UInt8>
        let bytesPerRow: Int
        let isBGRA: Bool
    }

    public static func sampleBlockBackground(image: CGImage, normalizedRect: CGRect) -> (r: Double, g: Double, b: Double, isDark: Bool) {
        let s = sampleBlockSurfaceProfile(image: image, normalizedRect: normalizedRect)
        return (s.startR, s.startG, s.startB, s.isDark)
    }

    public static func sampleBlockSurface(image: CGImage, normalizedRect: CGRect) -> (
        startR: Double, startG: Double, startB: Double,
        endR: Double, endG: Double, endB: Double,
        isHorizontal: Bool, isDark: Bool
    ) {
        let s = sampleBlockSurfaceProfile(image: image, normalizedRect: normalizedRect)
        return (s.startR, s.startG, s.startB, s.endR, s.endG, s.endB, s.isHorizontal, s.isDark)
    }

    @concurrent
    public static func sampleBlockSurfaceProfiles(
        image: CGImage,
        rects: [CGRect]
    ) async -> [BlockSurfaceProfile] {
        guard !rects.isEmpty, image.width > 0, image.height > 0 else {
            return Array(repeating: .defaultLight, count: rects.count)
        }
        if let zeroCopy = directSurfaceBuffer(for: image) {
            return rects.indices.map { idx in
                sampleSurfaceProfile(
                    inBuffer: zeroCopy.ptr,
                    bytesPerRow: zeroCopy.bytesPerRow,
                    isBGRA: zeroCopy.isBGRA,
                    width: image.width,
                    height: image.height,
                    normalizedRect: rects[idx],
                    allRects: rects,
                    index: idx
                )
            }
        }
        let maxDim = 2048.0
        let scale = min(1.0, maxDim / Double(max(image.width, image.height)))
        let bufW = max(1, Int((Double(image.width) * scale).rounded()))
        let bufH = max(1, Int((Double(image.height) * scale).rounded()))
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var bytes = [UInt8](repeating: 0, count: bufW * bufH * 4)
        guard let ctx = CGContext(
            data: &bytes,
            width: bufW,
            height: bufH,
            bitsPerComponent: 8,
            bytesPerRow: bufW * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return rects.map { rect in
                let s = sampleBlockSurfaceProfile(image: image, normalizedRect: rect)
                return BlockSurfaceProfile(
                    startR: s.startR, startG: s.startG, startB: s.startB,
                    endR: s.endR, endG: s.endG, endB: s.endB,
                    isHorizontal: s.isHorizontal, isDark: s.isDark, isComplex: s.isComplex,
                    fgR: nil, fgG: nil, fgB: nil, isBoldSource: false,
                    freeLeftNormalized: 0.0, freeRightNormalized: 1.0, freeBottomNormalized: 1.0,
                    hasMeasuredFreeSpace: false, bottomBlockedByPixelBorder: false,
                    sourceAlignment: .left,
                    tightInkRectNormalized: nil
                )
            }
        }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: bufW, height: bufH))

        return bytes.withUnsafeBufferPointer { raw in
            guard let base = raw.baseAddress else {
                return Array(repeating: .defaultLight, count: rects.count)
            }
            return rects.indices.map { idx in
                sampleSurfaceProfile(
                    inBuffer: base,
                    bytesPerRow: bufW * 4,
                    isBGRA: false,
                    width: bufW,
                    height: bufH,
                    normalizedRect: rects[idx],
                    allRects: rects,
                    index: idx
                )
            }
        }
    }

    private static func directSurfaceBuffer(for image: CGImage) -> DirectSurfaceBuffer? {
        guard image.width <= 2048,
              image.height <= 2048,
              image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              image.colorSpace?.name == CGColorSpace.sRGB,
              let data = image.dataProvider?.data,
              CFDataGetLength(data) >= image.bytesPerRow * image.height,
              let ptr = CFDataGetBytePtr(data) else {
            return nil
        }
        let alpha = image.alphaInfo
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        let isRGBA = (order == [] || order == .byteOrder32Big)
            && (alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast)
        let isBGRA = (order == .byteOrder32Little)
            && (alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst)
        guard isRGBA || isBGRA else { return nil }
        return DirectSurfaceBuffer(data: data, ptr: ptr, bytesPerRow: image.bytesPerRow, isBGRA: isBGRA)
    }

    private static func sampleSurfaceProfile(
        inBuffer bytes: UnsafePointer<UInt8>,
        bytesPerRow: Int,
        isBGRA: Bool,
        width: Int,
        height: Int,
        normalizedRect: CGRect,
        allRects: [CGRect],
        index: Int
    ) -> BlockSurfaceProfile {
        let w = CGFloat(width)
        let h = CGFloat(height)
        let minX = Int((normalizedRect.minX * w).rounded(.down))
        let maxX = Int((normalizedRect.maxX * w).rounded(.up))
        let minY = Int((normalizedRect.minY * h).rounded(.down))
        let maxY = Int((normalizedRect.maxY * h).rounded(.up))
        let pad = max(2, Int((4.0 * Double(width) / 1024.0).rounded()))
        let topY = max(0, min(height - 1, minY - pad))
        let botY = max(0, min(height - 1, maxY + pad))
        let leftX = max(0, min(width - 1, minX - pad))
        let rightX = max(0, min(width - 1, maxX + pad))
        let spanX = max(1, maxX - minX)
        let spanY = max(1, maxY - minY)

        @inline(__always)
        func pixel(_ x: Int, _ y: Int) -> (Double, Double, Double) {
            let cx = max(0, min(width - 1, x))
            let cy = max(0, min(height - 1, y))
            let off = cy &* bytesPerRow &+ cx &* 4
            if isBGRA {
                return (Double(bytes[off + 2]) / 255.0, Double(bytes[off + 1]) / 255.0, Double(bytes[off]) / 255.0)
            }
            return (Double(bytes[off]) / 255.0, Double(bytes[off + 1]) / 255.0, Double(bytes[off + 2]) / 255.0)
        }
        func median(_ samples: [(Double, Double, Double)]) -> (r: Double, g: Double, b: Double)? {
            guard !samples.isEmpty else { return nil }
            let m = samples.count / 2
            return (samples.map(\.0).sorted()[m], samples.map(\.1).sorted()[m], samples.map(\.2).sorted()[m])
        }

        func modeColor(_ samples: [(Double, Double, Double)]) -> (r: Double, g: Double, b: Double)? {
            guard !samples.isEmpty else { return nil }
            var buckets: [Int: [(Double, Double, Double)]] = [:]
            for s in samples {
                let qr = min(63, max(0, Int((s.0 * 63.0).rounded())))
                let qg = min(63, max(0, Int((s.1 * 63.0).rounded())))
                let qb = min(63, max(0, Int((s.2 * 63.0).rounded())))
                let key = (qr << 12) | (qg << 6) | qb
                buckets[key, default: []].append(s)
            }
            guard let best = buckets.values.max(by: { $0.count < $1.count }) else { return median(samples) }
            return median(best)
        }

        let ys = (0...8).map { max(0, min(height - 1, minY + spanY * $0 / 8)) }
        let xs = (0...8).map { max(0, min(width - 1, minX + spanX * $0 / 8)) }
        let lS = ys.map { pixel(leftX, $0) }
        let rS = ys.map { pixel(rightX, $0) }
        let tS = xs.map { pixel($0, topY) }
        let bS = xs.map { pixel($0, botY) }
        let allSamples = lS + rS + tS + bS
        let all = modeColor(allSamples) ?? (1.0, 1.0, 1.0)
        let left = modeColor(lS) ?? all
        let right = modeColor(rS) ?? all
        let top = modeColor(tS) ?? all
        let bot = modeColor(bS) ?? all

        @inline(__always)
        func colorDiff(_ a: (r: Double, g: Double, b: Double), _ b: (r: Double, g: Double, b: Double)) -> Double {
            abs(a.r - b.r) + abs(a.g - b.g) + abs(a.b - b.b)
        }

        let hDiff = colorDiff(left, right)
        let vDiff = colorDiff(top, bot)

        // Verify true spatial gradients along orthogonal edges so a single contaminated edge
        // (e.g. grazing an adjacent pill badge, icon, or 1px divider) never creates a false gradient box.
        let tbLeft = modeColor(Array(tS.prefix(3)) + Array(bS.prefix(3))) ?? all
        let tbRight = modeColor(Array(tS.suffix(3)) + Array(bS.suffix(3))) ?? all
        let lrTop = modeColor(Array(lS.prefix(3)) + Array(rS.prefix(3))) ?? all
        let lrBot = modeColor(Array(lS.suffix(3)) + Array(rS.suffix(3))) ?? all

        let isTrueHorizontalGradient = hDiff > 0.045
            && colorDiff(tbLeft, tbRight) > 0.03
            && colorDiff(tbLeft, left) < colorDiff(tbLeft, right)
            && colorDiff(tbRight, right) < colorDiff(tbRight, left)
        let isTrueVerticalGradient = vDiff > 0.045
            && colorDiff(lrTop, lrBot) > 0.03
            && colorDiff(lrTop, top) < colorDiff(lrTop, bot)
            && colorDiff(lrBot, bot) < colorDiff(lrBot, top)

        let (start, end, horiz): ((r: Double, g: Double, b: Double), (r: Double, g: Double, b: Double), Bool)
        if isTrueHorizontalGradient && (!isTrueVerticalGradient || hDiff >= vDiff) {
            (start, end, horiz) = (left, right, true)
        } else if isTrueVerticalGradient {
            (start, end, horiz) = (top, bot, false)
        } else {
            (start, end, horiz) = (all, all, true)
        }
        let midBg = ((start.r + end.r) * 0.5, (start.g + end.g) * 0.5, (start.b + end.b) * 0.5)
        let isDark = !PixelColorSampler.prefersDarkForeground(red: midBg.0, green: midBg.1, blue: midBg.2)

        let modeLum = PixelColorSampler.relativeLuminance(red: midBg.0, green: midBg.1, blue: midBg.2)
        let outlierCount = allSamples.filter {
            abs(PixelColorSampler.relativeLuminance(red: $0.0, green: $0.1, blue: $0.2) - modeLum) > 0.18
        }.count
        let isComplex = Double(outlierCount) / Double(max(1, allSamples.count)) > 0.35

        // Dense interior ink scan for faithful foreground color (both chromatic and neutral grays)
        // plus tight pixel ink bounds that reject inflated Vision padding and faint badge overhang.
        var fgWithDist: [(color: (Double, Double, Double), dist: Double, x: Int, y: Int)] = []
        let rowSteps = min(max(8, spanY), 24)
        let colSteps = min(max(16, spanX), 48)
        var peakDist = 0.0
        for row in 0...rowSteps {
            let py = max(0, min(height - 1, minY + spanY * row / max(1, rowSteps)))
            for col in 0...colSteps {
                let px = max(0, min(width - 1, minX + spanX * col / max(1, colSteps)))
                let c = pixel(px, py)
                let dist = abs(c.0 - midBg.0) + abs(c.1 - midBg.1) + abs(c.2 - midBg.2)
                if dist > 0.10 {
                    fgWithDist.append((c, dist, px, py))
                    if dist > peakDist {
                        peakDist = dist
                    }
                }
            }
        }

        let sortedInk = fgWithDist.sorted { $0.dist > $1.dist }
        let coreInkCount = max(1, sortedInk.count / 5)
        let coreInk = sortedInk.isEmpty ? [] : Array(sortedInk.prefix(coreInkCount)).map(\.color)
        let allInkColors = fgWithDist.map(\.color)
        let fgMedian = sampledInkColor(allInk: allInkColors, coreInk: coreInk)

        var tightInkRectNorm: CGRect?
        var exactBoundsPx: (minX: Int, maxX: Int, minY: Int, maxY: Int)?
        if peakDist > 0.16 && fgWithDist.count >= 4 {
            // Keep tightThreshold low enough that muted/anti-aliased strokes and secondary suffixes
            // inside the same block are always enclosed and erased (never left behind as ghost pixels).
            let tightThreshold = min(0.24, max(0.08, peakDist * 0.10))
            var tMinX = maxX
            var tMaxX = minX
            var tMinY = maxY
            var tMaxY = minY
            var hitCount = 0
            for sample in fgWithDist where sample.dist >= tightThreshold {
                if sample.x < tMinX { tMinX = sample.x }
                if sample.x > tMaxX { tMaxX = sample.x }
                if sample.y < tMinY { tMinY = sample.y }
                if sample.y > tMaxY { tMaxY = sample.y }
                hitCount += 1
            }
            if hitCount >= 4 && tMaxX > tMinX && tMaxY > tMinY {
                // Refine tight bounds at 1px vertical & horizontal resolution around the detected core
                let refMinY = max(minY, tMinY - max(1, spanY / max(1, rowSteps)))
                let refMaxY = min(maxY, tMaxY + max(1, spanY / max(1, rowSteps)))
                let refMinX = max(minX, tMinX - max(1, spanX / max(1, colSteps)))
                let refMaxX = min(maxX, tMaxX + max(1, spanX / max(1, colSteps)))
                let refineStepX = max(1, (refMaxX - refMinX) / 80)
                let refineStepY = max(1, (refMaxY - refMinY) / 48)
                var exactMinX = refMaxX
                var exactMaxX = refMinX
                var exactMinY = refMaxY
                var exactMaxY = refMinY
                var exactHits = 0
                var yCursor = refMinY
                while yCursor <= refMaxY {
                    var xCursor = refMinX
                    while xCursor <= refMaxX {
                        let c = pixel(xCursor, yCursor)
                        let d = abs(c.0 - midBg.0) + abs(c.1 - midBg.1) + abs(c.2 - midBg.2)
                        if d >= tightThreshold {
                            if xCursor < exactMinX { exactMinX = xCursor }
                            if xCursor > exactMaxX { exactMaxX = xCursor }
                            if yCursor < exactMinY { exactMinY = yCursor }
                            if yCursor > exactMaxY { exactMaxY = yCursor }
                            exactHits += 1
                        }
                        xCursor += refineStepX
                    }
                    yCursor += refineStepY
                }
                if exactHits >= 4 && exactMaxX > exactMinX && exactMaxY > exactMinY {
                    exactBoundsPx = (exactMinX, exactMaxX, exactMinY, exactMaxY)
                    tightInkRectNorm = CGRect(
                        x: Double(exactMinX) / Double(width),
                        y: Double(exactMinY) / Double(height),
                        width: Double(exactMaxX - exactMinX + 1) / Double(width),
                        height: Double(exactMaxY - exactMinY + 1) / Double(height)
                    )
                }
            }
        }

        let isBoldSource = detectBoldStrokeWeight(
            pixel: pixel,
            bounds: exactBoundsPx,
            bg: midBg,
            peakDist: peakDist,
            isComplex: isComplex
        )

        let rayMinX = tightInkRectNorm.map { Int(($0.minX * w).rounded(.down)) } ?? minX
        let rayMaxX = tightInkRectNorm.map { Int(($0.maxX * w).rounded(.up)) } ?? maxX
        let rayMinY = tightInkRectNorm.map { Int(($0.minY * h).rounded(.down)) } ?? minY
        let rayMaxY = tightInkRectNorm.map { Int(($0.maxY * h).rounded(.up)) } ?? maxY

        let corridor = raycastFreeCorridor(
            pixel: pixel,
            width: width,
            height: height,
            minX: rayMinX,
            maxX: rayMaxX,
            minY: rayMinY,
            maxY: rayMaxY,
            bg: midBg,
            allRects: allRects,
            index: index
        )
        let freeLeftNorm = max(0.0, min(Double(normalizedRect.minX), Double(corridor.leftPx) / Double(width)))
        let freeRightNorm = min(1.0, max(Double(tightInkRectNorm?.maxX ?? normalizedRect.maxX), Double(corridor.rightPx) / Double(width)))
        let freeBottomNorm = min(1.0, max(Double(normalizedRect.maxY), Double(corridor.bottomPx) / Double(height)))

        let leftSpace = Double(normalizedRect.minX) - freeLeftNorm
        let rightSpace = freeRightNorm - Double(normalizedRect.maxX)
        let sourceAlignment: TranslationTextAlignment
        if leftSpace > 0.01 && rightSpace > 0.01
            && abs(leftSpace - rightSpace) <= max(0.025, min(leftSpace, rightSpace) * 0.45)
            && (freeRightNorm - freeLeftNorm) < 0.55 {
            sourceAlignment = .center
        } else if rightSpace < 0.015 && leftSpace > 0.04 {
            sourceAlignment = .right
        } else {
            sourceAlignment = .left
        }

        return BlockSurfaceProfile(
            startR: start.r, startG: start.g, startB: start.b,
            endR: end.r, endG: end.g, endB: end.b,
            isHorizontal: horiz, isDark: isDark, isComplex: isComplex,
            fgR: fgMedian?.r, fgG: fgMedian?.g, fgB: fgMedian?.b,
            isBoldSource: isBoldSource,
            freeLeftNormalized: freeLeftNorm,
            freeRightNormalized: freeRightNorm,
            freeBottomNormalized: freeBottomNorm,
            hasMeasuredFreeSpace: true,
            bottomBlockedByPixelBorder: corridor.bottomHitPixelBorder,
            sourceAlignment: sourceAlignment,
            tightInkRectNormalized: tightInkRectNorm
        )
    }

    private static func detectBoldStrokeWeight(
        pixel: (Int, Int) -> (Double, Double, Double),
        bounds: (minX: Int, maxX: Int, minY: Int, maxY: Int)?,
        bg: (Double, Double, Double),
        peakDist: Double,
        isComplex: Bool
    ) -> Bool {
        guard !isComplex, peakDist >= 0.32, let b = bounds else {
            return false
        }
        let tightW = b.maxX - b.minX + 1
        let tightH = b.maxY - b.minY + 1
        // Only estimate bold stroke width on single-line-like boxes with enough resolution
        guard tightH >= 12, tightW >= 18, Double(tightW) / Double(tightH) >= 1.2 else {
            return false
        }
        let coreThreshold = max(0.24, peakDist * 0.48)
        let bandStartY = b.minY + (tightH * 22) / 100
        let bandEndY = b.minY + (tightH * 78) / 100
        let rowStep = max(1, (bandEndY - bandStartY) / 14)
        let maxStemWidth = max(3, Int((Double(tightH) * 0.45).rounded()))

        var stemRuns: [Int] = []
        var corePixels = 0
        var scannedPixels = 0
        var y = bandStartY
        while y <= bandEndY {
            var currentRun = 0
            for x in b.minX...b.maxX {
                let c = pixel(x, y)
                let dist = abs(c.0 - bg.0) + abs(c.1 - bg.1) + abs(c.2 - bg.2)
                scannedPixels += 1
                if dist >= coreThreshold {
                    corePixels += 1
                    currentRun += 1
                } else {
                    if currentRun >= 1 && currentRun <= maxStemWidth {
                        stemRuns.append(currentRun)
                    }
                    currentRun = 0
                }
            }
            if currentRun >= 1 && currentRun <= maxStemWidth {
                stemRuns.append(currentRun)
            }
            y += rowStep
        }
        guard stemRuns.count >= 8, scannedPixels > 0 else {
            return false
        }
        stemRuns.sort()
        let medianStem = Double(stemRuns[stemRuns.count / 2])
        let p75Stem = Double(stemRuns[(stemRuns.count * 3) / 4])
        let strokeRatio = (medianStem * 0.65 + p75Stem * 0.35) / Double(tightH)
        let inkDensity = Double(corePixels) / Double(scannedPixels)
        return (strokeRatio >= 0.145 && inkDensity >= 0.22) || (strokeRatio >= 0.175 && inkDensity >= 0.16)
    }

    private static func raycastFreeCorridor(
        pixel: (Int, Int) -> (Double, Double, Double),
        width: Int,
        height: Int,
        minX: Int,
        maxX: Int,
        minY: Int,
        maxY: Int,
        bg: (Double, Double, Double),
        allRects: [CGRect],
        index: Int
    ) -> (leftPx: Int, rightPx: Int, bottomPx: Int, bottomHitPixelBorder: Bool) {
        let spanY = max(1, maxY - minY)
        let spanX = max(1, maxX - minX)
        let probeYs = [15, 32, 50, 68, 85].map { max(0, min(height - 1, minY + spanY * $0 / 100)) }
        let probeXs = [15, 32, 50, 68, 85].map { max(0, min(width - 1, minX + spanX * $0 / 100)) }
        @inline(__always)
        func matchesBg(_ c: (Double, Double, Double)) -> Bool {
            abs(c.0 - bg.0) + abs(c.1 - bg.1) + abs(c.2 - bg.2) <= 0.055
        }
        let step = max(1, width / 1200)
        let inset = 4

        var leftLimit = 0
        var rightLimit = width
        var bottomLimit = height
        let selfRect = allRects[index]
        for (j, sib) in allRects.enumerated() where j != index {
            let vOverlap = min(sib.maxY, selfRect.maxY) - max(sib.minY, selfRect.minY)
            if vOverlap > min(sib.height, selfRect.height) * 0.25 {
                if sib.maxX <= selfRect.minX {
                    leftLimit = max(leftLimit, Int((Double(sib.maxX) * Double(width)).rounded(.up)) + 6)
                }
                if sib.minX >= selfRect.maxX {
                    rightLimit = min(rightLimit, Int((Double(sib.minX) * Double(width)).rounded(.down)) - 6)
                }
            }
            let hOverlap = min(sib.maxX, selfRect.maxX) - max(sib.minX, selfRect.minX)
            if hOverlap > 0.01 && sib.minY >= selfRect.maxY {
                bottomLimit = min(bottomLimit, Int((Double(sib.minY) * Double(height)).rounded(.down)) - 4)
            }
        }

        var leftPx = max(leftLimit, minX - inset)
        var x = max(0, minX - inset - step)
        while x >= leftLimit {
            if probeYs.contains(where: { !matchesBg(pixel(x, $0)) }) {
                leftPx = min(minX, x + inset + step)
                break
            }
            leftPx = x
            x -= step
        }

        var rightPx = min(rightLimit, maxX + inset)
        x = min(width - 1, maxX + inset + step)
        while x < rightLimit {
            if probeYs.contains(where: { !matchesBg(pixel(x, $0)) }) {
                rightPx = max(maxX, x - inset - step)
                break
            }
            rightPx = x + 1
            x += step
        }

        var bottomPx = min(bottomLimit, maxY + inset)
        var bottomHitPixelBorder = false
        var y = min(height - 1, maxY + inset + step)
        while y < bottomLimit {
            if probeXs.contains(where: { !matchesBg(pixel($0, y)) }) {
                bottomPx = max(maxY, y - inset - step)
                bottomHitPixelBorder = true
                break
            }
            bottomPx = y + 1
            y += step
        }
        return (min(minX, leftPx), max(maxX, rightPx), max(maxY, bottomPx), bottomHitPixelBorder)
    }

    private static func sampledInkColor(
        allInk: [(Double, Double, Double)],
        coreInk: [(Double, Double, Double)]
    ) -> (r: Double, g: Double, b: Double)? {
        guard !coreInk.isEmpty, !allInk.isEmpty else { return nil }
        var chromaticAllCount = 0
        for c in allInk {
            let maxC = max(c.0, max(c.1, c.2))
            let minC = min(c.0, min(c.1, c.2))
            let delta = maxC - minC
            let sat = maxC > 0.001 ? delta / maxC : 0
            if sat >= 0.25 && maxC >= 0.15 && delta > 0.06 {
                chromaticAllCount += 1
            }
        }
        let chromaticRatio = Double(chromaticAllCount) / Double(allInk.count)
        if chromaticRatio >= 0.12 {
            // Either a pure chromatic block (e.g. blue link) or mixed neutral+chromatic prose (rejected -> nil)
            return uniformHueInkColor(from: coreInk)
        }

        // Pure neutral / grayscale / subtle-charcoal text (e.g. #848485 muted headers, #3F3F47 nav items)
        let lums = coreInk.map { PixelColorSampler.relativeLuminance(red: $0.0, green: $0.1, blue: $0.2) }.sorted()
        let p25 = lums[lums.count / 4]
        let p75 = lums[(lums.count * 3) / 4]
        guard (p75 - p25) <= 0.18 else { return nil }

        let m = coreInk.count / 2
        let r = coreInk.map(\.0).sorted()[m]
        let g = coreInk.map(\.1).sorted()[m]
        let b = coreInk.map(\.2).sorted()[m]
        return (r, g, b)
    }

    private static func uniformHueInkColor(from coreInk: [(Double, Double, Double)]) -> (r: Double, g: Double, b: Double)? {
        guard !coreInk.isEmpty else { return nil }
        var hues: [Double] = []
        hues.reserveCapacity(coreInk.count)
        for c in coreInk {
            let maxC = max(c.0, max(c.1, c.2))
            let minC = min(c.0, min(c.1, c.2))
            let delta = maxC - minC
            let sat = maxC > 0.001 ? delta / maxC : 0
            if sat >= 0.25 && maxC >= 0.15 && delta > 0.001 {
                let hueDeg: Double
                if maxC == c.0 {
                    hueDeg = 60.0 * (((c.1 - c.2) / delta).truncatingRemainder(dividingBy: 6.0))
                } else if maxC == c.1 {
                    hueDeg = 60.0 * (((c.2 - c.0) / delta) + 2.0)
                } else {
                    hueDeg = 60.0 * (((c.0 - c.1) / delta) + 4.0)
                }
                let rad = ((hueDeg < 0 ? hueDeg + 360.0 : hueDeg) * .pi) / 180.0
                hues.append(rad)
            }
        }
        guard Double(hues.count) / Double(coreInk.count) >= 0.75 else {
            return nil
        }
        let meanCos = hues.reduce(0.0) { $0 + cos($1) } / Double(hues.count)
        let meanSin = hues.reduce(0.0) { $0 + sin($1) } / Double(hues.count)
        let resultant = hypot(meanCos, meanSin)
        guard resultant >= 0.88 else { return nil }

        let m = coreInk.count / 2
        return (coreInk.map(\.0).sorted()[m], coreInk.map(\.1).sorted()[m], coreInk.map(\.2).sorted()[m])
    }

    public static func sampleBlockSurfaceProfile(image: CGImage, normalizedRect: CGRect) -> (
        startR: Double, startG: Double, startB: Double,
        endR: Double, endG: Double, endB: Double,
        isHorizontal: Bool, isDark: Bool, isComplex: Bool
    ) {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        guard w > 0, h > 0 else { return (0.98, 0.98, 0.98, 0.98, 0.98, 0.98, true, false, false) }
        let minX = Int((normalizedRect.minX * w).rounded(.down)), maxX = Int((normalizedRect.maxX * w).rounded(.up))
        let minY = Int((normalizedRect.minY * h).rounded(.down)), maxY = Int((normalizedRect.maxY * h).rounded(.up))
        let topY = max(0, min(image.height - 1, minY - 4)), botY = max(0, min(image.height - 1, maxY + 4))
        let leftX = max(0, min(image.width - 1, minX - 4)), rightX = max(0, min(image.width - 1, maxX + 4))
        let spanX = max(1, maxX - minX), spanY = max(1, maxY - minY)

        func sampleEdge(_ pts: [(Int, Int)]) -> [(Double, Double, Double)] {
            pts.compactMap { px, py in
                PixelColorSampler.sample(from: image, pixelX: px, pixelY: py).map { (Double($0.red) / 255, Double($0.green) / 255, Double($0.blue) / 255) }
            }
        }
        func median(_ samples: [(Double, Double, Double)]) -> (r: Double, g: Double, b: Double)? {
            guard !samples.isEmpty else { return nil }
            let m = samples.count / 2
            return (samples.map(\.0).sorted()[m], samples.map(\.1).sorted()[m], samples.map(\.2).sorted()[m])
        }

        let ys = (0...8).map { max(0, min(image.height - 1, minY + spanY * $0 / 8)) }
        let xs = (0...8).map { max(0, min(image.width - 1, minX + spanX * $0 / 8)) }
        let lS = sampleEdge(ys.map { (leftX, $0) }), rS = sampleEdge(ys.map { (rightX, $0) })
        let tS = sampleEdge(xs.map { ($0, topY) }), bS = sampleEdge(xs.map { ($0, botY) })
        let allSamples = lS + rS + tS + bS
        let all = median(allSamples) ?? (0.98, 0.98, 0.98)
        let left = median(lS) ?? all, right = median(rS) ?? all, top = median(tS) ?? all, bot = median(bS) ?? all

        let hDiff = abs(left.r - right.r) + abs(left.g - right.g) + abs(left.b - right.b)
        let vDiff = abs(top.r - bot.r) + abs(top.g - bot.g) + abs(top.b - bot.b)
        let (start, end, horiz): ((r: Double, g: Double, b: Double), (r: Double, g: Double, b: Double), Bool) =
            (hDiff > 0.03 || vDiff > 0.03) ? (hDiff >= vDiff ? (left, right, true) : (top, bot, false)) : (all, all, true)
        let isDark = !PixelColorSampler.prefersDarkForeground(red: (start.r + end.r) * 0.5, green: (start.g + end.g) * 0.5, blue: (start.b + end.b) * 0.5)

        let sortedByLum = allSamples.sorted {
            PixelColorSampler.relativeLuminance(red: $0.0, green: $0.1, blue: $0.2)
                < PixelColorSampler.relativeLuminance(red: $1.0, green: $1.1, blue: $1.2)
        }
        let trim = max(1, sortedByLum.count / 5)
        let coreSamples = sortedByLum.count > trim * 2 ? Array(sortedByLum[trim..<(sortedByLum.count - trim)]) : sortedByLum
        let lums = coreSamples.map { PixelColorSampler.relativeLuminance(red: $0.0, green: $0.1, blue: $0.2) }
        let lumSpread = (lums.max() ?? 0) - (lums.min() ?? 0)
        let rgbSpread = ((coreSamples.map(\.0).max() ?? 0) - (coreSamples.map(\.0).min() ?? 0))
            + ((coreSamples.map(\.1).max() ?? 0) - (coreSamples.map(\.1).min() ?? 0))
            + ((coreSamples.map(\.2).max() ?? 0) - (coreSamples.map(\.2).min() ?? 0))
        let isComplex = lumSpread > 0.22 || rgbSpread > 0.38
        return (start.r, start.g, start.b, end.r, end.g, end.b, horiz, isDark, isComplex)
    }
}
