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
    public let isDisplayP3: Bool
    public let protectedBoxesNormalized: [CGRect]
    public let measuredContainerMinX: Double?
    public let measuredContainerMaxX: Double?
    public let isCleanUniformSurface: Bool
    public let strokeInkConfidence: Double

    init(
        startR: Double, startG: Double, startB: Double, endR: Double, endG: Double, endB: Double,
        isHorizontal: Bool, isDark: Bool, isComplex: Bool, fgR: Double?, fgG: Double?, fgB: Double?,
        isBoldSource: Bool, freeLeftNormalized: Double, freeRightNormalized: Double, freeBottomNormalized: Double,
        hasMeasuredFreeSpace: Bool, bottomBlockedByPixelBorder: Bool, sourceAlignment: TranslationTextAlignment,
        tightInkRectNormalized: CGRect?, isDisplayP3: Bool = false,
        protectedBoxesNormalized: [CGRect] = [],
        measuredContainerMinX: Double? = nil,
        measuredContainerMaxX: Double? = nil,
        isCleanUniformSurface: Bool = false,
        strokeInkConfidence: Double = 0.0
    ) {
        self.startR = startR; self.startG = startG; self.startB = startB
        self.endR = endR; self.endG = endG; self.endB = endB
        self.isHorizontal = isHorizontal; self.isDark = isDark; self.isComplex = isComplex
        self.fgR = fgR; self.fgG = fgG; self.fgB = fgB; self.isBoldSource = isBoldSource
        self.freeLeftNormalized = freeLeftNormalized; self.freeRightNormalized = freeRightNormalized
        self.freeBottomNormalized = freeBottomNormalized; self.hasMeasuredFreeSpace = hasMeasuredFreeSpace
        self.bottomBlockedByPixelBorder = bottomBlockedByPixelBorder; self.sourceAlignment = sourceAlignment
        self.tightInkRectNormalized = tightInkRectNormalized; self.isDisplayP3 = isDisplayP3
        self.protectedBoxesNormalized = protectedBoxesNormalized
        self.measuredContainerMinX = measuredContainerMinX
        self.measuredContainerMaxX = measuredContainerMaxX
        self.isCleanUniformSurface = isCleanUniformSurface
        self.strokeInkConfidence = strokeInkConfidence
    }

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
    @TaskLocal internal static var surfaceProfilesOverride: (@Sendable (CGImage, [CGRect]) async -> [BlockSurfaceProfile])? = nil

    private struct DirectSurfaceBuffer {
        let data: CFData
        let ptr: UnsafePointer<UInt8>
        let bytesPerRow: Int
        let isBGRA: Bool
        let alphaOffset: Int?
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
        if let surfaceProfilesOverride {
            return await surfaceProfilesOverride(image, rects)
        }
        return sampleSurfaceProfilesSync(image: image, rects: rects)
    }

    private static func sampleSurfaceProfilesSync(image: CGImage, rects: [CGRect]) -> [BlockSurfaceProfile] {
        guard !rects.isEmpty, image.width > 0, image.height > 0, !Task.isCancelled else {
            return Array(repeating: .defaultLight, count: rects.count)
        }
        let isDisplayP3 = image.colorSpace?.name == CGColorSpace.displayP3
        if let direct = directSurfaceBuffer(for: image) {
            return collectSurfaceProfiles(
                bytes: direct.ptr, bytesPerRow: direct.bytesPerRow, isBGRA: direct.isBGRA,
                alphaOffset: direct.alphaOffset, width: image.width, height: image.height,
                rects: rects, isDisplayP3: isDisplayP3
            )
        }
        let scale = min(1.0, 2048.0 / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        let sourceSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: sourceSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        if context == nil, sourceSpace.name != CGColorSpace.displayP3 {
            context = CGContext(
                data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        }
        guard let context else { return Array(repeating: .defaultLight, count: rects.count) }
        context.interpolationQuality = .none
        guard !Task.isCancelled else { return Array(repeating: .defaultLight, count: rects.count) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes.withUnsafeBufferPointer { raw in
            guard let base = raw.baseAddress else { return Array(repeating: .defaultLight, count: rects.count) }
            return collectSurfaceProfiles(
                bytes: base, bytesPerRow: width * 4, isBGRA: false, alphaOffset: 3,
                width: width, height: height, rects: rects, isDisplayP3: isDisplayP3
            )
        }
    }

    private static func collectSurfaceProfiles(
        bytes: UnsafePointer<UInt8>, bytesPerRow: Int, isBGRA: Bool, alphaOffset: Int?,
        width: Int, height: Int, rects: [CGRect], isDisplayP3: Bool
    ) -> [BlockSurfaceProfile] {
        var profiles: [BlockSurfaceProfile] = []
        profiles.reserveCapacity(rects.count)
        for index in rects.indices {
            if Task.isCancelled { return Array(repeating: .defaultLight, count: rects.count) }
            profiles.append(sampleSurfaceProfile(
                inBuffer: bytes, bytesPerRow: bytesPerRow, isBGRA: isBGRA, alphaOffset: alphaOffset,
                width: width, height: height, normalizedRect: rects[index], allRects: rects,
                index: index, isDisplayP3: isDisplayP3
            ))
        }
        return profiles
    }

    private static func directSurfaceBuffer(for image: CGImage) -> DirectSurfaceBuffer? {
        guard image.width <= 2048,
              image.height <= 2048,
              image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              let colorSpaceName = image.colorSpace?.name,
              colorSpaceName == CGColorSpace.sRGB || colorSpaceName == CGColorSpace.displayP3,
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
        let alphaOffset: Int? = if alpha == .premultipliedFirst || alpha == .first { 0 }
            else if alpha == .premultipliedLast || alpha == .last { 3 }
            else { nil }
        return DirectSurfaceBuffer(
            data: data, ptr: ptr, bytesPerRow: image.bytesPerRow, isBGRA: isBGRA, alphaOffset: alphaOffset
        )
    }

    private static func sampleSurfaceProfile(
        inBuffer bytes: UnsafePointer<UInt8>,
        bytesPerRow: Int,
        isBGRA: Bool,
        alphaOffset: Int?,
        width: Int,
        height: Int,
        normalizedRect: CGRect,
        allRects: [CGRect],
        index: Int,
        isDisplayP3: Bool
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
        func alpha(_ x: Int, _ y: Int) -> Double {
            guard let alphaOffset else { return 1.0 }
            let cx = max(0, min(width - 1, x)), cy = max(0, min(height - 1, y))
            return Double(bytes[cy &* bytesPerRow &+ cx &* 4 &+ alphaOffset]) / 255.0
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

        func trimmed(_ samples: [(Double, Double, Double)]) -> [(Double, Double, Double)] {
            guard samples.count >= 5, let middle = median(samples) else { return samples }
            let ranked = samples.map { sample -> (sample: (Double, Double, Double), distance: Double) in
                let distance = abs(sample.0 - middle.r) + abs(sample.1 - middle.g) + abs(sample.2 - middle.b)
                return (sample, distance)
            }
            return ranked.sorted { $0.distance < $1.distance }.prefix(samples.count - samples.count / 5).map(\.sample)
        }

        let ys = (0...8).map { max(0, min(height - 1, minY + spanY * $0 / 8)) }
        let xs = (0...8).map { max(0, min(width - 1, minX + spanX * $0 / 8)) }
        let lS: [(Double, Double, Double)]
        let rS: [(Double, Double, Double)]
        let tS: [(Double, Double, Double)]
        let bS: [(Double, Double, Double)]
        if FeatureFlags.shared.isEnabled(.translationSceneV2) {
            var siblingPxRects: [(x0: Int, x1: Int, y0: Int, y1: Int)] = []
            siblingPxRects.reserveCapacity(max(0, allRects.count - 1))
            for (j, sib) in allRects.enumerated() where j != index {
                siblingPxRects.append((
                    Int((sib.minX * w).rounded(.down)) - 2,
                    Int((sib.maxX * w).rounded(.up)) + 2,
                    Int((sib.minY * h).rounded(.down)) - 2,
                    Int((sib.maxY * h).rounded(.up)) + 2
                ))
            }
            func isBorderSampleValid(_ px: Int, _ py: Int) -> Bool {
                if alpha(px, py) < 0.92 { return false }
                for r in siblingPxRects {
                    if px >= r.x0 && px <= r.x1 && py >= r.y0 && py <= r.y1 {
                        return false
                    }
                }
                return true
            }
            lS = ys.compactMap { isBorderSampleValid(leftX, $0) ? pixel(leftX, $0) : nil }
            rS = ys.compactMap { isBorderSampleValid(rightX, $0) ? pixel(rightX, $0) : nil }
            tS = xs.compactMap { isBorderSampleValid($0, topY) ? pixel($0, topY) : nil }
            bS = xs.compactMap { isBorderSampleValid($0, botY) ? pixel($0, botY) : nil }
        } else {
            lS = ys.compactMap { alpha(leftX, $0) >= 0.92 ? pixel(leftX, $0) : nil }
            rS = ys.compactMap { alpha(rightX, $0) >= 0.92 ? pixel(rightX, $0) : nil }
            tS = xs.compactMap { alpha($0, topY) >= 0.92 ? pixel($0, topY) : nil }
            bS = xs.compactMap { alpha($0, botY) >= 0.92 ? pixel($0, botY) : nil }
        }
        let allSamples = lS + rS + tS + bS
        let all = modeColor(trimmed(allSamples)) ?? (1.0, 1.0, 1.0)
        let left = modeColor(trimmed(lS)) ?? all
        let right = modeColor(trimmed(rS)) ?? all
        let top = modeColor(trimmed(tS)) ?? all
        let bot = modeColor(trimmed(bS)) ?? all

        @inline(__always)
        func colorDiff(_ a: (r: Double, g: Double, b: Double), _ b: (r: Double, g: Double, b: Double)) -> Double {
            abs(a.r - b.r) + abs(a.g - b.g) + abs(a.b - b.b)
        }

        let hDiff = colorDiff(left, right)
        let vDiff = colorDiff(top, bot)

        let (start, end, horiz): ((r: Double, g: Double, b: Double), (r: Double, g: Double, b: Double), Bool)
        if max(hDiff, vDiff) > 0.36 {
            (start, end, horiz) = hDiff >= vDiff ? (left, right, true) : (top, bot, false)
        } else {
            (start, end, horiz) = (all, all, true)
        }
        let midBg = ((start.r + end.r) * 0.5, (start.g + end.g) * 0.5, (start.b + end.b) * 0.5)
        let isDark = !PixelColorSampler.prefersDarkForeground(red: midBg.0, green: midBg.1, blue: midBg.2)

        let modeLum = PixelColorSampler.relativeLuminance(red: midBg.0, green: midBg.1, blue: midBg.2)
        let outlierCount = allSamples.filter {
            abs(PixelColorSampler.relativeLuminance(red: $0.0, green: $0.1, blue: $0.2) - modeLum) > 0.18
        }.count
        let hasComplexEdges = Double(outlierCount) / Double(max(1, allSamples.count)) > 0.35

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

        let interiorCoverage = Double(fgWithDist.count) / Double((rowSteps + 1) * (colSteps + 1))
        let sortedInk = fgWithDist.sorted { $0.dist > $1.dist }
        let coreInkCount = max(1, sortedInk.count / 5)
        let coreInk = sortedInk.isEmpty ? [] : Array(sortedInk.prefix(coreInkCount)).map(\.color)
        let allInkColors = fgWithDist.map(\.color)
        let fgMedian = sampledInkColor(allInk: allInkColors, coreInk: coreInk)
        let isComplex = hasComplexEdges || (peakDist > 0.45 && interiorCoverage > 0.38 && fgMedian == nil)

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

        var finalStart = start
        var finalEnd = end
        var finalIsDark = isDark
        var finalFg = fgMedian
        var finalIsComplex = isComplex
        var finalTightRect = tightInkRectNorm
        var protectedBoxes: [CGRect] = []
        var containerMinX: Double?
        var containerMaxX: Double?
        var isCleanUniformSurface = false
        var strokeInkConfidence = 0.0

        // Global Invariant B: Before declaring a compact button/pill complex from wide `pad` sampling
        // (which can cross a pill border or adjacent icon), inspect a close 1–2px perimeter ring.
        var verifiedCleanCloseRing = false
        if isComplex {
            let closePad = width >= 1600 ? 2 : 1
            let cTopY = max(0, min(height - 1, minY - closePad))
            let cBotY = max(0, min(height - 1, maxY + closePad))
            let cLeftX = max(0, min(width - 1, minX - closePad))
            let cRightX = max(0, min(width - 1, maxX + closePad))
            let cXs = (0...10).map { max(0, min(width - 1, minX + spanX * $0 / 10)) }
            let cYs = (0...6).map { max(0, min(height - 1, minY + spanY * $0 / 6)) }
            var closeRing: [(Double, Double, Double)] = []
            closeRing.reserveCapacity(36)
            for cx in cXs {
                if alpha(cx, cTopY) >= 0.92 { closeRing.append(pixel(cx, cTopY)) }
                if alpha(cx, cBotY) >= 0.92 { closeRing.append(pixel(cx, cBotY)) }
            }
            for cy in cYs {
                if alpha(cLeftX, cy) >= 0.92 { closeRing.append(pixel(cLeftX, cy)) }
                if alpha(cRightX, cy) >= 0.92 { closeRing.append(pixel(cRightX, cy)) }
            }
            if closeRing.count >= 12, let closeMode = modeColor(closeRing) {
                let ringMatch = closeRing.filter { colorDiff($0, closeMode) <= 0.05 }.count
                if Double(ringMatch) / Double(closeRing.count) >= 0.85 {
                    let totalInteriorCells = (rowSteps + 1) * (colSteps + 1)
                    var interiorBgMatch = 0
                    for row in 0...rowSteps {
                        let py = max(0, min(height - 1, minY + spanY * row / max(1, rowSteps)))
                        for col in 0...colSteps {
                            let px = max(0, min(width - 1, minX + spanX * col / max(1, colSteps)))
                            if colorDiff(pixel(px, py), closeMode) <= 0.06 {
                                interiorBgMatch += 1
                            }
                        }
                    }
                    if Double(interiorBgMatch) / Double(max(1, totalInteriorCells)) >= 0.35 {
                        verifiedCleanCloseRing = true
                        finalStart = closeMode
                        finalEnd = closeMode
                        finalIsDark = !PixelColorSampler.prefersDarkForeground(red: closeMode.r, green: closeMode.g, blue: closeMode.b)
                        finalIsComplex = false
                        isCleanUniformSurface = true
                    }
                }
            }
        }

        if FeatureFlags.shared.isEnabled(.translationSceneV2) {
            let decomp = TranslationSceneDecomposer.decompose(
                bytes: bytes,
                bytesPerRow: bytesPerRow,
                isBGRA: isBGRA,
                alphaOffset: alphaOffset,
                width: width,
                height: height,
                normalizedRect: normalizedRect,
                allRects: allRects,
                index: index,
                midBg: verifiedCleanCloseRing ? finalStart : midBg,
                exteriorSamples: allSamples,
                isDisplayP3: isDisplayP3
            )
            protectedBoxes = decomp.protectedBoxesNormalized
            containerMinX = decomp.measuredContainerMinX
            containerMaxX = decomp.measuredContainerMaxX
            isCleanUniformSurface = isCleanUniformSurface || decomp.isCleanUniformSurface
            strokeInkConfidence = decomp.strokeInkConfidence
            if let decompTight = decomp.tightTextRectNormalized {
                finalTightRect = decompTight
                exactBoundsPx = (
                    minX: max(0, min(width - 1, Int((decompTight.minX * w).rounded(.down)))),
                    maxX: max(0, min(width - 1, Int((decompTight.maxX * w).rounded(.up)) - 1)),
                    minY: max(0, min(height - 1, Int((decompTight.minY * h).rounded(.down)))),
                    maxY: max(0, min(height - 1, Int((decompTight.maxY * h).rounded(.up)) - 1))
                )
            }
            if decomp.strokeInkConfidence >= 0.4, let strokeInk = decomp.strokeInkRGB {
                finalFg = strokeInk
            } else if !decomp.protectedBoxesNormalized.isEmpty {
                finalFg = decomp.strokeInkRGB
            }
            if decomp.hasComplexBackdrop {
                finalIsComplex = true
                isCleanUniformSurface = false
            } else if decomp.isCleanUniformSurface {
                finalIsComplex = false
                if !verifiedCleanCloseRing, let cleanBg = decomp.cleanSurfaceRGB, max(hDiff, vDiff) <= 0.36 {
                    finalStart = cleanBg
                    finalEnd = cleanBg
                    finalIsDark = !PixelColorSampler.prefersDarkForeground(red: cleanBg.r, green: cleanBg.g, blue: cleanBg.b)
                }
            }
        }

        let isBoldSource = detectBoldStrokeWeight(
            pixel: pixel,
            bounds: exactBoundsPx,
            bg: midBg,
            peakDist: peakDist,
            isComplex: finalIsComplex
        )

        let rayMinX = finalTightRect.map { Int(($0.minX * w).rounded(.down)) } ?? minX
        let rayMaxX = finalTightRect.map { Int(($0.maxX * w).rounded(.up)) } ?? maxX
        let rayMinY = finalTightRect.map { Int(($0.minY * h).rounded(.down)) } ?? minY
        let rayMaxY = finalTightRect.map { Int(($0.maxY * h).rounded(.up)) } ?? maxY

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
        let freeRightNorm = min(1.0, max(Double(finalTightRect?.maxX ?? normalizedRect.maxX), Double(corridor.rightPx) / Double(width)))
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
            startR: finalStart.r, startG: finalStart.g, startB: finalStart.b,
            endR: finalEnd.r, endG: finalEnd.g, endB: finalEnd.b,
            isHorizontal: horiz, isDark: finalIsDark, isComplex: finalIsComplex,
            fgR: finalFg?.r, fgG: finalFg?.g, fgB: finalFg?.b,
            isBoldSource: isBoldSource,
            freeLeftNormalized: freeLeftNorm,
            freeRightNormalized: freeRightNorm,
            freeBottomNormalized: freeBottomNorm,
            hasMeasuredFreeSpace: true,
            bottomBlockedByPixelBorder: corridor.bottomHitPixelBorder,
            sourceAlignment: sourceAlignment,
            tightInkRectNormalized: finalTightRect,
            isDisplayP3: isDisplayP3,
            protectedBoxesNormalized: protectedBoxes,
            measuredContainerMinX: containerMinX,
            measuredContainerMaxX: containerMaxX,
            isCleanUniformSurface: isCleanUniformSurface,
            strokeInkConfidence: strokeInkConfidence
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
        let profile = sampleSurfaceProfilesSync(image: image, rects: [normalizedRect])[0]
        return (
            profile.startR, profile.startG, profile.startB,
            profile.endR, profile.endG, profile.endB,
            profile.isHorizontal, profile.isDark, profile.isComplex
        )
    }
}
