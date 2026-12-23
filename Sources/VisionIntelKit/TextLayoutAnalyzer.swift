import CoreFoundationKit
import CoreGraphics
import Foundation

public struct DetectedTextColumn: Sendable, Equatable {
    public let bounds: CGRect
    public let observations: [OCRTextObservation]

    public init(bounds: CGRect, observations: [OCRTextObservation]) {
        self.bounds = bounds
        self.observations = observations
    }
}

public struct DocumentTextLayout: Sendable, Equatable {
    public let columns: [DetectedTextColumn]
    public let blocks: [OCRTextBlock]

    public init(columns: [DetectedTextColumn], blocks: [OCRTextBlock]) {
        self.columns = columns
        self.blocks = blocks
    }

    public var orderedPlainText: String {
        blocks
            .map { $0.sourceText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }
}

/// Deterministic 3-pass document layout analyzer shared by Quick OCR, Translation, and Smart Highlighter:
/// 1. Filters isolated icon-artifact noise and coalesces same-row fragments into physical lines.
/// 2. Partitions columns with 2D XY-Cut and clusters strictly contiguous lines (zero leapfrog overlap).
/// 3. Classifies typographic roles (.heading / .body / .caption).
public enum TextLayoutAnalyzer {
    public static func analyze(observations: [OCRTextObservation]) -> DocumentTextLayout {
        let nonEmpty = observations.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty else {
            return DocumentTextLayout(columns: [], blocks: [])
        }

        // Pass 1: Filter isolated icon noise & coalesce same-row fragments into physical lines.
        let cleaned = filterAndCoalesceRows(nonEmpty)
        guard !cleaned.isEmpty else {
            return DocumentTextLayout(columns: [], blocks: [])
        }
        let cleanedObs = cleaned.map(\.observation)

        let sortedHeights = cleanedObs.map { $0.normalizedRect.height }.sorted()
        let medianLineHeight = max(0.012, sortedHeights[sortedHeights.count / 2])
        let minGutterWidth = max(0.024, min(0.08, medianLineHeight * 1.4))
        let minBandGap = max(0.032, medianLineHeight * 2.2)

        let regions = recursiveXYCut(
            cleanedObs,
            minGutterWidth: minGutterWidth,
            minBandGap: minBandGap,
            depth: 0
        )

        let columns: [DetectedTextColumn] = regions.compactMap { group in
            guard let bounds = boundingBox(of: group) else { return nil }
            let ordered = sortReadingOrder(group)
            return DetectedTextColumn(bounds: bounds, observations: ordered)
        }
        .sorted { a, b in
            if abs(a.bounds.minX - b.bounds.minX) > 0.04 {
                return a.bounds.minX < b.bounds.minX
            }
            return a.bounds.minY < b.bounds.minY
        }

        var rawBlocks: [OCRTextBlock] = []
        for column in columns {
            let colBlocks = clusterWithinColumn(
                column.observations,
                columnMinX: Double(column.bounds.minX),
                columnMaxX: Double(column.bounds.maxX)
            )
            rawBlocks.append(contentsOf: colBlocks)
        }

        // Pass 3: Classify typographic roles using descender-normalized document-wide median em-height.
        let allLineHeights = rawBlocks.flatMap { block -> [Double] in
            let rects = block.lineRects.isEmpty ? [block.normalizedRect] : block.lineRects
            return rects.map { normalizedEmHeight(text: block.sourceText, rawHeight: $0.height) }
        }
        .sorted()
        let globalMedianH = allLineHeights.isEmpty ? medianLineHeight : allLineHeights[allLineHeights.count / 2]
        let classified = rawBlocks.map { block -> OCRTextBlock in
            let lineHeights = (block.lineRects.isEmpty ? [block.normalizedRect] : block.lineRects)
                .map { normalizedEmHeight(text: block.sourceText, rawHeight: $0.height) }
                .sorted()
            let blockH = lineHeights.isEmpty
                ? normalizedEmHeight(text: block.sourceText, rawHeight: block.normalizedRect.height)
                : lineHeights[lineHeights.count / 2]
            let role: OCRTextBlockRole
            if block.lineCount <= 2 && blockH >= globalMedianH * 1.32 {
                role = .heading
            } else if blockH <= globalMedianH * 0.74 {
                role = .caption
            } else {
                role = .body
            }
            return OCRTextBlock(
                id: block.id,
                sourceText: block.sourceText,
                normalizedRect: block.normalizedRect,
                lineCount: block.lineCount,
                sourceObservationCount: block.sourceObservationCount,
                columnNormalizedMinX: block.columnNormalizedMinX,
                columnNormalizedMaxX: block.columnNormalizedMaxX,
                lineRects: block.lineRects,
                role: role
            )
        }
        return DocumentTextLayout(columns: columns, blocks: classified)
    }

    private static func filterAndCoalesceRows(_ items: [OCRTextObservation]) -> [(observation: OCRTextObservation, mergedCount: Int)] {
        let sanitized = items.compactMap { obs -> OCRTextObservation? in
            guard let iconClean = sanitizeLeadingIconArtifact(obs) else { return nil }
            return detachTrailingCountBadge(iconClean)
        }
        let sortedByY = sanitized.sorted {
            if $0.normalizedRect.minY != $1.normalizedRect.minY {
                return $0.normalizedRect.minY < $1.normalizedRect.minY
            }
            return $0.normalizedRect.minX < $1.normalizedRect.minX
        }
        var rows: [[OCRTextObservation]] = []
        for obs in sortedByY {
            if let rowIdx = rows.indices.reversed().first(where: { idx in
                let rep = rows[idx][0].normalizedRect
                let minH = max(0.0001, min(rep.height, obs.normalizedRect.height))
                let overlapY = min(rep.maxY, obs.normalizedRect.maxY) - max(rep.minY, obs.normalizedRect.minY)
                return overlapY >= minH * 0.45
            }) {
                rows[rowIdx].append(obs)
            } else {
                rows.append([obs])
            }
        }

        var result: [(observation: OCRTextObservation, mergedCount: Int)] = []
        result.reserveCapacity(sanitized.count)
        for row in rows {
            let ordered = row.sorted { $0.normalizedRect.minX < $1.normalizedRect.minX }
            let denoised = dropIsolatedRowIconNoise(ordered)
            guard !denoised.isEmpty else { continue }
            let sceneV2 = FeatureFlags.shared.isEnabled(.translationSceneV2)

            var merged: [(observation: OCRTextObservation, mergedCount: Int)] = []
            var startIdx = 0
            if sceneV2, denoised.count >= 2 {
                let firstTrim = denoised[0].text.trimmingCharacters(in: .whitespacesAndNewlines)
                if firstTrim.count == 1,
                   let ch = firstTrim.unicodeScalars.first,
                   "•·●◦▪○◉◎".unicodeScalars.contains(ch),
                   denoised[0].normalizedRect.height >= denoised[1].normalizedRect.height * 1.38 {
                    startIdx = 1
                }
            }
            merged.append((denoised[startIdx], denoised[startIdx].mergedSourceCount))
            for next in denoised.dropFirst(startIdx + 1) {
                let prevEntry = merged[merged.count - 1]
                let prev = prevEntry.observation
                if sceneV2 {
                    let prevTrim = prev.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if prevTrim.count == 1,
                       let ch = prevTrim.unicodeScalars.first,
                       "•·●◦▪○◉◎".unicodeScalars.contains(ch),
                       prev.normalizedRect.height >= next.normalizedRect.height * 1.38 {
                        merged[merged.count - 1] = (next, next.mergedSourceCount)
                        continue
                    }
                }
                let minH = max(0.0001, min(prev.normalizedRect.height, next.normalizedRect.height))
                let gapX = next.normalizedRect.minX - prev.normalizedRect.maxX
                let isSeparateCountBadge = isPureCountBadgeText(next.text)
                    && gapX >= minH * 0.42
                    && isStandaloneUILabel(prev)
                    && !endsWithNumberingPrefix(prev.text)
                if !isSeparateCountBadge && gapX >= -minH * 0.35 && gapX <= max(minH * 1.6, 0.02) {
                    let combinedText = joinRowText(prev.text, next.text)
                    let combinedRect = prev.normalizedRect.union(next.normalizedRect)
                    let combinedTokens = (prev.tokens + next.tokens).sorted { $0.normalizedRect.minX < $1.normalizedRect.minX }
                    let nextCount = next.mergedSourceCount
                    let combinedCount = prevEntry.mergedCount + nextCount
                    let combinedConf = (
                        prev.confidence * Float(prevEntry.mergedCount) + next.confidence * Float(nextCount)
                    ) / Float(combinedCount)
                    var combinedObs = OCRTextObservation(
                        text: combinedText,
                        normalizedRect: combinedRect,
                        tokens: combinedTokens,
                        confidence: combinedConf
                    )
                    combinedObs.mergedSourceCount = combinedCount
                    merged[merged.count - 1] = (combinedObs, combinedCount)
                } else {
                    merged.append((next, next.mergedSourceCount))
                }
            }
            result.append(contentsOf: merged)
        }
        return result
    }

    private static let symbolArtifactScalars = Set("&§©®™◊◆◇□■▪▫".unicodeScalars)
    private static let iconGlyphScalars = symbolArtifactScalars.union("★☆●○◉◎".unicodeScalars)
    private static let fileSuffixes = [".swift", ".md", ".json", ".ts", ".js", ".py", ".sh", ".h", ".m", ".txt", ".yml", ".yaml", ".xml", ".html", ".css"]

    private static func isIconGlyphScalar(_ ch: Unicode.Scalar) -> Bool {
        if iconGlyphScalars.contains(ch) {
            return true
        }
        switch ch.value {
        case 0x2190...0x21FF, 0x2460...0x24FF, 0x25A0...0x25FF, 0x2600...0x27BF:
            return true
        default:
            return false
        }
    }

    private static func sanitizeLeadingIconArtifact(_ obs: OCRTextObservation) -> OCRTextObservation? {
        let trimmed = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("• ") || trimmed.hasPrefix("· ") || trimmed.hasPrefix("- ") {
            let rest = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            let parts = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            if parts.count == 2, parts[0].count == 1, let ch = parts[0].unicodeScalars.first {
                let isLowConfSingleLetter = obs.confidence < 0.55 && CharacterSet.letters.contains(ch) && !["I", "A"].contains(String(parts[0]))
                if isIconGlyphScalar(ch) || isLowConfSingleLetter {
                    let bullet = String(trimmed.prefix(1))
                    let artifactText = String(parts[0])
                    var removedArtifact = false
                    let filteredTokens = obs.tokens.filter { token in
                        if !removedArtifact && token.text == artifactText {
                            removedArtifact = true
                            return false
                        }
                        return true
                    }
                    return OCRTextObservation(
                        text: "\(bullet) \(parts[1])",
                        normalizedRect: obs.normalizedRect,
                        tokens: filteredTokens,
                        confidence: obs.confidence
                    )
                }
            }
        }

        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        if parts.count == 2, parts[0].count == 1, let ch = parts[0].unicodeScalars.first {
            let rest = String(parts[1]).trimmingCharacters(in: .whitespaces)
            let hasAlphabeticRest = rest.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) })
            guard hasAlphabeticRest else { return obs }

            let restHasHan = PixelColorSampler.containsHan(rest)
            let restStartsUpperASCII = rest.unicodeScalars.first.map { ("A"..."Z").contains($0) } ?? false
            let iconLookalikeHan = "口日曰目田四自白回凸凹品国图册书页门户".unicodeScalars.contains(ch)
            let isHallucinatedHanIcon = PixelColorSampler.isHanScalar(ch)
                && !restHasHan
                && (obs.confidence <= 0.65 || (obs.confidence <= 0.80 && iconLookalikeHan && restStartsUpperASCII))
            let isLowConfSingleLetterIcon = obs.confidence <= 0.55
                && (("A"..."Z").contains(ch) || ("a"..."z").contains(ch))
                && !["I", "A", "a"].contains(String(parts[0]))
                && restStartsUpperASCII

            if isIconGlyphScalar(ch) || isHallucinatedHanIcon || isLowConfSingleLetterIcon {
                let artifactText = String(parts[0])
                var removedArtifact = false
                let filteredTokens = obs.tokens.filter { token in
                    if !removedArtifact && token.text == artifactText {
                        removedArtifact = true
                        return false
                    }
                    return true
                }
                let updatedRect = clampedRect(for: filteredTokens, within: obs.normalizedRect)
                return OCRTextObservation(
                    text: rest,
                    normalizedRect: updatedRect,
                    tokens: filteredTokens,
                    confidence: obs.confidence
                )
            }
        }
        return obs
    }

    private static func detachTrailingCountBadge(_ obs: OCRTextObservation) -> OCRTextObservation {
        let trimmed = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { "。.!?！？;；:：".unicodeScalars.contains($0) }) else {
            return obs
        }

        var digitStart = trimmed.endIndex
        var digitCount = 0
        while digitStart > trimmed.startIndex {
            let prev = trimmed.index(before: digitStart)
            let ch = trimmed[prev]
            guard ch.isASCII, ch.isNumber else { break }
            digitStart = prev
            digitCount += 1
        }
        guard (1...3).contains(digitCount), digitStart > trimmed.startIndex else {
            return obs
        }
        let badgeDigits = String(trimmed[digitStart...])
        let beforeDigits = trimmed[..<digitStart]
        let isGluedLowercase = beforeDigits.last.map { $0.isASCII && ("a"..."z").contains($0) } ?? false
        let labelPart = String(beforeDigits).trimmingCharacters(in: .whitespaces)
        guard !labelPart.isEmpty else { return obs }

        let labelHasDigits = labelPart.unicodeScalars.contains(where: { ("0"..."9").contains($0) })
        guard !labelHasDigits else { return obs }

        let labelCandidateObs = OCRTextObservation(text: labelPart, normalizedRect: obs.normalizedRect, confidence: obs.confidence)
        let isShortCJKLabel = PixelColorSampler.containsHan(labelPart) && labelPart.count <= 16
        guard isShortCJKLabel || isStandaloneUILabel(labelCandidateObs) else {
            return obs
        }
        guard !endsWithNumberingPrefix(labelPart) else {
            return obs
        }

        let wideTokenGap: Bool
        if obs.tokens.count >= 2,
           let lastTok = obs.tokens.last,
           lastTok.text == badgeDigits {
            let prevTok = obs.tokens[obs.tokens.count - 2]
            let gap = lastTok.normalizedRect.minX - prevTok.normalizedRect.maxX
            wideTokenGap = gap >= obs.normalizedRect.height * 0.45
        } else {
            wideTokenGap = false
        }

        let hasSpaceBeforeDigits = beforeDigits.last?.isWhitespace ?? false
        let lastWordLower = labelPart.split(whereSeparator: \.isWhitespace).last.map { String($0).lowercased() } ?? ""
        let isGluedLongWord = isGluedLowercase && lastWordLower.count >= 4
        let isSidebarCountLabel = hasSpaceBeforeDigits && isLikelyCountBadgeLabel(labelPart, lastWordLower: lastWordLower)
        let shouldDetach = isGluedLongWord || (isGluedLowercase && obs.confidence <= 0.65) || wideTokenGap || isSidebarCountLabel
        guard shouldDetach else { return obs }

        var remainingTokens = obs.tokens
        if remainingTokens.last?.text == badgeDigits {
            remainingTokens.removeLast()
        }
        let updatedRect = clampedRect(for: remainingTokens, within: obs.normalizedRect)
        return OCRTextObservation(
            text: labelPart,
            normalizedRect: updatedRect,
            tokens: remainingTokens,
            confidence: obs.confidence
        )
    }

    private static let numberingPrefixWords: Set<String> = [
        "step", "part", "phase", "stage", "chapter", "section", "level", "version",
        "line", "item", "page", "slide", "tab", "row", "col", "column", "day",
        "week", "month", "year", "top", "no", "no.", "option", "method", "plan",
        "tier", "grade", "group", "team", "room", "track", "port", "channel",
        "node", "disk", "core", "screen", "display", "window", "space", "desktop",
        "macos", "ios", "ipados", "watchos", "visionos", "swift", "xcode", "gpt",
        "claude", "gemini", "llama", "python", "http", "tls", "usb", "hdmi",
        "terminal", "gate", "wave", "pass", "batch", "round", "trial", "case"
    ]

    private static func endsWithNumberingPrefix(_ label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let lastScalar = trimmed.unicodeScalars.last,
           "第图图表页行章节".unicodeScalars.contains(lastScalar) {
            return true
        }
        for cjkPrefix in ["步骤", "阶段", "版本", "通道", "窗口"] {
            if trimmed.hasSuffix(cjkPrefix) {
                return true
            }
        }
        guard let lastWord = trimmed.split(whereSeparator: \.isWhitespace).last else {
            return false
        }
        let lower = lastWord.lowercased()
        if numberingPrefixWords.contains(lower) {
            return true
        }
        if lastWord.count <= 2 {
            return true
        }
        return false
    }

    private static func isPureCountBadgeText(_ text: String) -> Bool {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasSuffix("+") {
            trimmed.removeLast()
        }
        guard (1...3).contains(trimmed.count) else { return false }
        return trimmed.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isLikelyCountBadgeLabel(_ label: String, lastWordLower: String) -> Bool {
        guard !lastWordLower.isEmpty else { return false }
        if PixelColorSampler.containsHan(label) {
            return label.count <= 8
        }
        let singularCategoryNouns: Set<String> = [
            "inbox", "trash", "spam", "draft", "unread", "starred", "flagged",
            "archive", "history", "activity", "pending", "active", "queued",
            "running", "failed", "open", "closed", "all", "today", "upcoming",
            "watchlist", "backlog", "roadmap", "changelog"
        ]
        if singularCategoryNouns.contains(lastWordLower) {
            return true
        }
        // Plural UI category labels (Subagents, Side Issues, Background Tasks, Artifacts, Notifications, Messages...)
        if lastWordLower.count >= 4 && lastWordLower.hasSuffix("s") && !lastWordLower.hasSuffix("ss") {
            return true
        }
        return false
    }

    public static func normalizedEmHeight(text: String, rawHeight: Double) -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, rawHeight > 0 else { return rawHeight }
        if PixelColorSampler.containsHan(trimmed) {
            return rawHeight / 0.90
        }
        var hasAscender = false
        var hasDescender = false
        for ch in trimmed {
            if ch.isASCII {
                if ("A"..."Z").contains(ch) || ("0"..."9").contains(ch) || "bdfhklt".contains(ch) {
                    hasAscender = true
                }
                if "gjpqy".contains(ch) {
                    hasDescender = true
                }
            }
        }
        let spanFactor: Double
        switch (hasAscender, hasDescender) {
        case (true, true): spanFactor = 0.94
        case (true, false): spanFactor = 0.74
        case (false, true): spanFactor = 0.72
        case (false, false): spanFactor = 0.56
        }
        return rawHeight / spanFactor
    }

    private static func dropIsolatedRowIconNoise(_ row: [OCRTextObservation]) -> [OCRTextObservation] {
        guard row.count > 1 else {
            if let only = row.first, isIsolatedLowConfidenceGlyph(only) {
                return []
            }
            return row
        }
        return row.enumerated().compactMap { idx, obs in
            let trimmed = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count == 1, let scalar = trimmed.unicodeScalars.first else {
                return obs
            }
            let isCJK = PixelColorSampler.isHanScalar(scalar)
            let isListBullet = "•·●◦▪-*".unicodeScalars.contains(scalar)
            let isDigit = CharacterSet.decimalDigits.contains(scalar)
            if isCJK || isListBullet || isDigit {
                return obs
            }
            if obs.confidence < 0.55 {
                return nil
            }
            if idx + 1 < row.count {
                let next = row[idx + 1]
                let gap = next.normalizedRect.minX - obs.normalizedRect.maxX
                let aspect = obs.normalizedRect.width / max(obs.normalizedRect.height, 0.0001)
                let nextTrimmed = next.text.trimmingCharacters(in: .whitespaces)
                let isSymbolArtifact = symbolArtifactScalars.contains(scalar)
                if isSymbolArtifact && gap >= -obs.normalizedRect.height * 0.2 && gap <= obs.normalizedRect.height * 1.4 {
                    return nil
                }
                let hasFileSuffix = fileSuffixes.contains(where: { nextTrimmed.lowercased().contains($0) })
                if obs.confidence < 0.72 && aspect <= 1.35 && gap >= -obs.normalizedRect.height * 0.2 && gap <= obs.normalizedRect.height * 1.4 && hasFileSuffix {
                    return nil
                }
            }
            return obs
        }
    }

    private static func isIsolatedLowConfidenceGlyph(_ obs: OCRTextObservation) -> Bool {
        let trimmed = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 1, let scalar = trimmed.unicodeScalars.first else { return false }
        if PixelColorSampler.isHanScalar(scalar) || CharacterSet.decimalDigits.contains(scalar) {
            return false
        }
        return obs.confidence < 0.55
    }

    private static func joinRowText(_ left: String, _ right: String) -> String {
        let l = left.trimmingCharacters(in: .whitespaces)
        let r = right.trimmingCharacters(in: .whitespaces)
        guard !l.isEmpty else { return r }
        guard !r.isEmpty else { return l }
        let lastHan = l.unicodeScalars.last.map(PixelColorSampler.isHanScalar) ?? false
        let firstHan = r.unicodeScalars.first.map(PixelColorSampler.isHanScalar) ?? false
        return (lastHan && firstHan) ? (l + r) : (l + " " + r)
    }

    public static func clusterParagraphBlocks(from observations: [OCRTextObservation]) -> [OCRTextBlock] {
        analyze(observations: observations).blocks
    }

    private static func recursiveXYCut(
        _ items: [OCRTextObservation],
        minGutterWidth: Double,
        minBandGap: Double,
        depth: Int
    ) -> [[OCRTextObservation]] {
        guard items.count > 1, depth < 4 else { return [items] }

        if let xSlices = splitByVerticalGutters(items, minGutterWidth: minGutterWidth) {
            return xSlices.flatMap {
                recursiveXYCut(
                    $0,
                    minGutterWidth: minGutterWidth,
                    minBandGap: minBandGap,
                    depth: depth + 1
                )
            }
        }
        // Only split horizontally if a horizontal band itself can be further split into columns
        if let ySlices = splitByHorizontalBands(items, minVerticalGap: minBandGap),
           ySlices.contains(where: { splitByVerticalGutters($0, minGutterWidth: minGutterWidth) != nil }) {
            return ySlices.flatMap {
                recursiveXYCut(
                    $0,
                    minGutterWidth: minGutterWidth,
                    minBandGap: minBandGap,
                    depth: depth + 1
                )
            }
        }
        return [items]
    }

    private static func splitByVerticalGutters(
        _ items: [OCRTextObservation],
        minGutterWidth: Double
    ) -> [[OCRTextObservation]]? {
        guard let overall = boundingBox(of: items), overall.width > minGutterWidth * 2 else { return nil }
        let bins = 200
        var occupied = [Bool](repeating: false, count: bins)
        let originX = Double(overall.minX)
        let spanX = max(1e-5, Double(overall.width))

        for item in items {
            let startBin = max(0, min(bins - 1, Int(floor((Double(item.normalizedRect.minX) - originX) / spanX * Double(bins)))))
            let endBin = max(startBin, min(bins - 1, Int(ceil((Double(item.normalizedRect.maxX) - originX) / spanX * Double(bins))) - 1))
            for b in startBin...endBin {
                occupied[b] = true
            }
        }

        let binWidth = spanX / Double(bins)
        let minEmptyBins = max(2, Int(ceil(minGutterWidth / binWidth)))
        var splitXs: [Double] = []
        var emptyRunStart: Int?

        for b in 0..<bins {
            if !occupied[b] {
                if emptyRunStart == nil { emptyRunStart = b }
            } else if let start = emptyRunStart {
                if b - start >= minEmptyBins && start > 0 {
                    let midBin = Double(start + b) * 0.5
                    splitXs.append(originX + midBin * binWidth)
                }
                emptyRunStart = nil
            }
        }
        guard !splitXs.isEmpty else { return nil }

        var buckets = [[OCRTextObservation]](repeating: [], count: splitXs.count + 1)
        for item in items {
            let mx = Double(item.normalizedRect.midX)
            let bucketIdx = splitXs.firstIndex(where: { mx < $0 }) ?? splitXs.count
            buckets[bucketIdx].append(item)
        }
        let nonEmpty = buckets.filter { !$0.isEmpty }
        return nonEmpty.count >= 2 ? nonEmpty : nil
    }

    private static func splitByHorizontalBands(
        _ items: [OCRTextObservation],
        minVerticalGap: Double
    ) -> [[OCRTextObservation]]? {
        let sortedByY = items.sorted { $0.normalizedRect.minY < $1.normalizedRect.minY }
        var bands: [[OCRTextObservation]] = []
        var currentBand: [OCRTextObservation] = [sortedByY[0]]
        var currentMaxY = Double(sortedByY[0].normalizedRect.maxY)

        for item in sortedByY.dropFirst() {
            if Double(item.normalizedRect.minY) - currentMaxY >= minVerticalGap {
                bands.append(currentBand)
                currentBand = [item]
                currentMaxY = Double(item.normalizedRect.maxY)
            } else {
                currentBand.append(item)
                currentMaxY = max(currentMaxY, Double(item.normalizedRect.maxY))
            }
        }
        bands.append(currentBand)
        return bands.count >= 2 ? bands : nil
    }

    private static func sortReadingOrder(_ items: [OCRTextObservation]) -> [OCRTextObservation] {
        let byY = items.sorted { a, b in
            if a.normalizedRect.minY != b.normalizedRect.minY { return a.normalizedRect.minY < b.normalizedRect.minY }
            if a.normalizedRect.minX != b.normalizedRect.minX { return a.normalizedRect.minX < b.normalizedRect.minX }
            if a.normalizedRect.height != b.normalizedRect.height { return a.normalizedRect.height < b.normalizedRect.height }
            return a.normalizedRect.width != b.normalizedRect.width ? (a.normalizedRect.width < b.normalizedRect.width) : (a.text < b.text)
        }
        guard !byY.isEmpty else { return [] }
        var sorted: [OCRTextObservation] = []
        sorted.reserveCapacity(byY.count)
        var row: [OCRTextObservation] = [byY[0]]
        var anchorMinY = byY[0].normalizedRect.minY
        var anchorH = byY[0].normalizedRect.height
        for obs in byY.dropFirst() {
            if obs.normalizedRect.minY - anchorMinY <= min(obs.normalizedRect.height, anchorH) * 0.5 {
                row.append(obs)
            } else {
                sorted.append(contentsOf: row.sorted { $0.normalizedRect.minX < $1.normalizedRect.minX })
                row = [obs]
                anchorMinY = obs.normalizedRect.minY
                anchorH = obs.normalizedRect.height
            }
        }
        sorted.append(contentsOf: row.sorted { $0.normalizedRect.minX < $1.normalizedRect.minX })
        return sorted
    }

    private static func clusterWithinColumn(
        _ sorted: [OCRTextObservation],
        columnMinX: Double,
        columnMaxX: Double
    ) -> [OCRTextBlock] {
        // Compute intrinsic inter-line vertical gap within this column so 1.2x compact UI
        // and 1.65x prose line-heights both merge cleanly into coherent paragraphs.
        var candidateGaps: [Double] = []
        for idx in 1..<sorted.count {
            let prev = sorted[idx - 1].normalizedRect
            let cur = sorted[idx].normalizedRect
            let minH = max(0.0001, min(prev.height, cur.height))
            let maxH = max(prev.height, cur.height)
            guard maxH / minH <= 1.22 else { continue }
            let horizOverlap = min(cur.maxX, prev.maxX) > max(cur.minX, prev.minX)
            let vGap = cur.minY - prev.maxY
            if horizOverlap && vGap > 0 && vGap <= maxH * 2.1 {
                candidateGaps.append(vGap)
            }
        }
        let sortedGaps = candidateGaps.sorted()
        let medianGap: Double? = sortedGaps.isEmpty ? nil : sortedGaps[sortedGaps.count / 2]

        let columnWidth = max(0.0, columnMaxX - columnMinX)
        // Strictly contiguous clustering: only test against the immediately preceding group (zero leapfrog merging).
        var groups: [(items: [OCRTextObservation], rect: CGRect)] = []
        for obs in sorted {
            if !groups.isEmpty {
                let lastIdx = groups.count - 1
                if shouldMerge(
                    obs,
                    into: groups[lastIdx].items,
                    groupRect: groups[lastIdx].rect,
                    columnWidth: columnWidth,
                    medianInterLineGap: medianGap
                ) {
                    groups[lastIdx].items.append(obs)
                    groups[lastIdx].rect = groups[lastIdx].rect.union(obs.normalizedRect)
                    continue
                }
            }
            groups.append(([obs], obs.normalizedRect))
        }

        // Enforce strict non-overlap invariant across consecutive blocks in the same column.
        for idx in 1..<groups.count {
            let prev = groups[idx - 1].rect
            let cur = groups[idx].rect
            if prev.intersects(cur) && cur.minY < prev.maxY {
                let splitY = (prev.maxY + cur.minY) * 0.5
                if splitY > prev.minY && cur.maxY > splitY {
                    groups[idx - 1].rect.size.height = splitY - prev.minY
                    let newCurH = cur.maxY - splitY
                    groups[idx].rect.origin.y = splitY
                    groups[idx].rect.size.height = newCurH
                }
            }
        }

        return groups.map {
            let totalObs = $0.items.reduce(0) { acc, item in
                acc + item.mergedSourceCount
            }
            return OCRTextBlock(
                sourceText: OCRTextFormatter.mergeNewlines($0.items.map(\.text).joined(separator: "\n")),
                normalizedRect: $0.rect,
                lineCount: $0.items.count,
                sourceObservationCount: totalObs,
                columnNormalizedMinX: columnMinX,
                columnNormalizedMaxX: columnMaxX,
                lineRects: $0.items.map(\.normalizedRect)
            )
        }
    }

    private static func shouldMerge(
        _ c: OCRTextObservation,
        into group: [OCRTextObservation],
        groupRect: CGRect,
        columnWidth: Double,
        medianInterLineGap: Double?
    ) -> Bool {
        guard let prev = group.last else { return false }
        let cr = c.normalizedRect
        let pr = prev.normalizedRect
        if OCRTextFormatter.isListItemStart(c.text.trimmingCharacters(in: .whitespaces)) {
            return false
        }
        let minH = max(0.0001, min(cr.height, pr.height))
        let maxH = max(cr.height, pr.height)
        guard maxH / minH <= 1.22 else { return false }

        if min(cr.maxY, pr.maxY) - max(cr.minY, pr.minY) > minH * 0.5 {
            let gap = cr.minX - pr.maxX
            let isSeparateCountBadge = isPureCountBadgeText(c.text)
                && gap >= minH * 0.42
                && isStandaloneUILabel(prev)
                && !endsWithNumberingPrefix(prev.text)
            if isSeparateCountBadge {
                return false
            }
            return gap >= -minH * 0.5 && gap <= maxH * 1.25
        }
        if cr.minX - groupRect.maxX > maxH * 1.25 || groupRect.minX - cr.maxX > maxH * 1.25 {
            return false
        }

        let prevTrimmed = prev.text.trimmingCharacters(in: .whitespaces)
        let cTrimmed = c.text.trimmingCharacters(in: .whitespaces)
        let prevEndsWithSentenceTerminal = prevTrimmed.unicodeScalars.last.map {
            "。.!?！？".unicodeScalars.contains($0)
        } ?? false
        let cEndsWithSentenceTerminal = cTrimmed.unicodeScalars.last.map {
            "。.!?！？".unicodeScalars.contains($0)
        } ?? false
        let prevIsWrappingProse = (pr.width / max(columnWidth, 0.001) >= 0.65)
            && (pr.width / max(pr.height, 0.001) >= 14.0 || prevTrimmed.count >= 24)
            && !prevEndsWithSentenceTerminal
            && !isStandaloneUIBadge(prev)
            && !isStandaloneUILabel(prev)
        let cHasModifierGlyph = c.text.unicodeScalars.contains {
            "⌘⌥⌃⇧⎋⏎⌫⇥".unicodeScalars.contains($0)
        }
        let blockByBadgeC = isStandaloneUIBadge(c) && (cHasModifierGlyph || !prevIsWrappingProse)

        if isAtomicSymbolOrDivider(prev.text)
            || isAtomicSymbolOrDivider(c.text)
            || blockByBadgeC
            || (group.count == 1 && isStandaloneUIBadge(prev)) {
            return false
        }
        if isStandaloneUILabel(prev) && isStandaloneUILabel(c) {
            return false
        }

        let firstTrimmed = group[0].text.trimmingCharacters(in: .whitespaces)
        let isHangingIndent = cr.minX >= groupRect.minX - maxH * 0.35
            && cr.minX <= groupRect.minX + maxH * 2.8
        let alignedX = isHangingIndent
            || abs(cr.minX - pr.minX) <= maxH * 0.9
            || abs(cr.midX - pr.midX) <= maxH * 0.9
            || abs(cr.maxX - pr.maxX) <= maxH * 0.9
        guard alignedX else { return false }

        let vGap = cr.minY - pr.maxY
        if FeatureFlags.shared.isEnabled(.translationSceneV2) {
            let prevWords = prevTrimmed.split(whereSeparator: \.isWhitespace).count
            let prevEndsWithCont = prevTrimmed.unicodeScalars.last.map { ",;:-—(".unicodeScalars.contains($0) } ?? false
            let prevAspect = pr.width / max(pr.height, 0.001)
            let prevIsShortRow = prevWords <= 4 && prevTrimmed.count <= 28 && prevAspect < 12.5 && !prevEndsWithCont
            if vGap > maxH * 1.15 && !prevIsWrappingProse && prevIsShortRow {
                return false
            }
            let cWords = cTrimmed.split(whereSeparator: \.isWhitespace).count
            let prevStartsUpperOrDigit = prevTrimmed.unicodeScalars.first.map { ("A"..."Z").contains($0) || ("0"..."9").contains($0) } ?? false
            let cStartsUpperOrDigit = cTrimmed.unicodeScalars.first.map { ("A"..."Z").contains($0) || ("0"..."9").contains($0) } ?? false
            let cAspect = cr.width / max(cr.height, 0.001)
            let isSentenceCaseUIRowPair = prevIsShortRow
                && cWords <= 4 && cTrimmed.count <= 28 && cAspect < 12.5
                && prevStartsUpperOrDigit && cStartsUpperOrDigit
                && !prevEndsWithSentenceTerminal && !cEndsWithSentenceTerminal
            if isSentenceCaseUIRowPair && vGap >= maxH * 0.95 {
                return false
            }
        }
        let isOrphanTail = (pr.width / max(columnWidth, 0.001) >= 0.55 || group.count >= 2 || (cEndsWithSentenceTerminal && !prevEndsWithSentenceTerminal && cr.width < pr.width * 0.68))
            && cr.width < pr.width * 0.68
            && cr.width < groupRect.width * 0.68
        if isOrphanTail && vGap >= -minH * 0.48 && vGap <= max(maxH * 1.42, (medianInterLineGap ?? maxH) * 1.45) {
            return min(cr.maxX, groupRect.maxX) > max(cr.minX, groupRect.minX)
        }

        if group.count == 1
            && pr.width < cr.width * 0.62
            && abs(cr.minX - pr.minX) > maxH * 1.1
            && !OCRTextFormatter.isListItemStart(firstTrimmed) {
            return false
        }
        if prevEndsWithSentenceTerminal,
           pr.width < groupRect.width * 0.68 {
            return false
        }

        let maxAllowedVGap = max(maxH * 1.32, (medianInterLineGap ?? maxH) * 1.38)
        return vGap >= -minH * 0.48
            && vGap <= maxAllowedVGap
            && min(cr.maxX, groupRect.maxX) > max(cr.minX, groupRect.minX)
    }

    private static func isAtomicSymbolOrDivider(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return !trimmed.unicodeScalars.contains {
            CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
        }
    }

    private static func isStandaloneUIBadge(_ obs: OCRTextObservation) -> Bool {
        let trimmed = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 14 else { return false }
        if trimmed.unicodeScalars.contains(where: { "⌘⌥⌃⇧⎋⏎⌫⇥".unicodeScalars.contains($0) }) {
            return true
        }
        let scalars = trimmed.unicodeScalars
        let hasWhitespace = scalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) })
        if !hasWhitespace {
            let hasDigit = scalars.contains(where: { ("0"..."9").contains($0) })
            if hasDigit {
                let isVersionPrefix = scalars.first.map { $0 == "v" || $0 == "V" } ?? false
                let body = isVersionPrefix ? scalars.dropFirst() : scalars[...]
                var trailingLetters = 0
                var sawNonLeadingLetter = false
                var allBadgeChars = !body.isEmpty
                for s in body {
                    if ("0"..."9").contains(s) || ".+-/%".unicodeScalars.contains(s) {
                        if sawNonLeadingLetter {
                            allBadgeChars = false
                            break
                        }
                    } else if ("a"..."z").contains(s) || ("A"..."Z").contains(s) {
                        sawNonLeadingLetter = true
                        trailingLetters += 1
                        if trailingLetters > 2 {
                            allBadgeChars = false
                            break
                        }
                    } else {
                        allBadgeChars = false
                        break
                    }
                }
                if allBadgeChars {
                    return true
                }
            }
        }
        let badgeScalars = scalars.last == Unicode.Scalar(0x0021) ? scalars.dropLast() : scalars[...]
        if badgeScalars.count >= 2 && trimmed.count <= 8 {
            var hasUpper = false
            var allUpperOrDigit = true
            for s in badgeScalars {
                if ("A"..."Z").contains(s) {
                    hasUpper = true
                } else if !("0"..."9").contains(s) {
                    allUpperOrDigit = false
                    break
                }
            }
            if hasUpper && allUpperOrDigit {
                return true
            }
        }
        return false
    }

    private static func isStandaloneUILabel(_ obs: OCRTextObservation) -> Bool {
        let trimmed = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let last = trimmed.unicodeScalars.last,
           ",，、;；:-—(（[".unicodeScalars.contains(last) {
            return false
        }
        if let first = trimmed.unicodeScalars.first,
           ".,)）".unicodeScalars.contains(first) {
            return false
        }
        let endsWithEllipsis = trimmed.hasSuffix("...") || trimmed.hasSuffix("…")
        if !endsWithEllipsis,
           let last = trimmed.unicodeScalars.last,
           "。.!?！？".unicodeScalars.contains(last) {
            return false
        }
        guard obs.normalizedRect.width / max(obs.normalizedRect.height, 0.001) <= 40.0 else {
            return false
        }

        if PixelColorSampler.containsHan(trimmed) {
            if let first = trimmed.unicodeScalars.first, ("a"..."z").contains(first) {
                return false
            }
            var effectiveLength = 0
            for scalar in trimmed.unicodeScalars {
                effectiveLength += PixelColorSampler.isHanScalar(scalar) ? 2 : 1
            }
            return effectiveLength <= 36
        }

        let hasAsciiLetter = trimmed.unicodeScalars.contains {
            ("A"..."Z").contains($0) || ("a"..."z").contains($0)
        }
        guard hasAsciiLetter else { return false }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard (1...6).contains(words.count) else { return false }

        @inline(__always)
        func startsWithUpperOrDigitOrBrandCamel(_ word: Substring) -> Bool {
            guard let scalar = word.unicodeScalars.first else { return false }
            if ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar) {
                return true
            }
            if ("a"..."z").contains(scalar) {
                return word.unicodeScalars.dropFirst().contains { ("A"..."Z").contains($0) }
            }
            return false
        }

        guard let firstWord = words.first, let lastWord = words.last,
              startsWithUpperOrDigitOrBrandCamel(firstWord),
              startsWithUpperOrDigitOrBrandCamel(lastWord) else {
            return false
        }
        for word in words where word.count >= 4 {
            if !startsWithUpperOrDigitOrBrandCamel(word) {
                return false
            }
        }
        return true
    }

    private static func clampedRect(for tokens: [OCRTextToken], within fallbackRect: CGRect) -> CGRect {
        guard !tokens.isEmpty, let tokenUnion = boundingBox(of: tokens.map {
            OCRTextObservation(text: $0.text, normalizedRect: $0.normalizedRect)
        }) else { return fallbackRect }
        let clampedMinX = max(fallbackRect.minX, min(fallbackRect.maxX - 0.002, tokenUnion.minX))
        let clampedMaxX = max(clampedMinX + 0.002, min(fallbackRect.maxX, tokenUnion.maxX))
        let clampedMinY = max(fallbackRect.minY, min(fallbackRect.maxY - 0.002, tokenUnion.minY))
        let clampedMaxY = max(clampedMinY + 0.002, min(fallbackRect.maxY, tokenUnion.maxY))
        return CGRect(
            x: clampedMinX,
            y: clampedMinY,
            width: clampedMaxX - clampedMinX,
            height: clampedMaxY - clampedMinY
        )
    }

    private static func boundingBox(of items: [OCRTextObservation]) -> CGRect? {
        guard let first = items.first else { return nil }
        return items.dropFirst().reduce(first.normalizedRect) { $0.union($1.normalizedRect) }
    }
}
