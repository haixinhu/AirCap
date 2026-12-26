import AppKit
import Combine
import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
import ImageProcessingKit
import os
import TranslationKit
import VisionIntelKit

struct SurfaceBackdropPatch: @unchecked Sendable {
    let image: CGImage
    let normalizedRect: CGRect
    let isDark: Bool
    let retainedBytes: Int
}

final class BoundedPatchCache: @unchecked Sendable, SessionPurgeableCache {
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

    func purgeCache() {
        removeAll()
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
    static let layoutNamespace = "translation.layout"
    static let streamingLayoutNamespace = "translation.streamingLayout"
    private static let patchNamespace = "translation.patch"
    private static let paragraphStyleNamespace = "translation.paragraphStyle"

    static var layoutCache: LRUCache<LayoutCacheKey, [RenderedTranslationBlock]> {
        SessionCacheScope.lru(namespace: layoutNamespace, capacity: 16)
    }
    @TaskLocal internal static var patchCacheOverride: BoundedPatchCache?
    static var patchCache: BoundedPatchCache {
        if let override = patchCacheOverride { return override }
        return SessionCacheScope.store(namespace: patchNamespace) {
            BoundedPatchCache(maxCount: 256, maxBytes: 4_500_000)
        }
    }

    public static var layoutCacheEntryCount: Int {
        SessionCacheScope.existingStore(
            namespace: layoutNamespace,
            as: LRUCache<LayoutCacheKey, [RenderedTranslationBlock]>.self
        )?.count ?? 0
    }
    public static var streamingLayoutCacheEntryCount: Int {
        SessionCacheScope.existingStore(
            namespace: streamingLayoutNamespace,
            as: LRUCache<StreamingLayoutCacheKey, [RenderedTranslationBlock]>.self
        )?.count ?? 0
    }
    public static var paragraphStyleCacheEntryCount: Int {
        SessionCacheScope.existingStore(
            namespace: paragraphStyleNamespace,
            as: LRUCache<ParagraphStyleKey, CachedParagraphStyle>.self
        )?.count ?? 0
    }
    public static var surfacePatchCacheEntryCount: Int {
        if let override = patchCacheOverride { return override.count }
        return SessionCacheScope.existingStore(
            namespace: patchNamespace,
            as: BoundedPatchCache.self
        )?.count ?? 0
    }
    public static func surfacePatchCacheRetainedBytes(for blocks: [TranslatedTextBlock]) -> Int {
        _ = blocks
        if let override = patchCacheOverride { return override.totalBytes }
        return SessionCacheScope.existingStore(
            namespace: patchNamespace,
            as: BoundedPatchCache.self
        )?.totalBytes ?? 0
    }

    public static func clearLayoutCache() {
        SessionCacheScope.clearNamespace(layoutNamespace)
        SessionCacheScope.clearNamespace(streamingLayoutNamespace)
        SessionCacheScope.clearNamespace(paragraphStyleNamespace)
        if let override = patchCacheOverride {
            override.removeAll()
        } else {
            SessionCacheScope.clearNamespace(patchNamespace)
        }
    }

    private struct ParagraphStyleKey: Hashable, Sendable {
        let fontSizeQuarterPt: Int
        let alignmentRaw: Int
        let lineSpacingMillis: Int
        let tailTruncate: Bool
    }
    private struct CachedParagraphStyle: @unchecked Sendable {
        let value: CTParagraphStyle
    }

    private static func activeParagraphStyleStore() -> LRUCache<ParagraphStyleKey, CachedParagraphStyle> {
        SessionCacheScope.lru(namespace: paragraphStyleNamespace, capacity: 256)
    }

    private static func makeParagraphStyle(
        fontSize: CGFloat,
        alignment: NSTextAlignment = .left,
        lineSpacingFactor: CGFloat = 0.08,
        tailTruncate: Bool = false
    ) -> CTParagraphStyle {
        let key = ParagraphStyleKey(
            fontSizeQuarterPt: Int((fontSize * 4.0).rounded()),
            alignmentRaw: alignment.rawValue,
            lineSpacingMillis: Int((max(0.0, min(1.8, fontSize * lineSpacingFactor)) * 1000.0).rounded()),
            tailTruncate: tailTruncate
        )
        let store = activeParagraphStyleStore()
        if let hit = store.value(forKey: key) {
            return hit.value
        }
        var lineBreakMode = tailTruncate ? CTLineBreakMode.byTruncatingTail : CTLineBreakMode.byWordWrapping
        var lineSpacing = max(0.0, min(1.8, fontSize * lineSpacingFactor))
        var textAlignment: CTTextAlignment = switch alignment {
        case .center: .center
        case .right: .right
        case .justified: .justified
        case .natural: .natural
        default: .left
        }
        let style = withUnsafePointer(to: &lineBreakMode) { lineBreakPointer in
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
        _ = store.insert(CachedParagraphStyle(value: style), forKey: key)
        return style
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
        lineSpacingFactor: CGFloat = 0.08,
        maxAllowedWidth: CGFloat? = nil
    ) -> (size: NSSize, fits: Bool) {
        if maxWidth >= 9000, !text.contains("\n") {
            let line = CTLineCreateWithAttributedString(attributedText(
                text,
                font: font,
                color: .black,
                kern: kern,
                alignment: alignment,
                lineSpacingFactor: lineSpacingFactor,
                tailTruncate: false
            ))
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
            let suggested = NSSize(width: ceil(CGFloat(width)), height: ceil(ascent + descent + leading))
            if suggested.height > maxHeight + 0.5 {
                return (suggested, false)
            }
            if let maxAllowedWidth, suggested.width > maxAllowedWidth + 0.5 {
                return (suggested, false)
            }
            return (suggested, true)
        }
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
        let suggested = NSSize(width: ceil(size.width), height: ceil(size.height))
        if suggested.height > maxHeight + 0.5 {
            return (suggested, false)
        }
        if let maxAllowedWidth, suggested.width > maxAllowedWidth + 0.5 {
            return (suggested, false)
        }
        let rect = CGRect(x: 0, y: 0, width: max(1, maxWidth), height: max(1, maxHeight))
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil)
        let visible = CTFrameGetVisibleStringRange(frame)
        let fits = visible.location + visible.length >= (text as NSString).length
        return (suggested, fits)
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

    public static func prewarmSurfacePatches(image: CGImage, blocks: [TranslatedTextBlock], scale: CGFloat = 2.0) {
        prepareSurfacePatches(image: image, blocks: blocks, scale: scale)
    }

    private struct PatchJob: @unchecked Sendable {
        let id: UUID
        let normalizedRect: CGRect
        let tightRect: CGRect?
        let protectedBoxes: [CGRect]
        let bgRGB: (Double, Double, Double)
        let fgRGB: (Double, Double, Double)?
    }

    private struct PatchImageBox: @unchecked Sendable {
        let image: CGImage
    }

    private struct PatchResultBox: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<SurfaceBackdropPatch?>
    }

    private static func buildMissingInpaintedPatches(image: CGImage, jobs: [PatchJob], scale: CGFloat) {
        let activePatchCache = patchCache
        let pending = jobs.filter { activePatchCache.value(forKey: $0.id) == nil }
        guard !pending.isEmpty else { return }
        let generation = activePatchCache.generation
        if pending.count == 1 {
            let job = pending[0]
            guard let created = TranslationInpainter.makeInpaintedSurfacePatch(
                image: image,
                normalizedRect: job.normalizedRect,
                tightRect: job.tightRect,
                protectedBoxes: job.protectedBoxes,
                bgRGB: job.bgRGB,
                fgRGB: job.fgRGB,
                scale: scale
            ) else { return }
            _ = activePatchCache.insert(created, forKey: job.id, ifGeneration: generation)
            return
        }
        let count = pending.count
        let outPtr = UnsafeMutablePointer<SurfaceBackdropPatch?>.allocate(capacity: count)
        outPtr.initialize(repeating: nil, count: count)
        defer {
            outPtr.deinitialize(count: count)
            outPtr.deallocate()
        }
        let imageBox = PatchImageBox(image: image)
        let outBox = PatchResultBox(ptr: outPtr)
        DispatchQueue.concurrentPerform(iterations: count) { idx in
            let job = pending[idx]
            outBox.ptr[idx] = TranslationInpainter.makeInpaintedSurfacePatch(
                image: imageBox.image,
                normalizedRect: job.normalizedRect,
                tightRect: job.tightRect,
                protectedBoxes: job.protectedBoxes,
                bgRGB: job.bgRGB,
                fgRGB: job.fgRGB,
                scale: scale
            )
        }
        for idx in 0..<count {
            if let patch = outPtr[idx] {
                _ = activePatchCache.insert(patch, forKey: pending[idx].id, ifGeneration: generation)
            }
        }
    }

    private static func prepareSurfacePatches(image: CGImage, blocks: [TranslatedTextBlock], scale: CGFloat) {
        let jobs: [PatchJob] = blocks.compactMap { block in
            guard block.isComplexBackground else { return nil }
            let fgRGB: (Double, Double, Double)? = if let fr = block.foregroundRed, let fg = block.foregroundGreen, let fb = block.foregroundBlue {
                (fr, fg, fb)
            } else {
                nil
            }
            return PatchJob(
                id: block.id,
                normalizedRect: block.normalizedRect,
                tightRect: block.tightInkRectNormalized,
                protectedBoxes: block.protectedBoxesNormalized,
                bgRGB: (block.backgroundRed, block.backgroundGreen, block.backgroundBlue),
                fgRGB: fgRGB
            )
        }
        buildMissingInpaintedPatches(image: image, jobs: jobs, scale: scale)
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
        if item.block.isComplexBackground, let patch = patchCache.value(forKey: item.block.id) {
            let rect = patch.normalizedRect
            context.draw(patch.image, in: CGRect(
                x: imageRect.minX + rect.minX * imageRect.width,
                y: imageRect.minY + (1 - rect.maxY) * imageRect.height,
                width: rect.width * imageRect.width, height: rect.height * imageRect.height
            ))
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
        let hasProtected = !item.block.protectedBoxesNormalized.isEmpty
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

        let eraseOnlyTightLines = !item.lineAppRects.isEmpty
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
        if item.block.isComplexBackground {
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
        let jobs: [PatchJob] = sources.indices.compactMap { index in
            guard profiles[index].isComplex else { return nil }
            let source = sources[index], profile = profiles[index]
            let fgRGB: (Double, Double, Double)? = if let fr = profile.fgR, let fg = profile.fgG, let fb = profile.fgB {
                (fr, fg, fb)
            } else {
                nil
            }
            return PatchJob(
                id: source.id,
                normalizedRect: source.normalizedRect,
                tightRect: profile.tightInkRectNormalized,
                protectedBoxes: profile.protectedBoxesNormalized,
                bgRGB: (profile.startR, profile.startG, profile.startB),
                fgRGB: fgRGB
            )
        }
        buildMissingInpaintedPatches(image: image, jobs: jobs, scale: 2.0)
    }

    public static func translateImageBlocks(
        image: CGImage,
        direction: TranslationDirection
    ) async throws -> ImageTranslationPipelineOutput {
        try await translateImageBlocksStreaming(image: image, direction: direction, onProgress: { _ in })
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
        let isHDR = BitmapContextFactory.resolvedPrecision(for: base) == .hdrFloat16
        let sourceSpace = base.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let innerSource: CGImage
        if imageInset > 0, baseLogicalTarget.width > 0, baseLogicalTarget.height > 0 {
            let cropRect = CGRect(
                x: baseLogicalTarget.minX * effectiveScale,
                y: baseLogicalTarget.minY * effectiveScale,
                width: baseLogicalTarget.width * effectiveScale,
                height: baseLogicalTarget.height * effectiveScale
            ).integral
            innerSource = base.cropping(to: cropRect) ?? base
        } else {
            innerSource = base
        }
        let patchSource: CGImage
        if isHDR {
            let meta = HDRImageInspector.inspect(innerSource)
            patchSource = HDRToneMapper.toneMapToSDRDisplayP3(innerSource, sourceHeadroom: meta.contentHeadroom) ?? innerSource
        } else {
            patchSource = innerSource
        }
        prepareSurfacePatches(image: patchSource, blocks: blocks, scale: effectiveScale)

        let order = base.bitmapInfo.intersection(.byteOrderMask)
        let isMatchingRGBA = !isHDR
            && base.bitsPerComponent == 8
            && base.bitsPerPixel == 32
            && base.alphaInfo == .premultipliedLast
            && (order.isEmpty || order == .byteOrder32Big)
            && (base.colorSpace?.model == .rgb && base.colorSpace?.supportsOutput == true)
        if isMatchingRGBA,
           let srcData = base.dataProvider?.data,
           let srcPtr = CFDataGetBytePtr(srcData) {
            let srcBPR = base.bytesPerRow
            let dstBPR = outputPxW * 4
            let minNeeded = (outputPxH - 1) * srcBPR + dstBPR
            if srcBPR >= dstBPR && CFDataGetLength(srcData) >= minNeeded {
                let totalBytes = dstBPR * outputPxH
                let buf = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: 64)
                if srcBPR == dstBPR {
                    memcpy(buf, srcPtr, totalBytes)
                } else {
                    for row in 0..<outputPxH {
                        memcpy(buf.advanced(by: row * dstBPR), srcPtr.advanced(by: row * srcBPR), dstBPR)
                    }
                }
                let drewIntoBuffer: Bool = {
                    guard let fastContext = CGContext(
                        data: buf,
                        width: outputPxW,
                        height: outputPxH,
                        bitsPerComponent: 8,
                        bytesPerRow: dstBPR,
                        space: sourceSpace,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    ) else {
                        return false
                    }
                    if baseLogicalTarget.width > 4, baseLogicalTarget.height > 4 {
                        fastContext.saveGState()
                        fastContext.scaleBy(x: effectiveScale, y: effectiveScale)
                        draw(
                            blocks: blocks,
                            in: baseLogicalTarget,
                            context: fastContext,
                            hoveredID: nil
                        )
                        fastContext.restoreGState()
                    }
                    return true
                }()
                if drewIntoBuffer {
                    guard let provider = CGDataProvider(
                        dataInfo: buf,
                        data: buf,
                        size: totalBytes,
                        releaseData: { info, _, _ in info?.deallocate() }
                    ) else {
                        buf.deallocate()
                        throw ImageOutputError.compositionFailed
                    }
                    guard let output = CGImage(
                        width: outputPxW,
                        height: outputPxH,
                        bitsPerComponent: 8,
                        bitsPerPixel: 32,
                        bytesPerRow: dstBPR,
                        space: sourceSpace,
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                        provider: provider,
                        decode: nil,
                        shouldInterpolate: true,
                        intent: .defaultIntent
                    ) else {
                        throw ImageOutputError.compositionFailed
                    }
                    return output
                }
                buf.deallocate()
            }
        }

        let context: CGContext?
        if isHDR {
            context = BitmapContextFactory.makeContext(
                width: outputPxW,
                height: outputPxH,
                precision: .hdrFloat16,
                colorSpace: BitmapContextFactory.extendedLinearDisplayP3
            )
        } else {
            var sdrCtx = CGContext(
                data: nil, width: outputPxW, height: outputPxH, bitsPerComponent: 8, bytesPerRow: outputPxW * 4,
                space: sourceSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            if sdrCtx == nil, sourceSpace.name != CGColorSpace.displayP3 {
                sdrCtx = CGContext(
                    data: nil, width: outputPxW, height: outputPxH, bitsPerComponent: 8, bytesPerRow: outputPxW * 4,
                    space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            }
            context = sdrCtx
        }
        guard let context else { throw ImageOutputError.compositionFailed }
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
        if isHDR {
            let headroom: Float? = base.contentHeadroom > 1.001 ? base.contentHeadroom : nil
            guard let output = BitmapContextFactory.makeCGImage(from: context, headroom: headroom) else {
                throw ImageOutputError.compositionFailed
            }
            return output
        }
        guard let output = context.makeImage() else {
            throw ImageOutputError.compositionFailed
        }
        return output
    }
}

