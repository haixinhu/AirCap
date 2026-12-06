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
    public let gradientIsHorizontal, isDarkBackground, isComplexBackground: Bool

    public init(
        id: UUID = UUID(), sourceText: String, translatedText: String, normalizedRect: CGRect, lineCount: Int,
        backgroundRed: Double, backgroundGreen: Double, backgroundBlue: Double,
        gradientEndRed: Double? = nil, gradientEndGreen: Double? = nil, gradientEndBlue: Double? = nil,
        gradientIsHorizontal: Bool = true, isDarkBackground: Bool, isComplexBackground: Bool = false
    ) {
        self.id = id; self.sourceText = sourceText; self.translatedText = translatedText; self.normalizedRect = normalizedRect; self.lineCount = lineCount
        self.backgroundRed = backgroundRed; self.backgroundGreen = backgroundGreen; self.backgroundBlue = backgroundBlue
        self.gradientEndRed = gradientEndRed ?? backgroundRed; self.gradientEndGreen = gradientEndGreen ?? backgroundGreen; self.gradientEndBlue = gradientEndBlue ?? backgroundBlue
        self.gradientIsHorizontal = gradientIsHorizontal; self.isDarkBackground = isDarkBackground; self.isComplexBackground = isComplexBackground
    }
}

public struct RenderedTranslationBlock: @unchecked Sendable {
    public let block: TranslatedTextBlock
    public let cardRect, textRect: NSRect
    public let font: NSFont
    public let isExpanded, isHorizontalGradient, isFrosted, isTightlyFitted: Bool
    public let alignment: NSTextAlignment
    public let kern: CGFloat
    public let startColor, endColor, textColor: NSColor
}

public enum TranslationOverlayRenderer {
    private struct LayoutCacheKey: Hashable { let rx, ry, rw, rh, blocksHash, count: Int }
    private static let layoutCache = LRUCache<LayoutCacheKey, [RenderedTranslationBlock]>(capacity: 16)
    private static let darkInk = NSColor(srgbRed: 0.02, green: 0.02, blue: 0.025, alpha: 1.0)
    private static let lightInk = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    private static var wrapStyle: NSParagraphStyle { let p = NSMutableParagraphStyle(); p.lineBreakMode = .byWordWrapping; p.lineSpacing = 1.5; return p }

    private static func makeParagraphStyle(fontSize: CGFloat, alignment: NSTextAlignment = .left) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        p.lineSpacing = max(0.5, min(1.8, fontSize * 0.10))
        p.alignment = alignment
        return p
    }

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

        let lums = allSamples.map { PixelColorSampler.relativeLuminance(red: $0.0, green: $0.1, blue: $0.2) }
        let lumSpread = (lums.max() ?? 0) - (lums.min() ?? 0)
        let rgbSpread = ((allSamples.map(\.0).max() ?? 0) - (allSamples.map(\.0).min() ?? 0))
            + ((allSamples.map(\.1).max() ?? 0) - (allSamples.map(\.1).min() ?? 0))
            + ((allSamples.map(\.2).max() ?? 0) - (allSamples.map(\.2).min() ?? 0))
        let isComplex = lumSpread > 0.22 || rgbSpread > 0.38
        return (start.r, start.g, start.b, end.r, end.g, end.b, horiz, isDark, isComplex)
    }

    public static func layoutBlocks(_ blocks: [TranslatedTextBlock], in imageRect: NSRect) -> [RenderedTranslationBlock] {
        guard imageRect.width > 4, imageRect.height > 4, !blocks.isEmpty else { return [] }
        var h = Hasher()
        for b in blocks {
            h.combine(b.id); h.combine(b.translatedText); h.combine(b.lineCount); h.combine(b.isDarkBackground); h.combine(b.isComplexBackground)
            for v in [b.normalizedRect.minX, b.normalizedRect.minY, b.normalizedRect.width, b.normalizedRect.height] { h.combine(Int((v * 10_000).rounded())) }
            for v in [b.backgroundRed, b.backgroundGreen, b.backgroundBlue, b.gradientEndRed] { h.combine(Int((v * 255).rounded())) }
        }
        let key = LayoutCacheKey(rx: Int((imageRect.minX * 2).rounded()), ry: Int((imageRect.minY * 2).rounded()), rw: Int((imageRect.width * 2).rounded()), rh: Int((imageRect.height * 2).rounded()), blocksHash: h.finalize(), count: blocks.count)
        if let hit = layoutCache.value(forKey: key) { return hit }

        let baseRects = blocks.map { block -> NSRect in
            let nr = block.normalizedRect
            return NSRect(x: imageRect.minX + nr.minX * imageRect.width, y: imageRect.minY + (1.0 - nr.maxY) * imageRect.height, width: max(20, nr.width * imageRect.width), height: max(14, nr.height * imageRect.height))
        }

        var computed = blocks.indices.map { idx in
            layoutBlock(blocks[idx], index: idx, baseRects: baseRects, in: imageRect)
        }

        // 2D collision resolution: prevent expanded cards from covering neighboring blocks in dense UIs
        let order = computed.indices.sorted { computed[$0].cardRect.maxY > computed[$1].cardRect.maxY }
        for pos in order.indices {
            let i = order[pos]
            guard computed[i].isExpanded else { continue }
            var rect = computed[i].cardRect
            let ownBase = baseRects[i]
            for otherPos in order.indices where otherPos != pos {
                let j = order[otherPos]
                let neighbor = (otherPos < pos) ? computed[j].cardRect : baseRects[j]
                guard rect.intersects(neighbor) else { continue }
                if neighbor.maxY < ownBase.midY {
                    // Neighbor is below: clamp bottom edge above neighbor
                    let allowedMinY = min(ownBase.minY, neighbor.maxY + 2)
                    if rect.minY < allowedMinY {
                        let newH = max(ownBase.height, rect.maxY - allowedMinY)
                        rect = NSRect(x: rect.minX, y: rect.maxY - newH, width: rect.width, height: newH)
                    }
                } else if neighbor.minX > ownBase.midX && abs(neighbor.midY - rect.midY) < rect.height * 0.65 {
                    // Neighbor is to the right on the same row
                    let allowedMaxX = max(ownBase.maxX, neighbor.minX - 2)
                    if rect.maxX > allowedMaxX {
                        rect.size.width = max(ownBase.width, allowedMaxX - rect.minX)
                    }
                }
            }
            rect = clampRect(rect, to: imageRect)
            if rect != computed[i].cardRect {
                computed[i] = refitBlock(computed[i], inside: rect)
            }
        }

        layoutCache.insert(computed, forKey: key)
        return computed
    }

    private static func wcagContrast(_ c1: (Double, Double, Double), _ c2: (Double, Double, Double)) -> Double {
        let l1 = PixelColorSampler.relativeLuminance(red: c1.0, green: c1.1, blue: c1.2)
        let l2 = PixelColorSampler.relativeLuminance(red: c2.0, green: c2.1, blue: c2.2)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private static func layoutBlock(_ block: TranslatedTextBlock, index: Int, baseRects: [NSRect], in imageRect: NSRect) -> RenderedTranslationBlock {
        let baseRect = baseRects[index]
        let covered = baseRect.insetBy(dx: -3, dy: -2)
        let naturalLineH = baseRect.height / max(1, CGFloat(block.lineCount))
        let startSize = max(9.0, min(30.0, naturalLineH * 0.76))
        let minSize = max(7.5, min(10.5, naturalLineH * 0.68))
        let weight: NSFont.Weight = (block.lineCount == 1 && block.translatedText.count <= 24) ? .medium : .regular

        let rawStart = (block.backgroundRed, block.backgroundGreen, block.backgroundBlue)
        let rawEnd = (block.gradientEndRed, block.gradientEndGreen, block.gradientEndBlue)
        let midRGB = ((rawStart.0 + rawEnd.0) * 0.5, (rawStart.1 + rawEnd.1) * 0.5, (rawStart.2 + rawEnd.2) * 0.5)
        let darkInkChoice = PixelColorSampler.prefersDarkForeground(red: midRGB.0, green: midRGB.1, blue: midRGB.2)
        let inkRGB: (Double, Double, Double) = darkInkChoice ? (0.02, 0.02, 0.025) : (1.0, 1.0, 1.0)
        let minContrast = min(wcagContrast(rawStart, inkRGB), wcagContrast(rawEnd, inkRGB))
        let isFrosted = block.isComplexBackground || minContrast < 5.0

        let startC: NSColor
        let endC: NSColor
        let fg: NSColor
        if isFrosted {
            if darkInkChoice {
                startC = NSColor(srgbRed: 0.94 + rawStart.0 * 0.05, green: 0.94 + rawStart.1 * 0.05, blue: 0.96 + rawStart.2 * 0.04, alpha: 1)
                endC = startC
                fg = darkInk
            } else {
                startC = NSColor(srgbRed: 0.08 + rawStart.0 * 0.08, green: 0.09 + rawStart.1 * 0.08, blue: 0.11 + rawStart.2 * 0.09, alpha: 1)
                endC = startC
                fg = lightInk
            }
        } else {
            startC = NSColor(srgbRed: rawStart.0, green: rawStart.1, blue: rawStart.2, alpha: 1)
            endC = NSColor(srgbRed: rawEnd.0, green: rawEnd.1, blue: rawEnd.2, alpha: 1)
            fg = darkInkChoice ? darkInk : lightInk
        }

        // Compute available unobstructed expansion room around baseRect
        var freeRight = imageRect.maxX - 2
        var freeBottom = imageRect.minY + 2
        for (j, sib) in baseRects.enumerated() where j != index {
            if sib.minX >= baseRect.maxX - 1 && abs(sib.midY - baseRect.midY) < baseRect.height * 0.85 {
                freeRight = min(freeRight, sib.minX - 3)
            }
            if sib.maxY <= baseRect.minY + 1 && sib.minX < max(covered.maxX, baseRect.maxX + 40) && sib.maxX > covered.minX {
                freeBottom = max(freeBottom, sib.maxY + 3)
            }
        }

        let maxBaseW = max(12, covered.width - 4)
        var chosenFont = NSFont.systemFont(ofSize: minSize, weight: weight), fitsInBase = false
        var chosenKern: CGFloat = 0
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
                } else {
                    let tightKern = -0.02 * minSize
                    if measureText(block.translatedText, font: minCand, maxWidth: maxBaseW, kern: tightKern).height <= covered.height + 1.5 {
                        chosenFont = minCand; chosenKern = tightKern; fitsInBase = true
                    }
                }
            }
        }

        var cardRect = covered
        let isExpanded = !fitsInBase
        var isTightlyFitted = chosenKern < 0
        if isExpanded {
            let maxAvailW = max(covered.width, min(freeRight - covered.minX, max(covered.width * 1.45, 160)))
            chosenFont = NSFont.systemFont(ofSize: max(7.5, min(minSize, 10.5)), weight: weight)
            let m = measureText(block.translatedText, font: chosenFont, maxWidth: max(12, maxAvailW - 10))
            let tw = max(covered.width, min(maxAvailW, ceil(m.width) + 14))
            var th = max(covered.height, ceil(m.height) + 10)
            let maxAvailH = max(covered.height, covered.maxY - freeBottom)
            if th > maxAvailH && chosenFont.pointSize > 7.5 {
                chosenFont = NSFont.systemFont(ofSize: 7.5, weight: weight)
                let mSmall = measureText(block.translatedText, font: chosenFont, maxWidth: max(12, tw - 10))
                th = max(covered.height, min(maxAvailH, ceil(mSmall.height) + 8))
                isTightlyFitted = true
            }
            cardRect = NSRect(x: covered.minX, y: covered.maxY - th, width: tw, height: th)
        }
        cardRect = clampRect(cardRect, to: imageRect)
        let alignment: NSTextAlignment = (block.lineCount == 1 && block.translatedText.count <= 20 && !isExpanded) ? .center : .left
        return buildRenderedBlock(block: block, cardRect: cardRect, font: chosenFont, isExpanded: isExpanded, isFrosted: isFrosted, isTightlyFitted: isTightlyFitted, alignment: alignment, kern: chosenKern, startColor: startC, endColor: endC, textColor: fg)
    }

    private static func refitBlock(_ item: RenderedTranslationBlock, inside rect: NSRect) -> RenderedTranslationBlock {
        let aw = max(8, rect.width - 8)
        let ah = max(8, rect.height - 4)
        var font = item.font
        var tight = item.isTightlyFitted
        if measureText(item.block.translatedText, font: font, maxWidth: aw, kern: item.kern).height > ah && font.pointSize > 7.5 {
            var lo: CGFloat = 7.5, hi = font.pointSize
            for _ in 0..<5 where (hi - lo) > 0.25 {
                let mid = (lo + hi) * 0.5
                let cand = NSFont.systemFont(ofSize: mid, weight: .regular)
                if measureText(item.block.translatedText, font: cand, maxWidth: aw, kern: item.kern).height <= ah {
                    font = cand; lo = mid
                } else { hi = mid }
            }
            if measureText(item.block.translatedText, font: font, maxWidth: aw, kern: item.kern).height > ah {
                font = NSFont.systemFont(ofSize: 7.5, weight: .regular)
            }
            tight = true
        }
        return buildRenderedBlock(block: item.block, cardRect: rect, font: font, isExpanded: item.isExpanded, isFrosted: item.isFrosted, isTightlyFitted: tight, alignment: item.alignment, kern: item.kern, startColor: item.startColor, endColor: item.endColor, textColor: item.textColor)
    }

    private static func buildRenderedBlock(
        block: TranslatedTextBlock, cardRect: NSRect, font: NSFont, isExpanded: Bool, isFrosted: Bool,
        isTightlyFitted: Bool, alignment: NSTextAlignment, kern: CGFloat,
        startColor: NSColor, endColor: NSColor, textColor: NSColor
    ) -> RenderedTranslationBlock {
        let ix = min(isExpanded ? 5.0 : 2.0, cardRect.width * 0.2), iy = min(isExpanded ? 3.0 : 1.0, cardRect.height * 0.2)
        let aw = max(1, cardRect.width - ix * 2), ah = max(1, cardRect.height - iy * 2)
        let th = min(ah, max(1, ceil(measureText(block.translatedText, font: font, maxWidth: aw, kern: kern, alignment: alignment).height) + 2))
        let textRect = NSRect(x: cardRect.minX + ix, y: cardRect.midY - th / 2, width: aw, height: th)
        return RenderedTranslationBlock(
            block: block, cardRect: cardRect, textRect: textRect, font: font,
            isExpanded: isExpanded, isHorizontalGradient: block.gradientIsHorizontal,
            isFrosted: isFrosted, isTightlyFitted: isTightlyFitted,
            alignment: alignment, kern: kern,
            startColor: startColor, endColor: endColor, textColor: textColor
        )
    }

    public static func draw(blocks: [TranslatedTextBlock], in imageRect: NSRect, hoveredID: UUID? = nil) {
        let laidOut = layoutBlocks(blocks, in: imageRect)
        let nonHovered = laidOut.filter { $0.block.id != hoveredID }
        let hoveredItem = laidOut.first { $0.block.id == hoveredID }

        for item in nonHovered {
            drawSingleBlock(item, hovered: false)
        }
        if let hoveredItem {
            drawSingleBlock(hoveredItem, hovered: true)
            if (hoveredItem.font.pointSize <= 12.0 || hoveredItem.isExpanded || hoveredItem.isTightlyFitted),
               imageRect.width >= 200, imageRect.height >= 120 {
                drawBilingualHoverPopover(for: hoveredItem, in: imageRect)
            }
        }
    }

    private static func drawSingleBlock(_ item: RenderedTranslationBlock, hovered: Bool) {
        let radius = min(item.isExpanded || item.isFrosted ? 7.0 : 5.0, min(item.cardRect.width, item.cardRect.height) * 0.4)
        let path = NSBezierPath(roundedRect: item.cardRect, xRadius: radius, yRadius: radius)
        if item.isExpanded || item.isFrosted || hovered {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(item.block.isDarkBackground ? 0.34 : 0.14)
            shadow.shadowBlurRadius = hovered ? 8 : (item.isFrosted ? 5 : 3)
            shadow.shadowOffset = NSSize(width: 0, height: -1.5)
            shadow.set()
            item.startColor.withAlphaComponent(item.isFrosted ? 0.90 : 1.0).setFill()
            NSBezierPath(roundedRect: item.cardRect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        if !item.isFrosted && item.startColor != item.endColor, let g = NSGradient(starting: item.startColor, ending: item.endColor) {
            g.draw(in: path, angle: item.isHorizontalGradient ? 0 : -90)
        } else {
            item.startColor.withAlphaComponent(item.isFrosted ? 0.90 : 1.0).setFill()
            path.fill()
        }
        if item.isFrosted {
            let rim = (item.block.isDarkBackground ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.08))
            rim.setStroke()
            path.lineWidth = 0.6
            path.stroke()
        }
        if hovered {
            NSColor.controlAccentColor.withAlphaComponent(0.85).setStroke()
            path.lineWidth = 1.4
            path.stroke()
        }
        var attrs: [NSAttributedString.Key: Any] = [
            .font: item.font,
            .foregroundColor: item.textColor,
            .paragraphStyle: makeParagraphStyle(fontSize: item.font.pointSize, alignment: item.alignment)
        ]
        if item.kern != 0 { attrs[.kern] = item.kern }
        (item.block.translatedText as NSString).draw(with: item.textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)
    }

    private static func drawBilingualHoverPopover(for item: RenderedTranslationBlock, in imageRect: NSRect) {
        let maxW = min(280.0, imageRect.width - 16)
        let transFont = NSFont.systemFont(ofSize: 13.0, weight: .medium)
        let srcFont = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        let contentMaxW = max(60, maxW - 20)
        let transSize = measureText(item.block.translatedText, font: transFont, maxWidth: contentMaxW)
        let srcSize = measureText(item.block.sourceText, font: srcFont, maxWidth: contentMaxW)
        let popW = max(120, min(maxW, ceil(max(transSize.width, srcSize.width)) + 20))
        let transH = ceil(transSize.height) + 2
        let srcH = min(64, ceil(srcSize.height) + 2)
        let popH = transH + srcH + 22

        var popX = max(imageRect.minX + 8, min(imageRect.maxX - popW - 8, item.cardRect.midX - popW / 2))
        var popY = item.cardRect.maxY + 8
        if popY + popH > imageRect.maxY - 8 {
            popY = max(imageRect.minY + 8, item.cardRect.minY - popH - 8)
        }
        popX = max(imageRect.minX + 6, min(imageRect.maxX - popW - 6, popX))
        let popRect = NSRect(x: popX, y: popY, width: popW, height: popH)
        let path = NSBezierPath(roundedRect: popRect, xRadius: 10, yRadius: 10)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = 12
        shadow.shadowOffset = NSSize(width: 0, height: -3)
        shadow.set()
        NSColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 0.94).setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.withAlphaComponent(0.18).setStroke()
        path.lineWidth = 0.75
        path.stroke()

        let transRect = NSRect(x: popRect.minX + 10, y: popRect.maxY - 8 - transH, width: popW - 20, height: transH)
        (item.block.translatedText as NSString).draw(
            with: transRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: transFont, .foregroundColor: NSColor.white, .paragraphStyle: makeParagraphStyle(fontSize: 13.0)]
        )

        let divY = transRect.minY - 5
        NSColor.white.withAlphaComponent(0.14).setFill()
        NSRect(x: popRect.minX + 10, y: divY, width: popW - 20, height: 0.75).fill()

        let srcRect = NSRect(x: popRect.minX + 10, y: popRect.minY + 6, width: popW - 20, height: srcH)
        (item.block.sourceText as NSString).draw(
            with: srcRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: srcFont, .foregroundColor: NSColor.white.withAlphaComponent(0.68), .paragraphStyle: makeParagraphStyle(fontSize: 10.5)]
        )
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

    private static func measureText(_ text: String, font: NSFont, maxWidth: CGFloat, kern: CGFloat = 0, alignment: NSTextAlignment = .left) -> NSSize {
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: makeParagraphStyle(fontSize: font.pointSize, alignment: alignment)]
        if kern != 0 { attrs[.kern] = kern }
        return (text as NSString).boundingRect(with: NSSize(width: maxWidth, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs).size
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
                let rawBlocks = ocr.blocks.isEmpty ? ocr.observations.map { OCRTextBlock(sourceText: $0.text, normalizedRect: $0.normalizedRect, lineCount: 1) } : ocr.blocks
                let filtered = rawBlocks.filter { OCRTextFormatter.containsTranslatableText($0.sourceText) }
                let ocrBlocks = filtered.isEmpty ? rawBlocks : filtered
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
                    let s = TranslationOverlayRenderer.sampleBlockSurfaceProfile(image: image, normalizedRect: src.normalizedRect)
                    return TranslatedTextBlock(id: src.id, sourceText: src.sourceText, translatedText: dst, normalizedRect: src.normalizedRect, lineCount: src.lineCount, backgroundRed: s.startR, backgroundGreen: s.startG, backgroundBlue: s.startB, gradientEndRed: s.endR, gradientEndGreen: s.endG, gradientEndBlue: s.endB, gradientIsHorizontal: s.isHorizontal, isDarkBackground: s.isDark, isComplexBackground: s.isComplex)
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
