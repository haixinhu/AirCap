import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
import os
import Vision

public enum DocumentOCREngine {
    private static let isWarmedLock = OSAllocatedUnfairLock(initialState: false)
    private static let prewarmStartedLock = OSAllocatedUnfairLock(initialState: false)

    public static var isWarmed: Bool {
        isWarmedLock.withLock { $0 }
    }

    public static func prewarmInBackground() {
        let shouldStart = prewarmStartedLock.withLock { started -> Bool in
            if started { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        Task.detached(priority: .utility) {
            await prewarmAndWait()
        }
    }

    public static func prewarmAndWait() async {
        guard !isWarmed else { return }
        if #available(macOS 26.0, *) {
            guard let warmupImage = makeWarmupImage() else { return }
            var req = RecognizeDocumentsRequest()
            req.textRecognitionOptions.recognitionLanguages = [
                Locale.Language(identifier: "zh-Hans"),
                Locale.Language(identifier: "en-US")
            ]
            req.textRecognitionOptions.automaticallyDetectLanguage = true
            req.barcodeDetectionOptions.enabled = false
            _ = try? await req.perform(on: warmupImage)
            isWarmedLock.withLock { $0 = true }
        }
    }

    /// Runs macOS 26/27 structured document OCR (`RecognizeDocumentsRequest`) in parallel with
    /// an independent `(zh-Hans, en-US)` text prior and pure-geometry `DetectTextRectanglesRequest`
    /// to strip non-text UI icons via zero-blacklist OOD consensus before layout & translation.
    public static func recognizeDocumentLayout(
        image: CGImage,
        timeoutSeconds: Double = 25.0
    ) async throws -> (observations: [OCRTextObservation], layout: DocumentTextLayout)? {
        guard #available(macOS 26.0, *) else { return nil }
        let docTimeout = isWarmed ? min(timeoutSeconds, 6.0) : min(timeoutSeconds, 3.5)

        var mutableDocReq = RecognizeDocumentsRequest()
        mutableDocReq.textRecognitionOptions.recognitionLanguages = [
            Locale.Language(identifier: "zh-Hans"),
            Locale.Language(identifier: "en-US")
        ]
        mutableDocReq.textRecognitionOptions.automaticallyDetectLanguage = true
        mutableDocReq.barcodeDetectionOptions.enabled = false
        let docReq = mutableDocReq

        var mutableZhReq = RecognizeTextRequest()
        mutableZhReq.recognitionLevel = .accurate
        mutableZhReq.recognitionLanguages = [
            Locale.Language(identifier: "zh-Hans"),
            Locale.Language(identifier: "en-US")
        ]
        mutableZhReq.automaticallyDetectsLanguage = false
        if let ane = mutableZhReq.supportedComputeStageDevices[.main]?.first(where: {
            if case .neuralEngine = $0 { return true }
            return false
        }) {
            mutableZhReq.setComputeDevice(ane, for: .main)
        }
        let zhReq = mutableZhReq

        var mutableGeomReq = DetectTextRectanglesRequest()
        mutableGeomReq.reportCharacterBoxes = true
        let geomReq = mutableGeomReq

        let docs: [DocumentObservation]
        let zhObs: [RecognizedTextObservation]
        let geomBoxes: [CGRect]
        do {
            async let docsTask: [DocumentObservation] = withHardTimeout(
                .seconds(docTimeout),
                timeoutError: DocumentOCRError.timedOut
            ) {
                try await docReq.perform(on: image)
            }
            async let zhTask: [RecognizedTextObservation] = (try? await zhReq.perform(on: image)) ?? []
            async let geomTask: [CGRect] = ((try? await geomReq.perform(on: image)) ?? []).map { obs in
                let r = obs.boundingBox.cgRect
                return CGRect(
                    x: max(0, min(1, r.minX)),
                    y: max(0, min(1, 1.0 - r.maxY)),
                    width: max(0.001, min(1, r.width)),
                    height: max(0.001, min(1, r.height))
                )
            }
            let (d, z, g) = try await (docsTask, zhTask, geomTask)
            docs = d
            zhObs = z
            geomBoxes = g
            isWarmedLock.withLock { $0 = true }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }

        try Task.checkCancellation()
        guard let root = docs.first?.document, !root.paragraphs.isEmpty else {
            return nil
        }

        let zhLines: [(text: String, rect: CGRect)] = zhObs.compactMap { item in
            guard let cand = item.topCandidates(1).first else { return nil }
            let trimmed = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return (trimmed, toTopDownRect(item.boundingBox.cgRect))
        }

        let listBulletItems: [(marker: String, itemText: String, rect: CGRect)] = root.lists.flatMap { list in
            list.items.compactMap { item in
                guard item.markerType == .bullet || item.markerType == .hyphen else { return nil }
                let marker = item.markerString.trimmingCharacters(in: .whitespacesAndNewlines)
                let body = item.itemString.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !marker.isEmpty, !body.isEmpty else { return nil }
                return (marker, body, toTopDownRect(item.content.boundingRegion.boundingBox.cgRect))
            }
        }

        let titleRect: CGRect? = root.title.map { toTopDownRect($0.boundingRegion.boundingBox.cgRect) }

        struct RawParagraph {
            let observations: [OCRTextObservation]
            let isTitle: Bool
        }

        var rawParagraphs: [RawParagraph] = []
        rawParagraphs.reserveCapacity(root.paragraphs.count)

        for paragraph in root.paragraphs {
            var cleanedLines: [OCRTextObservation] = []
            for lineObs in paragraph.lines {
                guard let candidate = lineObs.topCandidates(1).first else { continue }
                let rawText = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawText.isEmpty else { continue }
                let lineRect = toTopDownRect(lineObs.boundingBox.cgRect)

                let stripped = stripNonTextEdges(
                    text: rawText,
                    candidate: candidate,
                    lineRect: lineRect,
                    confidence: candidate.confidence,
                    zhLines: zhLines,
                    geomBoxes: geomBoxes,
                    listBulletItems: listBulletItems
                )
                guard let stripped else { continue }
                cleanedLines.append(stripped)
            }
            guard !cleanedLines.isEmpty else { continue }
            let paraRect = cleanedLines.dropFirst().reduce(cleanedLines[0].normalizedRect) { $0.union($1.normalizedRect) }
            let isTitle: Bool
            if let titleRect {
                isTitle = rectIoU(paraRect, titleRect) >= 0.70
            } else {
                isTitle = false
            }
            rawParagraphs.append(RawParagraph(observations: cleanedLines, isTitle: isTitle))
        }

        guard !rawParagraphs.isEmpty else { return nil }

        // Group paragraphs into horizontal columns based on X-overlap without merging separate cards/cells.
        let paraRects = rawParagraphs.map { p in
            p.observations.dropFirst().reduce(p.observations[0].normalizedRect) { $0.union($1.normalizedRect) }
        }

        let layout = buildStructuredLayout(
            paragraphs: rawParagraphs.enumerated().map { idx, p in
                (observations: p.observations, rect: paraRects[idx], isTitle: p.isTitle)
            }
        )
        let allObs = rawParagraphs.flatMap(\.observations)
        return (allObs, layout)
    }

    // MARK: - Zero-Blacklist Edge Token Stripping

    private static func stripNonTextEdges(
        text rawText: String,
        candidate: RecognizedText,
        lineRect: CGRect,
        confidence: Float,
        zhLines: [(text: String, rect: CGRect)],
        geomBoxes: [CGRect],
        listBulletItems: [(marker: String, itemText: String, rect: CGRect)]
    ) -> OCRTextObservation? {
        var currentRange = rawText.startIndex..<rawText.endIndex
        let original = candidate.string
        let baseStart = original.range(of: rawText)?.lowerBound ?? original.startIndex
        let baseEnd = original.range(of: rawText)?.upperBound ?? original.endIndex
        currentRange = baseStart..<baseEnd

        func currentText() -> String {
            String(original[currentRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func shrinkRangeToTrimmed(_ range: Range<String.Index>) -> Range<String.Index>? {
            var lo = range.lowerBound
            var hi = range.upperBound
            while lo < hi, original[lo].isWhitespace { lo = original.index(after: lo) }
            while hi > lo, original[original.index(before: hi)].isWhitespace { hi = original.index(before: hi) }
            return lo < hi ? (lo..<hi) : nil
        }

        // Step 1: Native list marker separation (RecognizeDocumentsRequest already classifies bullet/hyphen markers).
        let textAfterInit = currentText()
        for item in listBulletItems {
            let vOverlap = min(lineRect.maxY, item.rect.maxY) - max(lineRect.minY, item.rect.minY)
            guard vOverlap >= min(lineRect.height, item.rect.height) * 0.45 else { continue }
            let hOverlap = min(lineRect.maxX, item.rect.maxX) - max(lineRect.minX, item.rect.minX)
            guard hOverlap >= min(lineRect.width, item.rect.width) * 0.40 else { continue }
            if textAfterInit.hasPrefix(item.marker) {
                let dropCount = item.marker.count
                if let afterIdx = original.index(currentRange.lowerBound, offsetBy: dropCount, limitedBy: currentRange.upperBound),
                   let trimmed = shrinkRangeToTrimmed(afterIdx..<currentRange.upperBound) {
                    currentRange = trimmed
                    break
                }
            }
        }

        // Step 2: Cross-prior Out-Of-Distribution (OOD) edge-token consensus against (zh-Hans, en-US) oracle.
        if let matchedZh = bestIoUMatch(for: lineRect, in: zhLines, minIoU: 0.25) {
            // Leading edge check
            if let nextRange = stripOODLeadingEdge(
                in: original,
                range: currentRange,
                oracleText: matchedZh.text
            ), let trimmed = shrinkRangeToTrimmed(nextRange) {
                currentRange = trimmed
            }
            // Trailing edge check
            if let nextRange = stripOODTrailingEdge(
                in: original,
                range: currentRange,
                oracleText: matchedZh.text
            ), let trimmed = shrinkRangeToTrimmed(nextRange) {
                currentRange = trimmed
            }
        }

        // Step 3: Pure-geometry DetectTextRectanglesRequest edge-symbol trim (zero character vocabulary).
        if let leadingTrimmed = trimGeometricEdgeSymbol(
            in: original,
            range: currentRange,
            candidate: candidate,
            leading: true,
            geomBoxes: geomBoxes
        ), let trimmed = shrinkRangeToTrimmed(leadingTrimmed) {
            currentRange = trimmed
        }
        if let trailingTrimmed = trimGeometricEdgeSymbol(
            in: original,
            range: currentRange,
            candidate: candidate,
            leading: false,
            geomBoxes: geomBoxes
        ), let trimmed = shrinkRangeToTrimmed(trailingTrimmed) {
            currentRange = trimmed
        }

        let finalText = currentText()
        guard !finalText.isEmpty else { return nil }

        let keptRect: CGRect
        if currentRange != (baseStart..<baseEnd),
           let shrunk = candidate.boundingBox(for: currentRange)?.boundingBox.cgRect {
            keptRect = toTopDownRect(shrunk)
        } else {
            keptRect = lineRect
        }

        let tokens: [OCRTextToken] = OCRService.tokenSubranges(in: finalText).compactMap { localRange in
            let tokenText = String(finalText[localRange])
            let startOffset = finalText.distance(from: finalText.startIndex, to: localRange.lowerBound)
            let len = finalText.distance(from: localRange.lowerBound, to: localRange.upperBound)
            guard let fullStart = original.index(currentRange.lowerBound, offsetBy: startOffset, limitedBy: currentRange.upperBound),
                  let fullEnd = original.index(fullStart, offsetBy: len, limitedBy: currentRange.upperBound),
                  let tokenBox = candidate.boundingBox(for: fullStart..<fullEnd)?.boundingBox.cgRect else {
                return nil
            }
            return OCRTextToken(text: tokenText, normalizedRect: toTopDownRect(tokenBox))
        }

        return OCRTextObservation(
            text: finalText,
            normalizedRect: keptRect,
            tokens: tokens,
            confidence: confidence
        )
    }

    /// Compares a single-character (or short non-alphanumeric symbol) leading edge token between
    /// the primary text and the independent oracle. Strips ONLY when the body agrees strongly
    /// AND the edge token mutated across priors (OOD non-text graphic hallmark).
    internal static func stripOODLeadingEdge(
        in full: String,
        range: Range<String.Index>,
        oracleText: String
    ) -> Range<String.Index>? {
        let primary = String(full[range])
        guard let pSplit = splitLeadingEdge(primary), isOODCandidateEdge(pSplit.edge) else {
            return nil
        }
        let normPRest = normalizeForConsensus(pSplit.rest)
        guard !normPRest.isEmpty else { return nil }

        if let oSplit = splitLeadingEdge(oracleText) {
            let normORest = normalizeForConsensus(oSplit.rest)
            if normalizedSimilarity(normPRest, normORest) >= 0.70 {
                if !edgesMatchCaseInsensitive(pSplit.edge, oSplit.edge) {
                    let dropLen = pSplit.consumedLength
                    if let newStart = full.index(range.lowerBound, offsetBy: dropLen, limitedBy: range.upperBound),
                       newStart < range.upperBound {
                        return newStart..<range.upperBound
                    }
                }
                return nil
            }
        }
        // Also handle case where oracle completely dropped the non-text icon token.
        let normOracleFull = normalizeForConsensus(oracleText)
        if normalizedSimilarity(normPRest, normOracleFull) >= 0.80,
           !isAlphabeticASCIIWordEdge(pSplit.edge) {
            let dropLen = pSplit.consumedLength
            if let newStart = full.index(range.lowerBound, offsetBy: dropLen, limitedBy: range.upperBound),
               newStart < range.upperBound {
                return newStart..<range.upperBound
            }
        }
        return nil
    }

    internal static func stripOODTrailingEdge(
        in full: String,
        range: Range<String.Index>,
        oracleText: String
    ) -> Range<String.Index>? {
        let primary = String(full[range])
        guard let pSplit = splitTrailingEdge(primary), isOODCandidateEdge(pSplit.edge) else {
            return nil
        }
        let normPRest = normalizeForConsensus(pSplit.rest)
        guard !normPRest.isEmpty else { return nil }

        if let oSplit = splitTrailingEdge(oracleText) {
            let normORest = normalizeForConsensus(oSplit.rest)
            if normalizedSimilarity(normPRest, normORest) >= 0.70 {
                if !edgesMatchCaseInsensitive(pSplit.edge, oSplit.edge) {
                    let keepLen = primary.count - pSplit.consumedLength
                    if keepLen > 0,
                       let newEnd = full.index(range.lowerBound, offsetBy: keepLen, limitedBy: range.upperBound),
                       newEnd > range.lowerBound {
                        return range.lowerBound..<newEnd
                    }
                }
                return nil
            }
        }
        // Also handle case where oracle completely dropped the trailing non-text symbol.
        let normOracleFull = normalizeForConsensus(oracleText)
        if normalizedSimilarity(normPRest, normOracleFull) >= 0.80,
           !isAlphabeticASCIIWordEdge(pSplit.edge) {
            let keepLen = primary.count - pSplit.consumedLength
            if keepLen > 0,
               let newEnd = full.index(range.lowerBound, offsetBy: keepLen, limitedBy: range.upperBound),
               newEnd > range.lowerBound {
                return range.lowerBound..<newEnd
            }
        }
        return nil
    }

    private static func trimGeometricEdgeSymbol(
        in full: String,
        range: Range<String.Index>,
        candidate: RecognizedText,
        leading: Bool,
        geomBoxes: [CGRect]
    ) -> Range<String.Index>? {
        guard !geomBoxes.isEmpty else { return nil }
        let slice = String(full[range])
        guard let split = leading ? splitLeadingEdge(slice) : splitTrailingEdge(slice),
              isNonAlphanumericSymbol(split.edge),
              !isCommonSentencePunctuation(split.edge) else {
            return nil
        }
        let edgeRange: Range<String.Index>
        let bodyRange: Range<String.Index>
        if leading {
            guard let bodyStart = full.index(range.lowerBound, offsetBy: split.consumedLength, limitedBy: range.upperBound),
                  bodyStart < range.upperBound,
                  let edgeEnd = full.index(range.lowerBound, offsetBy: split.edge.count, limitedBy: range.upperBound) else {
                return nil
            }
            edgeRange = range.lowerBound..<edgeEnd
            bodyRange = bodyStart..<range.upperBound
        } else {
            let keepLen = slice.count - split.consumedLength
            guard keepLen > 0,
                  let bodyEnd = full.index(range.lowerBound, offsetBy: keepLen, limitedBy: range.upperBound),
                  let edgeStart = full.index(range.upperBound, offsetBy: -split.edge.count, limitedBy: range.lowerBound) else {
                return nil
            }
            bodyRange = range.lowerBound..<bodyEnd
            edgeRange = edgeStart..<range.upperBound
        }
        guard let edgeCG = candidate.boundingBox(for: edgeRange)?.boundingBox.cgRect,
              let bodyCG = candidate.boundingBox(for: bodyRange)?.boundingBox.cgRect else {
            return nil
        }
        let edgeRect = toTopDownRect(edgeCG)
        let bodyRect = toTopDownRect(bodyCG)
        let overlappingBody = geomBoxes.filter { box in
            let vOv = min(box.maxY, bodyRect.maxY) - max(box.minY, bodyRect.minY)
            let hOv = min(box.maxX, bodyRect.maxX) - max(box.minX, bodyRect.minX)
            return vOv >= min(box.height, bodyRect.height) * 0.40 && hOv > 0
        }
        guard !overlappingBody.isEmpty else { return nil }
        let edgeMidX = edgeRect.midX
        let tol: CGFloat = 0.002
        let insideAnyTextBox = overlappingBody.contains { box in
            edgeMidX >= box.minX - tol && edgeMidX <= box.maxX + tol
        }
        return insideAnyTextBox ? nil : bodyRange
    }

    private struct EdgeSplit {
        let edge: String
        let rest: String
        let consumedLength: Int
    }

    private static func splitLeadingEdge(_ s: String) -> EdgeSplit? {
        guard !s.isEmpty else { return nil }
        if let spaceIdx = s.firstIndex(where: \.isWhitespace) {
            let edge = String(s[..<spaceIdx])
            let afterSpace = s[spaceIdx...].drop(while: \.isWhitespace)
            let rest = String(afterSpace)
            if !edge.isEmpty, !rest.isEmpty {
                return EdgeSplit(edge: edge, rest: rest, consumedLength: s.distance(from: s.startIndex, to: afterSpace.startIndex))
            }
        }
        if let first = s.first, isNonAlphanumericSymbol(String(first)), s.count >= 2 {
            let restStart = s.index(after: s.startIndex)
            return EdgeSplit(edge: String(first), rest: String(s[restStart...]), consumedLength: 1)
        }
        return nil
    }

    private static func splitTrailingEdge(_ s: String) -> EdgeSplit? {
        guard !s.isEmpty else { return nil }
        if let spaceIdx = s.lastIndex(where: \.isWhitespace) {
            let edgeStart = s.index(after: spaceIdx)
            let edge = String(s[edgeStart...])
            let beforeSpace = s[..<spaceIdx]
            let restEnd = beforeSpace.lastIndex(where: { !$0.isWhitespace }).map { s.index(after: $0) } ?? s.startIndex
            let rest = String(s[..<restEnd])
            if !edge.isEmpty, !rest.isEmpty {
                return EdgeSplit(edge: edge, rest: rest, consumedLength: s.distance(from: restEnd, to: s.endIndex))
            }
        }
        if let last = s.last, isNonAlphanumericSymbol(String(last)), s.count >= 2 {
            let restEnd = s.index(before: s.endIndex)
            return EdgeSplit(edge: String(last), rest: String(s[..<restEnd]), consumedLength: 1)
        }
        return nil
    }

    private static func isOODCandidateEdge(_ edge: String) -> Bool {
        if edge.count == 1 { return true }
        return edge.count == 2 && isNonAlphanumericSymbol(edge)
    }

    private static func isNonAlphanumericSymbol(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        return s.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.letters.contains(scalar) && !CharacterSet.decimalDigits.contains(scalar)
        }
    }

    private static func isCommonSentencePunctuation(_ s: String) -> Bool {
        guard s.count == 1, let scalar = s.unicodeScalars.first else { return false }
        return "。.!?！？,，;；:：)]}”’\"'".unicodeScalars.contains(scalar)
    }

    private static func isAlphabeticASCIIWordEdge(_ s: String) -> Bool {
        s.count == 1 && s.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("a"..."z").contains($0) }
    }

    private static func edgesMatchCaseInsensitive(_ a: String, _ b: String) -> Bool {
        a.lowercased() == b.lowercased()
    }

    internal static func normalizeForConsensus(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s where !ch.isWhitespace {
            out.append(ch.lowercased())
        }
        return out
    }

    internal static func normalizedSimilarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1.0 }
        let ca = Array(a)
        let cb = Array(b)
        let m = ca.count
        let n = cb.count
        if m == 0 || n == 0 { return 0.0 }
        var prev = Array(0...n)
        var curr = [Int](repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            let ai = ca[i - 1]
            for j in 1...n {
                let cost = (ai == cb[j - 1]) ? 0 : 1
                curr[j] = min(prev[j] + 1, min(curr[j - 1] + 1, prev[j - 1] + cost))
            }
            swap(&prev, &curr)
        }
        let dist = prev[n]
        return 1.0 - Double(dist) / Double(max(m, n))
    }

    // MARK: - Structured Layout Builder

    private static func buildStructuredLayout(
        paragraphs: [(observations: [OCRTextObservation], rect: CGRect, isTitle: Bool)]
    ) -> DocumentTextLayout {
        // Assign horizontal column bins based on X-overlap clusters (preserves separate tables/sidebars).
        let sortedByX = paragraphs.indices.sorted {
            if paragraphs[$0].rect.minX != paragraphs[$1].rect.minX {
                return paragraphs[$0].rect.minX < paragraphs[$1].rect.minX
            }
            return paragraphs[$0].rect.minY < paragraphs[$1].rect.minY
        }

        // Partition into columns by checking whether vertical bands have clear X gutters.
        let orderedIndices = paragraphs.indices.sorted {
            if abs(paragraphs[$0].rect.minY - paragraphs[$1].rect.minY) > 0.015 {
                return paragraphs[$0].rect.minY < paragraphs[$1].rect.minY
            }
            return paragraphs[$0].rect.minX < paragraphs[$1].rect.minX
        }
        _ = sortedByX

        var columnGroups: [(minX: CGFloat, maxX: CGFloat, indices: [Int])] = []
        for idx in orderedIndices {
            let r = paragraphs[idx].rect
            if let gIdx = columnGroups.firstIndex(where: { g in
                let colW = max(0.001, g.maxX - g.minX)
                let minDiff = abs(r.minX - g.minX)
                let sameRail = minDiff <= 0.045
                let overlappingWide = min(r.maxX, g.maxX) - max(r.minX, g.minX) > min(r.width, colW) * 0.5
                    && abs(r.midX - (g.minX + g.maxX) * 0.5) <= 0.08
                return sameRail || overlappingWide
            }) {
                columnGroups[gIdx].indices.append(idx)
                columnGroups[gIdx].minX = min(columnGroups[gIdx].minX, r.minX)
                columnGroups[gIdx].maxX = max(columnGroups[gIdx].maxX, r.maxX)
            } else {
                columnGroups.append((r.minX, r.maxX, [idx]))
            }
        }
        columnGroups.sort {
            if abs($0.minX - $1.minX) > 0.04 { return $0.minX < $1.minX }
            let y0 = paragraphs[$0.indices[0]].rect.minY
            let y1 = paragraphs[$1.indices[0]].rect.minY
            return y0 < y1
        }

        // Compute global median em-height for heading/body/caption role classification.
        let allEmHeights: [Double] = paragraphs.flatMap { p in
            p.observations.map { TextLayoutAnalyzer.normalizedEmHeight(text: $0.text, rawHeight: $0.normalizedRect.height) }
        }.sorted()
        let globalMedianH = allEmHeights.isEmpty ? 0.025 : allEmHeights[allEmHeights.count / 2]

        var columns: [DetectedTextColumn] = []
        var blocks: [OCRTextBlock] = []
        for group in columnGroups {
            let sortedIds = group.indices.sorted {
                if paragraphs[$0].rect.minY != paragraphs[$1].rect.minY {
                    return paragraphs[$0].rect.minY < paragraphs[$1].rect.minY
                }
                return paragraphs[$0].rect.minX < paragraphs[$1].rect.minX
            }
            let groupObs = sortedIds.flatMap { paragraphs[$0].observations }
            guard let colBounds = groupObs.dropFirst().reduce(groupObs.first?.normalizedRect, { acc, item in
                acc?.union(item.normalizedRect)
            }) else { continue }
            columns.append(DetectedTextColumn(bounds: colBounds, observations: groupObs))

            var colBlocks: [OCRTextBlock] = []
            for idx in sortedIds {
                let p = paragraphs[idx]
                let lineHeights = p.observations.map {
                    TextLayoutAnalyzer.normalizedEmHeight(text: $0.text, rawHeight: $0.normalizedRect.height)
                }.sorted()
                let blockH = lineHeights.isEmpty ? globalMedianH : lineHeights[lineHeights.count / 2]
                let role: OCRTextBlockRole
                if (p.isTitle && p.observations.count <= 2 && blockH >= globalMedianH * 1.15)
                    || (p.observations.count <= 2 && blockH >= globalMedianH * 1.32) {
                    role = .heading
                } else if blockH <= globalMedianH * 0.74 {
                    role = .caption
                } else {
                    role = .body
                }
                let joined = OCRTextFormatter.mergeNewlines(p.observations.map(\.text).joined(separator: "\n"))
                colBlocks.append(OCRTextBlock(
                    sourceText: joined,
                    normalizedRect: p.rect,
                    lineCount: p.observations.count,
                    sourceObservationCount: p.observations.count,
                    columnNormalizedMinX: Double(colBounds.minX),
                    columnNormalizedMaxX: Double(colBounds.maxX),
                    lineRects: p.observations.map(\.normalizedRect),
                    role: role
                ))
            }

            // Enforce non-overlap across consecutive blocks in the same column.
            for i in 1..<colBlocks.count {
                let prev = colBlocks[i - 1]
                let cur = colBlocks[i]
                if prev.normalizedRect.intersects(cur.normalizedRect)
                    && cur.normalizedRect.minY < prev.normalizedRect.maxY {
                    let splitY = (prev.normalizedRect.maxY + cur.normalizedRect.minY) * 0.5
                    if splitY > prev.normalizedRect.minY && cur.normalizedRect.maxY > splitY {
                        let newPrev = CGRect(
                            x: prev.normalizedRect.minX,
                            y: prev.normalizedRect.minY,
                            width: prev.normalizedRect.width,
                            height: splitY - prev.normalizedRect.minY
                        )
                        let newCur = CGRect(
                            x: cur.normalizedRect.minX,
                            y: splitY,
                            width: cur.normalizedRect.width,
                            height: cur.normalizedRect.maxY - splitY
                        )
                        colBlocks[i - 1] = OCRTextBlock(
                            id: prev.id, sourceText: prev.sourceText, normalizedRect: newPrev,
                            lineCount: prev.lineCount, sourceObservationCount: prev.sourceObservationCount,
                            columnNormalizedMinX: prev.columnNormalizedMinX, columnNormalizedMaxX: prev.columnNormalizedMaxX,
                            lineRects: prev.lineRects, role: prev.role
                        )
                        colBlocks[i] = OCRTextBlock(
                            id: cur.id, sourceText: cur.sourceText, normalizedRect: newCur,
                            lineCount: cur.lineCount, sourceObservationCount: cur.sourceObservationCount,
                            columnNormalizedMinX: cur.columnNormalizedMinX, columnNormalizedMaxX: cur.columnNormalizedMaxX,
                            lineRects: cur.lineRects, role: cur.role
                        )
                    }
                }
            }
            blocks.append(contentsOf: colBlocks)
        }
        return DocumentTextLayout(columns: columns, blocks: blocks)
    }

    // MARK: - Helpers

    private enum DocumentOCRError: Error { case timedOut }

    private static func toTopDownRect(_ box: CGRect) -> CGRect {
        CGRect(
            x: max(0, min(1, box.minX)),
            y: max(0, min(1, 1.0 - box.maxY)),
            width: max(0.001, min(1, box.width)),
            height: max(0.001, min(1, box.height))
        )
    }

    private static func rectIoU(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        if inter.isNull || inter.isEmpty { return 0 }
        let ia = inter.width * inter.height
        let ua = a.width * a.height + b.width * b.height - ia
        return ua > 1e-9 ? ia / ua : 0
    }

    private static func bestIoUMatch(
        for rect: CGRect,
        in candidates: [(text: String, rect: CGRect)],
        minIoU: CGFloat
    ) -> (text: String, rect: CGRect)? {
        var bestScore = minIoU
        var best: (text: String, rect: CGRect)?
        for cand in candidates {
            let iou = rectIoU(rect, cand.rect)
            if iou > bestScore {
                bestScore = iou
                best = cand
            }
        }
        return best
    }

    private static func makeWarmupImage() -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: 240,
            height: 60,
            bitsPerComponent: 8,
            bytesPerRow: 240 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 60))
        let attr = CFAttributedStringCreate(
            nil,
            "AirCap 轻截 Review 123" as CFString,
            [
                kCTFontAttributeName: CTFontCreateWithName("Helvetica" as CFString, 20, nil),
                kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
            ] as CFDictionary
        )!
        ctx.textPosition = CGPoint(x: 10, y: 20)
        CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
        return ctx.makeImage()
    }
}
