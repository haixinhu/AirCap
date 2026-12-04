import AppKit
import Combine
import CoreFoundationKit
import CoreGraphics
import Foundation
import TranslationKit
import VisionIntelKit

public struct TranslatedTextBlock: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let sourceText, translatedText: String
    /// Top-left normalized coordinates in base image space (0...1)
    public let normalizedRect: CGRect
    public let lineCount: Int
    public let backgroundRed, backgroundGreen, backgroundBlue: Double
    public let gradientEndRed, gradientEndGreen, gradientEndBlue: Double
    public let gradientIsHorizontal, isDarkBackground: Bool

    public init(
        id: UUID = UUID(), sourceText: String, translatedText: String, normalizedRect: CGRect, lineCount: Int,
        backgroundRed: Double, backgroundGreen: Double, backgroundBlue: Double,
        gradientEndRed: Double? = nil, gradientEndGreen: Double? = nil, gradientEndBlue: Double? = nil,
        gradientIsHorizontal: Bool = true, isDarkBackground: Bool
    ) {
        self.id = id; self.sourceText = sourceText; self.translatedText = translatedText; self.normalizedRect = normalizedRect; self.lineCount = lineCount
        self.backgroundRed = backgroundRed; self.backgroundGreen = backgroundGreen; self.backgroundBlue = backgroundBlue
        self.gradientEndRed = gradientEndRed ?? backgroundRed; self.gradientEndGreen = gradientEndGreen ?? backgroundGreen; self.gradientEndBlue = gradientEndBlue ?? backgroundBlue
        self.gradientIsHorizontal = gradientIsHorizontal; self.isDarkBackground = isDarkBackground
    }
}

public struct RenderedTranslationBlock: @unchecked Sendable {
    public let block: TranslatedTextBlock
    public let cardRect, textRect: NSRect
    public let font: NSFont
    public let isExpanded, isHorizontalGradient: Bool
    public let startColor, endColor, textColor: NSColor
}

public enum TranslationOverlayRenderer {
    private struct LayoutCacheKey: Hashable { let rx, ry, rw, rh, blocksHash, count: Int }
    private static let layoutCache = LRUCache<LayoutCacheKey, [RenderedTranslationBlock]>(capacity: 16)
    private static let darkInk = NSColor(srgbRed: 0.02, green: 0.02, blue: 0.025, alpha: 1.0)
    private static let lightInk = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    private static var wrapStyle: NSParagraphStyle { let p = NSMutableParagraphStyle(); p.lineBreakMode = .byWordWrapping; p.lineSpacing = 1.5; return p }

    public static func clearLayoutCache() { layoutCache.removeAll() }

    public static func sampleBlockBackground(image: CGImage, normalizedRect: CGRect) -> (r: Double, g: Double, b: Double, isDark: Bool) {
        let s = sampleBlockSurface(image: image, normalizedRect: normalizedRect)
        return (s.startR, s.startG, s.startB, s.isDark)
    }

    public static func sampleBlockSurface(image: CGImage, normalizedRect: CGRect) -> (
        startR: Double, startG: Double, startB: Double,
        endR: Double, endG: Double, endB: Double,
        isHorizontal: Bool, isDark: Bool
    ) {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        guard w > 0, h > 0 else { return (0.98, 0.98, 0.98, 0.98, 0.98, 0.98, true, false) }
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

        let ys = (0...4).map { max(0, min(image.height - 1, minY + spanY * $0 / 4)) }
        let xs = (0...4).map { max(0, min(image.width - 1, minX + spanX * $0 / 4)) }
        let lS = sampleEdge(ys.map { (leftX, $0) }), rS = sampleEdge(ys.map { (rightX, $0) })
        let tS = sampleEdge(xs.map { ($0, topY) }), bS = sampleEdge(xs.map { ($0, botY) })
        let all = median(lS + rS + tS + bS) ?? (0.98, 0.98, 0.98)
        let left = median(lS) ?? all, right = median(rS) ?? all, top = median(tS) ?? all, bot = median(bS) ?? all

        let hDiff = abs(left.r - right.r) + abs(left.g - right.g) + abs(left.b - right.b)
        let vDiff = abs(top.r - bot.r) + abs(top.g - bot.g) + abs(top.b - bot.b)
        let (start, end, horiz): ((r: Double, g: Double, b: Double), (r: Double, g: Double, b: Double), Bool) =
            (hDiff > 0.03 || vDiff > 0.03) ? (hDiff >= vDiff ? (left, right, true) : (top, bot, false)) : (all, all, true)
        let isDark = !PixelColorSampler.prefersDarkForeground(red: (start.r + end.r) * 0.5, green: (start.g + end.g) * 0.5, blue: (start.b + end.b) * 0.5)
        return (start.r, start.g, start.b, end.r, end.g, end.b, horiz, isDark)
    }

    public static func layoutBlocks(_ blocks: [TranslatedTextBlock], in imageRect: NSRect) -> [RenderedTranslationBlock] {
        guard imageRect.width > 4, imageRect.height > 4, !blocks.isEmpty else { return [] }
        var h = Hasher()
        for b in blocks {
            h.combine(b.id); h.combine(b.translatedText); h.combine(b.lineCount); h.combine(b.isDarkBackground)
            for v in [b.normalizedRect.minX, b.normalizedRect.minY, b.normalizedRect.width, b.normalizedRect.height] { h.combine(Int((v * 10_000).rounded())) }
            for v in [b.backgroundRed, b.backgroundGreen, b.backgroundBlue, b.gradientEndRed] { h.combine(Int((v * 255).rounded())) }
        }
        let key = LayoutCacheKey(rx: Int((imageRect.minX * 2).rounded()), ry: Int((imageRect.minY * 2).rounded()), rw: Int((imageRect.width * 2).rounded()), rh: Int((imageRect.height * 2).rounded()), blocksHash: h.finalize(), count: blocks.count)
        if let hit = layoutCache.value(forKey: key) { return hit }
        let computed = blocks.map { layoutBlock($0, in: imageRect) }
        layoutCache.insert(computed, forKey: key)
        return computed
    }

    private static func layoutBlock(_ block: TranslatedTextBlock, in imageRect: NSRect) -> RenderedTranslationBlock {
        let nr = block.normalizedRect
        let baseRect = NSRect(x: imageRect.minX + nr.minX * imageRect.width, y: imageRect.minY + (1.0 - nr.maxY) * imageRect.height, width: max(20, nr.width * imageRect.width), height: max(14, nr.height * imageRect.height))
        let covered = baseRect.insetBy(dx: -3, dy: -2)
        let startSize = max(11.0, min(30.0, (baseRect.height / max(1, CGFloat(block.lineCount))) * 0.74)), minSize: CGFloat = 10.5
        let weight: NSFont.Weight = (block.lineCount == 1 && block.translatedText.count <= 24) ? .medium : .regular
        let startC = NSColor(srgbRed: block.backgroundRed, green: block.backgroundGreen, blue: block.backgroundBlue, alpha: 1)
        let endC = NSColor(srgbRed: block.gradientEndRed, green: block.gradientEndGreen, blue: block.gradientEndBlue, alpha: 1)
        let fg = PixelColorSampler.prefersDarkForeground(red: (block.backgroundRed + block.gradientEndRed) * 0.5, green: (block.backgroundGreen + block.gradientEndGreen) * 0.5, blue: (block.backgroundBlue + block.gradientEndBlue) * 0.5) ? darkInk : lightInk

        let maxBaseW = max(12, covered.width - 4)
        var chosenFont = NSFont.systemFont(ofSize: minSize, weight: weight), fitsInBase = false
        let startFont = NSFont.systemFont(ofSize: startSize, weight: weight)
        if measureText(block.translatedText, font: startFont, maxWidth: maxBaseW).height <= covered.height + 1.5 {
            chosenFont = startFont; fitsInBase = true
        } else {
            var lo = minSize, hi = startSize
            for _ in 0..<6 where (hi - lo) > 0.25 {
                let mid = (lo + hi) * 0.5, cand = NSFont.systemFont(ofSize: mid, weight: weight)
                if measureText(block.translatedText, font: cand, maxWidth: maxBaseW).height <= covered.height + 1.5 {
                    chosenFont = cand; fitsInBase = true; lo = mid
                } else { hi = mid }
            }
            if !fitsInBase {
                let minCand = NSFont.systemFont(ofSize: minSize, weight: weight)
                if measureText(block.translatedText, font: minCand, maxWidth: maxBaseW).height <= covered.height + 1.5 {
                    chosenFont = minCand; fitsInBase = true
                }
            }
        }

        var cardRect = covered
        let isExpanded = !fitsInBase
        if isExpanded {
            chosenFont = NSFont.systemFont(ofSize: minSize, weight: weight)
            let expW = min(min(imageRect.width - 4, max(covered.width * 1.42, 160)), max(covered.width, 160))
            let m = measureText(block.translatedText, font: chosenFont, maxWidth: max(12, expW - 10))
            let tw = max(covered.width, min(expW, ceil(m.width) + 14)), th = max(covered.height, ceil(m.height) + 12)
            cardRect = NSRect(x: covered.minX, y: covered.maxY - th, width: tw, height: th)
        }
        cardRect = clampRect(cardRect, to: imageRect)
        let ix = min(isExpanded ? 5.0 : 2.0, cardRect.width * 0.2), iy = min(isExpanded ? 3.0 : 1.0, cardRect.height * 0.2)
        let aw = max(1, cardRect.width - ix * 2), ah = max(1, cardRect.height - iy * 2)
        let th = min(ah, max(1, ceil(measureText(block.translatedText, font: chosenFont, maxWidth: aw).height) + 2))
        let textRect = NSRect(x: cardRect.minX + ix, y: cardRect.midY - th / 2, width: aw, height: th)
        return RenderedTranslationBlock(block: block, cardRect: cardRect, textRect: textRect, font: chosenFont, isExpanded: isExpanded, isHorizontalGradient: block.gradientIsHorizontal, startColor: startC, endColor: endC, textColor: fg)
    }

    public static func draw(blocks: [TranslatedTextBlock], in imageRect: NSRect, hoveredID: UUID? = nil) {
        for item in layoutBlocks(blocks, in: imageRect) {
            let hovered = hoveredID == item.block.id
            let radius = min(item.isExpanded ? 7.0 : 5.0, min(item.cardRect.width, item.cardRect.height) * 0.4)
            let path = NSBezierPath(roundedRect: item.cardRect, xRadius: radius, yRadius: radius)
            if item.isExpanded || hovered {
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(item.block.isDarkBackground ? 0.30 : 0.10)
                shadow.shadowBlurRadius = hovered ? 6 : 4; shadow.shadowOffset = NSSize(width: 0, height: -1.5); shadow.set()
                item.startColor.setFill()
                NSBezierPath(roundedRect: item.cardRect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            if item.startColor != item.endColor, let g = NSGradient(starting: item.startColor, ending: item.endColor) {
                g.draw(in: path, angle: item.isHorizontalGradient ? 0 : -90)
            } else { item.startColor.setFill(); path.fill() }
            if hovered { NSColor.controlAccentColor.withAlphaComponent(0.75).setStroke(); path.lineWidth = 1.25; path.stroke() }
            (item.block.translatedText as NSString).draw(with: item.textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: item.font, .foregroundColor: item.textColor, .paragraphStyle: wrapStyle])
        }
    }

    public static func hitTest(at viewPoint: NSPoint, blocks: [TranslatedTextBlock], in imageRect: NSRect) -> TranslatedTextBlock? {
        layoutBlocks(blocks, in: imageRect).reversed().first(where: { $0.cardRect.contains(viewPoint) })?.block
    }

    public static func renderCompositeImage(base: CGImage, blocks: [TranslatedTextBlock], imageInset: CGFloat = 0, scale: Double = 1.0) throws -> CGImage {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: base.width, pixelsHigh: base.height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { throw ImageOutputError.encodingFailed }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
        let full = NSRect(x: 0, y: 0, width: base.width, height: base.height)
        ctx.cgContext.draw(base, in: full)
        let target = full.insetBy(dx: imageInset * scale, dy: imageInset * scale)
        if target.width > 4, target.height > 4 { draw(blocks: blocks, in: target) }
        NSGraphicsContext.restoreGraphicsState()
        guard let output = rep.cgImage else { throw ImageOutputError.encodingFailed }
        return output
    }

    private static func measureText(_ text: String, font: NSFont, maxWidth: CGFloat) -> NSSize {
        (text as NSString).boundingRect(with: NSSize(width: maxWidth, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font, .paragraphStyle: wrapStyle]).size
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

    private var lastTranslatedImageID: ObjectIdentifier?
    private var lastTranslatedDirection: TranslationDirection?
    private var toastTask, activeTask: Task<Void, Never>?
    private var runGeneration: UInt64 = 0

    public init() {}

    public func reset() {
        runGeneration &+= 1; activeTask?.cancel(); activeTask = nil; toastTask?.cancel()
        blocks = []; recognizedText = ""; translatedText = ""; showingOriginal = false
        isRunning = false; status = ""; errorMessage = nil
        downloadSource = nil; downloadTarget = nil; lastCopiedKind = nil
        lastTranslatedImageID = nil; lastTranslatedDirection = nil
    }

    @discardableResult
    public func extractFullText(from image: CGImage) async -> String {
        let merged = OCRTextFormatter.mergeNewlines(((try? await OCRService.recognize(image: image))?.lines ?? []).joined(separator: "\n"))
        recognizedText = merged
        return merged
    }

    public func translateImage(_ image: CGImage, force: Bool = false) async {
        let imageID = ObjectIdentifier(image)
        if !force, !blocks.isEmpty, lastTranslatedImageID == imageID, lastTranslatedDirection == direction { showingOriginal = false; return }
        if !force, isRunning, lastTranslatedImageID == imageID, lastTranslatedDirection == direction { return }

        activeTask?.cancel()
        runGeneration &+= 1
        let gen = runGeneration
        lastTranslatedImageID = imageID; lastTranslatedDirection = direction
        isRunning = true; errorMessage = nil; downloadSource = nil; downloadTarget = nil; showingOriginal = false
        status = "正在识别并翻译图中文字…"

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.runGeneration == gen { self.isRunning = false } }
            do {
                let ocr = try await OCRService.recognize(image: image)
                guard self.runGeneration == gen, !Task.isCancelled else { return }
                let ocrBlocks = ocr.blocks.isEmpty ? ocr.observations.map { OCRTextBlock(sourceText: $0.text, normalizedRect: $0.normalizedRect, lineCount: 1) } : ocr.blocks
                self.recognizedText = ocrBlocks.map(\.sourceText).joined(separator: "\n\n")
                guard !ocrBlocks.isEmpty else {
                    self.blocks = []; self.translatedText = ""; self.status = "图中未检测到可翻译的文字"; self.errorMessage = "图中未检测到可翻译的文字"; return
                }
                let batch = try await TranslationService.translateBlocks(ocrBlocks.map(\.sourceText), direction: self.direction)
                guard self.runGeneration == gen, !Task.isCancelled else { return }
                if batch.requiresDownload {
                    self.downloadSource = batch.sourceLanguage; self.downloadTarget = batch.targetLanguage; self.errorMessage = batch.status; self.status = "需要下载离线语言包"; return
                }
                let built: [TranslatedTextBlock] = ocrBlocks.enumerated().map { idx, src in
                    let dst = batch.translatedTexts.indices.contains(idx) ? batch.translatedTexts[idx] : src.sourceText
                    let s = TranslationOverlayRenderer.sampleBlockSurface(image: image, normalizedRect: src.normalizedRect)
                    return TranslatedTextBlock(id: src.id, sourceText: src.sourceText, translatedText: dst, normalizedRect: src.normalizedRect, lineCount: src.lineCount, backgroundRed: s.startR, backgroundGreen: s.startG, backgroundBlue: s.startB, gradientEndRed: s.endR, gradientEndGreen: s.endG, gradientEndBlue: s.endB, gradientIsHorizontal: s.isHorizontal, isDarkBackground: s.isDark)
                }
                self.blocks = built; self.translatedText = built.map(\.translatedText).joined(separator: "\n\n")
                self.status = "已完成原图离线翻译 · 共 \(built.count) 段"
            } catch {
                guard self.runGeneration == gen, !(error is CancellationError) else { return }
                if case TranslationServiceError.unavailable(_, let src, let dst) = error { self.downloadSource = src; self.downloadTarget = dst }
                self.errorMessage = error.localizedDescription; self.status = "翻译失败"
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
        isRunning = true; errorMessage = nil; status = "正在调用系统界面准备语言包…"
        let prepared = await TranslationDownloadCoordinator().prepare(source: source, target: target)
        isRunning = false
        guard prepared else { errorMessage = "语言包准备未完成，请重试或前往系统设置下载"; status = "翻译未完成"; return }
        downloadSource = nil; downloadTarget = nil
        await translateImage(image, force: true)
    }

    public func copyFullSourceText(from image: CGImage) async {
        let text = recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? await extractFullText(from: image) : recognizedText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { errorMessage = "未识别到文字"; return }
        copyToPasteboard(text, kind: .fullSource)
    }

    public func copyFullTranslatedText() { copyToPasteboard(translatedText, kind: .fullTranslation) }
    public func copyBlock(_ block: TranslatedTextBlock) { copyToPasteboard(block.translatedText, kind: .block) }
    public func markTranslatedImageCopied() { showCopiedFeedback(.translatedImage) }

    private func copyToPasteboard(_ text: String, kind: CopiedKind) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else { errorMessage = "系统剪贴板拒绝写入"; return }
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
