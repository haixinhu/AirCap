import Accelerate
import AppKit
import Combine
import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
import os
import TranslationKit
import VisionIntelKit

struct SurfaceBackdropPatch: @unchecked Sendable {
    let image: CGImage
    let normalizedRect: CGRect
    let isDark: Bool
    let retainedBytes: Int
}

final class BoundedPatchCache: @unchecked Sendable {
    private struct State {
        var entries: [UUID: SurfaceBackdropPatch] = [:]
        var order: [UUID] = []
        var totalBytes = 0
        var generation: UInt64 = 0
    }

    private let maxCount: Int
    private let maxBytes: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(maxCount: Int, maxBytes: Int) {
        self.maxCount = maxCount
        self.maxBytes = maxBytes
    }

    var count: Int { state.withLock { $0.entries.count } }
    var totalBytes: Int { state.withLock { $0.totalBytes } }
    var generation: UInt64 { state.withLock { $0.generation } }

    func value(forKey key: UUID) -> SurfaceBackdropPatch? {
        state.withLock { state in
            guard let value = state.entries[key] else { return nil }
            touch(key, in: &state)
            return value
        }
    }

    func insert(_ value: SurfaceBackdropPatch, forKey key: UUID, ifGeneration expected: UInt64? = nil) -> Bool {
        state.withLock { state in
            guard expected == nil || expected == state.generation, value.retainedBytes <= maxBytes else { return false }
            if let previous = state.entries.removeValue(forKey: key) {
                state.totalBytes -= previous.retainedBytes
                state.order.removeAll { $0 == key }
            }
            state.entries[key] = value
            state.order.append(key)
            state.totalBytes += value.retainedBytes
            while state.entries.count > maxCount || state.totalBytes > maxBytes, let oldest = state.order.first {
                state.order.removeFirst()
                if let removed = state.entries.removeValue(forKey: oldest) {
                    state.totalBytes -= removed.retainedBytes
                }
            }
            return true
        }
    }

    func removeAll() {
        state.withLock { state in
            state.entries.removeAll()
            state.order.removeAll()
            state.totalBytes = 0
            state.generation &+= 1
        }
    }

    private func touch(_ key: UUID, in state: inout State) {
        state.order.removeAll { $0 == key }
        state.order.append(key)
    }
}

private actor StreamingSnapshotGate {
    typealias Builder = @Sendable ([String], Set<Int>) -> [TranslatedTextBlock]
    private var texts: [String] = []
    private var completed: Set<Int> = []
    private var builder: Builder?
    private let onProgress: @Sendable ([TranslatedTextBlock]) async -> Void

    init(onProgress: @escaping @Sendable ([TranslatedTextBlock]) async -> Void) {
        self.onProgress = onProgress
    }

    func update(texts: [String], completed: Set<Int>) async {
        self.texts = texts
        self.completed = completed
        if let builder {
            await onProgress(builder(texts, completed))
        }
    }

    func activate(builder: @escaping Builder) async {
        self.builder = builder
        if !completed.isEmpty {
            await onProgress(builder(texts, completed))
        }
    }
}

public enum TranslationOverlayRenderer {
    struct LayoutCacheKey: Hashable {
        let imageRect: CGRect
        let blocks: [TranslatedTextBlock]
    }
    static let layoutCache = LRUCache<LayoutCacheKey, [RenderedTranslationBlock]>(capacity: 16)
    static let patchCache = BoundedPatchCache(maxCount: 256, maxBytes: 4_500_000)

    public static var layoutCacheEntryCount: Int { layoutCache.count }
    public static var surfacePatchCacheEntryCount: Int { patchCache.count }
    public static func surfacePatchCacheRetainedBytes(for blocks: [TranslatedTextBlock]) -> Int {
        _ = blocks
        return patchCache.totalBytes
    }

    public static func clearLayoutCache() {
        layoutCache.removeAll()
        streamingLayoutCache.removeAll()
        patchCache.removeAll()
    }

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

    static func measureAndCheckFit(
        _ text: String,
        font: NSFont,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        kern: CGFloat = 0,
        alignment: NSTextAlignment = .left,
        lineSpacingFactor: CGFloat = 0.08
    ) -> (size: NSSize, fits: Bool) {
        let setter = framesetter(
            text: text,
            font: font,
            kern: kern,
            alignment: alignment,
            lineSpacingFactor: lineSpacingFactor,
            tailTruncate: false
        )
        let size = CTFramesetterSuggestFrameSizeWithConstraints(
            setter,
            CFRange(location: 0, length: 0),
            nil,
            CGSize(width: max(1, maxWidth), height: .greatestFiniteMagnitude),
            nil
        )
        let rect = CGRect(x: 0, y: 0, width: max(1, maxWidth), height: max(1, maxHeight))
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil)
        let visible = CTFrameGetVisibleStringRange(frame)
        let fits = visible.location + visible.length >= (text as NSString).length
        return (NSSize(width: ceil(size.width), height: ceil(size.height)), fits)
    }

    static func measureText(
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
            CGSize(width: max(1, maxWidth), height: .greatestFiniteMagnitude),
            nil
        )
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    public static func fitsCompletely(
        _ text: String,
        font: NSFont,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        kern: CGFloat = 0,
        lineSpacingFactor: CGFloat = 0.08
    ) -> Bool {
        measureAndCheckFit(
            text,
            font: font,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            kern: kern,
            alignment: .left,
            lineSpacingFactor: lineSpacingFactor
        ).fits
    }

    private static func gaussianRGBA(_ source: [UInt8], width: Int, height: Int, radius: Int) -> [UInt8]? {
        var input = source, temporary = [UInt8](repeating: 0, count: source.count)
        var output = [UInt8](repeating: 0, count: source.count)
        let sigma = max(1.0, Double(radius) / 3.0)
        let kernel = (-radius...radius).map {
            Int16(max(1, (exp(-Double($0 * $0) / (2 * sigma * sigma)) * 1024).rounded()))
        }
        let divisor = Int32(kernel.reduce(0) { $0 + Int32($1) })
        let background: [UInt8] = [0, 0, 0, 0]
        let result = input.withUnsafeMutableBytes { inputRaw in
            temporary.withUnsafeMutableBytes { temporaryRaw in
                output.withUnsafeMutableBytes { outputRaw in
                    kernel.withUnsafeBufferPointer { kernelPointer in
                        background.withUnsafeBufferPointer { backgroundPointer in
                            var sourceBuffer = vImage_Buffer(data: inputRaw.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
                            var temporaryBuffer = vImage_Buffer(data: temporaryRaw.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
                            var outputBuffer = vImage_Buffer(data: outputRaw.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
                            let horizontal = vImageConvolve_ARGB8888(
                                &sourceBuffer, &temporaryBuffer, nil, 0, 0, kernelPointer.baseAddress,
                                1, UInt32(kernel.count), divisor, backgroundPointer.baseAddress, vImage_Flags(kvImageEdgeExtend)
                            )
                            guard horizontal == kvImageNoError else { return horizontal }
                            return vImageConvolve_ARGB8888(
                                &temporaryBuffer, &outputBuffer, nil, 0, 0, kernelPointer.baseAddress,
                                UInt32(kernel.count), 1, divisor, backgroundPointer.baseAddress, vImage_Flags(kvImageEdgeExtend)
                            )
                        }
                    }
                }
            }
        }
        return result == kvImageNoError ? output : nil
    }

    private static func makeSurfacePatch(
        image: CGImage, normalizedRect: CGRect, tightRect: CGRect?,
        red: Double, green: Double, blue: Double, scale: CGFloat
    ) -> SurfaceBackdropPatch? {
        let anchor = tightRect ?? normalizedRect
        let padded = anchor.insetBy(
            dx: -5 * scale / CGFloat(image.width), dy: -5 * scale / CGFloat(image.height)
        ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !padded.isNull, !padded.isEmpty else { return nil }
        let cropRect = CGRect(
            x: padded.minX * CGFloat(image.width), y: padded.minY * CGFloat(image.height),
            width: padded.width * CGFloat(image.width), height: padded.height * CGFloat(image.height)
        ).integral
        guard let roi = image.cropping(to: cropRect) else { return nil }
        let width = max(1, roi.width / 2), height = max(1, roi.height / 2)
        let sourceSpace = image.colorSpace?.model == .rgb
            ? image.colorSpace!
            : CGColorSpace(name: CGColorSpace.displayP3)!
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: sourceSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        var renderSpace = sourceSpace
        if context == nil, sourceSpace.name != CGColorSpace.displayP3 {
            renderSpace = CGColorSpace(name: CGColorSpace.displayP3)!
            context = CGContext(
                data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: renderSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        }
        guard let context else { return nil }
        context.interpolationQuality = .high
        context.draw(roi, in: CGRect(x: 0, y: 0, width: width, height: height))
        let radius = max(4, min(16, height / 3))
        guard var blurred = gaussianRGBA(bytes, width: width, height: height, radius: radius) else { return nil }
        var meanRed = 0.0, meanGreen = 0.0, meanBlue = 0.0
        for offset in stride(from: 0, to: blurred.count, by: 4) {
            for channel in 0..<3 {
                let background = channel == 0 ? red : channel == 1 ? green : blue
                blurred[offset + channel] = UInt8((Double(blurred[offset + channel]) * 0.35 + background * 255 * 0.65).rounded())
            }
            blurred[offset + 3] = 255
            meanRed += Double(blurred[offset])
            meanGreen += Double(blurred[offset + 1])
            meanBlue += Double(blurred[offset + 2])
        }
        let normalizer = Double(width * height * 255)
        meanRed /= normalizer
        meanGreen /= normalizer
        meanBlue /= normalizer
        guard let provider = CGDataProvider(data: Data(blurred) as CFData),
              let patchImage = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: renderSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }

        var maskBytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let maskContext = CGContext(
            data: &maskBytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        maskContext.setFillColor(gray: 1, alpha: 1)
        let maskRect = CGRect(x: 2, y: 2, width: max(1, width - 4), height: max(1, height - 4))
        maskContext.addPath(CGPath(roundedRect: maskRect, cornerWidth: min(6, maskRect.height / 4), cornerHeight: min(6, maskRect.height / 4), transform: nil))
        maskContext.fillPath()
        guard let softMask = gaussianRGBA(maskBytes, width: width, height: height, radius: 2),
              let maskProvider = CGDataProvider(data: Data(softMask) as CFData) else { return nil }
        let decode: [CGFloat] = [1, 0]
        let mask = decode.withUnsafeBufferPointer {
            CGImage(maskWidth: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, provider: maskProvider, decode: $0.baseAddress, shouldInterpolate: false)
        }
        guard let mask, let masked = patchImage.masking(mask) else { return nil }
        let isDisplayP3 = renderSpace.name == CGColorSpace.displayP3
        let isDark = !PixelColorSampler.prefersDarkForegroundAPCA(
            red: meanRed, green: meanGreen, blue: meanBlue, isDisplayP3: isDisplayP3
        )
        return SurfaceBackdropPatch(image: masked, normalizedRect: padded, isDark: isDark, retainedBytes: width * height * 4)
    }

    private static func cacheSurfacePatch(for id: UUID, produce: () -> SurfaceBackdropPatch?) -> SurfaceBackdropPatch? {
        if let cached = patchCache.value(forKey: id) { return cached }
        let generation = patchCache.generation
        guard let created = produce() else { return nil }
        if patchCache.insert(created, forKey: id, ifGeneration: generation) { return created }
        return patchCache.value(forKey: id)
    }

    public static func prewarmSurfacePatches(image: CGImage, blocks: [TranslatedTextBlock], scale: CGFloat = 2.0) {
        prepareSurfacePatches(image: image, blocks: blocks, scale: scale)
    }

    private static func prepareSurfacePatches(image: CGImage, blocks: [TranslatedTextBlock], scale: CGFloat) {
        let useInpainting = FeatureFlags.shared.isEnabled(.translationPatchInpainting)
        for block in blocks where block.isComplexBackground {
            _ = cacheSurfacePatch(for: block.id) {
                if useInpainting {
                    let fgRGB: (Double, Double, Double)? = if let fr = block.foregroundRed, let fg = block.foregroundGreen, let fb = block.foregroundBlue {
                        (fr, fg, fb)
                    } else {
                        nil
                    }
                    return TranslationInpainter.makeInpaintedSurfacePatch(
                        image: image,
                        normalizedRect: block.normalizedRect,
                        tightRect: block.tightInkRectNormalized,
                        protectedBoxes: block.protectedBoxesNormalized,
                        bgRGB: (block.backgroundRed, block.backgroundGreen, block.backgroundBlue),
                        fgRGB: fgRGB,
                        scale: scale
                    )
                }
                return makeSurfacePatch(
                    image: image, normalizedRect: block.normalizedRect, tightRect: block.tightInkRectNormalized,
                    red: block.backgroundRed, green: block.backgroundGreen, blue: block.backgroundBlue, scale: scale
                )
            }
        }
    }

    public static func draw(
        blocks: [TranslatedTextBlock],
        in imageRect: NSRect,
        hoveredID: UUID? = nil
    ) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        draw(
            blocks: blocks,
            in: imageRect,
            context: context,
            hoveredID: hoveredID
        )
    }

    private static func draw(
        blocks: [TranslatedTextBlock],
        in imageRect: NSRect,
        context: CGContext,
        hoveredID: UUID?
    ) {
        let laidOut = layoutBlocks(blocks, in: imageRect)
        let visible = laidOut.filter { !$0.block.isPendingTranslation }
        let nonHovered = visible.filter { $0.block.id != hoveredID }
        let hoveredItem = visible.first { $0.block.id == hoveredID }

        // Pass 1: Erase ALL original ink regions before any foreground text is drawn
        // so downward-flowing upper blocks are never wiped out by a lower block's surface erasure.
        for item in nonHovered {
            eraseBlockSurface(item, in: imageRect, context: context)
        }
        if let hoveredItem {
            eraseBlockSurface(hoveredItem, in: imageRect, context: context)
        }

        // Pass 2: Draw ALL translated foregrounds.
        for item in nonHovered {
            drawBlockForeground(item, hovered: false, context: context)
        }
        if let hoveredItem {
            drawBlockForeground(hoveredItem, hovered: true, context: context)
        }
    }

    private static func eraseBlockSurface(_ item: RenderedTranslationBlock, in imageRect: CGRect, context: CGContext) {
        let useInpainting = FeatureFlags.shared.isEnabled(.translationPatchInpainting)
        if useInpainting && item.block.isComplexBackground {
            if let patch = patchCache.value(forKey: item.block.id) {
                let rect = patch.normalizedRect
                context.draw(patch.image, in: CGRect(
                    x: imageRect.minX + rect.minX * imageRect.width,
                    y: imageRect.minY + (1 - rect.maxY) * imageRect.height,
                    width: rect.width * imageRect.width, height: rect.height * imageRect.height
                ))
            }
            return
        }
        if item.isFrosted, let patch = patchCache.value(forKey: item.block.id) {
            let rect = patch.normalizedRect
            context.draw(patch.image, in: CGRect(
                x: imageRect.minX + rect.minX * imageRect.width,
                y: imageRect.minY + (1 - rect.maxY) * imageRect.height,
                width: rect.width * imageRect.width, height: rect.height * imageRect.height
            ))
            return
        }
        let hasProtected = useInpainting && !item.block.protectedBoxesNormalized.isEmpty
        if hasProtected {
            context.saveGState()
            let clipPath = CGMutablePath()
            clipPath.addRect(imageRect)
            for pNorm in item.block.protectedBoxesNormalized {
                let pApp = CGRect(
                    x: imageRect.minX + pNorm.minX * imageRect.width,
                    y: imageRect.minY + (1 - pNorm.maxY) * imageRect.height,
                    width: pNorm.width * imageRect.width,
                    height: pNorm.height * imageRect.height
                )
                clipPath.addRect(pApp)
            }
            context.addPath(clipPath)
            context.clip(using: .evenOdd)
        }
        defer {
            if hasProtected { context.restoreGState() }
        }

        let eraseOnlyTightLines = useInpainting && !item.lineAppRects.isEmpty
        let radius = min(item.isFrosted ? 6.0 : 3.0, min(item.cardRect.width, item.cardRect.height) * 0.35)
        let path = CGPath(roundedRect: item.cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        if !item.isFrosted && item.startColor != item.endColor,
           let gradient = CGGradient(
            colorsSpace: CGColorSpace(name: item.block.isDisplayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB),
            colors: [item.startColor.cgColor, item.endColor.cgColor] as CFArray,
            locations: nil
           ) {
            context.saveGState()
            for lineRect in item.lineAppRects {
                context.addPath(CGPath(roundedRect: lineRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
            }
            if !eraseOnlyTightLines {
                context.addPath(path)
            }
            context.clip()
            let start = CGPoint(
                x: item.isHorizontalGradient ? item.cardRect.minX : item.cardRect.midX,
                y: item.isHorizontalGradient ? item.cardRect.midY : item.cardRect.maxY
            )
            let end = CGPoint(
                x: item.isHorizontalGradient ? item.cardRect.maxX : item.cardRect.midX,
                y: item.isHorizontalGradient ? item.cardRect.midY : item.cardRect.minY
            )
            context.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            context.restoreGState()
            return
        }
        context.setFillColor(item.startColor.cgColor)
        for lineRect in item.lineAppRects {
            context.addPath(CGPath(roundedRect: lineRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
            context.fillPath()
        }
        if !eraseOnlyTightLines {
            context.addPath(path)
            context.fillPath()
        }
    }

    private static func drawBlockForeground(_ item: RenderedTranslationBlock, hovered: Bool, context: CGContext) {
        let radius = min(item.isFrosted ? 6.0 : 3.0, min(item.cardRect.width, item.cardRect.height) * 0.35)
        let path = CGPath(roundedRect: item.cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        if hovered {
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: -1.5),
                blur: 8,
                color: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: item.block.isDarkBackground ? 0.30 : 0.12).cgColor
            )
            let accent = Thread.isMainThread
                ? NSColor.controlAccentColor.withAlphaComponent(0.85)
                : NSColor(srgbRed: 0.0, green: 0.478, blue: 1.0, alpha: 0.85)
            context.setStrokeColor(accent.cgColor)
            context.setLineWidth(1.4)
            context.addPath(path)
            context.strokePath()
            context.restoreGState()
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
        let applyInpaintHalo = FeatureFlags.shared.isEnabled(.translationPatchInpainting) && item.block.isComplexBackground
        if applyInpaintHalo {
            let textComps = item.textColor.cgColor.components ?? []
            let textLum = textComps.count >= 3 ? (0.2126 * textComps[0] + 0.7152 * textComps[1] + 0.0722 * textComps[2]) : 0.9
            let haloColor = textLum >= 0.5
                ? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.58)
                : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.58)
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -1), blur: 3.5, color: haloColor)
            context.textMatrix = .identity
            CTFrameDraw(frame, context)
            context.restoreGState()
        } else {
            context.textMatrix = .identity
            CTFrameDraw(frame, context)
        }
    }

    public static func hitTestRendered(at viewPoint: NSPoint, blocks: [TranslatedTextBlock], in imageRect: NSRect) -> RenderedTranslationBlock? {
        layoutBlocks(blocks, in: imageRect).reversed().first(where: {
            !$0.block.isPendingTranslation && $0.cardRect.contains(viewPoint)
        })
    }

    public static func hitTest(at viewPoint: NSPoint, blocks: [TranslatedTextBlock], in imageRect: NSRect) -> TranslatedTextBlock? {
        hitTestRendered(at: viewPoint, blocks: blocks, in: imageRect)?.block
    }

    public struct ImageTranslationPipelineOutput: Sendable {
        public let blocks: [TranslatedTextBlock]
        public let recognizedText: String
        public let translatedText: String
        public let requiresDownload: Bool
        public let downloadStatus: String
        public let sourceLanguage: Locale.Language?
        public let targetLanguage: Locale.Language?
    }

    private static func makeTranslatedBlock(
        source: OCRTextBlock,
        translated: String,
        profile: BlockSurfaceProfile,
        pending: Bool = false
    ) -> TranslatedTextBlock {
        TranslatedTextBlock(
            id: source.id, sourceText: source.sourceText, translatedText: translated,
            normalizedRect: source.normalizedRect, lineCount: source.lineCount,
            backgroundRed: profile.startR, backgroundGreen: profile.startG, backgroundBlue: profile.startB,
            gradientEndRed: profile.endR, gradientEndGreen: profile.endG, gradientEndBlue: profile.endB,
            gradientIsHorizontal: profile.isHorizontal,
            isDarkBackground: profile.isComplex ? (patchCache.value(forKey: source.id)?.isDark ?? profile.isDark) : profile.isDark,
            isComplexBackground: profile.isComplex,
            columnNormalizedMinX: source.columnNormalizedMinX, columnNormalizedMaxX: source.columnNormalizedMaxX,
            freeLeftNormalized: profile.freeLeftNormalized, freeRightNormalized: profile.freeRightNormalized,
            freeBottomNormalized: profile.freeBottomNormalized, hasMeasuredFreeSpace: profile.hasMeasuredFreeSpace,
            bottomBlockedByPixelBorder: profile.bottomBlockedByPixelBorder, lineRects: source.lineRects,
            foregroundRed: profile.fgR, foregroundGreen: profile.fgG, foregroundBlue: profile.fgB,
            isBoldSource: profile.isBoldSource, role: source.role, sourceAlignment: profile.sourceAlignment,
            tightInkRectNormalized: profile.tightInkRectNormalized, isDisplayP3: profile.isDisplayP3,
            isPendingTranslation: pending,
            protectedBoxesNormalized: profile.protectedBoxesNormalized,
            measuredContainerMinX: profile.measuredContainerMinX,
            measuredContainerMaxX: profile.measuredContainerMaxX,
            isCleanUniformSurface: profile.isCleanUniformSurface,
            strokeInkConfidence: profile.strokeInkConfidence
        )
    }

    private static func prepareComplexSurfacePatches(
        image: CGImage,
        sources: [OCRTextBlock],
        profiles: [BlockSurfaceProfile]
    ) {
        let useInpainting = FeatureFlags.shared.isEnabled(.translationPatchInpainting)
        for index in sources.indices where profiles[index].isComplex {
            let source = sources[index], profile = profiles[index]
            _ = cacheSurfacePatch(for: source.id) {
                if useInpainting {
                    let fgRGB: (Double, Double, Double)? = if let fr = profile.fgR, let fg = profile.fgG, let fb = profile.fgB {
                        (fr, fg, fb)
                    } else {
                        nil
                    }
                    return TranslationInpainter.makeInpaintedSurfacePatch(
                        image: image,
                        normalizedRect: source.normalizedRect,
                        tightRect: profile.tightInkRectNormalized,
                        protectedBoxes: profile.protectedBoxesNormalized,
                        bgRGB: (profile.startR, profile.startG, profile.startB),
                        fgRGB: fgRGB,
                        scale: 2.0
                    )
                }
                return makeSurfacePatch(
                    image: image, normalizedRect: source.normalizedRect, tightRect: profile.tightInkRectNormalized,
                    red: profile.startR, green: profile.startG, blue: profile.startB, scale: 2.0
                )
            }
        }
    }

    public static func translateImageBlocks(
        image: CGImage,
        direction: TranslationDirection
    ) async throws -> ImageTranslationPipelineOutput {
        if FeatureFlags.shared.isEnabled(.translationUnifiedStreaming) {
            return try await translateImageBlocksStreaming(image: image, direction: direction, onProgress: { _ in })
        }
        let ocr = try await OCRService.recognize(image: image)
        try Task.checkCancellation()
        let rawBlocks = ocr.blocks.isEmpty
            ? ocr.observations.map { OCRTextBlock(sourceText: $0.text, normalizedRect: $0.normalizedRect, lineCount: 1) }
            : ocr.blocks
        let filtered = rawBlocks.filter { OCRTextFormatter.containsTranslatableText($0.sourceText) }
        let ocrBlocks = filtered.isEmpty ? rawBlocks : filtered
        let recognizedText = ocrBlocks.map(\.sourceText).joined(separator: "\n\n")
        guard !ocrBlocks.isEmpty else {
            return ImageTranslationPipelineOutput(
                blocks: [],
                recognizedText: recognizedText,
                translatedText: "",
                requiresDownload: false,
                downloadStatus: "",
                sourceLanguage: nil,
                targetLanguage: nil
            )
        }
        async let batchTask = TranslationService.translateBlocks(ocrBlocks.map(\.sourceText), direction: direction)
        async let profilesTask = sampleBlockSurfaceProfiles(
            image: image,
            rects: ocrBlocks.map(\.normalizedRect)
        )
        let batch = try await batchTask
        try Task.checkCancellation()
        if batch.requiresDownload {
            return ImageTranslationPipelineOutput(
                blocks: [],
                recognizedText: recognizedText,
                translatedText: "",
                requiresDownload: true,
                downloadStatus: batch.status,
                sourceLanguage: batch.sourceLanguage,
                targetLanguage: batch.targetLanguage
            )
        }
        let profiles = await profilesTask
        try Task.checkCancellation()
        prepareComplexSurfacePatches(image: image, sources: ocrBlocks, profiles: profiles)
        let built: [TranslatedTextBlock] = ocrBlocks.enumerated().map { index, source in
            makeTranslatedBlock(
                source: source,
                translated: batch.translatedTexts.indices.contains(index) ? batch.translatedTexts[index] : source.sourceText,
                profile: profiles[index]
            )
        }
        return ImageTranslationPipelineOutput(
            blocks: built,
            recognizedText: recognizedText,
            translatedText: built.map(\.translatedText).joined(separator: "\n\n"),
            requiresDownload: false,
            downloadStatus: "",
            sourceLanguage: nil,
            targetLanguage: nil
        )
    }

    @concurrent
    public static func translateImageBlocksStreaming(
        image: CGImage,
        direction: TranslationDirection,
        onProgress: @Sendable @escaping ([TranslatedTextBlock]) async -> Void
    ) async throws -> ImageTranslationPipelineOutput {
        let ocr = try await OCRService.recognize(image: image)
        try Task.checkCancellation()
        let rawBlocks = ocr.blocks.isEmpty
            ? ocr.observations.map { OCRTextBlock(sourceText: $0.text, normalizedRect: $0.normalizedRect, lineCount: 1) }
            : ocr.blocks
        let filtered = rawBlocks.filter { OCRTextFormatter.containsTranslatableText($0.sourceText) }
        let ocrBlocks = filtered.isEmpty ? rawBlocks : filtered
        let recognizedText = ocrBlocks.map(\.sourceText).joined(separator: "\n\n")
        guard !ocrBlocks.isEmpty else {
            return ImageTranslationPipelineOutput(
                blocks: [], recognizedText: recognizedText, translatedText: "", requiresDownload: false,
                downloadStatus: "", sourceLanguage: nil, targetLanguage: nil
            )
        }

        let gate = StreamingSnapshotGate(onProgress: onProgress)
        enum PipelineBranch: Sendable {
            case batch(TranslationBatchResult)
            case profiles([BlockSurfaceProfile])
        }
        let sourceTexts = ocrBlocks.map(\.sourceText)
        let sourceRects = ocrBlocks.map(\.normalizedRect)
        let (batch, profiles): (TranslationBatchResult, [BlockSurfaceProfile]?) = try await withThrowingTaskGroup(of: PipelineBranch.self) { group in
            group.addTask {
                let res = try await TranslationService.translateBlocksStreaming(
                    sourceTexts, direction: direction,
                    onProgress: { texts, completed in await gate.update(texts: texts, completed: completed) }
                )
                return .batch(res)
            }
            group.addTask {
                let sampled = await sampleBlockSurfaceProfiles(image: image, rects: sourceRects)
                return .profiles(sampled)
            }
            var resolvedBatch: TranslationBatchResult?
            var resolvedProfiles: [BlockSurfaceProfile]?
            for try await branch in group {
                switch branch {
                case .batch(let b):
                    if b.requiresDownload {
                        group.cancelAll()
                        return (b, nil)
                    }
                    resolvedBatch = b
                case .profiles(let p):
                    resolvedProfiles = p
                    if resolvedBatch == nil {
                        prepareComplexSurfacePatches(image: image, sources: ocrBlocks, profiles: p)
                        await gate.activate { texts, completed in
                            ocrBlocks.indices.map { index in
                                makeTranslatedBlock(
                                    source: ocrBlocks[index],
                                    translated: completed.contains(index) ? texts[index] : ocrBlocks[index].sourceText,
                                    profile: p[index],
                                    pending: !completed.contains(index)
                                )
                            }
                        }
                    }
                }
            }
            guard let finalBatch = resolvedBatch else {
                throw CancellationError()
            }
            return (finalBatch, resolvedProfiles)
        }
        try Task.checkCancellation()
        if batch.requiresDownload {
            return ImageTranslationPipelineOutput(
                blocks: [], recognizedText: recognizedText, translatedText: "", requiresDownload: true,
                downloadStatus: batch.status, sourceLanguage: batch.sourceLanguage, targetLanguage: batch.targetLanguage
            )
        }
        let finalProfiles = profiles ?? Array(repeating: .defaultLight, count: ocrBlocks.count)
        prepareComplexSurfacePatches(image: image, sources: ocrBlocks, profiles: finalProfiles)
        let built = ocrBlocks.indices.map {
            makeTranslatedBlock(source: ocrBlocks[$0], translated: batch.translatedTexts[$0], profile: finalProfiles[$0])
        }
        return ImageTranslationPipelineOutput(
            blocks: built, recognizedText: recognizedText,
            translatedText: built.map(\.translatedText).joined(separator: "\n\n"), requiresDownload: false,
            downloadStatus: "", sourceLanguage: nil, targetLanguage: nil
        )
    }

    public static func renderCompositeImage(
        base: CGImage,
        blocks: [TranslatedTextBlock],
        imageInset: CGFloat = 0,
        scale: Double = 1.0
    ) throws -> CGImage {
        let effectiveScale = max(1.0, scale)
        let logicalW = CGFloat(base.width) / effectiveScale
        let logicalH = CGFloat(base.height) / effectiveScale
        let baseLogicalTarget = CGRect(x: 0, y: 0, width: logicalW, height: logicalH)
            .insetBy(dx: imageInset, dy: imageInset)

        let outputPxW = base.width
        let outputPxH = base.height
        guard outputPxW > 0, outputPxH > 0 else { throw ImageOutputError.compositionFailed }
        let sourceSpace = base.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        var context = CGContext(
            data: nil, width: outputPxW, height: outputPxH, bitsPerComponent: 8, bytesPerRow: outputPxW * 4,
            space: sourceSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        if context == nil, sourceSpace.name != CGColorSpace.displayP3 {
            context = CGContext(
                data: nil, width: outputPxW, height: outputPxH, bitsPerComponent: 8, bytesPerRow: outputPxW * 4,
                space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        }
        guard let context else { throw ImageOutputError.compositionFailed }
        prepareSurfacePatches(image: base, blocks: blocks, scale: effectiveScale)
        context.draw(base, in: CGRect(x: 0, y: 0, width: outputPxW, height: outputPxH))

        if baseLogicalTarget.width > 4, baseLogicalTarget.height > 4 {
            context.saveGState()
            context.scaleBy(x: effectiveScale, y: effectiveScale)
            draw(
                blocks: blocks,
                in: baseLogicalTarget,
                context: context,
                hoveredID: nil
            )
            context.restoreGState()
        }
        guard let output = context.makeImage() else {
            throw ImageOutputError.compositionFailed
        }
        return output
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

    internal private(set) var lastTranslatedImageFingerprint: CGImageContentFingerprint?
    private var lastTranslatedDirection: TranslationDirection?
    private var toastTask: Task<Void, Never>?
    private var activeTask: Task<Void, Never>?
    private var activeDownloadTask: Task<Void, Never>?
    private var latestProgressBlocks: [TranslatedTextBlock]?
    private var progressFlushTask: Task<Void, Never>?
    private var hasPublishedProgress = false
    private var runGeneration: UInt64 = 0
    private let downloadCoordinator: TranslationDownloadCoordinator
    internal var translationAfterDownloadHandler: (() async -> Void)?

    public init() {
        downloadCoordinator = TranslationDownloadCoordinator()
    }

    internal init(downloadCoordinator: TranslationDownloadCoordinator) {
        self.downloadCoordinator = downloadCoordinator
    }

    public func reset() {
        TranslationOverlayRenderer.clearLayoutCache()
        clearPendingProgress()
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

    internal func receiveStreamingProgress(_ snapshot: [TranslatedTextBlock], generation: UInt64) {
        guard runGeneration == generation, !Task.isCancelled else { return }
        if !hasPublishedProgress {
            blocks = snapshot
            hasPublishedProgress = true
            return
        }
        latestProgressBlocks = snapshot
        guard progressFlushTask == nil else { return }
        progressFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            self?.flushStreamingProgress(generation: generation)
        }
    }

    private func flushStreamingProgress(generation: UInt64) {
        guard runGeneration == generation, !Task.isCancelled else { return }
        if let latestProgressBlocks {
            blocks = latestProgressBlocks
        }
        latestProgressBlocks = nil
        progressFlushTask = nil
    }

    internal func finishStreamingProgress(_ finalBlocks: [TranslatedTextBlock]) {
        progressFlushTask?.cancel()
        progressFlushTask = nil
        latestProgressBlocks = nil
        if blocks != finalBlocks {
            blocks = finalBlocks
        }
        hasPublishedProgress = false
    }

    private func clearPendingProgress() {
        progressFlushTask?.cancel()
        progressFlushTask = nil
        latestProgressBlocks = nil
        hasPublishedProgress = false
        if blocks.contains(where: { $0.isPendingTranslation }) {
            blocks = []
            translatedText = ""
        }
    }

    public func translateImage(_ image: CGImage, force: Bool = false) async {
        let imageFingerprint = CGImageContentFingerprint.forSession(image)
        if !force, !blocks.isEmpty, blocks.allSatisfy({ !$0.isPendingTranslation }),
           lastTranslatedImageFingerprint == imageFingerprint, lastTranslatedDirection == direction {
            showingOriginal = false
            return
        }
        if !force, isRunning, lastTranslatedImageFingerprint == imageFingerprint, lastTranslatedDirection == direction { return }

        if lastTranslatedImageFingerprint != imageFingerprint {
            TranslationOverlayRenderer.clearLayoutCache()
        }
        activeTask?.cancel()
        progressFlushTask?.cancel()
        progressFlushTask = nil
        latestProgressBlocks = nil
        hasPublishedProgress = false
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
                let output = try await TranslationOverlayRenderer.translateImageBlocksStreaming(
                    image: image,
                    direction: self.direction,
                    onProgress: { snapshot in
                        await self.receiveStreamingProgress(snapshot, generation: gen)
                    }
                )
                guard self.runGeneration == gen else { return }
                if Task.isCancelled {
                    self.lastTranslatedImageFingerprint = nil
                    self.clearPendingProgress()
                    return
                }
                self.recognizedText = output.recognizedText
                if output.requiresDownload {
                    self.lastTranslatedImageFingerprint = nil
                    self.clearPendingProgress()
                    self.downloadSource = output.sourceLanguage
                    self.downloadTarget = output.targetLanguage
                    self.errorMessage = output.downloadStatus
                    self.status = "需要下载离线语言包"
                    return
                }
                guard !output.blocks.isEmpty else {
                    self.clearPendingProgress()
                    self.blocks = []
                    self.translatedText = ""
                    self.status = "图中未检测到可翻译的文字"
                    self.errorMessage = "图中未检测到可翻译的文字"
                    return
                }
                self.finishStreamingProgress(output.blocks)
                self.translatedText = output.translatedText
                self.status = "已完成原图离线翻译 · 共 \(output.blocks.count) 段"
            } catch {
                guard self.runGeneration == gen else { return }
                self.lastTranslatedImageFingerprint = nil
                self.clearPendingProgress()
                guard !(error is CancellationError), !Task.isCancelled else { return }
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
        if let activeDownloadTask {
            await activeDownloadTask.value
            return
        }
        guard let source = downloadSource, let target = downloadTarget else { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeDownloadTask = nil }
            self.isRunning = true
            self.errorMessage = nil
            self.status = "正在调用系统界面准备语言包…"
            let prepared = await self.downloadCoordinator.prepare(source: source, target: target)
            self.isRunning = false
            guard prepared else {
                self.errorMessage = "语言包准备未完成，请重试或前往系统设置下载"
                self.status = "翻译未完成"
                return
            }
            self.downloadSource = nil
            self.downloadTarget = nil
            if let translationAfterDownloadHandler = self.translationAfterDownloadHandler {
                await translationAfterDownloadHandler()
            } else {
                await self.translateImage(image, force: true)
            }
        }
        activeDownloadTask = task
        await task.value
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
