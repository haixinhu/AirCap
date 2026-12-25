import CoreFoundationKit
import CoreGraphics
import Foundation
import os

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

    private struct SurfaceBufferView: @unchecked Sendable {
        let bytes: UnsafePointer<UInt8>
        let bytesPerRow: Int
        let isBGRA: Bool
        let alphaOffset: Int?
        let width: Int
        let height: Int
        let isDisplayP3: Bool
        let rects: [CGRect]
        let pxRects: [(minX: Int, maxX: Int, minY: Int, maxY: Int)]
        let resScale: Double
    }

    private struct SurfaceProfileOutputBox: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<BlockSurfaceProfile>
    }

    private struct Component {
        var minX: Int
        var maxX: Int
        var minY: Int
        var maxY: Int
        var count: Int
        var sumR: Double
        var sumG: Double
        var sumB: Double

        var width: Int { maxX - minX + 1 }
        var height: Int { maxY - minY + 1 }
        var fillRatio: Double { Double(count) / Double(max(1, width * height)) }
        var aspect: Double { Double(width) / Double(max(1, height)) }
        var meanRGB: (r: Double, g: Double, b: Double) {
            let inv = 1.0 / Double(max(1, count))
            return (sumR * inv, sumG * inv, sumB * inv)
        }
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

    public static func sampleBlockSurfaceProfile(image: CGImage, normalizedRect: CGRect) -> (
        startR: Double, startG: Double, startB: Double,
        endR: Double, endG: Double, endB: Double,
        isHorizontal: Bool, isDark: Bool, isComplex: Bool
    ) {
        let profile = sampleSurfaceProfilesSync(image: image, rects: [normalizedRect], cancelledFlag: nil)[0]
        return (
            profile.startR, profile.startG, profile.startB,
            profile.endR, profile.endG, profile.endB,
            profile.isHorizontal, profile.isDark, profile.isComplex
        )
    }

    @concurrent
    public static func sampleBlockSurfaceProfiles(
        image: CGImage,
        rects: [CGRect]
    ) async -> [BlockSurfaceProfile] {
        if let surfaceProfilesOverride {
            return await surfaceProfilesOverride(image, rects)
        }
        let cancelledFlag = OSAllocatedUnfairLock(initialState: Task.isCancelled)
        return await withTaskCancellationHandler {
            sampleSurfaceProfilesSync(image: image, rects: rects, cancelledFlag: cancelledFlag)
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
        }
    }

    private static func isCancelled(_ flag: OSAllocatedUnfairLock<Bool>?) -> Bool {
        flag?.withLock { $0 } ?? Task.isCancelled
    }

    private static func sampleSurfaceProfilesSync(
        image: CGImage,
        rects: [CGRect],
        cancelledFlag: OSAllocatedUnfairLock<Bool>?
    ) -> [BlockSurfaceProfile] {
        guard !rects.isEmpty, image.width > 0, image.height > 0, !isCancelled(cancelledFlag) else {
            return Array(repeating: .defaultLight, count: rects.count)
        }
        var effectiveIsDisplayP3 = image.colorSpace?.name == CGColorSpace.displayP3
        if let direct = directSurfaceBuffer(for: image) {
            return withExtendedLifetime(direct.data) {
                collectSurfaceProfiles(
                    bytes: direct.ptr, bytesPerRow: direct.bytesPerRow, isBGRA: direct.isBGRA,
                    alphaOffset: direct.alphaOffset, width: image.width, height: image.height,
                    rects: rects, isDisplayP3: effectiveIsDisplayP3, cancelledFlag: cancelledFlag
                )
            }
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
            effectiveIsDisplayP3 = true
            context = CGContext(
                data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        }
        guard let context else { return Array(repeating: .defaultLight, count: rects.count) }
        context.interpolationQuality = .none
        guard !isCancelled(cancelledFlag) else { return Array(repeating: .defaultLight, count: rects.count) }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes.withUnsafeBufferPointer { raw in
            guard let base = raw.baseAddress else { return Array(repeating: .defaultLight, count: rects.count) }
            return collectSurfaceProfiles(
                bytes: base, bytesPerRow: width * 4, isBGRA: false, alphaOffset: 3,
                width: width, height: height, rects: rects, isDisplayP3: effectiveIsDisplayP3, cancelledFlag: cancelledFlag
            )
        }
    }

    private static func directSurfaceBuffer(for image: CGImage) -> DirectSurfaceBuffer? {
        guard image.width <= 8192,
              image.height <= 8192,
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
        // Little-endian BGRA ([B,G,R,A]) and big-endian RGBA ([R,G,B,A]) both store alpha at byte offset 3.
        let alphaOffset: Int? = (alpha == .noneSkipFirst || alpha == .noneSkipLast) ? nil : 3
        return DirectSurfaceBuffer(
            data: data, ptr: ptr, bytesPerRow: image.bytesPerRow, isBGRA: isBGRA, alphaOffset: alphaOffset
        )
    }

    private static func collectSurfaceProfiles(
        bytes: UnsafePointer<UInt8>,
        bytesPerRow: Int,
        isBGRA: Bool,
        alphaOffset: Int?,
        width: Int,
        height: Int,
        rects: [CGRect],
        isDisplayP3: Bool,
        cancelledFlag: OSAllocatedUnfairLock<Bool>?
    ) -> [BlockSurfaceProfile] {
        let w = CGFloat(width)
        let h = CGFloat(height)
        let pxRects: [(minX: Int, maxX: Int, minY: Int, maxY: Int)] = rects.map { r in
            (
                max(0, min(width - 1, Int((r.minX * w).rounded(.down)))),
                max(0, min(width - 1, Int((r.maxX * w).rounded(.up)))),
                max(0, min(height - 1, Int((r.minY * h).rounded(.down)))),
                max(0, min(height - 1, Int((r.maxY * h).rounded(.up))))
            )
        }
        let resScale = max(1.0, Double(max(width, height)) / 2048.0)
        let view = SurfaceBufferView(
            bytes: bytes,
            bytesPerRow: bytesPerRow,
            isBGRA: isBGRA,
            alphaOffset: alphaOffset,
            width: width,
            height: height,
            isDisplayP3: isDisplayP3,
            rects: rects,
            pxRects: pxRects,
            resScale: resScale
        )
        if rects.count < 4 {
            var profiles: [BlockSurfaceProfile] = []
            profiles.reserveCapacity(rects.count)
            for index in rects.indices {
                if isCancelled(cancelledFlag) { return Array(repeating: .defaultLight, count: rects.count) }
                profiles.append(analyzeBlockSurface(view: view, index: index))
            }
            return profiles
        }
        let count = rects.count
        let outPtr = UnsafeMutablePointer<BlockSurfaceProfile>.allocate(capacity: count)
        outPtr.initialize(repeating: .defaultLight, count: count)
        defer {
            outPtr.deinitialize(count: count)
            outPtr.deallocate()
        }
        let outBox = SurfaceProfileOutputBox(ptr: outPtr)
        DispatchQueue.concurrentPerform(iterations: count) { index in
            if isCancelled(cancelledFlag) { return }
            outBox.ptr[index] = analyzeBlockSurface(view: view, index: index)
        }
        if isCancelled(cancelledFlag) {
            return Array(repeating: .defaultLight, count: count)
        }
        return Array(UnsafeBufferPointer(start: outPtr, count: count))
    }

    // 3-stage single-owner pixel pipeline:
    // Stage 1: single dense unobstructed border scan (+ close-ring invariant check) -> surface background & complexity.
    // Stage 2: single interior ROI scan into flat Float grids -> connected components, icon protection, ink color, bold weight.
    // Stage 3: single combined horizontal/vertical raycast -> free layout corridor & bounded container span.
    private static func analyzeBlockSurface(view: SurfaceBufferView, index: Int) -> BlockSurfaceProfile {
        let bytes = view.bytes
        let bytesPerRow = view.bytesPerRow
        let isBGRA = view.isBGRA
        let alphaOffset = view.alphaOffset
        let width = view.width
        let height = view.height
        let normalizedRect = view.rects[index]
        let selfPx = view.pxRects[index]
        let resScale = view.resScale
        let w = CGFloat(width)
        let h = CGFloat(height)

        let roiMinX = selfPx.minX
        let roiMaxX = max(roiMinX, min(width - 1, selfPx.maxX - 1))
        let roiMinY = selfPx.minY
        let roiMaxY = max(roiMinY, min(height - 1, selfPx.maxY - 1))
        let roiW = roiMaxX - roiMinX + 1
        let roiH = roiMaxY - roiMinY + 1
        let spanX = max(1, selfPx.maxX - selfPx.minX)
        let spanY = max(1, selfPx.maxY - selfPx.minY)

        let pad = max(2, Int((4.0 * Double(width) / 1024.0).rounded()))
        let sibMargin = max(2, Int((2.0 * resScale).rounded()))
        let closePad = width >= 1600 ? max(2, Int((2.0 * resScale).rounded())) : 1
        let hairlineMaxPx = max(3, Int((3.0 * resScale).rounded()))
        let minSolidIconPx = max(12, Int((12.0 * resScale).rounded()))
        let minDenseIconPx = max(14, Int((14.0 * resScale).rounded()))
        let minIconGapPx = max(6, Int((6.0 * resScale).rounded()))
        let minBoldTightH = max(12, Int((12.0 * resScale).rounded()))
        let minBoldTightW = max(18, Int((18.0 * resScale).rounded()))
        let corridorInset = max(4, Int((4.0 * resScale).rounded()))
        let corridorSibPad = max(6, Int((6.0 * resScale).rounded()))
        let corridorBotSibPad = max(4, Int((4.0 * resScale).rounded()))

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

        @inline(__always)
        func alpha(_ x: Int, _ y: Int) -> Double {
            guard let alphaOffset else { return 1.0 }
            let cx = max(0, min(width - 1, x))
            let cy = max(0, min(height - 1, y))
            return Double(bytes[cy &* bytesPerRow &+ cx &* 4 &+ alphaOffset]) / 255.0
        }

        @inline(__always)
        func colorL1(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
            abs(a.0 - b.0) + abs(a.1 - b.1) + abs(a.2 - b.2)
        }

        @inline(__always)
        func lerpColor(_ a: (Double, Double, Double), _ b: (Double, Double, Double), _ t: Double) -> (Double, Double, Double) {
            (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t, a.2 + (b.2 - a.2) * t)
        }

        func medianColor(_ samples: [(Double, Double, Double)]) -> (r: Double, g: Double, b: Double)? {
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
            guard let best = buckets.values.max(by: { $0.count < $1.count }) else { return medianColor(samples) }
            return medianColor(best)
        }

        func trimmed(_ samples: [(Double, Double, Double)]) -> [(Double, Double, Double)] {
            guard samples.count >= 5, let middle = medianColor(samples) else { return samples }
            let ranked = samples.map { sample -> (sample: (Double, Double, Double), distance: Double) in
                (sample, abs(sample.0 - middle.r) + abs(sample.1 - middle.g) + abs(sample.2 - middle.b))
            }
            return ranked.sorted { $0.distance < $1.distance }.prefix(samples.count - samples.count / 5).map(\.sample)
        }

        // MARK: Stage 1 — Single dense unobstructed border scan
        let topY = max(0, min(height - 1, roiMinY - pad))
        let botY = max(0, min(height - 1, roiMaxY + pad))
        let leftX = max(0, min(width - 1, roiMinX - pad))
        let rightX = max(0, min(width - 1, roiMaxX + pad))

        let guardX0 = leftX - sibMargin
        let guardX1 = rightX + sibMargin
        let guardY0 = topY - sibMargin
        let guardY1 = botY + sibMargin
        var nearSibs: [(x0: Int, x1: Int, y0: Int, y1: Int)] = []
        for j in view.pxRects.indices where j != index {
            let sr = view.pxRects[j]
            let x0 = sr.minX - sibMargin
            let x1 = sr.maxX + sibMargin
            let y0 = sr.minY - sibMargin
            let y1 = sr.maxY + sibMargin
            if x1 >= guardX0 && x0 <= guardX1 && y1 >= guardY0 && y0 <= guardY1 {
                nearSibs.append((x0, x1, y0, y1))
            }
        }

        @inline(__always)
        func isBorderValid(_ px: Int, _ py: Int) -> Bool {
            if alpha(px, py) < 0.92 { return false }
            for r in nearSibs {
                if px >= r.x0 && px <= r.x1 && py >= r.y0 && py <= r.y1 {
                    return false
                }
            }
            return true
        }

        let stepX = max(1, min(3, max(1, roiW / 64)))
        let stepY = max(1, min(4, max(1, roiH / 32)))
        var horizCols: [(x: Int, topColor: (Double, Double, Double), botColor: (Double, Double, Double), topValid: Bool, botValid: Bool)] = []
        horizCols.reserveCapacity((roiW + stepX - 1) / stepX + 1)
        var topStrip: [(x: Int, c: (Double, Double, Double))] = []
        var botStrip: [(x: Int, c: (Double, Double, Double))] = []
        for x in stride(from: roiMinX, through: roiMaxX, by: stepX) {
            let tv = isBorderValid(x, topY)
            let bv = isBorderValid(x, botY)
            let tc = tv ? pixel(x, topY) : (0.0, 0.0, 0.0)
            let bc = bv ? pixel(x, botY) : (0.0, 0.0, 0.0)
            horizCols.append((x, tc, bc, tv, bv))
            if tv { topStrip.append((x, tc)) }
            if bv { botStrip.append((x, bc)) }
        }
        var leftStrip: [(Double, Double, Double)] = []
        var rightStrip: [(Double, Double, Double)] = []
        for y in stride(from: roiMinY, through: roiMaxY, by: stepY) {
            if isBorderValid(leftX, y) { leftStrip.append(pixel(leftX, y)) }
            if isBorderValid(rightX, y) { rightStrip.append(pixel(rightX, y)) }
        }

        func evenlySubsampled(_ arr: [(Double, Double, Double)], maxCount: Int = 9) -> [(Double, Double, Double)] {
            guard arr.count > maxCount, maxCount > 1 else { return arr }
            return (0..<maxCount).map { arr[$0 * (arr.count - 1) / (maxCount - 1)] }
        }

        let topColors = topStrip.map(\.c)
        let botColors = botStrip.map(\.c)
        var allSamples: [(Double, Double, Double)] = []
        allSamples.reserveCapacity(topColors.count + botColors.count + leftStrip.count + rightStrip.count)
        allSamples.append(contentsOf: topColors)
        allSamples.append(contentsOf: botColors)
        allSamples.append(contentsOf: leftStrip)
        allSamples.append(contentsOf: rightStrip)

        // Equal-side weighting prevents wide horizontal rows from drowning out left/right edge transitions.
        let tSub = evenlySubsampled(topColors)
        let bSub = evenlySubsampled(botColors)
        let lSub = evenlySubsampled(leftStrip)
        let rSub = evenlySubsampled(rightStrip)
        var equalSamples: [(Double, Double, Double)] = []
        equalSamples.reserveCapacity(tSub.count + bSub.count + lSub.count + rSub.count)
        equalSamples.append(contentsOf: lSub)
        equalSamples.append(contentsOf: rSub)
        equalSamples.append(contentsOf: tSub)
        equalSamples.append(contentsOf: bSub)

        let allMode = modeColor(trimmed(equalSamples)) ?? (1.0, 1.0, 1.0)
        let leftMode = modeColor(trimmed(lSub)) ?? allMode
        let rightMode = modeColor(trimmed(rSub)) ?? allMode
        let topMode = modeColor(trimmed(tSub)) ?? allMode
        let botMode = modeColor(trimmed(bSub)) ?? allMode

        let hDiff = colorL1(leftMode, rightMode)
        let vDiff = colorL1(topMode, botMode)
        let initialStart: (r: Double, g: Double, b: Double)
        let initialEnd: (r: Double, g: Double, b: Double)
        let horiz: Bool
        if max(hDiff, vDiff) > 0.36 {
            (initialStart, initialEnd, horiz) = hDiff >= vDiff ? (leftMode, rightMode, true) : (topMode, botMode, false)
        } else {
            (initialStart, initialEnd, horiz) = (allMode, allMode, true)
        }
        let midBg = ((initialStart.r + initialEnd.r) * 0.5, (initialStart.g + initialEnd.g) * 0.5, (initialStart.b + initialEnd.b) * 0.5)
        let modeLum = PixelColorSampler.relativeLuminance(red: midBg.0, green: midBg.1, blue: midBg.2)
        let edgeOutlierCount = equalSamples.filter {
            abs(PixelColorSampler.relativeLuminance(red: $0.0, green: $0.1, blue: $0.2) - modeLum) > 0.18
        }.count
        let hasComplexEdges = Double(edgeOutlierCount) / Double(max(1, equalSamples.count)) > 0.35

        let denseModeBg: (r: Double, g: Double, b: Double) = allSamples.count >= 6
            ? (modeColor(allSamples) ?? midBg)
            : midBg
        let matchingModeCount = allSamples.filter { colorL1($0, denseModeBg) <= 0.12 }.count
        let matchingModeFraction = allSamples.isEmpty ? 0.0 : Double(matchingModeCount) / Double(allSamples.count)
        let cleanSidesCount = [topColors, botColors, leftStrip, rightStrip].filter { side in
            guard side.count >= 4 else { return false }
            let m = side.filter { colorL1($0, denseModeBg) <= 0.12 }.count
            return Double(m) / Double(side.count) >= 0.88
        }.count

        // Detector A: passing vertical stripes along both top & bottom borders.
        var validPairedCols = 0
        var stripeCols = 0
        var stripeTransitions = 0
        var prevIsStripe: Bool?
        var pairedCols: [(t: Double, top: (Double, Double, Double), bot: (Double, Double, Double))] = []
        pairedCols.reserveCapacity(horizCols.count)
        let firstX = horizCols.first?.x ?? roiMinX
        let xSpan = Double(max(1, (horizCols.last?.x ?? roiMaxX) - firstX))
        for col in horizCols where col.topValid && col.botValid {
            validPairedCols += 1
            pairedCols.append((Double(col.x - firstX) / xSpan, col.topColor, col.botColor))
            let isStripe = colorL1(col.topColor, denseModeBg) > 0.12
                && colorL1(col.botColor, denseModeBg) > 0.12
                && colorL1(col.topColor, col.botColor) < 0.18
            if isStripe { stripeCols += 1 }
            if let prev = prevIsStripe, prev != isStripe {
                stripeTransitions += 1
            }
            prevIsStripe = isStripe
        }
        var hasPassingVerticalStripes = validPairedCols >= 8
            && stripeCols >= 2
            && Double(stripeCols) / Double(validPairedCols) < 0.75
            && (stripeTransitions >= 4 || (stripeTransitions >= 2 && stripeCols >= 3 && matchingModeFraction < 0.85))
        if !hasPassingVerticalStripes, pairedCols.count >= 8, matchingModeFraction < 0.75,
           let topFirst = medianColor(Array(pairedCols.prefix(3).map(\.top))),
           let topLast = medianColor(Array(pairedCols.suffix(3).map(\.top))),
           let botFirst = medianColor(Array(pairedCols.prefix(3).map(\.bot))),
           let botLast = medianColor(Array(pairedCols.suffix(3).map(\.bot))) {
            var gradStripeCols = 0
            var gradTransitions = 0
            var prevGradStripe: Bool?
            for col in pairedCols {
                let isGradStripe = colorL1(col.top, col.bot) < 0.18
                    && colorL1(col.top, lerpColor(topFirst, topLast, col.t)) > 0.12
                    && colorL1(col.bot, lerpColor(botFirst, botLast, col.t)) > 0.12
                if isGradStripe { gradStripeCols += 1 }
                if let prev = prevGradStripe, prev != isGradStripe {
                    gradTransitions += 1
                }
                prevGradStripe = isGradStripe
            }
            hasPassingVerticalStripes = gradStripeCols >= 2
                && Double(gradStripeCols) / Double(pairedCols.count) < 0.75
                && (gradTransitions >= 4 || (gradTransitions >= 2 && gradStripeCols >= 3))
        }

        // Detector B: non-linear / multi-stop RGB gradient or bokeh border variation.
        func nonLinearResidualFraction(_ strip: [(x: Int, c: (Double, Double, Double))]) -> Double {
            guard strip.count >= 8,
                  let cFirst = medianColor(Array(strip.prefix(3).map(\.c))),
                  let cLast = medianColor(Array(strip.suffix(3).map(\.c))) else { return 0.0 }
            let span = max(1, strip[strip.count - 1].x - strip[0].x)
            let hits = strip.filter { sample in
                let t = Double(sample.x - strip[0].x) / Double(span)
                return colorL1(sample.c, lerpColor(cFirst, cLast, t)) > 0.16
            }.count
            return Double(hits) / Double(strip.count)
        }
        let topNonLin = nonLinearResidualFraction(topStrip)
        let botNonLin = nonLinearResidualFraction(botStrip)
        let hasNonLinearBorderVariation = (topNonLin >= 0.16 && botNonLin >= 0.16)
            || (max(topNonLin, botNonLin) >= 0.24 && cleanSidesCount < 2 && matchingModeFraction < 0.70)

        let hasComplexBackdrop = hasPassingVerticalStripes || hasNonLinearBorderVariation
        var isCleanUniformSurface = !hasComplexBackdrop
            && (matchingModeFraction >= 0.78 || (cleanSidesCount >= 3 && matchingModeFraction >= 0.65))

        var finalStart = initialStart
        var finalEnd = initialEnd
        var finalIsDark = !PixelColorSampler.prefersDarkForeground(red: midBg.0, green: midBg.1, blue: midBg.2)
        var activeBg = midBg
        var verifiedCleanCloseRing = false

        // Global Invariant B: before declaring a compact button/pill complex from wide `pad` sampling,
        // inspect a close 1–2px perimeter ring and confirm interior background match.
        if hasComplexEdges && !hasComplexBackdrop {
            let cTopY = max(0, min(height - 1, selfPx.minY - closePad))
            let cBotY = max(0, min(height - 1, selfPx.maxY + closePad))
            let cLeftX = max(0, min(width - 1, selfPx.minX - closePad))
            let cRightX = max(0, min(width - 1, selfPx.maxX + closePad))
            var closeRing: [(Double, Double, Double)] = []
            closeRing.reserveCapacity(36)
            for i in 0...10 {
                let cx = max(0, min(width - 1, selfPx.minX + spanX * i / 10))
                if alpha(cx, cTopY) >= 0.92 { closeRing.append(pixel(cx, cTopY)) }
                if alpha(cx, cBotY) >= 0.92 { closeRing.append(pixel(cx, cBotY)) }
            }
            for i in 0...6 {
                let cy = max(0, min(height - 1, selfPx.minY + spanY * i / 6))
                if alpha(cLeftX, cy) >= 0.92 { closeRing.append(pixel(cLeftX, cy)) }
                if alpha(cRightX, cy) >= 0.92 { closeRing.append(pixel(cRightX, cy)) }
            }
            if closeRing.count >= 12, let closeMode = modeColor(closeRing) {
                let ringMatch = closeRing.filter { colorL1($0, closeMode) <= 0.05 }.count
                if Double(ringMatch) / Double(closeRing.count) >= 0.85 {
                    let probeRows = 8
                    let probeCols = 16
                    var interiorBgMatch = 0
                    for r in 0...probeRows {
                        let py = max(0, min(height - 1, selfPx.minY + spanY * r / probeRows))
                        for c in 0...probeCols {
                            let px = max(0, min(width - 1, selfPx.minX + spanX * c / probeCols))
                            if colorL1(pixel(px, py), closeMode) <= 0.06 {
                                interiorBgMatch += 1
                            }
                        }
                    }
                    if Double(interiorBgMatch) / Double((probeRows + 1) * (probeCols + 1)) >= 0.35 {
                        verifiedCleanCloseRing = true
                        finalStart = closeMode
                        finalEnd = closeMode
                        finalIsDark = !PixelColorSampler.prefersDarkForeground(red: closeMode.r, green: closeMode.g, blue: closeMode.b)
                        activeBg = closeMode
                        isCleanUniformSurface = true
                    }
                }
            }
        }

        // MARK: Stage 2 — Single interior ROI pass into flat Float grids
        let roiArea = roiW * roiH
        let stridePx: Int
        if roiArea > 80_000 {
            stridePx = max(2, Int((Double(roiW) / 280.0).rounded(.up)))
        } else if resScale >= 1.35 && roiArea > 20_000 {
            stridePx = 2
        } else {
            stridePx = 1
        }
        let gridW = max(1, (roiW + stridePx - 1) / stridePx)
        let gridH = max(1, (roiH + stridePx - 1) / stridePx)
        let cellCount = gridW * gridH

        var rs = [Float](repeating: 0, count: cellCount)
        var gs = [Float](repeating: 0, count: cellCount)
        var bs = [Float](repeating: 0, count: cellCount)
        var dists = [Float](repeating: 0, count: cellCount)
        let bgR = Float(activeBg.0)
        let bgG = Float(activeBg.1)
        let bgB = Float(activeBg.2)
        var peakDist: Float = 0
        var interiorFgCount = 0

        let inv255: Float = 1.0 / 255.0
        for gy in 0..<gridH {
            let py = min(roiMaxY, roiMinY + gy * stridePx)
            let rowByteBase = py &* bytesPerRow
            let gridRowBase = gy &* gridW
            for gx in 0..<gridW {
                let px = min(roiMaxX, roiMinX + gx * stridePx)
                let off = rowByteBase &+ px &* 4
                let r: Float
                let g: Float
                let b: Float
                if isBGRA {
                    r = Float(bytes[off + 2]) * inv255
                    g = Float(bytes[off + 1]) * inv255
                    b = Float(bytes[off]) * inv255
                } else {
                    r = Float(bytes[off]) * inv255
                    g = Float(bytes[off + 1]) * inv255
                    b = Float(bytes[off + 2]) * inv255
                }
                let idx = gridRowBase &+ gx
                rs[idx] = r
                gs[idx] = g
                bs[idx] = b
                let d = abs(r - bgR) + abs(g - bgG) + abs(b - bgB)
                dists[idx] = d
                if d > peakDist { peakDist = d }
                if d > 0.10 { interiorFgCount += 1 }
            }
        }

        let interiorCoverage = Double(interiorFgCount) / Double(max(1, cellCount))
        let peakDistD = Double(peakDist)

        var tightTextRect: CGRect?
        var protectedBoxes: [CGRect] = []
        var strokeInkRGB: (r: Double, g: Double, b: Double)?
        var strokeInkConfidence = 0.0
        var textBoundsGrid: (minX: Int, maxX: Int, minY: Int, maxY: Int)?

        if peakDist > 0.14 {
            let fgThresh = max(Float(0.10), peakDist * Float(0.14))
            var visited = [Bool](repeating: false, count: cellCount)
            var queue: [Int] = []
            queue.reserveCapacity(256)
            var components: [Component] = []

            for startIdx in 0..<cellCount where !visited[startIdx] && dists[startIdx] > fgThresh {
                visited[startIdx] = true
                let sy = startIdx / gridW
                let sx = startIdx - sy * gridW
                var comp = Component(minX: sx, maxX: sx, minY: sy, maxY: sy, count: 0, sumR: 0, sumG: 0, sumB: 0)
                queue.removeAll(keepingCapacity: true)
                queue.append(startIdx)
                var head = 0
                while head < queue.count {
                    let cur = queue[head]
                    head += 1
                    let cy = cur / gridW
                    let cx = cur - cy * gridW
                    comp.count += 1
                    comp.sumR += Double(rs[cur])
                    comp.sumG += Double(gs[cur])
                    comp.sumB += Double(bs[cur])
                    if cx < comp.minX { comp.minX = cx }
                    if cx > comp.maxX { comp.maxX = cx }
                    if cy < comp.minY { comp.minY = cy }
                    if cy > comp.maxY { comp.maxY = cy }

                    if cx > 0 {
                        let n = cur - 1
                        if !visited[n] && dists[n] > fgThresh { visited[n] = true; queue.append(n) }
                    }
                    if cx + 1 < gridW {
                        let n = cur + 1
                        if !visited[n] && dists[n] > fgThresh { visited[n] = true; queue.append(n) }
                    }
                    if cy > 0 {
                        let n = cur - gridW
                        if !visited[n] && dists[n] > fgThresh { visited[n] = true; queue.append(n) }
                    }
                    if cy + 1 < gridH {
                        let n = cur + gridW
                        if !visited[n] && dists[n] > fgThresh { visited[n] = true; queue.append(n) }
                    }
                }
                if comp.count >= 2 {
                    components.append(comp)
                }
            }

            let textCandidates = components.filter { comp in
                let cw = comp.width * stridePx
                let ch = comp.height * stridePx
                let isHairline = (Double(comp.width) >= Double(gridW) * 0.80 && ch <= hairlineMaxPx)
                    || (Double(comp.height) >= Double(gridH) * 0.80 && cw <= hairlineMaxPx)
                let isGiantFilled = comp.count > cellCount / 2 && comp.fillRatio > 0.65
                let isDenseSquareIcon = comp.fillRatio >= 0.62
                    && cw >= minDenseIconPx && ch >= minDenseIconPx
                    && comp.aspect >= 0.60 && comp.aspect <= 1.65
                return !isHairline && !isGiantFilled && !isDenseSquareIcon && ch >= 4
            }
            let sortedHeights = (textCandidates.isEmpty ? components : textCandidates).map { $0.height * stridePx }.sorted()
            let medH = max(6.0, Double(sortedHeights[sortedHeights.count / 2]))

            let dominantBase = textCandidates.isEmpty ? components : textCandidates
            let domCount = Double(max(1, dominantBase.reduce(0) { $0 + $1.count }))
            let domR = dominantBase.reduce(0.0) { $0 + $1.sumR } / domCount
            let domG = dominantBase.reduce(0.0) { $0 + $1.sumG } / domCount
            let domB = dominantBase.reduce(0.0) { $0 + $1.sumB } / domCount

            let skipIconDetection = Double(roiH) > 120.0 * resScale
                && Double(roiH) / Double(max(1, roiW)) > 0.25
                && components.count > 25

            var textComponents: [Component] = []
            var protectedComponents: [Component] = []
            for (compIdx, comp) in components.enumerated() {
                let cw = comp.width * stridePx
                let ch = comp.height * stridePx
                let isHairline = (Double(comp.width) >= Double(gridW) * 0.80 && ch <= hairlineMaxPx)
                    || (Double(comp.height) >= Double(gridH) * 0.80 && cw <= hairlineMaxPx)
                if isHairline {
                    protectedComponents.append(comp)
                    continue
                }
                if skipIconDetection {
                    textComponents.append(comp)
                    continue
                }
                let mean = comp.meanRGB
                let chroma = max(mean.r, max(mean.g, mean.b)) - min(mean.r, min(mean.g, mean.b))
                let colorDistFromInk = abs(mean.r - domR) + abs(mean.g - domG) + abs(mean.b - domB)

                var hasLeftNeighbor = false
                var hasRightNeighbor = false
                var minGapToNearestOther = Int.max
                for (otherIdx, other) in components.enumerated() where otherIdx != compIdx {
                    let vOverlap = min(other.maxY, comp.maxY) - max(other.minY, comp.minY)
                    guard vOverlap >= -1 else { continue }
                    let gapPx: Int
                    if other.minX > comp.maxX {
                        hasRightNeighbor = true
                        gapPx = (other.minX - comp.maxX) * stridePx
                    } else if comp.minX > other.maxX {
                        hasLeftNeighbor = true
                        gapPx = (comp.minX - other.maxX) * stridePx
                    } else {
                        gapPx = 0
                    }
                    if gapPx < minGapToNearestOther { minGapToNearestOther = gapPx }
                }
                let isLeadingEdge = comp.minX <= max(2, gridW / 16) && !hasLeftNeighbor
                let isTrailingEdge = comp.maxX >= gridW - max(3, gridW / 16) && !hasRightNeighbor
                let isIsolatedAtEdge = (isLeadingEdge || isTrailingEdge)
                    && minGapToNearestOther != Int.max
                    && minGapToNearestOther >= max(minIconGapPx, Int((medH * 0.42).rounded()))
                let isDistinctFromText = (colorDistFromInk >= 0.45 && chroma >= 0.25) || Double(ch) >= medH * 1.38
                if isIsolatedAtEdge && comp.fillRatio >= 0.66 && cw >= minSolidIconPx && ch >= minSolidIconPx
                    && comp.aspect >= 0.60 && comp.aspect <= 1.65 && isDistinctFromText {
                    protectedComponents.append(comp)
                } else {
                    textComponents.append(comp)
                }
            }

            func compNormRect(_ comp: Component) -> CGRect {
                let px0 = roiMinX + comp.minX * stridePx
                let py0 = roiMinY + comp.minY * stridePx
                let px1 = min(roiMaxX + 1, roiMinX + (comp.maxX + 1) * stridePx)
                let py1 = min(roiMaxY + 1, roiMinY + (comp.maxY + 1) * stridePx)
                return CGRect(
                    x: Double(px0) / Double(width),
                    y: Double(py0) / Double(height),
                    width: Double(max(1, px1 - px0)) / Double(width),
                    height: Double(max(1, py1 - py0)) / Double(height)
                )
            }

            protectedBoxes = protectedComponents.map(compNormRect)
            if let first = textComponents.first {
                var uMinX = first.minX, uMaxX = first.maxX, uMinY = first.minY, uMaxY = first.maxY
                for comp in textComponents.dropFirst() {
                    if comp.minX < uMinX { uMinX = comp.minX }
                    if comp.maxX > uMaxX { uMaxX = comp.maxX }
                    if comp.minY < uMinY { uMinY = comp.minY }
                    if comp.maxY > uMaxY { uMaxY = comp.maxY }
                }
                textBoundsGrid = (uMinX, uMaxX, uMinY, uMaxY)
                let px0 = roiMinX + uMinX * stridePx
                let py0 = roiMinY + uMinY * stridePx
                let px1 = min(roiMaxX + 1, roiMinX + (uMaxX + 1) * stridePx)
                let py1 = min(roiMaxY + 1, roiMinY + (uMaxY + 1) * stridePx)
                tightTextRect = CGRect(
                    x: Double(px0) / Double(width),
                    y: Double(py0) / Double(height),
                    width: Double(max(1, px1 - px0)) / Double(width),
                    height: Double(max(1, py1 - py0)) / Double(height)
                )
            }

            var protectedMask = [Bool](repeating: false, count: cellCount)
            for comp in protectedComponents {
                for gy in comp.minY...comp.maxY {
                    let rowBase = gy * gridW
                    for gx in comp.minX...comp.maxX {
                        protectedMask[rowBase + gx] = true
                    }
                }
            }
            var inkSamples: [(d: Float, r: Double, g: Double, b: Double)] = []
            inkSamples.reserveCapacity(256)
            if !textComponents.isEmpty {
                for i in 0..<cellCount where dists[i] > fgThresh && !protectedMask[i] {
                    inkSamples.append((dists[i], Double(rs[i]), Double(gs[i]), Double(bs[i])))
                }
            }
            let classified = classifyInkColor(inkSamples: &inkSamples, midBg: activeBg)
            strokeInkRGB = classified.rgb
            strokeInkConfidence = classified.confidence
        }

        var finalIsComplex = (hasComplexEdges && !verifiedCleanCloseRing)
            || (peakDistD > 0.45 && interiorCoverage > 0.38 && strokeInkRGB == nil)
        if hasComplexBackdrop {
            finalIsComplex = true
            isCleanUniformSurface = false
        } else if isCleanUniformSurface {
            finalIsComplex = false
            if !verifiedCleanCloseRing && max(hDiff, vDiff) <= 0.36 {
                finalStart = denseModeBg
                finalEnd = denseModeBg
                finalIsDark = !PixelColorSampler.prefersDarkForeground(red: denseModeBg.r, green: denseModeBg.g, blue: denseModeBg.b)
            }
        }

        let isBoldSource = detectBoldStrokeWeight(
            dists: dists,
            gridW: gridW,
            stridePx: stridePx,
            bounds: textBoundsGrid,
            peakDist: peakDist,
            minTightH: minBoldTightH,
            minTightW: minBoldTightW,
            isComplex: finalIsComplex
        )

        // MARK: Stage 3 — Single combined raycast for layout corridor & bounded container span
        let rayMinX = tightTextRect.map { max(0, min(width - 1, Int(($0.minX * w).rounded(.down)))) } ?? selfPx.minX
        let rayMaxX = tightTextRect.map { max(0, min(width - 1, Int(($0.maxX * w).rounded(.up)))) } ?? selfPx.maxX
        let rayMinY = tightTextRect.map { max(0, min(height - 1, Int(($0.minY * h).rounded(.down)))) } ?? selfPx.minY
        let rayMaxY = tightTextRect.map { max(0, min(height - 1, Int(($0.maxY * h).rounded(.up)))) } ?? selfPx.maxY

        let spanRayY = max(1, rayMaxY - rayMinY)
        let spanRayX = max(1, rayMaxX - rayMinX)
        let probeYs = [15, 32, 50, 68, 85].map { max(0, min(height - 1, rayMinY + spanRayY * $0 / 100)) }
        let probeXs = [15, 32, 50, 68, 85].map { max(0, min(width - 1, rayMinX + spanRayX * $0 / 100)) }
        let rayStep = max(1, width / 1200)

        var leftLimit = 0
        var rightLimit = width
        var bottomLimit = height
        for j in view.rects.indices where j != index {
            let sib = view.rects[j]
            let sibPx = view.pxRects[j]
            let vOverlap = min(sib.maxY, normalizedRect.maxY) - max(sib.minY, normalizedRect.minY)
            if vOverlap > min(sib.height, normalizedRect.height) * 0.25 {
                if sib.maxX <= normalizedRect.minX {
                    leftLimit = max(leftLimit, sibPx.maxX + corridorSibPad)
                }
                if sib.minX >= normalizedRect.maxX {
                    rightLimit = min(rightLimit, sibPx.minX - corridorSibPad)
                }
            }
            let hOverlap = min(sib.maxX, normalizedRect.maxX) - max(sib.minX, normalizedRect.minX)
            if hOverlap > 0.01 && sib.minY >= normalizedRect.maxY {
                bottomLimit = min(bottomLimit, sibPx.minY - corridorBotSibPad)
            }
        }

        let rayBg = verifiedCleanCloseRing ? finalStart : midBg
        @inline(__always)
        func matchesFreeBg(_ px: Int, _ py: Int) -> Bool {
            let c = pixel(px, py)
            return abs(c.0 - rayBg.0) + abs(c.1 - rayBg.1) + abs(c.2 - rayBg.2) <= 0.055
        }

        // Single dual-probe left/right sweep:
        // - free corridor checks all 5 probes [15, 32, 50, 68, 85] with L1 <= 0.055
        // - container span (clean uniform surfaces only) checks inner 3 probes [32, 50, 68] with alpha >= 0.90 & L1 <= 0.06
        var freeDoneLeft = false
        var contDoneLeft = !isCleanUniformSurface
        var contHitLeft = false
        var leftPx = max(leftLimit, rayMinX - corridorInset)
        var contLeftPx = leftPx
        var x = max(0, rayMinX - corridorInset - rayStep)
        while x >= leftLimit && (!freeDoneLeft || !contDoneLeft) {
            var freeBlocked = false
            var contBlocked = false
            for idxP in 0..<probeYs.count {
                let py = probeYs[idxP]
                let isInner = idxP >= 1 && idxP <= 3
                if !freeDoneLeft || (!contDoneLeft && isInner) {
                    let c = pixel(x, py)
                    let diff = abs(c.0 - rayBg.0) + abs(c.1 - rayBg.1) + abs(c.2 - rayBg.2)
                    if !freeDoneLeft && diff > 0.055 { freeBlocked = true }
                    if !contDoneLeft && isInner && (alpha(x, py) < 0.90 || diff > 0.06) { contBlocked = true }
                }
            }
            if !freeDoneLeft {
                if freeBlocked {
                    leftPx = min(rayMinX, x + corridorInset + rayStep)
                    freeDoneLeft = true
                } else {
                    leftPx = x
                }
            }
            if !contDoneLeft {
                if contBlocked {
                    contLeftPx = min(rayMinX, x + corridorInset + rayStep)
                    contDoneLeft = true
                    contHitLeft = true
                } else {
                    contLeftPx = x
                }
            }
            x -= rayStep
        }

        var freeDoneRight = false
        var contDoneRight = !isCleanUniformSurface
        var contHitRight = false
        var rightPx = min(rightLimit, rayMaxX + corridorInset)
        var contRightPx = rightPx
        x = min(width - 1, rayMaxX + corridorInset + rayStep)
        while x < rightLimit && (!freeDoneRight || !contDoneRight) {
            var freeBlocked = false
            var contBlocked = false
            for idxP in 0..<probeYs.count {
                let py = probeYs[idxP]
                let isInner = idxP >= 1 && idxP <= 3
                if !freeDoneRight || (!contDoneRight && isInner) {
                    let c = pixel(x, py)
                    let diff = abs(c.0 - rayBg.0) + abs(c.1 - rayBg.1) + abs(c.2 - rayBg.2)
                    if !freeDoneRight && diff > 0.055 { freeBlocked = true }
                    if !contDoneRight && isInner && (alpha(x, py) < 0.90 || diff > 0.06) { contBlocked = true }
                }
            }
            if !freeDoneRight {
                if freeBlocked {
                    rightPx = max(rayMaxX, x - corridorInset - rayStep)
                    freeDoneRight = true
                } else {
                    rightPx = x + 1
                }
            }
            if !contDoneRight {
                if contBlocked {
                    contRightPx = max(rayMaxX, x - corridorInset - rayStep)
                    contDoneRight = true
                    contHitRight = true
                } else {
                    contRightPx = x + 1
                }
            }
            x += rayStep
        }

        var bottomPx = min(bottomLimit, rayMaxY + corridorInset)
        var bottomHitPixelBorder = false
        var y = min(height - 1, rayMaxY + corridorInset + rayStep)
        while y < bottomLimit {
            if probeXs.contains(where: { !matchesFreeBg($0, y) }) {
                bottomPx = max(rayMaxY, y - corridorInset - rayStep)
                bottomHitPixelBorder = true
                break
            }
            bottomPx = y + 1
            y += rayStep
        }

        let clampedLeftPx = min(rayMinX, leftPx)
        let clampedRightPx = max(rayMaxX, rightPx)
        let clampedBottomPx = max(rayMaxY, bottomPx)

        var containerMinX: Double?
        var containerMaxX: Double?
        if isCleanUniformSurface {
            let anchor = tightTextRect ?? normalizedRect
            let cLx = min(rayMinX, contLeftPx)
            let cRx = max(rayMaxX, contRightPx)
            let spanNorm = Double(max(1, cRx - cLx)) / Double(width)
            if (contHitLeft || contHitRight) && spanNorm <= 0.65 {
                containerMinX = max(0.0, min(Double(anchor.minX), Double(cLx) / Double(width)))
                containerMaxX = min(1.0, max(Double(anchor.maxX), Double(cRx) / Double(width)))
            }
        }

        let anchorRect = tightTextRect ?? normalizedRect
        let freeLeftNorm = max(0.0, min(Double(anchorRect.minX), Double(clampedLeftPx) / Double(width)))
        let freeRightNorm = min(1.0, max(Double(anchorRect.maxX), Double(clampedRightPx) / Double(width)))
        let freeBottomNorm = min(1.0, max(Double(normalizedRect.maxY), Double(clampedBottomPx) / Double(height)))

        let leftSpace = max(0.0, Double(anchorRect.minX) - freeLeftNorm)
        let rightSpace = max(0.0, freeRightNorm - Double(anchorRect.maxX))
        let hasBoundedLeft = contHitLeft || freeLeftNorm > 0.005
        let hasBoundedRight = contHitRight || freeRightNorm < 0.995
        let sourceAlignment: TranslationTextAlignment
        if hasBoundedLeft && hasBoundedRight
            && leftSpace > 0.01 && rightSpace > 0.01
            && abs(leftSpace - rightSpace) <= max(0.025, min(leftSpace, rightSpace) * 0.45)
            && (freeRightNorm - freeLeftNorm) < 0.55 {
            sourceAlignment = .center
        } else if rightSpace < 0.015
            && leftSpace >= max(0.08, Double(anchorRect.width) * 0.35)
            && (hasBoundedLeft || Double(anchorRect.minX) >= 0.50) {
            sourceAlignment = .right
        } else {
            sourceAlignment = .left
        }

        return BlockSurfaceProfile(
            startR: finalStart.r, startG: finalStart.g, startB: finalStart.b,
            endR: finalEnd.r, endG: finalEnd.g, endB: finalEnd.b,
            isHorizontal: horiz, isDark: finalIsDark, isComplex: finalIsComplex,
            fgR: strokeInkRGB?.r, fgG: strokeInkRGB?.g, fgB: strokeInkRGB?.b,
            isBoldSource: isBoldSource,
            freeLeftNormalized: freeLeftNorm,
            freeRightNormalized: freeRightNorm,
            freeBottomNormalized: freeBottomNorm,
            hasMeasuredFreeSpace: true,
            bottomBlockedByPixelBorder: bottomHitPixelBorder,
            sourceAlignment: sourceAlignment,
            tightInkRectNormalized: tightTextRect,
            isDisplayP3: view.isDisplayP3,
            protectedBoxesNormalized: protectedBoxes,
            measuredContainerMinX: containerMinX,
            measuredContainerMaxX: containerMaxX,
            isCleanUniformSurface: isCleanUniformSurface,
            strokeInkConfidence: strokeInkConfidence
        )
    }

    private static func classifyInkColor(
        inkSamples: inout [(d: Float, r: Double, g: Double, b: Double)],
        midBg: (Double, Double, Double)
    ) -> (rgb: (r: Double, g: Double, b: Double)?, confidence: Double) {
        guard inkSamples.count >= 4 else { return (nil, 0.0) }
        @inline(__always)
        func isChromatic(_ r: Double, _ g: Double, _ b: Double) -> Bool {
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            return maxC > 0.001 && delta / maxC >= 0.25 && maxC >= 0.15 && delta > 0.06
        }
        inkSamples.sort { $0.d > $1.d }
        let core = Array(inkSamples.prefix(max(4, inkSamples.count / 4)))
        let m = core.count / 2
        let mr = core.map(\.r).sorted()[m]
        let mg = core.map(\.g).sorted()[m]
        let mb = core.map(\.b).sorted()[m]
        let bgChroma = max(midBg.0, max(midBg.1, midBg.2)) - min(midBg.0, min(midBg.1, midBg.2))
        let chromaticCoreRatio = Double(core.filter { isChromatic($0.r, $0.g, $0.b) }.count) / Double(core.count)
        let chromaticAllRatio = Double(inkSamples.filter { isChromatic($0.r, $0.g, $0.b) }.count) / Double(inkSamples.count)

        if chromaticCoreRatio <= 0.15 {
            if bgChroma < 0.18 && chromaticAllRatio >= 0.12 {
                return (nil, 0.0)
            }
            let lums = core.map { PixelColorSampler.relativeLuminance(red: $0.r, green: $0.g, blue: $0.b) }.sorted()
            let iqr = lums[(lums.count * 3) / 4] - lums[lums.count / 4]
            guard iqr <= 0.22 else { return (nil, 0.0) }
            return ((mr, mg, mb), max(0.0, min(1.0, 1.0 - iqr * 2.5)))
        }
        if chromaticCoreRatio >= 0.75 {
            var hues: [Double] = []
            hues.reserveCapacity(core.count)
            for c in core where isChromatic(c.r, c.g, c.b) {
                let maxC = max(c.r, max(c.g, c.b))
                let minC = min(c.r, min(c.g, c.b))
                let delta = maxC - minC
                let hueDeg: Double
                if maxC == c.r {
                    hueDeg = 60.0 * (((c.g - c.b) / delta).truncatingRemainder(dividingBy: 6.0))
                } else if maxC == c.g {
                    hueDeg = 60.0 * (((c.b - c.r) / delta) + 2.0)
                } else {
                    hueDeg = 60.0 * (((c.r - c.g) / delta) + 4.0)
                }
                hues.append(((hueDeg < 0 ? hueDeg + 360.0 : hueDeg) * .pi) / 180.0)
            }
            guard !hues.isEmpty else { return (nil, 0.0) }
            let meanCos = hues.reduce(0.0) { $0 + cos($1) } / Double(hues.count)
            let meanSin = hues.reduce(0.0) { $0 + sin($1) } / Double(hues.count)
            let resultant = hypot(meanCos, meanSin)
            guard resultant >= 0.88 else { return (nil, 0.0) }
            return ((mr, mg, mb), resultant)
        }
        return (nil, 0.0)
    }

    private static func detectBoldStrokeWeight(
        dists: [Float],
        gridW: Int,
        stridePx: Int,
        bounds: (minX: Int, maxX: Int, minY: Int, maxY: Int)?,
        peakDist: Float,
        minTightH: Int,
        minTightW: Int,
        isComplex: Bool
    ) -> Bool {
        guard !isComplex, peakDist >= 0.32, let b = bounds else { return false }
        let tightGridW = b.maxX - b.minX + 1
        let tightGridH = b.maxY - b.minY + 1
        let tightPxW = tightGridW * stridePx
        let tightPxH = tightGridH * stridePx
        guard tightPxH >= minTightH, tightPxW >= minTightW, Double(tightPxW) / Double(tightPxH) >= 1.2 else {
            return false
        }
        let coreThreshold = max(Float(0.24), peakDist * Float(0.48))
        let bandStartY = b.minY + (tightGridH * 22) / 100
        let bandEndY = b.minY + (tightGridH * 78) / 100
        let rowStep = max(1, (bandEndY - bandStartY) / 14)
        let maxStemWidth = max(3, Int((Double(tightPxH) * 0.45).rounded()))

        var stemRuns: [Int] = []
        var corePixels = 0
        var scannedPixels = 0
        var gy = bandStartY
        while gy <= bandEndY {
            let rowBase = gy * gridW
            var currentRunPx = 0
            for gx in b.minX...b.maxX {
                scannedPixels += 1
                if dists[rowBase + gx] >= coreThreshold {
                    corePixels += 1
                    currentRunPx += stridePx
                } else {
                    if currentRunPx >= 1 && currentRunPx <= maxStemWidth {
                        stemRuns.append(currentRunPx)
                    }
                    currentRunPx = 0
                }
            }
            if currentRunPx >= 1 && currentRunPx <= maxStemWidth {
                stemRuns.append(currentRunPx)
            }
            gy += rowStep
        }
        guard stemRuns.count >= 8, scannedPixels > 0 else { return false }
        stemRuns.sort()
        let medianStem = Double(stemRuns[stemRuns.count / 2])
        let p75Stem = Double(stemRuns[(stemRuns.count * 3) / 4])
        let strokeRatio = (medianStem * 0.65 + p75Stem * 0.35) / Double(tightPxH)
        let inkDensity = Double(corePixels) / Double(scannedPixels)
        return (strokeRatio >= 0.145 && inkDensity >= 0.22) || (strokeRatio >= 0.175 && inkDensity >= 0.16)
    }
}
