import AppKit
import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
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

public struct TranslatedTextBlock: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let sourceText, translatedText: String
    /// Top-left normalized coordinates in base image space (0...1)
    public let normalizedRect: CGRect
    public let lineCount: Int
    public let backgroundRed, backgroundGreen, backgroundBlue: Double
    public let gradientEndRed, gradientEndGreen, gradientEndBlue: Double
    public let gradientIsHorizontal, isDarkBackground, isComplexBackground: Bool
    public let isDisplayP3: Bool
    public let columnNormalizedMinX: Double
    public let columnNormalizedMaxX: Double
    public let freeLeftNormalized: Double
    public let freeRightNormalized: Double
    public let freeBottomNormalized: Double
    public let hasMeasuredFreeSpace: Bool
    public let bottomBlockedByPixelBorder: Bool
    public let lineRects: [CGRect]
    public let foregroundRed: Double?
    public let foregroundGreen: Double?
    public let foregroundBlue: Double?
    public let isBoldSource: Bool
    public let role: OCRTextBlockRole
    public let sourceAlignment: TranslationTextAlignment
    public let tightInkRectNormalized: CGRect?
    public let isPendingTranslation: Bool
    public let protectedBoxesNormalized: [CGRect]
    public let measuredContainerMinX: Double?
    public let measuredContainerMaxX: Double?
    public let isCleanUniformSurface: Bool
    public let strokeInkConfidence: Double

    public init(
        id: UUID = UUID(), sourceText: String, translatedText: String, normalizedRect: CGRect, lineCount: Int,
        backgroundRed: Double, backgroundGreen: Double, backgroundBlue: Double,
        gradientEndRed: Double? = nil, gradientEndGreen: Double? = nil, gradientEndBlue: Double? = nil,
        gradientIsHorizontal: Bool = true, isDarkBackground: Bool, isComplexBackground: Bool = false,
        columnNormalizedMinX: Double = 0.0, columnNormalizedMaxX: Double = 1.0,
        freeLeftNormalized: Double? = nil, freeRightNormalized: Double? = nil, freeBottomNormalized: Double = 1.0,
        hasMeasuredFreeSpace: Bool? = nil,
        bottomBlockedByPixelBorder: Bool = false,
        lineRects: [CGRect] = [],
        foregroundRed: Double? = nil, foregroundGreen: Double? = nil, foregroundBlue: Double? = nil,
        isBoldSource: Bool = false,
        role: OCRTextBlockRole = .body,
        sourceAlignment: TranslationTextAlignment = .left,
        tightInkRectNormalized: CGRect? = nil,
        isDisplayP3: Bool = false,
        isPendingTranslation: Bool = false,
        protectedBoxesNormalized: [CGRect] = [],
        measuredContainerMinX: Double? = nil,
        measuredContainerMaxX: Double? = nil,
        isCleanUniformSurface: Bool = false,
        strokeInkConfidence: Double = 0.0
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
        self.isDisplayP3 = isDisplayP3
        self.columnNormalizedMinX = columnNormalizedMinX
        self.columnNormalizedMaxX = columnNormalizedMaxX
        self.freeLeftNormalized = freeLeftNormalized ?? columnNormalizedMinX
        self.freeRightNormalized = freeRightNormalized ?? columnNormalizedMaxX
        self.freeBottomNormalized = freeBottomNormalized
        self.hasMeasuredFreeSpace = hasMeasuredFreeSpace ?? (freeLeftNormalized != nil || freeRightNormalized != nil)
        self.bottomBlockedByPixelBorder = bottomBlockedByPixelBorder
        self.lineRects = lineRects
        self.foregroundRed = foregroundRed
        self.foregroundGreen = foregroundGreen
        self.foregroundBlue = foregroundBlue
        self.isBoldSource = isBoldSource
        self.role = role
        self.sourceAlignment = sourceAlignment
        self.tightInkRectNormalized = tightInkRectNormalized
        self.isPendingTranslation = isPendingTranslation
        self.protectedBoxesNormalized = protectedBoxesNormalized
        self.measuredContainerMinX = measuredContainerMinX
        self.measuredContainerMaxX = measuredContainerMaxX
        self.isCleanUniformSurface = isCleanUniformSurface
        self.strokeInkConfidence = strokeInkConfidence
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

    func replacingBlock(_ block: TranslatedTextBlock) -> RenderedTranslationBlock {
        let originalFits = TranslationOverlayRenderer.measureAndCheckFit(
            block.translatedText, font: font, maxWidth: textRect.width, maxHeight: textRect.height,
            kern: kern, alignment: alignment, lineSpacingFactor: lineSpacingFactor
        ).fits
        var resolvedFont = font
        var truncated = !originalFits
        if !block.isPendingTranslation && !originalFits {
            let weight: NSFont.Weight = NSFontManager.shared.weight(of: font) >= 7 ? .semibold : .regular
            let fitted = TranslationOverlayRenderer.fitFontSize(
                text: block.translatedText, rawStartSize: font.pointSize, minSize: 7.0, weight: weight,
                maxWidth: textRect.width, maxHeight: textRect.height, kern: kern,
                alignment: alignment, lineSpacingFactor: lineSpacingFactor
            )
            resolvedFont = fitted.font
            truncated = !fitted.fits
        }
        return RenderedTranslationBlock(
            block: block, cardRect: cardRect, textRect: textRect, lineAppRects: lineAppRects, font: resolvedFont,
            isExpanded: isExpanded, isHorizontalGradient: isHorizontalGradient, isFrosted: isFrosted,
            isTightlyFitted: isTightlyFitted, alignment: alignment, kern: kern, lineSpacingFactor: lineSpacingFactor,
            needsTailTruncation: truncated, startColor: startColor, endColor: endColor, textColor: textColor
        )
    }
}

extension TranslationOverlayRenderer {
    struct StreamingLayoutCacheKey: Hashable {
        let imageRect: CGRect
        let ids: [UUID]
    }
    static let streamingLayoutCache = LRUCache<StreamingLayoutCacheKey, [RenderedTranslationBlock]>(capacity: 16)

    public static func layoutBlocks(_ blocks: [TranslatedTextBlock], in imageRect: NSRect) -> [RenderedTranslationBlock] {
        guard imageRect.width > 4, imageRect.height > 4, !blocks.isEmpty else {
            return []
        }
        let isStreaming = blocks.contains(where: { $0.isPendingTranslation })
        let streamingKey = StreamingLayoutCacheKey(imageRect: imageRect, ids: blocks.map(\.id))
        let streamingStartGen = isStreaming ? streamingLayoutCache.generation : nil
        if isStreaming, let frozen = streamingLayoutCache.value(forKey: streamingKey), frozen.count == blocks.count {
            return blocks.indices.map { frozen[$0].replacingBlock(blocks[$0]) }
        }
        let activeLayoutCache: LRUCache<LayoutCacheKey, [RenderedTranslationBlock]>
        if let ctx = CaptureSessionContext.current {
            activeLayoutCache = ctx.cache(namespace: "translation.layout", capacity: 16)
        } else {
            activeLayoutCache = layoutCache
        }
        let startGen = activeLayoutCache.generation
        let key = LayoutCacheKey(imageRect: imageRect, blocks: blocks)
        if let hit = activeLayoutCache.value(forKey: key) { return hit }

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
            estimatedEmHeight(for: blocks[idx], baseRect: baseRects[idx], imageRect: imageRect)
        }
        let bodyHeights = blocks.indices
            .filter { blocks[$0].role == .body }
            .map { naturalLineHeights[$0] }
        let sortedLineHeights = (bodyHeights.isEmpty ? naturalLineHeights : bodyHeights).sorted()
        let medianBodyLineH = sortedLineHeights[(sortedLineHeights.count - 1) / 2]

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
        let allowedFloorY: CGFloat = imageRect.minY + min(2.0, imageRect.height * 0.1)

        struct ColumnWorkResult: @unchecked Sendable {
            let ptr: UnsafeMutablePointer<([Int], [RenderedTranslationBlock])?>
        }
        struct ColumnWorkInput: @unchecked Sendable {
            let groups: [(minX: Double, maxX: Double, indices: [Int])]
            let blocks: [TranslatedTextBlock]
            let baseRects: [NSRect]
            let naturalLineHeights: [CGFloat]
            let medianBodyLineH: CGFloat
            let allowedFloorY: CGFloat
            let imageRect: NSRect
        }

        @Sendable func runColumn(_ group: (minX: Double, maxX: Double, indices: [Int]), input: ColumnWorkInput) -> ([Int], [RenderedTranslationBlock]) {
            let sortedIndices = group.indices.sorted { input.baseRects[$0].maxY > input.baseRects[$1].maxY }
            var laidOutGroup = layoutColumnFlow(
                indices: sortedIndices,
                blocks: input.blocks,
                baseRects: input.baseRects,
                naturalLineHeights: input.naturalLineHeights,
                medianBodyLineH: input.medianBodyLineH,
                bodyScale: 1.0,
                imageRect: input.imageRect
            )
            let minGroupY = laidOutGroup.map(\.cardRect.minY).min() ?? input.imageRect.minY
            if minGroupY < input.allowedFloorY {
                var lo: CGFloat = 0.48
                var hi: CGFloat = 1.0
                for _ in 0..<6 where (hi - lo) > 0.03 {
                    let mid = (lo + hi) * 0.5
                    let cand = layoutColumnFlow(
                        indices: sortedIndices,
                        blocks: input.blocks,
                        baseRects: input.baseRects,
                        naturalLineHeights: input.naturalLineHeights,
                        medianBodyLineH: input.medianBodyLineH,
                        bodyScale: mid,
                        imageRect: input.imageRect
                    )
                    if (cand.map(\.cardRect.minY).min() ?? input.imageRect.minY) >= input.allowedFloorY {
                        laidOutGroup = cand
                        lo = mid
                    } else {
                        hi = mid
                    }
                }
                if (laidOutGroup.map(\.cardRect.minY).min() ?? input.imageRect.minY) < input.allowedFloorY {
                    laidOutGroup = layoutColumnFlow(
                        indices: sortedIndices,
                        blocks: input.blocks,
                        baseRects: input.baseRects,
                        naturalLineHeights: input.naturalLineHeights,
                        medianBodyLineH: input.medianBodyLineH,
                        bodyScale: lo,
                        imageRect: input.imageRect
                    )
                }
            }
            laidOutGroup = packColumnInsideBoundsWithoutOverlap(laidOutGroup, in: input.imageRect)
            return (sortedIndices, laidOutGroup)
        }

        let workInput = ColumnWorkInput(
            groups: columnGroups,
            blocks: blocks,
            baseRects: baseRects,
            naturalLineHeights: naturalLineHeights,
            medianBodyLineH: medianBodyLineH,
            allowedFloorY: allowedFloorY,
            imageRect: imageRect
        )
        if columnGroups.count >= 2 && blocks.count >= 16 {
            let groupCount = columnGroups.count
            let outPtr = UnsafeMutablePointer<([Int], [RenderedTranslationBlock])?>.allocate(capacity: groupCount)
            outPtr.initialize(repeating: nil, count: groupCount)
            defer {
                outPtr.deinitialize(count: groupCount)
                outPtr.deallocate()
            }
            let outBox = ColumnWorkResult(ptr: outPtr)
            DispatchQueue.concurrentPerform(iterations: groupCount) { gIdx in
                outBox.ptr[gIdx] = runColumn(workInput.groups[gIdx], input: workInput)
            }
            for gIdx in 0..<groupCount {
                guard let (sortedIndices, laidOutGroup) = outPtr[gIdx] else { continue }
                for (pos, blockIdx) in sortedIndices.enumerated() {
                    resultSlots[blockIdx] = laidOutGroup[pos]
                }
            }
        } else {
            for group in columnGroups {
                let (sortedIndices, laidOutGroup) = runColumn(group, input: workInput)
                for (pos, blockIdx) in sortedIndices.enumerated() {
                    resultSlots[blockIdx] = laidOutGroup[pos]
                }
            }
        }

        var finalItems = resultSlots.compactMap { $0 }
        if finalItems.count > 1 {
            finalItems = resolveCrossBlockCollisions(finalItems, in: imageRect)
        }
        if finalItems.count > 1 {
            finalItems = harmonizeCrossColumnSiblings(
                finalItems,
                naturalLineHeights: naturalLineHeights,
                blocks: blocks
            )
        }
        _ = activeLayoutCache.insert(finalItems, forKey: key, ifGeneration: startGen)
        if isStreaming {
            _ = streamingLayoutCache.insert(finalItems, forKey: streamingKey, ifGeneration: streamingStartGen)
        }
        return finalItems
    }

    private static func harmonizeCrossColumnSiblings(
        _ items: [RenderedTranslationBlock],
        naturalLineHeights: [CGFloat],
        blocks: [TranslatedTextBlock]
    ) -> [RenderedTranslationBlock] {
        var result = items
        let blockEmByID = Dictionary(uniqueKeysWithValues: blocks.indices.map { (blocks[$0].id, naturalLineHeights[$0]) })
        func bgLuminance(_ b: TranslatedTextBlock) -> Double {
            let r = (b.backgroundRed + b.gradientEndRed) * 0.5
            let g = (b.backgroundGreen + b.gradientEndGreen) * 0.5
            let bl = (b.backgroundBlue + b.gradientEndBlue) * 0.5
            return PixelColorSampler.relativeLuminance(red: r, green: g, blue: bl)
        }

        let eligible = result.indices.filter { idx in
            let b = result[idx].block
            return b.lineCount == 1 && b.role != .heading && !b.isPendingTranslation
        }
        var visited = Set<Int>()
        for seedIdx in eligible where !visited.contains(seedIdx) {
            let seedBlock = result[seedIdx].block
            let seedEm = blockEmByID[seedBlock.id] ?? result[seedIdx].font.pointSize
            let seedLum = bgLuminance(seedBlock)
            var group: [Int] = [seedIdx]
            visited.insert(seedIdx)
            for candIdx in eligible where !visited.contains(candIdx) {
                let cb = result[candIdx].block
                guard cb.role == seedBlock.role else { continue }
                let cEm = blockEmByID[cb.id] ?? result[candIdx].font.pointSize
                let lo = min(seedEm, cEm), hi = max(seedEm, cEm)
                guard lo > 0 && hi / lo <= 1.18 else { continue }
                guard abs(bgLuminance(cb) - seedLum) <= 0.14 else { continue }
                group.append(candIdx)
                visited.insert(candIdx)
            }
            guard group.count >= 2 else { continue }
            let sizes = group.map { result[$0].font.pointSize }.sorted()
            guard let loSize = sizes.first, let hiSize = sizes.last, hiSize - loSize > 0.25 else { continue }
            let targetSize: CGFloat
            if hiSize - loSize <= 6.0 && loSize >= 10.0 {
                targetSize = loSize
            } else {
                targetSize = sizes[sizes.count / 2]
            }
            for idx in group {
                let item = result[idx]
                guard abs(item.font.pointSize - targetSize) > 0.25 else { continue }
                let weight: NSFont.Weight = NSFontManager.shared.weight(of: item.font) >= 7 ? .semibold : .regular
                let candidateFont = NSFont.systemFont(ofSize: targetSize, weight: weight)
                let check = measureAndCheckFit(
                    item.block.translatedText,
                    font: candidateFont,
                    maxWidth: item.textRect.width,
                    maxHeight: item.textRect.height,
                    kern: item.kern,
                    alignment: item.alignment,
                    lineSpacingFactor: item.lineSpacingFactor
                )
                if check.fits || targetSize < item.font.pointSize {
                    result[idx] = buildRenderedBlock(
                        block: item.block,
                        imageRect: nil,
                        existingLineRects: item.lineAppRects,
                        cardRect: item.cardRect,
                        font: check.fits ? candidateFont : item.font,
                        isExpanded: item.isExpanded,
                        isFrosted: item.isFrosted,
                        isTightlyFitted: item.isTightlyFitted,
                        alignment: item.alignment,
                        kern: item.kern,
                        lineSpacingFactor: item.lineSpacingFactor,
                        needsTailTruncation: check.fits ? false : item.needsTailTruncation,
                        startColor: item.startColor,
                        endColor: item.endColor,
                        textColor: item.textColor
                    )
                }
            }
        }
        return result
    }

    private static func packColumnInsideBoundsWithoutOverlap(
        _ items: [RenderedTranslationBlock],
        in imageRect: NSRect
    ) -> [RenderedTranslationBlock] {
        guard !items.isEmpty else { return [] }
        let edgePadY = min(2.0, imageRect.height * 0.1)
        let floorY = imageRect.minY + edgePadY
        let ceilY = imageRect.maxY - edgePadY
        var result = items.map { item -> RenderedTranslationBlock in
            let clamped = clampRect(item.cardRect, to: imageRect)
            return clamped != item.cardRect ? refitBlock(item, inside: clamped) : item
        }
        let minResultY = result.map(\.cardRect.minY).min() ?? floorY
        let hasOverlap = result.indices.contains { index in
            result.indices.dropFirst(index + 1).contains {
                result[index].cardRect.intersects(result[$0].cardRect)
            }
        }
        guard minResultY < floorY || hasOverlap else {
            return result
        }

        let topY = min(ceilY, result[0].cardRect.maxY)
        let count = result.count
        let available = max(0, topY - floorY)
        let gap = count > 1 ? min(2.0, available / CGFloat(count * 4)) : 0
        let usable = max(0, available - gap * CGFloat(count - 1))
        let minSliceH = min(4.0, usable / CGFloat(count))
        let extraPool = max(0, usable - minSliceH * CGFloat(count))
        let desiredExtra = result.map { max(0, $0.cardRect.height - minSliceH) }
        let desiredTotal = desiredExtra.reduce(0, +)
        var cursorTop = topY
        for index in 0..<count {
            let share = desiredTotal > 0
                ? extraPool * desiredExtra[index] / desiredTotal
                : extraPool / CGFloat(count)
            let sliceH = minSliceH + share
            let bottom = cursorTop - sliceH
            let sliceRect = NSRect(
                x: result[index].cardRect.minX,
                y: bottom,
                width: result[index].cardRect.width,
                height: sliceH
            )
            if sliceRect != result[index].cardRect {
                result[index] = refitBlock(result[index], inside: sliceRect)
            }
            cursorTop = bottom - gap
        }
        return result
    }

    private static func resolveCrossBlockCollisions(
        _ items: [RenderedTranslationBlock],
        in imageRect: NSRect
    ) -> [RenderedTranslationBlock] {
        var resolved = items
        let order = resolved.indices.sorted {
            if abs(resolved[$0].cardRect.maxY - resolved[$1].cardRect.maxY) > 1.0 {
                return resolved[$0].cardRect.maxY > resolved[$1].cardRect.maxY
            }
            return resolved[$0].cardRect.minX < resolved[$1].cardRect.minX
        }
        for pos in 0..<order.count {
            for nextPos in (pos + 1)..<order.count {
                let i = order[pos]
                let j = order[nextPos]
                let r1 = resolved[i].cardRect
                let r2 = resolved[j].cardRect
                guard r1.intersects(r2) else { continue }
                let inter = r1.intersection(r2)
                if inter.width < inter.height && abs(r1.midY - r2.midY) < max(r1.height, r2.height) * 0.75 {
                    if r1.minX <= r2.minX {
                        let maxX = max(r1.minX + 8.0, r2.minX - 2.0)
                        let trimmed = NSRect(x: r1.minX, y: r1.minY, width: maxX - r1.minX, height: r1.height)
                        resolved[i] = refitBlock(resolved[i], inside: clampRect(trimmed, to: imageRect))
                    } else {
                        let maxX = max(r2.minX + 8.0, r1.minX - 2.0)
                        let trimmed = NSRect(x: r2.minX, y: r2.minY, width: maxX - r2.minX, height: r2.height)
                        resolved[j] = refitBlock(resolved[j], inside: clampRect(trimmed, to: imageRect))
                    }
                } else {
                    let splitY = max(imageRect.minY + 4.0, r1.minY)
                    if r2.maxY > splitY {
                        let newMaxY = max(r2.minY + 4.0, splitY - 1.0)
                        let trimmed = NSRect(x: r2.minX, y: r2.minY, width: r2.width, height: newMaxY - r2.minY)
                        resolved[j] = refitBlock(resolved[j], inside: clampRect(trimmed, to: imageRect))
                    }
                }
            }
        }
        return resolved
    }

    static func fitFontSize(
        text: String,
        rawStartSize: CGFloat,
        minSize: CGFloat,
        weight: NSFont.Weight,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        kern: CGFloat = 0,
        alignment: NSTextAlignment = .left,
        lineSpacingFactor: CGFloat = 0.05,
        singleLineOnly: Bool = false
    ) -> (font: NSFont, fits: Bool, iterations: Int) {
        let lower = max(1.0, minSize), upper = max(lower, rawStartSize)
        func fits(_ size: CGFloat) -> Bool {
            let font = NSFont.systemFont(ofSize: size, weight: weight)
            if singleLineOnly {
                let check = measureAndCheckFit(
                    text, font: font, maxWidth: 10_000, maxHeight: maxHeight,
                    kern: kern, alignment: alignment, lineSpacingFactor: lineSpacingFactor,
                    maxAllowedWidth: maxWidth
                )
                return check.fits && check.size.width <= maxWidth
            }
            return measureAndCheckFit(
                text, font: font, maxWidth: maxWidth, maxHeight: maxHeight,
                kern: kern, alignment: alignment, lineSpacingFactor: lineSpacingFactor
            ).fits
        }
        if fits(upper) { return (NSFont.systemFont(ofSize: upper, weight: weight), true, 0) }
        var low = lower, high = upper, best: CGFloat?
        var iterations = 0
        for _ in 0..<7 where high - low > 0.25 {
            let middle = (low + high) * 0.5
            iterations += 1
            if fits(middle) {
                best = middle
                low = middle
            } else {
                high = middle
            }
        }
        let resolved = best ?? lower
        return (NSFont.systemFont(ofSize: resolved, weight: weight), fits(resolved), iterations)
    }

    private static func resolveColumnAlignments(
        indices: [Int],
        blocks: [TranslatedTextBlock],
        baseRects: [NSRect],
        columnMedianBodyEmH: CGFloat,
        imageRect: NSRect
    ) -> [Int: TranslationTextAlignment] {
        var resolved: [Int: TranslationTextAlignment] = [:]
        resolved.reserveCapacity(indices.count)
        for idx in indices {
            resolved[idx] = blocks[idx].sourceAlignment
        }

        let candidates = indices.filter { idx in
            let b = blocks[idx]
            guard let cMin = b.measuredContainerMinX, let cMax = b.measuredContainerMaxX else {
                return true
            }
            return (cMax - cMin) >= 0.45
        }
        guard candidates.count >= 3 else { return resolved }

        var anchorByIdx: [Int: NSRect] = [:]
        anchorByIdx.reserveCapacity(candidates.count)
        for idx in candidates {
            let b = blocks[idx]
            if b.lineCount == 1, let tr = b.tightInkRectNormalized {
                anchorByIdx[idx] = NSRect(
                    x: imageRect.minX + tr.minX * imageRect.width,
                    y: imageRect.minY + (1.0 - tr.maxY) * imageRect.height,
                    width: max(4.0, tr.width * imageRect.width),
                    height: max(4.0, tr.height * imageRect.height)
                )
            } else {
                anchorByIdx[idx] = baseRects[idx]
            }
        }

        let tol = max(6.0, columnMedianBodyEmH * 0.65)
        let minXs = candidates.map { anchorByIdx[$0]!.minX }.sorted()
        let maxXs = candidates.map { anchorByIdx[$0]!.maxX }.sorted()
        let midXs = candidates.map { anchorByIdx[$0]!.midX }.sorted()
        let mid = candidates.count / 2
        let medMinX = minXs[mid]
        let medMaxX = maxXs[mid]
        let medMidX = midXs[mid]
        let minXSpread = minXs[minXs.count - 1] - minXs[0]
        let maxXSpread = maxXs[maxXs.count - 1] - maxXs[0]

        let leftOnRail = candidates.filter { abs(anchorByIdx[$0]!.minX - medMinX) <= tol }
        let rightOnRail = candidates.filter { abs(anchorByIdx[$0]!.maxX - medMaxX) <= tol }
        let centerOnRail = candidates.filter { abs(anchorByIdx[$0]!.midX - medMidX) <= tol }
        let minCount = max(3, Int(ceil(Double(candidates.count) * 0.6)))

        if leftOnRail.count >= minCount && maxXSpread > tol * 2.5 {
            for idx in leftOnRail { resolved[idx] = .left }
        } else if rightOnRail.count >= minCount && minXSpread > tol * 2.5 {
            for idx in rightOnRail { resolved[idx] = .right }
        } else if centerOnRail.count >= minCount && minXSpread > tol * 2.5 && maxXSpread > tol * 2.5 {
            for idx in centerOnRail { resolved[idx] = .center }
        }
        return resolved
    }

    private static func layoutColumnFlow(
        indices: [Int],
        blocks: [TranslatedTextBlock],
        baseRects: [NSRect],
        naturalLineHeights: [CGFloat],
        medianBodyLineH: CGFloat,
        bodyScale: CGFloat,
        imageRect: NSRect
    ) -> [RenderedTranslationBlock] {
        var rendered: [RenderedTranslationBlock] = []
        rendered.reserveCapacity(indices.count)
        var prevBottomY = imageRect.maxY + 10_000.0
        let minFlowGap: CGFloat = 4.0

        let colBodyHeights = indices
            .filter { blocks[$0].role == .body }
            .map { naturalLineHeights[$0] }
            .sorted()
        let columnMedianBodyEmH = colBodyHeights.isEmpty
            ? medianBodyLineH
            : colBodyHeights[(colBodyHeights.count - 1) / 2]

        let resolvedAlignments = resolveColumnAlignments(
            indices: indices,
            blocks: blocks,
            baseRects: baseRects,
            columnMedianBodyEmH: columnMedianBodyEmH,
            imageRect: imageRect
        )

        for idx in indices {
            let block = blocks[idx]
            let blockAlignment = resolvedAlignments[idx] ?? block.sourceAlignment
            let baseRect = baseRects[idx]
            let naturalEmH = naturalLineHeights[idx]
            let isHeading = block.role == .heading
                || (block.lineCount == 1 && naturalEmH >= medianBodyLineH * 1.32)
            let isBold = isHeading || block.isBoldSource
            let isCaption = !isHeading && block.role == .caption

            // Harmonize sibling single-line body items in the same column whose em-heights are within 14%
            // so uniform UI menus render with crisp, identical typography instead of noisy 1-2pt jumps.
            let harmonizedBodyEmH: CGFloat
            if block.lineCount == 1 && abs(naturalEmH - columnMedianBodyEmH) <= columnMedianBodyEmH * 0.14 {
                harmonizedBodyEmH = columnMedianBodyEmH
            } else {
                harmonizedBodyEmH = min(naturalEmH, medianBodyLineH * 1.15)
            }

            let targetHasHan = PixelColorSampler.containsHan(block.translatedText)
            let bodyOpticalScale: CGFloat = targetHasHan ? 0.86 : 0.78
            let headingOpticalScale: CGFloat = targetHasHan ? 0.86 : 0.82

            let rawStartSize: CGFloat
            let weight: NSFont.Weight = isBold ? .semibold : .regular
            if isHeading {
                rawStartSize = max(10.5, min(32.0, naturalEmH * headingOpticalScale))
            } else if isCaption {
                rawStartSize = max(8.5, min(18.0, naturalEmH * bodyOpticalScale * bodyScale))
            } else {
                rawStartSize = max(9.0, min(26.0, harmonizedBodyEmH * bodyOpticalScale * bodyScale))
            }
            let minSize = isHeading ? max(9.5, rawStartSize * 0.72) : max(7.0, min(10.0, naturalEmH * 0.50))

            let surface = resolvedSurfaceColors(for: block)
            let corridor = horizontalCorridor(for: block, index: idx, baseRects: baseRects, in: imageRect)

            let tightAppRect: NSRect? = (block.lineCount == 1) ? block.tightInkRectNormalized.map { tr in
                NSRect(
                    x: imageRect.minX + tr.minX * imageRect.width,
                    y: imageRect.minY + (1.0 - tr.maxY) * imageRect.height,
                    width: max(4.0, tr.width * imageRect.width),
                    height: max(4.0, tr.height * imageRect.height)
                )
            } : nil

            let eraseBase = tightAppRect ?? baseRect
            let rawCovered = eraseBase.insetBy(dx: -2.5, dy: -2.0)
            let clampedCovMinX = max(corridor.minX, min(eraseBase.minX, rawCovered.minX))
            let clampedCovMaxX = min(corridor.maxX, max(eraseBase.maxX + 1.0, rawCovered.maxX))
            let covered = NSRect(
                x: clampedCovMinX,
                y: rawCovered.minY,
                width: max(eraseBase.width, clampedCovMaxX - clampedCovMinX),
                height: rawCovered.height
            )

            let alignment = blockAlignment.nsAlignment
            let availW = max(12.0, corridor.maxX - corridor.minX)
            let padX: CGFloat = 3.0
            let innerW = max(8.0, availW - padX * 2)

            let startFont = NSFont.systemFont(ofSize: rawStartSize, weight: weight)
            var chosenFont = startFont
            var chosenLineSpacing: CGFloat = 0.08
            var chosenKern: CGFloat = 0
            var needsTailTruncation = false

            let pixelBottomCapY: CGFloat? = block.bottomBlockedByPixelBorder
                ? (imageRect.minY + (1.0 - CGFloat(block.freeBottomNormalized)) * imageRect.height)
                : nil

            let singleCheck = measureAndCheckFit(
                block.translatedText,
                font: chosenFont,
                maxWidth: 10_000,
                maxHeight: max(12.0, covered.height * 1.4),
                kern: 0,
                alignment: alignment,
                lineSpacingFactor: chosenLineSpacing
            )
            var fitsSingleLineInCorridor = singleCheck.fits && singleCheck.size.width <= innerW && block.lineCount == 1

            let targetTopY = min(covered.maxY, prevBottomY - minFlowGap)
            let maxSingleBlockH: CGFloat
            if let pixelBottomCapY {
                maxSingleBlockH = max(covered.height, targetTopY - pixelBottomCapY)
            } else {
                maxSingleBlockH = max(covered.height, targetTopY - imageRect.minY - 2.0)
            }

            if !fitsSingleLineInCorridor,
               block.lineCount == 1,
               block.translatedText.unicodeScalars.allSatisfy({ !$0.properties.isWhitespace }) {
                let singleLineMin = max(9.0, rawStartSize * 0.72)
                let fitted = fitFontSize(
                    text: block.translatedText, rawStartSize: rawStartSize, minSize: singleLineMin,
                    weight: weight, maxWidth: innerW, maxHeight: max(12.0, covered.height * 1.4),
                    alignment: alignment, lineSpacingFactor: chosenLineSpacing, singleLineOnly: true
                )
                if fitted.fits {
                    chosenFont = fitted.font
                    fitsSingleLineInCorridor = true
                }
            }

            if !fitsSingleLineInCorridor {
                let multiMeasure = measureText(
                    block.translatedText,
                    font: chosenFont,
                    maxWidth: innerW,
                    kern: 0,
                    alignment: alignment,
                    lineSpacingFactor: chosenLineSpacing
                )
                let neededH = ceil(multiMeasure.height) + 6.0
                if (neededH > maxSingleBlockH || !singleCheck.fits) && rawStartSize > minSize {
                    let fitted = fitFontSize(
                        text: block.translatedText, rawStartSize: rawStartSize, minSize: minSize,
                        weight: weight, maxWidth: innerW, maxHeight: max(12.0, maxSingleBlockH - 6.0),
                        alignment: alignment, lineSpacingFactor: 0.05
                    )
                    chosenFont = fitted.font
                    chosenLineSpacing = 0.05
                    if !fitted.fits {
                        chosenLineSpacing = 0.02
                        chosenKern = -0.015 * minSize
                        needsTailTruncation = !fitsCompletely(
                            block.translatedText, font: chosenFont, maxWidth: innerW,
                            maxHeight: max(12.0, maxSingleBlockH - 6.0),
                            kern: chosenKern, lineSpacingFactor: chosenLineSpacing
                        )
                    }
                }
            }

            let reusedSingleLine = fitsSingleLineInCorridor && chosenFont === startFont
            let measured = reusedSingleLine
                ? singleCheck.size
                : measureText(block.translatedText, font: chosenFont, maxWidth: innerW, kern: chosenKern, alignment: alignment, lineSpacingFactor: chosenLineSpacing)
            let desiredCardW = max(covered.width, min(availW, ceil(measured.width) + padX * 2 + 2.0))
            let rawCardH = max(covered.height, ceil(measured.height) + 4.0)
            let desiredCardH = block.bottomBlockedByPixelBorder ? min(rawCardH, maxSingleBlockH) : rawCardH

            let cardX: CGFloat
            switch blockAlignment {
            case .center:
                let centeredX = eraseBase.midX - desiredCardW * 0.5
                cardX = max(corridor.minX, min(corridor.maxX - desiredCardW, centeredX))
            case .right:
                cardX = max(corridor.minX, min(corridor.maxX - desiredCardW, covered.maxX - desiredCardW))
            case .left:
                cardX = max(corridor.minX, min(corridor.maxX - desiredCardW, covered.minX))
            }

            // For single-line blocks that remain single-line and are not pushed down by an upper block,
            // keep the card centered on the original optical midline so translated labels stay aligned with adjacent icons.
            let opticalMidY = opticalVerticalCenter(for: block, rect: eraseBase)
            let cardY: CGFloat
            if fitsSingleLineInCorridor && covered.maxY <= prevBottomY - minFlowGap {
                let centeredBottom = opticalMidY - desiredCardH * 0.5
                let minAllowedBottom = min(covered.minY, centeredBottom)
                let maxAllowedTop = prevBottomY - minFlowGap
                var y = minAllowedBottom
                if y + desiredCardH < covered.maxY {
                    y = covered.maxY - desiredCardH
                }
                if y + desiredCardH > maxAllowedTop {
                    y = maxAllowedTop - desiredCardH
                }
                cardY = y
            } else {
                cardY = targetTopY - desiredCardH
            }

            let cardRect = NSRect(x: cardX, y: cardY, width: desiredCardW, height: desiredCardH)
            let expanded = cardRect.width > covered.width + 0.5 || cardRect.height > covered.height + 0.5
            let verticalInset = min(expanded ? 2.0 : 1.0, cardRect.height * 0.2)
            let finalHeight = max(1.0, cardRect.height - verticalInset * 2)
            let finalWidth = max(1.0, cardRect.width - 8.0)
            let skipFinalMeasure = reusedSingleLine
                && !needsTailTruncation
                && finalWidth >= singleCheck.size.width
                && finalHeight >= singleCheck.size.height
            if skipFinalMeasure {
                needsTailTruncation = false
            } else if needsTailTruncation || !measureAndCheckFit(
                block.translatedText, font: chosenFont, maxWidth: finalWidth, maxHeight: finalHeight,
                kern: chosenKern, alignment: alignment, lineSpacingFactor: chosenLineSpacing
            ).fits {
                let fitted = fitFontSize(
                    text: block.translatedText, rawStartSize: chosenFont.pointSize, minSize: minSize,
                    weight: weight, maxWidth: finalWidth, maxHeight: finalHeight,
                    kern: chosenKern, alignment: alignment, lineSpacingFactor: chosenLineSpacing
                )
                chosenFont = fitted.font
                needsTailTruncation = !fitted.fits
            } else {
                needsTailTruncation = false
            }
            let expandedHoriz = cardRect.width > covered.width + 1.0
            let effectiveAlignment: NSTextAlignment = (block.lineCount == 1 && block.translatedText.count <= 20 && !expandedHoriz && blockAlignment == .center)
                ? .center
                : (blockAlignment == .center && !expandedHoriz ? .center : alignment)

            let railLeftX: CGFloat? = (effectiveAlignment == .left) ? eraseBase.minX : nil
            let singleLineOpticalCenterY: CGFloat? = (fitsSingleLineInCorridor && covered.maxY <= prevBottomY - minFlowGap) ? opticalMidY : nil

            let item = buildRenderedBlock(
                block: block,
                imageRect: imageRect,
                corridor: corridor,
                railLeftX: railLeftX,
                opticalCenterY: singleLineOpticalCenterY,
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
        if let cMaxX = block.measuredContainerMaxX {
            maxX = max(maxX, min(imageRect.maxX - edgePad, imageRect.minX + CGFloat(cMaxX) * imageRect.width))
        } else if block.columnNormalizedMaxX < 0.99 {
            maxX = min(maxX, imageRect.minX + CGFloat(block.columnNormalizedMaxX) * imageRect.width + 6.0)
        } else if !block.hasMeasuredFreeSpace && block.role != .heading && baseRect.width >= imageRect.width * 0.42 {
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
        if !block.protectedBoxesNormalized.isEmpty {
            let textAnchor = block.tightInkRectNormalized.map { tr in
                NSRect(
                    x: imageRect.minX + tr.minX * imageRect.width,
                    y: imageRect.minY + (1.0 - tr.maxY) * imageRect.height,
                    width: max(4.0, tr.width * imageRect.width),
                    height: max(4.0, tr.height * imageRect.height)
                )
            } ?? baseRect
            for pNorm in block.protectedBoxesNormalized {
                let pApp = NSRect(
                    x: imageRect.minX + pNorm.minX * imageRect.width,
                    y: imageRect.minY + (1.0 - pNorm.maxY) * imageRect.height,
                    width: pNorm.width * imageRect.width,
                    height: pNorm.height * imageRect.height
                )
                guard pApp.maxY > textAnchor.minY && pApp.minY < textAnchor.maxY else { continue }
                if pApp.maxX <= textAnchor.minX + 2 {
                    minX = max(minX, pApp.maxX + 6.0)
                } else if pApp.minX >= textAnchor.maxX - 2 {
                    maxX = min(maxX, pApp.minX - 6.0)
                }
            }
            minX = min(minX, textAnchor.minX)
            maxX = max(maxX, min(imageRect.maxX - edgePad, textAnchor.maxX + 2.0))
        } else {
            minX = min(minX, baseRect.minX)
            maxX = max(maxX, min(imageRect.maxX - edgePad, baseRect.maxX + 2.0))
        }
        if maxX <= minX {
            maxX = min(imageRect.maxX - edgePad, minX + max(16.0, baseRect.width))
        }
        return (minX, maxX)
    }

    private static func resolvedSurfaceColors(for block: TranslatedTextBlock) -> (isFrosted: Bool, startColor: NSColor, endColor: NSColor, textColor: NSColor) {
        func color(_ red: Double, _ green: Double, _ blue: Double) -> NSColor {
            block.isDisplayP3
                ? NSColor(displayP3Red: red, green: green, blue: blue, alpha: 1)
                : NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        }
        let rawStart = (block.backgroundRed, block.backgroundGreen, block.backgroundBlue)
        let rawEnd = (block.gradientEndRed, block.gradientEndGreen, block.gradientEndBlue)
        let midRGB = ((rawStart.0 + rawEnd.0) * 0.5, (rawStart.1 + rawEnd.1) * 0.5, (rawStart.2 + rawEnd.2) * 0.5)
        let darkInkChoice = if block.isComplexBackground, let patch = TranslationOverlayRenderer.patchCache.value(forKey: block.id) {
            !patch.isDark
        } else {
            PixelColorSampler.prefersDarkForegroundAPCA(red: midRGB.0, green: midRGB.1, blue: midRGB.2, isDisplayP3: block.isDisplayP3)
        }
        let defaultInkRGB: (Double, Double, Double) = darkInkChoice ? (0.04, 0.04, 0.05) : (0.99, 0.99, 0.99)
        let startContrast = abs(PixelColorSampler.apcaContrast(text: defaultInkRGB, background: rawStart, isDisplayP3: block.isDisplayP3))
        let endContrast = abs(PixelColorSampler.apcaContrast(text: defaultInkRGB, background: rawEnd, isDisplayP3: block.isDisplayP3))
        let isFrosted: Bool
        if block.isCleanUniformSurface && !block.isComplexBackground {
            isFrosted = false
        } else {
            isFrosted = block.isComplexBackground || min(startContrast, endContrast) < 45.0
        }
        let darkForeground = color(0.114, 0.114, 0.122)
        let lightForeground = color(0.96, 0.96, 0.97)

        if isFrosted {
            if darkInkChoice {
                let c = color(0.95 + rawStart.0 * 0.04, 0.95 + rawStart.1 * 0.04, 0.96 + rawStart.2 * 0.04)
                return (true, c, c, darkForeground)
            } else {
                let c = color(0.09 + rawStart.0 * 0.07, 0.10 + rawStart.1 * 0.07, 0.12 + rawStart.2 * 0.07)
                return (true, c, c, lightForeground)
            }
        }
        let startC = color(rawStart.0, rawStart.1, rawStart.2)
        let endC = color(rawEnd.0, rawEnd.1, rawEnd.2)
        let fg: NSColor
        if block.isCleanUniformSurface,
           let fr = block.foregroundRed, let fgVal = block.foregroundGreen, let fb = block.foregroundBlue {
            let srcL = PixelColorSampler.relativeLuminance(red: fr, green: fgVal, blue: fb)
            let bgChroma = max(midRGB.0, max(midRGB.1, midRGB.2)) - min(midRGB.0, min(midRGB.1, midRGB.2))
            if srcL >= 0.72 && bgChroma >= 0.35 {
                return (false, startC, endC, lightForeground)
            }
        }
        if let fr = block.foregroundRed, let fgVal = block.foregroundGreen, let fb = block.foregroundBlue {
            let fgRGB = (fr, fgVal, fb)
            let contrast = abs(PixelColorSampler.apcaContrast(text: fgRGB, background: midRGB, isDisplayP3: block.isDisplayP3))
            if contrast >= 45.0 {
                fg = color(fr, fgVal, fb)
            } else if contrast >= 22.0 {
                let targetRGB: (Double, Double, Double) = darkInkChoice ? (0.114, 0.114, 0.122) : (0.96, 0.96, 0.97)
                var chosen = fgRGB
                for step in 1...8 {
                    let t = Double(step) / 8.0
                    chosen = (
                        fgRGB.0 + (targetRGB.0 - fgRGB.0) * t,
                        fgRGB.1 + (targetRGB.1 - fgRGB.1) * t,
                        fgRGB.2 + (targetRGB.2 - fgRGB.2) * t
                    )
                    let mixed = abs(PixelColorSampler.apcaContrast(text: chosen, background: midRGB, isDisplayP3: block.isDisplayP3))
                    if mixed >= 45.0 { break }
                }
                fg = color(chosen.0, chosen.1, chosen.2)
            } else {
                fg = darkInkChoice ? darkForeground : lightForeground
            }
        } else {
            fg = darkInkChoice ? darkForeground : lightForeground
        }
        return (false, startC, endC, fg)
    }

    private static func refitBlock(_ item: RenderedTranslationBlock, inside rect: NSRect) -> RenderedTranslationBlock {
        let aw = max(8, rect.width - 8)
        let ah = max(8, rect.height - 4)
        var font = item.font
        var tight = item.isTightlyFitted
        var spacing = item.lineSpacingFactor
        let preservedWeight: NSFont.Weight = NSFontManager.shared.weight(of: item.font) >= 7 ? .semibold : .regular
        if !fitsCompletely(item.block.translatedText, font: font, maxWidth: aw, maxHeight: ah, kern: item.kern, lineSpacingFactor: spacing) && font.pointSize > 7.0 {
            let fitted = fitFontSize(
                text: item.block.translatedText, rawStartSize: font.pointSize, minSize: 7.0,
                weight: preservedWeight, maxWidth: aw, maxHeight: ah, kern: item.kern,
                alignment: item.alignment, lineSpacingFactor: 0.02
            )
            font = fitted.font
            spacing = 0.02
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
        block: TranslatedTextBlock,
        imageRect: NSRect?,
        corridor: (minX: CGFloat, maxX: CGFloat)? = nil,
        railLeftX: CGFloat? = nil,
        opticalCenterY: CGFloat? = nil,
        existingLineRects: [NSRect]? = nil,
        cardRect: NSRect, font: NSFont, isExpanded: Bool, isFrosted: Bool,
        isTightlyFitted: Bool, alignment: NSTextAlignment, kern: CGFloat,
        lineSpacingFactor: CGFloat, needsTailTruncation: Bool,
        startColor: NSColor, endColor: NSColor, textColor: NSColor
    ) -> RenderedTranslationBlock {
        let defaultIX = min(isExpanded ? 3.5 : 2.0, cardRect.width * 0.2)
        let leftInset: CGFloat
        if let railLeftX, alignment == .left, railLeftX >= cardRect.minX, railLeftX < cardRect.maxX - 8.0 {
            leftInset = max(1.0, min(cardRect.width * 0.25, railLeftX - cardRect.minX))
        } else {
            leftInset = defaultIX
        }
        let rightInset = min(2.0, cardRect.width * 0.15)
        let iy = min(isExpanded ? 2.0 : 1.0, cardRect.height * 0.2)
        let aw = max(1, cardRect.width - leftInset - rightInset)
        let ah = max(1, cardRect.height - iy * 2)
        let finalCardRect = cardRect
        var verifiedFont = font
        var verifiedTrunc = needsTailTruncation
        let measuredHeight: CGFloat
        if !verifiedTrunc && aw >= 20 && ah >= 14 {
            let check = measureAndCheckFit(
                block.translatedText, font: verifiedFont, maxWidth: aw, maxHeight: ah,
                kern: kern, alignment: alignment, lineSpacingFactor: lineSpacingFactor
            )
            measuredHeight = check.size.height
            verifiedTrunc = !check.fits
        } else {
            measuredHeight = measureText(block.translatedText, font: verifiedFont, maxWidth: aw, kern: kern, alignment: alignment, lineSpacingFactor: lineSpacingFactor).height
        }
        let th = min(ah, max(1, ceil(measuredHeight) + 2))
        let textY: CGFloat
        if let opticalCenterY, measuredHeight <= verifiedFont.pointSize * 1.65 {
            // CoreText draws single-line text from the top of textRect down:
            // glyph visual center sits roughly at (textRect.maxY - ascent * 0.56).
            let ctFont = verifiedFont as CTFont
            let ascent = CTFontGetAscent(ctFont)
            let descent = CTFontGetDescent(ctFont)
            let visualMidFromTop = ascent * 0.55 + descent * 0.08
            let idealMaxY = opticalCenterY + visualMidFromTop
            let idealMinY = idealMaxY - th
            textY = max(finalCardRect.minY + 0.5, min(finalCardRect.maxY - th - 0.5, idealMinY))
        } else {
            textY = finalCardRect.midY - th / 2
        }
        var textRect = NSRect(x: finalCardRect.minX + leftInset, y: textY, width: aw, height: th)

        // Global Invariant A: non-empty translatedText must NEVER silently render 0 visible glyphs in CoreText,
        // without ever expanding `cardRect` beyond its containment/non-overlap bounds.
        if !block.translatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            func visibleGlyphLength(font candidateFont: NSFont, in rect: NSRect) -> Int {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: candidateFont,
                    .foregroundColor: textColor
                ]
                let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: block.translatedText, attributes: attrs))
                let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil)
                return CTFrameGetVisibleStringRange(frame).length
            }
            if visibleGlyphLength(font: verifiedFont, in: textRect) == 0 {
                // Reclaim vertical card padding inside `finalCardRect` first.
                let fullH = max(1, finalCardRect.height)
                textRect = NSRect(x: textRect.minX, y: finalCardRect.minY, width: max(1, textRect.width), height: fullH)
                // If still clipped, shrink font cleanly inside `finalCardRect` until CoreText draws glyphs.
                let floorPt = max(3.5, min(6.0, fullH * 0.72))
                var attempts = 0
                while visibleGlyphLength(font: verifiedFont, in: textRect) == 0 && verifiedFont.pointSize > floorPt && attempts < 10 {
                    let nextSize = max(floorPt, verifiedFont.pointSize * 0.82)
                    let weight: NSFont.Weight = NSFontManager.shared.weight(of: verifiedFont) >= 7 ? .semibold : .regular
                    verifiedFont = NSFont.systemFont(ofSize: nextSize, weight: weight)
                    attempts += 1
                }
                if visibleGlyphLength(font: verifiedFont, in: textRect) == 0 {
                    let wideW = max(1, finalCardRect.width)
                    textRect = NSRect(x: finalCardRect.minX, y: finalCardRect.minY, width: wideW, height: fullH)
                }
                verifiedTrunc = visibleGlyphLength(font: verifiedFont, in: textRect) < (block.translatedText as NSString).length
            }
        }
        let lineAppRects: [NSRect]
        if let existingLineRects {
            lineAppRects = existingLineRects
        } else if let imageRect {
            let sourceLineRects: [CGRect]
            if block.lineCount == 1, let tight = block.tightInkRectNormalized {
                sourceLineRects = [tight]
            } else {
                sourceLineRects = block.lineRects
            }
            lineAppRects = sourceLineRects.map { nr in
                var rx = imageRect.minX + nr.minX * imageRect.width - 2.5
                var rMaxX = imageRect.minX + nr.maxX * imageRect.width + 2.5
                if let corridor, block.lineCount == 1 {
                    rx = max(corridor.minX, rx)
                    rMaxX = min(corridor.maxX, rMaxX)
                }
                return NSRect(
                    x: rx,
                    y: imageRect.minY + (1.0 - nr.maxY) * imageRect.height - 2,
                    width: max(2.0, rMaxX - rx),
                    height: nr.height * imageRect.height + 4
                )
            }
        } else {
            lineAppRects = []
        }
        return RenderedTranslationBlock(
            block: block, cardRect: finalCardRect, textRect: textRect, lineAppRects: lineAppRects, font: verifiedFont,
            isExpanded: isExpanded, isHorizontalGradient: block.gradientIsHorizontal,
            isFrosted: isFrosted, isTightlyFitted: isTightlyFitted,
            alignment: alignment, kern: kern,
            lineSpacingFactor: lineSpacingFactor, needsTailTruncation: verifiedTrunc,
            startColor: startColor, endColor: endColor, textColor: textColor
        )
    }

    private static func estimatedEmHeight(for block: TranslatedTextBlock, baseRect: NSRect, imageRect: NSRect) -> CGFloat {
        let rawH: CGFloat
        if block.lineCount == 1, let tight = block.tightInkRectNormalized {
            rawH = max(8.0, tight.height * imageRect.height)
        } else {
            rawH = singleLineHeight(for: block, baseRect: baseRect, imageRect: imageRect)
        }
        return CGFloat(TextLayoutAnalyzer.normalizedEmHeight(text: block.sourceText, rawHeight: Double(rawH)))
    }

    private static func opticalVerticalCenter(for block: TranslatedTextBlock, rect: NSRect) -> CGFloat {
        guard !PixelColorSampler.containsHan(block.sourceText) else {
            return rect.midY
        }
        let hasDescender = block.sourceText.contains { "gjpqy".contains($0) }
        if hasDescender {
            // In AppKit Y-up coordinates, descenders extend downward; cap/x-height center sits slightly above geometric midY
            return rect.minY + rect.height * 0.56
        }
        return rect.midY
    }

    private static func singleLineHeight(for block: TranslatedTextBlock, baseRect: NSRect, imageRect: NSRect) -> CGFloat {
        if !block.lineRects.isEmpty {
            let heights = block.lineRects.map { $0.height * imageRect.height }.sorted()
            return max(8.0, heights[heights.count / 2])
        }
        return max(8.0, baseRect.height / max(1, CGFloat(block.lineCount)))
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
