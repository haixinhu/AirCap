import AppKit
import Combine
import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
import TranslationKit
import VisionIntelKit

public enum TranslationOverlayRenderer {
    struct LayoutCacheKey: Hashable { let rx, ry, rw, rh, growthKey, blocksHash, count: Int }
    static let layoutCache = LRUCache<LayoutCacheKey, TranslationLayoutOutput>(capacity: 16)
    static let darkInk = NSColor(srgbRed: 0.114, green: 0.114, blue: 0.122, alpha: 1.0)
    static let lightInk = NSColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1.0)

    public static var layoutCacheEntryCount: Int { layoutCache.count }

    public static func clearLayoutCache() { layoutCache.removeAll() }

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

        // Pass 1: Erase ALL original ink regions before any foreground text is drawn
        // so downward-flowing upper blocks are never wiped out by a lower block's surface erasure.
        for item in nonHovered {
            eraseBlockSurface(item, context: context)
        }
        if let hoveredItem {
            eraseBlockSurface(hoveredItem, context: context)
        }

        // Pass 2: Draw ALL translated foregrounds.
        for item in nonHovered {
            drawBlockForeground(item, hovered: false, context: context)
        }
        if let hoveredItem {
            drawBlockForeground(hoveredItem, hovered: true, context: context)
        }
    }

    private static func eraseBlockSurface(_ item: RenderedTranslationBlock, context: CGContext) {
        let radius = min(item.isFrosted ? 6.0 : 3.0, min(item.cardRect.width, item.cardRect.height) * 0.35)
        let path = CGPath(roundedRect: item.cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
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
            context.setFillColor(item.startColor.withAlphaComponent(item.isFrosted ? 0.88 : 1.0).cgColor)
            context.addPath(CGPath(
                roundedRect: item.cardRect.insetBy(dx: 0.5, dy: 0.5),
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            ))
            context.fillPath()
            context.restoreGState()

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

    public static func hitTestRendered(at viewPoint: NSPoint, blocks: [TranslatedTextBlock], in imageRect: NSRect) -> RenderedTranslationBlock? {
        layoutBlocks(blocks, in: imageRect).reversed().first(where: { $0.cardRect.contains(viewPoint) })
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

    public static func translateImageBlocks(
        image: CGImage,
        direction: TranslationDirection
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
                blocks: [],
                recognizedText: recognizedText,
                translatedText: "",
                requiresDownload: false,
                downloadStatus: "",
                sourceLanguage: nil,
                targetLanguage: nil
            )
        }
        let batch = try await TranslationService.translateBlocks(ocrBlocks.map(\.sourceText), direction: direction)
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
        let profiles = await sampleBlockSurfaceProfiles(
            image: image,
            rects: ocrBlocks.map(\.normalizedRect)
        )
        try Task.checkCancellation()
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
                hasMeasuredFreeSpace: s.hasMeasuredFreeSpace,
                bottomBlockedByPixelBorder: s.bottomBlockedByPixelBorder,
                lineRects: src.lineRects,
                foregroundRed: s.fgR,
                foregroundGreen: s.fgG,
                foregroundBlue: s.fgB,
                isBoldSource: s.isBoldSource,
                role: src.role,
                sourceAlignment: s.sourceAlignment,
                tightInkRectNormalized: s.tightInkRectNormalized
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

    public static func renderCompositeImage(
        base: CGImage,
        blocks: [TranslatedTextBlock],
        imageInset: CGFloat = 0,
        scale: Double = 1.0,
        allowVerticalGrowth: Bool = false,
        maxDisplayHeight: CGFloat? = nil
    ) throws -> CGImage {
        let effectiveScale = max(1.0, scale)
        let logicalW = CGFloat(base.width) / effectiveScale
        let logicalH = CGFloat(base.height) / effectiveScale
        let baseLogicalTarget = CGRect(x: 0, y: 0, width: logicalW, height: logicalH)
            .insetBy(dx: imageInset, dy: imageInset)

        var outputLogicalH = logicalH
        if allowVerticalGrowth, !blocks.isEmpty, baseLogicalTarget.width > 4, baseLogicalTarget.height > 4 {
            let layout = layoutBlocksWithFlow(
                blocks,
                in: baseLogicalTarget,
                allowVerticalGrowth: true,
                maxDisplayHeight: maxDisplayHeight
            )
            let cappedH = maxDisplayHeight.map { min($0, layout.requiredDisplayHeight) } ?? layout.requiredDisplayHeight
            outputLogicalH = max(logicalH, cappedH)
        }

        let outputPxW = base.width
        let outputPxH = max(base.height, Int((outputLogicalH * effectiveScale).rounded(.up)))
        guard outputPxW > 0, outputPxH > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: outputPxW,
                height: outputPxH,
                bitsPerComponent: 8,
                bytesPerRow: outputPxW * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw ImageOutputError.compositionFailed
        }

        let extraPxH = outputPxH - base.height
        if extraPxH > 0,
           let surfaceBlock = blocks
            .filter({ $0.role == .body })
            .max(by: { $0.normalizedRect.width < $1.normalizedRect.width })
            ?? blocks.max(by: { $0.normalizedRect.width < $1.normalizedRect.width }) {
            context.setFillColor(CGColor(
                srgbRed: surfaceBlock.backgroundRed,
                green: surfaceBlock.backgroundGreen,
                blue: surfaceBlock.backgroundBlue,
                alpha: 1.0
            ))
            context.fill(CGRect(x: 0, y: 0, width: outputPxW, height: extraPxH + 4))
        }

        context.draw(base, in: CGRect(x: 0, y: extraPxH, width: base.width, height: base.height))

        let extraLogicalH = CGFloat(extraPxH) / effectiveScale
        let targetLogical = CGRect(
            x: baseLogicalTarget.minX,
            y: baseLogicalTarget.minY + extraLogicalH,
            width: baseLogicalTarget.width,
            height: baseLogicalTarget.height
        )
        if targetLogical.width > 4, targetLogical.height > 4 {
            context.saveGState()
            context.scaleBy(x: effectiveScale, y: effectiveScale)
            draw(
                blocks: blocks,
                in: targetLogical,
                allowVerticalGrowth: allowVerticalGrowth,
                maxDisplayHeight: maxDisplayHeight,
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
                let output = try await TranslationOverlayRenderer.translateImageBlocks(image: image, direction: self.direction)
                guard self.runGeneration == gen, !Task.isCancelled else { return }
                self.recognizedText = output.recognizedText
                if output.requiresDownload {
                    self.downloadSource = output.sourceLanguage
                    self.downloadTarget = output.targetLanguage
                    self.errorMessage = output.downloadStatus
                    self.status = "需要下载离线语言包"
                    return
                }
                guard !output.blocks.isEmpty else {
                    self.blocks = []
                    self.translatedText = ""
                    self.status = "图中未检测到可翻译的文字"
                    self.errorMessage = "图中未检测到可翻译的文字"
                    return
                }
                self.blocks = output.blocks
                self.translatedText = output.translatedText
                self.status = "已完成原图离线翻译 · 共 \(output.blocks.count) 段"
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
