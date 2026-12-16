import AppKit
import Combine
import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
import TranslationKit
import VisionIntelKit

public enum TranslationTextAlignment: String, Sendable, Equatable {
    case left
    case center
    case right

    public var nsAlignment: NSTextAlignment {
        switch self {
        case .left: .left
        case .center: .center
        case .right: .right
        }
    }
}

public struct TranslatedTextBlock: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let sourceText, translatedText: String
    /// Top-left normalized coordinates in base image space (0...1)
    public let normalizedRect: CGRect
    public let lineCount: Int
    public let backgroundRed, backgroundGreen, backgroundBlue: Double
    public let gradientEndRed, gradientEndGreen, gradientEndBlue: Double
    public let gradientIsHorizontal, isDarkBackground, isComplexBackground: Bool
    public let columnNormalizedMinX: Double
    public let columnNormalizedMaxX: Double
    public let freeLeftNormalized: Double
    public let freeRightNormalized: Double
    public let freeBottomNormalized: Double
    public let lineRects: [CGRect]
    public let foregroundRed: Double?
    public let foregroundGreen: Double?
    public let foregroundBlue: Double?
    public let isBoldSource: Bool
    public let role: OCRTextBlockRole
    public let sourceAlignment: TranslationTextAlignment

    public init(
        id: UUID = UUID(), sourceText: String, translatedText: String, normalizedRect: CGRect, lineCount: Int,
        backgroundRed: Double, backgroundGreen: Double, backgroundBlue: Double,
        gradientEndRed: Double? = nil, gradientEndGreen: Double? = nil, gradientEndBlue: Double? = nil,
        gradientIsHorizontal: Bool = true, isDarkBackground: Bool, isComplexBackground: Bool = false,
        columnNormalizedMinX: Double = 0.0, columnNormalizedMaxX: Double = 1.0,
        freeLeftNormalized: Double? = nil, freeRightNormalized: Double? = nil, freeBottomNormalized: Double = 1.0,
        lineRects: [CGRect] = [],
        foregroundRed: Double? = nil, foregroundGreen: Double? = nil, foregroundBlue: Double? = nil,
        isBoldSource: Bool = false,
        role: OCRTextBlockRole = .body,
        sourceAlignment: TranslationTextAlignment = .left
    ) {
        self.id = id
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.normalizedRect = normalizedRect
        self.lineCount = lineCount
        self.backgroundRed = backgroundRed
        self.backgroundGreen = backgroundGreen
        self.backgroundBlue = backgroundBlue
        self.gradientEndRed = gradientEndRed ?? backgroundRed
        self.gradientEndGreen = gradientEndGreen ?? backgroundGreen
        self.gradientEndBlue = gradientEndBlue ?? backgroundBlue
        self.gradientIsHorizontal = gradientIsHorizontal
        self.isDarkBackground = isDarkBackground
        self.isComplexBackground = isComplexBackground
        self.columnNormalizedMinX = columnNormalizedMinX
        self.columnNormalizedMaxX = columnNormalizedMaxX
        self.freeLeftNormalized = freeLeftNormalized ?? columnNormalizedMinX
        self.freeRightNormalized = freeRightNormalized ?? columnNormalizedMaxX
        self.freeBottomNormalized = freeBottomNormalized
        self.lineRects = lineRects
        self.foregroundRed = foregroundRed
        self.foregroundGreen = foregroundGreen
        self.foregroundBlue = foregroundBlue
        self.isBoldSource = isBoldSource
        self.role = role
        self.sourceAlignment = sourceAlignment
    }
}

public struct RenderedTranslationBlock: @unchecked Sendable {
    public let block: TranslatedTextBlock
    public let cardRect, textRect: NSRect
    public let lineAppRects: [NSRect]
    public let font: NSFont
    public let isExpanded, isHorizontalGradient, isFrosted, isTightlyFitted: Bool
    public let alignment: NSTextAlignment
    public let kern: CGFloat
    public let lineSpacingFactor: CGFloat
    public let needsTailTruncation: Bool
    public let startColor, endColor, textColor: NSColor
}

public struct TranslationLayoutOutput: @unchecked Sendable {
    public let items: [RenderedTranslationBlock]
    public let requiredDisplayHeight: CGFloat
}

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
    public let sourceAlignment: TranslationTextAlignment

    public static let defaultLight = BlockSurfaceProfile(
        startR: 0.98, startG: 0.98, startB: 0.98,
        endR: 0.98, endG: 0.98, endB: 0.98,
        isHorizontal: true, isDark: false, isComplex: false,
        fgR: nil, fgG: nil, fgB: nil, isBoldSource: false,
        freeLeftNormalized: 0.0, freeRightNormalized: 1.0, freeBottomNormalized: 1.0,
        sourceAlignment: .left
    )
}

public enum TranslationOverlayRenderer {
    private struct LayoutCacheKey: Hashable { let rx, ry, rw, rh, growthKey, blocksHash, count: Int }
    private static let layoutCache = LRUCache<LayoutCacheKey, TranslationLayoutOutput>(capacity: 16)
    private static let darkInk = NSColor(srgbRed: 0.02, green: 0.02, blue: 0.025, alpha: 1.0)
    private static let lightInk = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    private static func makeParagraphStyle(
        fontSize: CGFloat,
        alignment: NSTextAlignment = .left,
        lineSpacingFactor: CGFloat = 0.08,
        tailTruncate: Bool = false
    ) -> CTParagraphStyle {
        var lineBreakMode = tailTruncate ? CTLineBreakMode.byTruncatingTail : CTLineBreakMode.byWordWrapping
        var lineSpacing = max(0.0, min(1.8, fontSize * lineSpacingFactor))
        var textAlignment: CTTextAlignment = switch alignment {
        case .center: .center
        case .right: .right
        case .justified: .justified
        case .natural: .natural
        default: .left
        }
        return withUnsafePointer(to: &lineBreakMode) { lineBreakPointer in
            withUnsafePointer(to: &lineSpacing) { lineSpacingPointer in
                withUnsafePointer(to: &textAlignment) { alignmentPointer in
                    let settings = [
                        CTParagraphStyleSetting(
                            spec: .lineBreakMode,
                            valueSize: MemoryLayout<CTLineBreakMode>.size,
                            value: lineBreakPointer
                        ),
                        CTParagraphStyleSetting(
                            spec: .minimumLineSpacing,
                            valueSize: MemoryLayout<CGFloat>.size,
                            value: lineSpacingPointer
                        ),
                        CTParagraphStyleSetting(
                            spec: .maximumLineSpacing,
                            valueSize: MemoryLayout<CGFloat>.size,
                            value: lineSpacingPointer
                        ),
                        CTParagraphStyleSetting(
                            spec: .alignment,
                            valueSize: MemoryLayout<CTTextAlignment>.size,
                            value: alignmentPointer
                        )
                    ]
                    return CTParagraphStyleCreate(settings, settings.count)
                }
            }
        }
    }

    private static func attributedText(
        _ text: String,
        font: NSFont,
        color: NSColor,
        kern: CGFloat,
        alignment: NSTextAlignment,
        lineSpacingFactor: CGFloat = 0.08,
        tailTruncate: Bool = false
    ) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font as CTFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): makeParagraphStyle(
                fontSize: font.pointSize,
                alignment: alignment,
                lineSpacingFactor: lineSpacingFactor,
                tailTruncate: tailTruncate
            )
        ]
        if kern != 0 {
            attributes[NSAttributedString.Key(kCTKernAttributeName as String)] = kern
        }
        return NSAttributedString(string: text, attributes: attributes)
    }

    private static func framesetter(
        text: String,
        font: NSFont,
        color: NSColor = .black,
        kern: CGFloat = 0,
        alignment: NSTextAlignment = .left,
        lineSpacingFactor: CGFloat = 0.08,
        tailTruncate: Bool = false
    ) -> CTFramesetter {
        CTFramesetterCreateWithAttributedString(attributedText(
            text,
            font: font,
            color: color,
            kern: kern,
            alignment: alignment,
            lineSpacingFactor: lineSpacingFactor,
            tailTruncate: tailTruncate
        ))
    }

    public static var layoutCacheEntryCount: Int { layoutCache.count }

    public static func clearLayoutCache() { layoutCache.removeAll() }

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
                    sourceAlignment: .left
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

    private struct DirectSurfaceBuffer {
        let data: CFData
        let ptr: UnsafePointer<UInt8>
        let bytesPerRow: Int
        let isBGRA: Bool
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

        let hDiff = abs(left.r - right.r) + abs(left.g - right.g) + abs(left.b - right.b)
        let vDiff = abs(top.r - bot.r) + abs(top.g - bot.g) + abs(top.b - bot.b)
        let (start, end, horiz): ((r: Double, g: Double, b: Double), (r: Double, g: Double, b: Double), Bool) =
            (hDiff > 0.035 || vDiff > 0.035) ? (hDiff >= vDiff ? (left, right, true) : (top, bot, false)) : (all, all, true)
        let midBg = ((start.r + end.r) * 0.5, (start.g + end.g) * 0.5, (start.b + end.b) * 0.5)
        let isDark = !PixelColorSampler.prefersDarkForeground(red: midBg.0, green: midBg.1, blue: midBg.2)

        // Check outlier fraction against mode luminance so 1px UI dividers never falsely trigger frosted cards,
        // while true multi-tone/photographic splits do.
        let modeLum = PixelColorSampler.relativeLuminance(red: midBg.0, green: midBg.1, blue: midBg.2)
        let outlierCount = allSamples.filter {
            abs(PixelColorSampler.relativeLuminance(red: $0.0, green: $0.1, blue: $0.2) - modeLum) > 0.18
        }.count
        let isComplex = Double(outlierCount) / Double(max(1, allSamples.count)) > 0.35

        // Free-space pixel raycast: march outward along uniform background until hitting pixel borders or sibling OCR rects.
        let (freeLeftPx, freeRightPx, freeBottomPx) = raycastFreeCorridor(
            pixel: pixel,
            width: width,
            height: height,
            minX: minX,
            maxX: maxX,
            minY: minY,
            maxY: maxY,
            bg: midBg,
            allRects: allRects,
            index: index
        )
        let freeLeftNorm = max(0.0, min(Double(normalizedRect.minX), Double(freeLeftPx) / Double(width)))
        let freeRightNorm = min(1.0, max(Double(normalizedRect.maxX), Double(freeRightPx) / Double(width)))
        let freeBottomNorm = min(1.0, max(Double(normalizedRect.maxY), Double(freeBottomPx) / Double(height)))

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

        // Top-25% core-ink foreground extraction with hue-variance gate
        var fgWithDist: [(color: (Double, Double, Double), dist: Double)] = []
        for row in 1...7 {
            let py = max(0, min(height - 1, minY + spanY * row / 8))
            for col in 1...15 {
                let px = max(0, min(width - 1, minX + spanX * col / 16))
                let c = pixel(px, py)
                let dist = abs(c.0 - midBg.0) + abs(c.1 - midBg.1) + abs(c.2 - midBg.2)
                if dist > 0.14 {
                    fgWithDist.append((c, dist))
                }
            }
        }
        let sortedInk = fgWithDist.sorted { $0.dist > $1.dist }
        let coreInkCount = max(1, sortedInk.count / 4)
        let coreInk = sortedInk.isEmpty ? [] : Array(sortedInk.prefix(coreInkCount)).map(\.color)
        let fgMedian = uniformHueInkColor(from: coreInk)

        return BlockSurfaceProfile(
            startR: start.r, startG: start.g, startB: start.b,
            endR: end.r, endG: end.g, endB: end.b,
            isHorizontal: horiz, isDark: isDark, isComplex: isComplex,
            fgR: fgMedian?.r, fgG: fgMedian?.g, fgB: fgMedian?.b,
            isBoldSource: false,
            freeLeftNormalized: freeLeftNorm,
            freeRightNormalized: freeRightNorm,
            freeBottomNormalized: freeBottomNorm,
            sourceAlignment: sourceAlignment
        )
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
    ) -> (leftPx: Int, rightPx: Int, bottomPx: Int) {
        let probeYs = [
            max(0, min(height - 1, minY + (maxY - minY) / 4)),
            max(0, min(height - 1, (minY + maxY) / 2)),
            max(0, min(height - 1, minY + (maxY - minY) * 3 / 4))
        ]
        let probeXs = [
            max(0, min(width - 1, minX + (maxX - minX) / 4)),
            max(0, min(width - 1, (minX + maxX) / 2)),
            max(0, min(width - 1, minX + (maxX - minX) * 3 / 4))
        ]
        @inline(__always)
        func matchesBg(_ c: (Double, Double, Double)) -> Bool {
            abs(c.0 - bg.0) + abs(c.1 - bg.1) + abs(c.2 - bg.2) <= 0.11
        }
        let step = max(1, min(3, width / 400))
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
        var y = min(height - 1, maxY + inset + step)
        while y < bottomLimit {
            if probeXs.contains(where: { !matchesBg(pixel($0, y)) }) {
                bottomPx = max(maxY, y - inset - step)
                break
            }
            bottomPx = y + 1
            y += step
        }
        return (min(minX, leftPx), max(maxX, rightPx), max(maxY, bottomPx))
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

    public static func layoutBlocks(_ blocks: [TranslatedTextBlock], in imageRect: NSRect) -> [RenderedTranslationBlock] {
        layoutBlocksWithFlow(blocks, in: imageRect, allowVerticalGrowth: false, maxDisplayHeight: nil).items
    }

    public static func layoutBlocksWithFlow(
        _ blocks: [TranslatedTextBlock],
        in imageRect: NSRect,
        allowVerticalGrowth: Bool = false,
        maxDisplayHeight: CGFloat? = nil
    ) -> TranslationLayoutOutput {
        guard imageRect.width > 4, imageRect.height > 4, !blocks.isEmpty else {
            return TranslationLayoutOutput(items: [], requiredDisplayHeight: imageRect.height)
        }
        var h = Hasher()
        for b in blocks {
            h.combine(b.id)
            h.combine(b.translatedText)
            h.combine(b.lineCount)
            h.combine(b.isDarkBackground)
            h.combine(b.isComplexBackground)
            h.combine(b.role)
            h.combine(b.sourceAlignment)
            for v in [
                b.normalizedRect.minX, b.normalizedRect.minY, b.normalizedRect.width, b.normalizedRect.height,
                b.freeLeftNormalized, b.freeRightNormalized, b.freeBottomNormalized
            ] {
                h.combine(Int((v * 10_000).rounded()))
            }
            for v in [b.backgroundRed, b.backgroundGreen, b.backgroundBlue, b.gradientEndRed] {
                h.combine(Int((v * 255).rounded()))
            }
        }
        let growthKey = (allowVerticalGrowth ? 1 : 0) ^ Int(((maxDisplayHeight ?? 0) * 2).rounded())
        let startGen = layoutCache.generation
        let key = LayoutCacheKey(
            rx: Int((imageRect.minX * 2).rounded()),
            ry: Int((imageRect.minY * 2).rounded()),
            rw: Int((imageRect.width * 2).rounded()),
            rh: Int((imageRect.height * 2).rounded()),
            growthKey: growthKey,
            blocksHash: h.finalize(),
            count: blocks.count
        )
        if let hit = layoutCache.value(forKey: key) { return hit }

        let baseRects = blocks.map { block -> NSRect in
            let nr = block.normalizedRect
            return NSRect(
                x: imageRect.minX + nr.minX * imageRect.width,
                y: imageRect.minY + (1.0 - nr.maxY) * imageRect.height,
                width: max(min(20, imageRect.width), nr.width * imageRect.width),
                height: max(min(14, imageRect.height), nr.height * imageRect.height)
            )
        }

        let naturalLineHeights = blocks.indices.map { idx in
            singleLineHeight(for: blocks[idx], baseRect: baseRects[idx], imageRect: imageRect)
        }
        let bodyHeights = blocks.indices
            .filter { blocks[$0].role == .body }
            .map { naturalLineHeights[$0] }
        let sortedLineHeights = (bodyHeights.isEmpty ? naturalLineHeights : bodyHeights).sorted()
        let medianBodyLineH = sortedLineHeights[(sortedLineHeights.count - 1) / 2]

        // Partition blocks into columns for coherent flow layout
        var columnGroups: [(minX: Double, maxX: Double, indices: [Int])] = []
        for idx in blocks.indices {
            let b = blocks[idx]
            if let gIdx = columnGroups.firstIndex(where: {
                abs($0.minX - b.columnNormalizedMinX) < 0.04 && abs($0.maxX - b.columnNormalizedMaxX) < 0.04
            }) {
                columnGroups[gIdx].indices.append(idx)
            } else {
                columnGroups.append((b.columnNormalizedMinX, b.columnNormalizedMaxX, [idx]))
            }
        }

        var resultSlots = [RenderedTranslationBlock?](repeating: nil, count: blocks.count)
        let allowedFloorY: CGFloat = allowVerticalGrowth
            ? (imageRect.maxY - max(imageRect.height, maxDisplayHeight ?? imageRect.height * 2.5))
            : (imageRect.minY + min(2.0, imageRect.height * 0.1))

        for group in columnGroups {
            let sortedIndices = group.indices.sorted { baseRects[$0].maxY > baseRects[$1].maxY }
            var bodyScale: CGFloat = 1.0
            var laidOutGroup = layoutColumnFlow(
                indices: sortedIndices,
                blocks: blocks,
                baseRects: baseRects,
                naturalLineHeights: naturalLineHeights,
                medianBodyLineH: medianBodyLineH,
                bodyScale: bodyScale,
                imageRect: imageRect,
                allowVerticalGrowth: allowVerticalGrowth
            )
            let minGroupY = laidOutGroup.map(\.cardRect.minY).min() ?? imageRect.minY
            if minGroupY < allowedFloorY {
                var lo: CGFloat = allowVerticalGrowth ? 0.72 : 0.48
                var hi: CGFloat = 1.0
                for _ in 0..<6 where (hi - lo) > 0.03 {
                    let mid = (lo + hi) * 0.5
                    let cand = layoutColumnFlow(
                        indices: sortedIndices,
                        blocks: blocks,
                        baseRects: baseRects,
                        naturalLineHeights: naturalLineHeights,
                        medianBodyLineH: medianBodyLineH,
                        bodyScale: mid,
                        imageRect: imageRect,
                        allowVerticalGrowth: allowVerticalGrowth
                    )
                    let candMinY = cand.map(\.cardRect.minY).min() ?? imageRect.minY
                    if candMinY >= allowedFloorY {
                        bodyScale = mid
                        laidOutGroup = cand
                        lo = mid
                    } else {
                        hi = mid
                    }
                }
                if (laidOutGroup.map(\.cardRect.minY).min() ?? imageRect.minY) < allowedFloorY {
                    laidOutGroup = layoutColumnFlow(
                        indices: sortedIndices,
                        blocks: blocks,
                        baseRects: baseRects,
                        naturalLineHeights: naturalLineHeights,
                        medianBodyLineH: medianBodyLineH,
                        bodyScale: lo,
                        imageRect: imageRect,
                        allowVerticalGrowth: allowVerticalGrowth
                    )
                }
            }

            for (pos, blockIdx) in sortedIndices.enumerated() {
                var item = laidOutGroup[pos]
                if !allowVerticalGrowth {
                    let clamped = clampRect(item.cardRect, to: imageRect)
                    if clamped != item.cardRect {
                        item = refitBlock(item, inside: clamped)
                    }
                }
                resultSlots[blockIdx] = item
            }
        }

        let finalItems = resultSlots.compactMap { $0 }
        let lowestMinY = finalItems.map(\.cardRect.minY).min() ?? imageRect.minY
        let requiredDisplayHeight = max(imageRect.height, imageRect.maxY - lowestMinY + 6.0)
        let output = TranslationLayoutOutput(items: finalItems, requiredDisplayHeight: requiredDisplayHeight)
        _ = layoutCache.insert(output, forKey: key, ifGeneration: startGen)
        return output
    }

    private static func layoutColumnFlow(
        indices: [Int],
        blocks: [TranslatedTextBlock],
        baseRects: [NSRect],
        naturalLineHeights: [CGFloat],
        medianBodyLineH: CGFloat,
        bodyScale: CGFloat,
        imageRect: NSRect,
        allowVerticalGrowth: Bool
    ) -> [RenderedTranslationBlock] {
        var rendered: [RenderedTranslationBlock] = []
        rendered.reserveCapacity(indices.count)
        var prevBottomY = imageRect.maxY + 10_000.0
        let minFlowGap: CGFloat = 4.0

        for idx in indices {
            let block = blocks[idx]
            let baseRect = baseRects[idx]
            let naturalLineH = naturalLineHeights[idx]
            let isHeading = block.role == .heading
                || block.isBoldSource
                || (block.lineCount == 1 && naturalLineH >= medianBodyLineH * 1.18)
            let isCaption = !isHeading && block.role == .caption

            let rawStartSize: CGFloat
            let weight: NSFont.Weight
            if isHeading {
                rawStartSize = max(10.5, min(32.0, naturalLineH * 0.86))
                weight = .semibold
            } else if isCaption {
                rawStartSize = max(8.5, min(18.0, naturalLineH * 0.84 * bodyScale))
                weight = .regular
            } else {
                rawStartSize = max(9.0, min(26.0, medianBodyLineH * 0.84 * bodyScale))
                weight = .regular
            }
            let minSize = isHeading ? max(9.5, rawStartSize * 0.72) : max(7.0, min(10.0, naturalLineH * 0.54))

            let surface = resolvedSurfaceColors(for: block)
            let corridor = horizontalCorridor(for: block, index: idx, baseRects: baseRects, in: imageRect)
            let covered = baseRect.insetBy(dx: -3, dy: -2)
            let targetTopY = min(covered.maxY, prevBottomY - minFlowGap)

            let alignment = block.sourceAlignment.nsAlignment
            let availW = max(12.0, corridor.maxX - corridor.minX)
            let padX: CGFloat = 4.0
            let innerW = max(8.0, availW - padX * 2)

            var chosenFont = NSFont.systemFont(ofSize: rawStartSize, weight: weight)
            var chosenLineSpacing: CGFloat = 0.08
            var chosenKern: CGFloat = 0
            var needsTailTruncation = false

            // Single-line comfortable fit check in horizontal corridor first (keeps headings 100% original size!)
            let singleLineMeasure = measureText(block.translatedText, font: chosenFont, maxWidth: 10_000, kern: 0, alignment: alignment, lineSpacingFactor: chosenLineSpacing)
            let fitsSingleLineInCorridor = singleLineMeasure.width <= innerW && block.lineCount == 1

            if !fitsSingleLineInCorridor {
                let multiMeasure = measureText(block.translatedText, font: chosenFont, maxWidth: innerW, kern: 0, alignment: alignment, lineSpacingFactor: chosenLineSpacing)
                let neededH = ceil(multiMeasure.height) + 6.0
                let maxSingleBlockH = allowVerticalGrowth
                    ? max(covered.height * 3.5, neededH)
                    : max(covered.height, targetTopY - imageRect.minY - 2.0)

                if neededH > maxSingleBlockH && rawStartSize > minSize {
                    var lo = minSize
                    var hi = rawStartSize
                    var fitFound = false
                    for _ in 0..<7 where (hi - lo) > 0.25 {
                        let mid = (lo + hi) * 0.5
                        let cand = NSFont.systemFont(ofSize: mid, weight: weight)
                        if fitsCompletely(block.translatedText, font: cand, maxWidth: innerW, maxHeight: max(12.0, maxSingleBlockH - 6.0), kern: 0, lineSpacingFactor: 0.05) {
                            chosenFont = cand
                            chosenLineSpacing = 0.05
                            fitFound = true
                            lo = mid
                        } else {
                            hi = mid
                        }
                    }
                    if !fitFound {
                        chosenFont = NSFont.systemFont(ofSize: minSize, weight: weight)
                        chosenLineSpacing = 0.02
                        chosenKern = -0.015 * minSize
                        needsTailTruncation = !fitsCompletely(
                            block.translatedText,
                            font: chosenFont,
                            maxWidth: innerW,
                            maxHeight: max(12.0, maxSingleBlockH - 6.0),
                            kern: chosenKern,
                            lineSpacingFactor: 0.02
                        )
                    }
                }
            }

            let measured = measureText(block.translatedText, font: chosenFont, maxWidth: innerW, kern: chosenKern, alignment: alignment, lineSpacingFactor: chosenLineSpacing)
            let desiredCardW = max(covered.width, min(availW, ceil(measured.width) + padX * 2 + 2.0))
            let desiredCardH = max(covered.height, ceil(measured.height) + 6.0)

            let cardX: CGFloat
            switch block.sourceAlignment {
            case .center:
                let centeredX = baseRect.midX - desiredCardW * 0.5
                cardX = max(corridor.minX, min(corridor.maxX - desiredCardW, centeredX))
            case .right:
                cardX = max(corridor.minX, min(corridor.maxX - desiredCardW, covered.maxX - desiredCardW))
            case .left:
                cardX = max(corridor.minX, min(corridor.maxX - desiredCardW, covered.minX))
            }
            let cardRect = NSRect(x: cardX, y: targetTopY - desiredCardH, width: desiredCardW, height: desiredCardH)
            let expandedHoriz = cardRect.width > covered.width + 1.0
            let effectiveAlignment: NSTextAlignment = (block.lineCount == 1 && block.translatedText.count <= 20 && !expandedHoriz && block.sourceAlignment == .center)
                ? .center
                : (block.sourceAlignment == .center && !expandedHoriz ? .center : alignment)

            let item = buildRenderedBlock(
                block: block,
                imageRect: imageRect,
                cardRect: cardRect,
                font: chosenFont,
                isExpanded: cardRect.width > covered.width + 0.5 || cardRect.height > covered.height + 0.5,
                isFrosted: surface.isFrosted,
                isTightlyFitted: chosenKern < 0,
                alignment: effectiveAlignment,
                kern: chosenKern,
                lineSpacingFactor: chosenLineSpacing,
                needsTailTruncation: needsTailTruncation,
                startColor: surface.startColor,
                endColor: surface.endColor,
                textColor: surface.textColor
            )
            rendered.append(item)
            prevBottomY = item.cardRect.minY
        }
        return rendered
    }

    private static func horizontalCorridor(
        for block: TranslatedTextBlock,
        index: Int,
        baseRects: [NSRect],
        in imageRect: NSRect
    ) -> (minX: CGFloat, maxX: CGFloat) {
        let baseRect = baseRects[index]
        let edgePad = min(2.0, imageRect.width * 0.1)
        var minX = max(imageRect.minX + edgePad, imageRect.minX + CGFloat(max(block.columnNormalizedMinX, block.freeLeftNormalized)) * imageRect.width)
        var maxX = min(imageRect.maxX - edgePad, imageRect.minX + CGFloat(min(block.columnNormalizedMaxX, block.freeRightNormalized)) * imageRect.width)
        if block.columnNormalizedMaxX < 0.99 {
            maxX = min(maxX, imageRect.minX + CGFloat(block.columnNormalizedMaxX) * imageRect.width + 6.0)
        } else if block.role != .heading && baseRect.width >= imageRect.width * 0.42 && block.freeRightNormalized >= 0.99 {
            maxX = min(maxX, baseRect.maxX + 36.0)
        }
        for (j, sib) in baseRects.enumerated() where j != index {
            if abs(sib.midY - baseRect.midY) < max(baseRect.height, sib.height) * 0.85 {
                if sib.maxX <= baseRect.minX + 1 {
                    minX = max(minX, sib.maxX + 6.0)
                }
                if sib.minX >= baseRect.maxX - 1 {
                    maxX = min(maxX, sib.minX - 6.0)
                }
            }
        }
        minX = min(minX, baseRect.minX)
        maxX = max(maxX, min(imageRect.maxX - edgePad, baseRect.maxX + 2.0))
        if maxX <= minX {
            maxX = min(imageRect.maxX - edgePad, minX + max(16.0, baseRect.width))
        }
        return (minX, maxX)
    }

    private static func resolvedSurfaceColors(for block: TranslatedTextBlock) -> (isFrosted: Bool, startColor: NSColor, endColor: NSColor, textColor: NSColor) {
        let rawStart = (block.backgroundRed, block.backgroundGreen, block.backgroundBlue)
        let rawEnd = (block.gradientEndRed, block.gradientEndGreen, block.gradientEndBlue)
        let midRGB = ((rawStart.0 + rawEnd.0) * 0.5, (rawStart.1 + rawEnd.1) * 0.5, (rawStart.2 + rawEnd.2) * 0.5)
        let darkInkChoice = PixelColorSampler.prefersDarkForeground(red: midRGB.0, green: midRGB.1, blue: midRGB.2)
        let defaultInkRGB: (Double, Double, Double) = darkInkChoice ? (0.04, 0.04, 0.05) : (0.99, 0.99, 0.99)
        let minContrast = min(wcagContrast(rawStart, defaultInkRGB), wcagContrast(rawEnd, defaultInkRGB))
        let isFrosted = block.isComplexBackground || minContrast < 4.5

        if isFrosted {
            if darkInkChoice {
                let c = NSColor(srgbRed: 0.95 + rawStart.0 * 0.04, green: 0.95 + rawStart.1 * 0.04, blue: 0.96 + rawStart.2 * 0.04, alpha: 1)
                return (true, c, c, darkInk)
            } else {
                let c = NSColor(srgbRed: 0.09 + rawStart.0 * 0.07, green: 0.10 + rawStart.1 * 0.07, blue: 0.12 + rawStart.2 * 0.07, alpha: 1)
                return (true, c, c, lightInk)
            }
        }
        let startC = NSColor(srgbRed: rawStart.0, green: rawStart.1, blue: rawStart.2, alpha: 1)
        let endC = NSColor(srgbRed: rawEnd.0, green: rawEnd.1, blue: rawEnd.2, alpha: 1)
        let fg: NSColor
        if let fr = block.foregroundRed, let fgVal = block.foregroundGreen, let fb = block.foregroundBlue,
           wcagContrast(midRGB, (fr, fgVal, fb)) >= 4.0 {
            fg = NSColor(srgbRed: fr, green: fgVal, blue: fb, alpha: 1)
        } else {
            fg = darkInkChoice ? darkInk : lightInk
        }
        return (false, startC, endC, fg)
    }

    private static func wcagContrast(_ c1: (Double, Double, Double), _ c2: (Double, Double, Double)) -> Double {
        let l1 = PixelColorSampler.relativeLuminance(red: c1.0, green: c1.1, blue: c1.2)
        let l2 = PixelColorSampler.relativeLuminance(red: c2.0, green: c2.1, blue: c2.2)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private static func singleLineHeight(for block: TranslatedTextBlock, baseRect: NSRect, imageRect: NSRect) -> CGFloat {
        if !block.lineRects.isEmpty {
            let heights = block.lineRects.map { $0.height * imageRect.height }.sorted()
            return max(8.0, heights[heights.count / 2])
        }
        return max(8.0, baseRect.height / max(1, CGFloat(block.lineCount)))
    }

    private static func refitBlock(_ item: RenderedTranslationBlock, inside rect: NSRect) -> RenderedTranslationBlock {
        let aw = max(8, rect.width - 8)
        let ah = max(8, rect.height - 4)
        var font = item.font
        var tight = item.isTightlyFitted
        var spacing = item.lineSpacingFactor
        if !fitsCompletely(item.block.translatedText, font: font, maxWidth: aw, maxHeight: ah, kern: item.kern, lineSpacingFactor: spacing) && font.pointSize > 7.0 {
            var lo: CGFloat = 7.0
            var hi = font.pointSize
            for _ in 0..<6 where (hi - lo) > 0.2 {
                let mid = (lo + hi) * 0.5
                let cand = NSFont.systemFont(ofSize: mid, weight: .regular)
                if fitsCompletely(item.block.translatedText, font: cand, maxWidth: aw, maxHeight: ah, kern: item.kern, lineSpacingFactor: 0.02) {
                    font = cand
                    spacing = 0.02
                    lo = mid
                } else {
                    hi = mid
                }
            }
            if !fitsCompletely(item.block.translatedText, font: font, maxWidth: aw, maxHeight: ah, kern: item.kern, lineSpacingFactor: 0.02) {
                font = NSFont.systemFont(ofSize: 7.0, weight: .regular)
                spacing = 0.02
            }
            tight = true
        }
        let trunc = !fitsCompletely(item.block.translatedText, font: font, maxWidth: aw, maxHeight: ah, kern: item.kern, lineSpacingFactor: spacing)
        return buildRenderedBlock(
            block: item.block,
            imageRect: nil,
            existingLineRects: item.lineAppRects,
            cardRect: rect,
            font: font,
            isExpanded: item.isExpanded,
            isFrosted: item.isFrosted,
            isTightlyFitted: tight,
            alignment: item.alignment,
            kern: item.kern,
            lineSpacingFactor: spacing,
            needsTailTruncation: trunc,
            startColor: item.startColor,
            endColor: item.endColor,
            textColor: item.textColor
        )
    }

    private static func buildRenderedBlock(
        block: TranslatedTextBlock, imageRect: NSRect?, existingLineRects: [NSRect]? = nil,
        cardRect: NSRect, font: NSFont, isExpanded: Bool, isFrosted: Bool,
        isTightlyFitted: Bool, alignment: NSTextAlignment, kern: CGFloat,
        lineSpacingFactor: CGFloat, needsTailTruncation: Bool,
        startColor: NSColor, endColor: NSColor, textColor: NSColor
    ) -> RenderedTranslationBlock {
        let ix = min(isExpanded ? 4.0 : 2.0, cardRect.width * 0.2)
        let iy = min(isExpanded ? 2.0 : 1.0, cardRect.height * 0.2)
        let aw = max(1, cardRect.width - ix * 2)
        let ah = max(1, cardRect.height - iy * 2)
        var verifiedFont = font
        var verifiedTrunc = needsTailTruncation
        if !verifiedTrunc && aw >= 20 && ah >= 14 {
            while !fitsCompletely(block.translatedText, font: verifiedFont, maxWidth: aw, maxHeight: ah, kern: kern, lineSpacingFactor: lineSpacingFactor)
                    && verifiedFont.pointSize > 7.5 {
                verifiedFont = NSFont.systemFont(ofSize: max(7.0, verifiedFont.pointSize - 0.5), weight: NSFontManager.shared.weight(of: font) >= 7 ? .semibold : .regular)
            }
            verifiedTrunc = !fitsCompletely(block.translatedText, font: verifiedFont, maxWidth: aw, maxHeight: ah, kern: kern, lineSpacingFactor: lineSpacingFactor)
        }
        let th = min(ah, max(1, ceil(measureText(block.translatedText, font: verifiedFont, maxWidth: aw, kern: kern, alignment: alignment, lineSpacingFactor: lineSpacingFactor).height) + 3))
        let textRect = NSRect(x: cardRect.minX + ix, y: cardRect.midY - th / 2, width: aw, height: th)
        let lineAppRects: [NSRect]
        if let existingLineRects {
            lineAppRects = existingLineRects
        } else if let imageRect, !block.lineRects.isEmpty {
            lineAppRects = block.lineRects.map { nr in
                NSRect(
                    x: imageRect.minX + nr.minX * imageRect.width - 3,
                    y: imageRect.minY + (1.0 - nr.maxY) * imageRect.height - 2,
                    width: nr.width * imageRect.width + 6,
                    height: nr.height * imageRect.height + 4
                )
            }
        } else {
            lineAppRects = []
        }
        return RenderedTranslationBlock(
            block: block, cardRect: cardRect, textRect: textRect, lineAppRects: lineAppRects, font: verifiedFont,
            isExpanded: isExpanded, isHorizontalGradient: block.gradientIsHorizontal,
            isFrosted: isFrosted, isTightlyFitted: isTightlyFitted,
            alignment: alignment, kern: kern,
            lineSpacingFactor: lineSpacingFactor, needsTailTruncation: verifiedTrunc,
            startColor: startColor, endColor: endColor, textColor: textColor
        )
    }

    public static func draw(
        blocks: [TranslatedTextBlock],
        in imageRect: NSRect,
        allowVerticalGrowth: Bool = false,
        maxDisplayHeight: CGFloat? = nil,
        hoveredID: UUID? = nil
    ) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        draw(
            blocks: blocks,
            in: imageRect,
            allowVerticalGrowth: allowVerticalGrowth,
            maxDisplayHeight: maxDisplayHeight,
            context: context,
            hoveredID: hoveredID
        )
    }

    private static func draw(
        blocks: [TranslatedTextBlock],
        in imageRect: NSRect,
        allowVerticalGrowth: Bool = false,
        maxDisplayHeight: CGFloat? = nil,
        context: CGContext,
        hoveredID: UUID?
    ) {
        let laidOut = layoutBlocksWithFlow(
            blocks,
            in: imageRect,
            allowVerticalGrowth: allowVerticalGrowth,
            maxDisplayHeight: maxDisplayHeight
        ).items
        let nonHovered = laidOut.filter { $0.block.id != hoveredID }
        let hoveredItem = laidOut.first { $0.block.id == hoveredID }

        for item in nonHovered {
            drawSingleBlock(item, hovered: false, context: context)
        }
        if let hoveredItem {
            drawSingleBlock(hoveredItem, hovered: true, context: context)
        }
    }

    private static func drawSingleBlock(_ item: RenderedTranslationBlock, hovered: Bool, context: CGContext) {
        let radius = min(item.isFrosted ? 6.0 : 3.0, min(item.cardRect.width, item.cardRect.height) * 0.35)
        let path = CGPath(roundedRect: item.cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        if hovered {
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: -1.5),
                blur: 8,
                color: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: item.block.isDarkBackground ? 0.30 : 0.12).cgColor
            )
            context.setFillColor(item.startColor.withAlphaComponent(item.isFrosted ? 0.88 : 1.0).cgColor)
            context.addPath(CGPath(
                roundedRect: item.cardRect.insetBy(dx: 0.5, dy: 0.5),
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            ))
            context.fillPath()
            context.restoreGState()
        }
        if !item.isFrosted && item.startColor != item.endColor,
           let gradient = CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
            colors: [item.startColor.cgColor, item.endColor.cgColor] as CFArray,
            locations: nil
           ) {
            context.saveGState()
            for lr in item.lineAppRects {
                context.addPath(CGPath(roundedRect: lr, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
            }
            context.addPath(path)
            context.clip()
            let start = CGPoint(
                x: item.isHorizontalGradient ? item.cardRect.minX : item.cardRect.midX,
                y: item.isHorizontalGradient ? item.cardRect.midY : item.cardRect.maxY
            )
            let end = CGPoint(
                x: item.isHorizontalGradient ? item.cardRect.maxX : item.cardRect.midX,
                y: item.isHorizontalGradient ? item.cardRect.midY : item.cardRect.minY
            )
            context.drawLinearGradient(gradient, start: start, end: end, options: [])
            context.restoreGState()
        } else if !item.isFrosted {
            context.setFillColor(item.startColor.cgColor)
            for lr in item.lineAppRects {
                context.addPath(CGPath(roundedRect: lr, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
                context.fillPath()
            }
            context.addPath(path)
            context.fillPath()
        } else {
            context.setFillColor(item.startColor.withAlphaComponent(0.82).cgColor)
            for lr in item.lineAppRects {
                context.addPath(CGPath(roundedRect: lr, cornerWidth: 4.0, cornerHeight: 4.0, transform: nil))
                context.fillPath()
            }
            context.addPath(path)
            context.fillPath()
        }
        if hovered {
            let accent = Thread.isMainThread
                ? NSColor.controlAccentColor.withAlphaComponent(0.85)
                : NSColor(srgbRed: 0.0, green: 0.478, blue: 1.0, alpha: 0.85)
            context.setStrokeColor(accent.cgColor)
            context.setLineWidth(1.4)
            context.addPath(path)
            context.strokePath()
        }
        let setter = framesetter(
            text: item.block.translatedText,
            font: item.font,
            color: item.textColor,
            kern: item.kern,
            alignment: item.alignment,
            lineSpacingFactor: item.lineSpacingFactor,
            tailTruncate: item.needsTailTruncation
        )
        let textPath = CGPath(rect: item.textRect, transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), textPath, nil)
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
    }

    public static func fitsCompletely(
        _ text: String,
        font: NSFont,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        kern: CGFloat = 0,
        lineSpacingFactor: CGFloat = 0.08
    ) -> Bool {
        let setter = framesetter(
            text: text,
            font: font,
            kern: kern,
            alignment: .left,
            lineSpacingFactor: lineSpacingFactor,
            tailTruncate: false
        )
        let rect = CGRect(x: 0, y: 0, width: max(1, maxWidth), height: max(1, maxHeight))
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil)
        let visible = CTFrameGetVisibleStringRange(frame)
        return visible.location + visible.length >= (text as NSString).length
    }

    public static func hitTestRendered(at viewPoint: NSPoint, blocks: [TranslatedTextBlock], in imageRect: NSRect) -> RenderedTranslationBlock? {
        layoutBlocks(blocks, in: imageRect).reversed().first(where: { $0.cardRect.contains(viewPoint) })
    }

    public static func hitTest(at viewPoint: NSPoint, blocks: [TranslatedTextBlock], in imageRect: NSRect) -> TranslatedTextBlock? {
        hitTestRendered(at: viewPoint, blocks: blocks, in: imageRect)?.block
    }

    public static func renderCompositeImage(base: CGImage, blocks: [TranslatedTextBlock], imageInset: CGFloat = 0, scale: Double = 1.0) throws -> CGImage {
        guard base.width > 0, base.height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: base.width,
                height: base.height,
                bitsPerComponent: 8,
                bytesPerRow: base.width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw ImageOutputError.compositionFailed
        }
        let full = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        context.draw(base, in: full)
        let target = full.insetBy(dx: imageInset * scale, dy: imageInset * scale)
        if target.width > 4, target.height > 4 {
            draw(blocks: blocks, in: target, context: context, hoveredID: nil)
        }
        guard let output = context.makeImage() else {
            throw ImageOutputError.compositionFailed
        }
        return output
    }

    private static func measureText(
        _ text: String,
        font: NSFont,
        maxWidth: CGFloat,
        kern: CGFloat = 0,
        alignment: NSTextAlignment = .left,
        lineSpacingFactor: CGFloat = 0.08
    ) -> NSSize {
        let setter = framesetter(
            text: text,
            font: font,
            kern: kern,
            alignment: alignment,
            lineSpacingFactor: lineSpacingFactor
        )
        let size = CTFramesetterSuggestFrameSizeWithConstraints(
            setter,
            CFRange(location: 0, length: 0),
            nil,
            CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
            nil
        )
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    private static func clampRect(_ rect: NSRect, to bounds: NSRect) -> NSRect {
        let px = min(2.0, bounds.width * 0.1), py = min(2.0, bounds.height * 0.1)
        var r = rect
        r.size.width = max(1, min(r.width, max(1, bounds.width - px * 2)))
        r.size.height = max(1, min(r.height, max(1, bounds.height - py * 2)))
        r.origin.x = max(bounds.minX + px, min(bounds.maxX - px - r.width, r.origin.x))
        r.origin.y = max(bounds.minY + py, min(bounds.maxY - py - r.height, r.origin.y))
        return r
    }
}

@MainActor
public final class ImageIntelligenceStore: ObservableObject {
    public enum CopiedKind: Equatable { case fullSource, fullTranslation, translatedImage, block }

    @Published public var blocks: [TranslatedTextBlock] = []
    @Published public var recognizedText = ""
    @Published public var translatedText = ""
    @Published public var direction: TranslationDirection = .automatic
    @Published public var showingOriginal = false
    @Published public var isRunning = false
    @Published public var status = ""
    @Published public var errorMessage: String?
    @Published public var downloadSource: Locale.Language?
    @Published public var downloadTarget: Locale.Language?
    @Published public var lastCopiedKind: CopiedKind?

    private var lastTranslatedImageFingerprint: CGImageContentFingerprint?
    private var lastTranslatedDirection: TranslationDirection?
    private var toastTask: Task<Void, Never>?
    private var activeTask: Task<Void, Never>?
    private var runGeneration: UInt64 = 0

    public init() {}

    public func reset() {
        runGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        toastTask?.cancel()
        blocks = []
        recognizedText = ""
        translatedText = ""
        showingOriginal = false
        isRunning = false
        status = ""
        errorMessage = nil
        downloadSource = nil
        downloadTarget = nil
        lastCopiedKind = nil
        lastTranslatedImageFingerprint = nil
        lastTranslatedDirection = nil
    }

    @discardableResult
    public func extractFullText(from image: CGImage) async -> String {
        let ocr = try? await OCRService.recognize(image: image)
        let ordered = ocr?.layout.orderedPlainText ?? ""
        let merged = ordered.isEmpty
            ? OCRTextFormatter.mergeNewlines((ocr?.lines ?? []).joined(separator: "\n"))
            : ordered
        recognizedText = merged
        return merged
    }

    public func translateImage(_ image: CGImage, force: Bool = false) async {
        let imageFingerprint = CGImageContentFingerprint.forSession(image)
        if !force, !blocks.isEmpty, lastTranslatedImageFingerprint == imageFingerprint, lastTranslatedDirection == direction {
            showingOriginal = false
            return
        }
        if !force, isRunning, lastTranslatedImageFingerprint == imageFingerprint, lastTranslatedDirection == direction { return }

        activeTask?.cancel()
        runGeneration &+= 1
        let gen = runGeneration
        lastTranslatedImageFingerprint = imageFingerprint
        lastTranslatedDirection = direction
        isRunning = true
        errorMessage = nil
        downloadSource = nil
        downloadTarget = nil
        showingOriginal = false
        status = "正在识别并翻译图中文字…"

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.runGeneration == gen { self.isRunning = false } }
            do {
                let ocr = try await OCRService.recognize(image: image)
                guard self.runGeneration == gen, !Task.isCancelled else { return }
                let rawBlocks = ocr.blocks.isEmpty ? ocr.observations.map { OCRTextBlock(sourceText: $0.text, normalizedRect: $0.normalizedRect, lineCount: 1) } : ocr.blocks
                let filtered = rawBlocks.filter { OCRTextFormatter.containsTranslatableText($0.sourceText) }
                let ocrBlocks = filtered.isEmpty ? rawBlocks : filtered
                self.recognizedText = ocrBlocks.map(\.sourceText).joined(separator: "\n\n")
                guard !ocrBlocks.isEmpty else {
                    self.blocks = []
                    self.translatedText = ""
                    self.status = "图中未检测到可翻译的文字"
                    self.errorMessage = "图中未检测到可翻译的文字"
                    return
                }
                let batch = try await TranslationService.translateBlocks(ocrBlocks.map(\.sourceText), direction: self.direction)
                guard self.runGeneration == gen, !Task.isCancelled else { return }
                if batch.requiresDownload {
                    self.downloadSource = batch.sourceLanguage
                    self.downloadTarget = batch.targetLanguage
                    self.errorMessage = batch.status
                    self.status = "需要下载离线语言包"
                    return
                }
                let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(
                    image: image,
                    rects: ocrBlocks.map(\.normalizedRect)
                )
                guard self.runGeneration == gen, !Task.isCancelled else { return }
                let built: [TranslatedTextBlock] = ocrBlocks.enumerated().map { idx, src in
                    let dst = batch.translatedTexts.indices.contains(idx) ? batch.translatedTexts[idx] : src.sourceText
                    let s = profiles[idx]
                    return TranslatedTextBlock(
                        id: src.id,
                        sourceText: src.sourceText,
                        translatedText: dst,
                        normalizedRect: src.normalizedRect,
                        lineCount: src.lineCount,
                        backgroundRed: s.startR,
                        backgroundGreen: s.startG,
                        backgroundBlue: s.startB,
                        gradientEndRed: s.endR,
                        gradientEndGreen: s.endG,
                        gradientEndBlue: s.endB,
                        gradientIsHorizontal: s.isHorizontal,
                        isDarkBackground: s.isDark,
                        isComplexBackground: s.isComplex,
                        columnNormalizedMinX: src.columnNormalizedMinX,
                        columnNormalizedMaxX: src.columnNormalizedMaxX,
                        freeLeftNormalized: s.freeLeftNormalized,
                        freeRightNormalized: s.freeRightNormalized,
                        freeBottomNormalized: s.freeBottomNormalized,
                        lineRects: src.lineRects,
                        foregroundRed: s.fgR,
                        foregroundGreen: s.fgG,
                        foregroundBlue: s.fgB,
                        isBoldSource: s.isBoldSource,
                        role: src.role,
                        sourceAlignment: s.sourceAlignment
                    )
                }
                self.blocks = built
                self.translatedText = built.map(\.translatedText).joined(separator: "\n\n")
                self.status = "已完成原图离线翻译 · 共 \(built.count) 段"
            } catch {
                guard self.runGeneration == gen, !(error is CancellationError) else { return }
                if case TranslationServiceError.unavailable(_, let src, let dst) = error {
                    self.downloadSource = src
                    self.downloadTarget = dst
                }
                self.errorMessage = error.localizedDescription
                self.status = "翻译失败"
            }
        }
        activeTask = task
        await task.value
    }

    public func setDirection(_ newDirection: TranslationDirection, image: CGImage) async {
        direction = newDirection
        await translateImage(image, force: true)
    }

    public func prepareTranslationDownload(image: CGImage) async {
        guard let source = downloadSource, let target = downloadTarget else { return }
        isRunning = true
        errorMessage = nil
        status = "正在调用系统界面准备语言包…"
        let prepared = await TranslationDownloadCoordinator().prepare(source: source, target: target)
        isRunning = false
        guard prepared else {
            errorMessage = "语言包准备未完成，请重试或前往系统设置下载"
            status = "翻译未完成"
            return
        }
        downloadSource = nil
        downloadTarget = nil
        await translateImage(image, force: true)
    }

    public func copyFullSourceText(from image: CGImage) async {
        let text = recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? await extractFullText(from: image) : recognizedText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = "未识别到文字"
            return
        }
        copyToPasteboard(text, kind: .fullSource)
    }

    public func copyFullTranslatedText() { copyToPasteboard(translatedText, kind: .fullTranslation) }
    public func copyBlock(_ block: TranslatedTextBlock) { copyToPasteboard(block.translatedText, kind: .block) }
    public func markTranslatedImageCopied() { showCopiedFeedback(.translatedImage) }

    private func copyToPasteboard(_ text: String, kind: CopiedKind) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else {
            errorMessage = "系统剪贴板拒绝写入"
            return
        }
        showCopiedFeedback(kind)
    }

    private func showCopiedFeedback(_ kind: CopiedKind) {
        lastCopiedKind = kind
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { self?.lastCopiedKind = nil }
        }
    }
}
