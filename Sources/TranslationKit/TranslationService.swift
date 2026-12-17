import CoreFoundationKit
import Foundation
import os
import Translation

public enum TranslationDirection: Sendable, Hashable {
    case automatic, englishToChinese, chineseToEnglish

    public func languages(for text: String) -> (source: Locale.Language, target: Locale.Language) {
        switch self {
        case .englishToChinese: return (Locale.Language(identifier: "en-US"), Locale.Language(identifier: "zh-Hans"))
        case .chineseToEnglish: return (Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "en-US"))
        case .automatic:
            return Self.isHanDominant(text)
                ? (Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "en-US"))
                : (Locale.Language(identifier: "en-US"), Locale.Language(identifier: "zh-Hans"))
        }
    }

    private static func isHanDominant(_ text: String) -> Bool {
        var totalHan = 0
        var genuineHan = 0
        var runLen = 0
        var firstRunScalar: Unicode.Scalar?
        var hasDistinctHanInRun = false

        var totalLatin = 0
        var effectiveLatinProse = 0
        var tokenLatinCount = 0
        var tokenIsTechnical = false
        var prevWasLowerLatin = false
        var prevWasDot = false

        @inline(__always)
        func flushHanRun() {
            guard runLen > 0 else { return }
            totalHan += runLen
            if runLen >= 2 && hasDistinctHanInRun {
                genuineHan += runLen
            }
            runLen = 0
            firstRunScalar = nil
            hasDistinctHanInRun = false
        }

        @inline(__always)
        func flushLatinToken() {
            if tokenLatinCount > 0 {
                totalLatin += tokenLatinCount
                effectiveLatinProse += tokenIsTechnical ? min(tokenLatinCount, 2) : tokenLatinCount
            }
            tokenLatinCount = 0
            tokenIsTechnical = false
            prevWasLowerLatin = false
            prevWasDot = false
        }

        for scalar in text.unicodeScalars {
            if PixelColorSampler.isHanScalar(scalar) {
                if let first = firstRunScalar {
                    if scalar != first {
                        hasDistinctHanInRun = true
                    }
                    runLen += 1
                } else {
                    firstRunScalar = scalar
                    hasDistinctHanInRun = false
                    runLen = 1
                }
                prevWasLowerLatin = false
                prevWasDot = false
                continue
            }

            flushHanRun()

            if scalar.properties.isWhitespace {
                flushLatinToken()
                continue
            }

            let v = scalar.value
            let isAsciiUpper = (0x0041...0x005A).contains(v)
            let isAsciiLower = (0x0061...0x007A).contains(v)
            let isAsciiDigit = (0x0030...0x0039).contains(v)

            if prevWasDot && (isAsciiUpper || isAsciiLower || isAsciiDigit || v == 0x005F) {
                tokenIsTechnical = true
            }
            if v == 0x003A || v == 0x002F || v == 0x005F || v == 0x0028 || v == 0x0029 {
                tokenIsTechnical = true
            }
            if prevWasLowerLatin && isAsciiUpper {
                tokenIsTechnical = true
            }

            if PixelColorSampler.isLatinScalar(scalar) {
                tokenLatinCount += 1
            }

            prevWasLowerLatin = isAsciiLower
            prevWasDot = (v == 0x002E)
        }

        flushHanRun()
        flushLatinToken()

        guard totalHan > 0 else { return false }
        if totalLatin <= 1 { return true }
        guard genuineHan > 0 else { return false }
        return genuineHan * 30 > effectiveLatinProse
    }
}

public struct TranslationPOCResult: Sendable {
    public let status: String
    public let translatedText: String?
    public let elapsed: Duration?
    public let requiresDownload: Bool
    public let sourceLanguage, targetLanguage: Locale.Language?
    public init(status: String, translatedText: String?, elapsed: Duration?, requiresDownload: Bool = false, sourceLanguage: Locale.Language? = nil, targetLanguage: Locale.Language? = nil) {
        self.status = status
        self.translatedText = translatedText
        self.elapsed = elapsed
        self.requiresDownload = requiresDownload
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
    }
}

public enum TranslationServiceError: LocalizedError {
    case emptyText
    case unavailable(String, source: Locale.Language? = nil, target: Locale.Language? = nil)
    case timedOut
    public var errorDescription: String? {
        switch self {
        case .emptyText:
            return "没有可翻译的文字"
        case .unavailable(let r, _, _):
            return r
        case .timedOut:
            return "系统翻译服务响应超时，请稍后重试"
        }
    }
}

public struct TranslationBatchResult: Sendable {
    public let translatedTexts: [String]
    public let status: String
    public let elapsed: Duration?
    public let requiresDownload: Bool
    public let sourceLanguage, targetLanguage: Locale.Language?
    public init(translatedTexts: [String], status: String, elapsed: Duration?, requiresDownload: Bool = false, sourceLanguage: Locale.Language? = nil, targetLanguage: Locale.Language? = nil) {
        self.translatedTexts = translatedTexts
        self.status = status
        self.elapsed = elapsed
        self.requiresDownload = requiresDownload
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
    }
}

public struct TranslationTextSegment: Sendable, Equatable {
    public let text: String
    public let containsHan, containsLatin: Bool
}

public enum TranslationService {
    private struct CacheKey: Hashable {
        let sourceID: String
        let targetID: String
        let domain: TranslationDomain
        let text: String
    }
    private static let enUS = Locale.Language(identifier: "en-US")
    private static let zhHans = Locale.Language(identifier: "zh-Hans")
    private static let translationCache = LRUCache<CacheKey, String>(capacity: 256)
    @TaskLocal internal static var testTranslatorOverride: (@Sendable ([String], Locale.Language, Locale.Language) async throws -> [String])? = nil
    @TaskLocal internal static var languageAvailabilityOverride: (@Sendable (Locale.Language, Locale.Language) async -> (strategy: TranslationSession.Strategy?, status: LanguageAvailability.Status))? = nil
    @TaskLocal internal static var translationTimeoutOverride: Duration? = nil
    @TaskLocal internal static var enableTerminologyWithTestOverride: Bool = false

    public static var cacheEntryCount: Int { translationCache.count }
    public static var cacheGeneration: UInt64 { translationCache.generation }

    public static func clearCache() { translationCache.removeAll() }

    @concurrent
    public static func translate(_ text: String, direction: TranslationDirection = .automatic) async throws -> TranslationPOCResult {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TranslationServiceError.emptyText }
        let batch = try await translateBlocks([text], direction: direction)
        if batch.requiresDownload {
            return TranslationPOCResult(status: batch.status, translatedText: nil, elapsed: nil, requiresDownload: true, sourceLanguage: batch.sourceLanguage, targetLanguage: batch.targetLanguage)
        }
        let status = (PixelColorSampler.containsHan(text) && PixelColorSampler.containsLatin(text))
            ? "已按原始语言分段翻译中英混排文本，并保留标识符与数字"
            : "已调用本地语言包完成翻译"
        return TranslationPOCResult(status: status, translatedText: batch.translatedTexts.first ?? text, elapsed: batch.elapsed)
    }

    @concurrent
    public static func translateBlocks(_ texts: [String], direction: TranslationDirection = .automatic) async throws -> TranslationBatchResult {
        let items = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let combined = items.filter { !$0.isEmpty }.joined(separator: "\n")
        guard !combined.isEmpty else { throw TranslationServiceError.emptyText }

        let start = ContinuousClock.now
        let startGen = translationCache.generation
        let (src, dst) = direction.languages(for: combined)

        let dstIsEn = dst == enUS
        let targetIsChinese = !dstIsEn
        let applyTerminology = testTranslatorOverride == nil || enableTerminologyWithTestOverride
        let domain: TranslationDomain = applyTerminology
            ? TranslationTerminology.detectDomain(blocks: items)
            : .generalProse

        var outputs = Array(repeating: "", count: texts.count)
        var reqs: [RequestSpec] = []
        var meta: [(index: Int, key: CacheKey)] = []
        var mixedIndices: [Int] = []

        for (i, item) in items.enumerated() where !item.isEmpty {
            if applyTerminology,
               let glossaryHit = TranslationTerminology.resolveGlossary(
                   text: item,
                   targetIsChinese: targetIsChinese,
                   domain: domain
               ) {
                outputs[i] = glossaryHit
                continue
            }

            let hasHan = PixelColorSampler.containsHan(item)
            let hasLatin = PixelColorSampler.containsLatin(item)

            if hasHan && hasLatin {
                mixedIndices.append(i)
                continue
            }
            if (!hasHan && !hasLatin) || (dstIsEn && !hasHan) || (!dstIsEn && !hasLatin) {
                outputs[i] = item
                continue
            }

            if applyTerminology && TranslationTerminology.isEntirelyProtected(item) {
                outputs[i] = item
                continue
            }

            let attributed: AttributedString? = applyTerminology
                ? TranslationTerminology.attributedSourceForTranslation(item, targetIsChinese: targetIsChinese)
                : nil

            let key = CacheKey(
                sourceID: src.minimalIdentifier,
                targetID: dst.minimalIdentifier,
                domain: domain,
                text: item
            )
            if let hit = translationCache.value(forKey: key) {
                outputs[i] = hit
                continue
            }
            reqs.append(RequestSpec(plainText: item, attributedText: attributed, clientID: String(reqs.count)))
            meta.append((i, key))
            outputs[i] = item
        }

        if reqs.isEmpty && mixedIndices.isEmpty {
            return TranslationBatchResult(
                translatedTexts: outputs,
                status: "已完成原图分段离线翻译",
                elapsed: start.duration(to: .now)
            )
        }

        if reqs.isEmpty && !mixedIndices.isEmpty,
           let cachedOutputs = fullyCachedMixedTranslation(
               of: items,
               mixedIndices: mixedIndices,
               target: dst,
               domain: domain,
               applyTerminology: applyTerminology,
               outputs: outputs
           ) {
            return TranslationBatchResult(
                translatedTexts: cachedOutputs,
                status: "已完成原图分段离线翻译",
                elapsed: start.duration(to: .now)
            )
        }

        if let override = testTranslatorOverride {
            let timeout = translationTimeoutOverride
            if !reqs.isEmpty {
                let reqTexts = reqs.map(\.plainText)
                let translated: [String]
                if let timeout {
                    translated = try await withTranslationTimeout(timeout) {
                        try await override(reqTexts, src, dst)
                    }
                } else {
                    translated = try await override(reqTexts, src, dst)
                }
                for (offset, entry) in meta.enumerated() {
                    let raw = translated.indices.contains(offset) ? translated[offset] : entry.key.text
                    let value = applyTerminology
                        ? TranslationTerminology.postProcess(
                            translated: raw,
                            source: entry.key.text,
                            targetIsChinese: targetIsChinese,
                            domain: domain
                        )
                        : raw
                    outputs[entry.index] = value
                    _ = translationCache.insert(value, forKey: entry.key, ifGeneration: startGen)
                }
            }
            for i in mixedIndices {
                let rawMixed = try await translateMixedText(
                    items[i],
                    target: dst,
                    domain: domain,
                    applyTerminology: applyTerminology,
                    preferHighFidelity: false,
                    override: override,
                    startGen: startGen
                )
                outputs[i] = applyTerminology
                    ? TranslationTerminology.postProcess(
                        translated: rawMixed,
                        source: items[i],
                        targetIsChinese: targetIsChinese,
                        domain: domain
                    )
                    : rawMixed
            }
            return TranslationBatchResult(translatedTexts: outputs, status: "已完成原图分段离线翻译", elapsed: start.duration(to: .now))
        }

        let selection = try await resolvedStrategyAndStatus(source: src, target: dst)
        switch selection.status {
        case .installed: break
        case .supported:
            return TranslationBatchResult(translatedTexts: [], status: "系统支持该语言对，但语言包尚未安装，请先下载语言包后重试", elapsed: nil, requiresDownload: true, sourceLanguage: src, targetLanguage: dst)
        case .unsupported:
            throw TranslationServiceError.unavailable("系统不支持该语言对")
        @unknown default:
            throw TranslationServiceError.unavailable("系统返回未知语言可用性状态")
        }

        let preferHighFidelity = selection.strategy == .highFidelity
        if !reqs.isEmpty {
            let responses = try await executeTranslations(
                reqs: reqs,
                source: src,
                target: dst,
                preferHighFidelity: preferHighFidelity
            )
            let byID = Dictionary(responses.compactMap { r in r.clientID.map { ($0, r.text) } }, uniquingKeysWith: { $1 })
            for (offset, entry) in meta.enumerated() {
                let rawTranslated = byID[String(offset)] ?? (responses.indices.contains(offset) ? responses[offset].text : entry.key.text)
                let refined = TranslationTerminology.postProcess(
                    translated: rawTranslated,
                    source: entry.key.text,
                    targetIsChinese: targetIsChinese,
                    domain: domain
                )
                outputs[entry.index] = refined
                _ = translationCache.insert(refined, forKey: entry.key, ifGeneration: startGen)
            }
        }
        for i in mixedIndices {
            let rawMixed = try await translateMixedText(
                items[i],
                target: dst,
                domain: domain,
                applyTerminology: true,
                preferHighFidelity: preferHighFidelity,
                override: nil,
                startGen: startGen
            )
            outputs[i] = TranslationTerminology.postProcess(
                translated: rawMixed,
                source: items[i],
                targetIsChinese: targetIsChinese,
                domain: domain
            )
        }
        return TranslationBatchResult(translatedTexts: outputs, status: "已完成原图分段离线翻译", elapsed: start.duration(to: .now))
    }

    @inline(__always)
    private static func isCJKPunctuationScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0029, 0x005D, 0x007D, 0x3000...0x303F, 0xFF01...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65,
             0x2014, 0x2018, 0x2019, 0x201C, 0x201D, 0x2026, 0x00B7:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isOpeningCJKPunctuationScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0028, 0x005B, 0x007B, 0x3008, 0x300A, 0x300C, 0x300E, 0x3010, 0x3014, 0x3016, 0x3018, 0x301A,
             0xFF08, 0xFF3B, 0xFF5B, 0x201C, 0x2018:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func closingBracketValue(for scalar: Unicode.Scalar) -> UInt32? {
        switch scalar.value {
        case 0x0028: 0x0029
        case 0x005B: 0x005D
        case 0x007B: 0x007D
        case 0x3008: 0x3009
        case 0x300A: 0x300B
        case 0x300C: 0x300D
        case 0x300E: 0x300F
        case 0x3010: 0x3011
        case 0x3014: 0x3015
        case 0x3016: 0x3017
        case 0x3018: 0x3019
        case 0x301A: 0x301B
        case 0xFF08: 0xFF09
        case 0xFF3B: 0xFF3D
        case 0xFF5B: 0xFF5D
        case 0x2018: 0x2019
        case 0x201C: 0x201D
        default: nil
        }
    }

    private static func pairedBracketEnds(
        in scalars: String.UnicodeScalarView
    ) -> [String.UnicodeScalarIndex: String.UnicodeScalarIndex] {
        guard scalars.contains(where: isOpeningCJKPunctuationScalar) else { return [:] }
        var pairs: [String.UnicodeScalarIndex: String.UnicodeScalarIndex] = [:]
        var stack: [(opening: Unicode.Scalar, index: String.UnicodeScalarIndex)] = []
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if isOpeningCJKPunctuationScalar(scalar) {
                stack.append((scalar, index))
            } else if let last = stack.last,
                      let closingValue = closingBracketValue(for: last.opening),
                      scalar.value == closingValue {
                stack.removeLast()
                pairs[last.index] = index
            }
            index = scalars.index(after: index)
        }
        return pairs
    }

    private static func atomicBracketLanguages(
        _ pair: String.UnicodeScalarView.SubSequence, currentHan: Bool?
    ) -> (han: Bool, latin: Bool)? {
        let han = pair.contains(where: PixelColorSampler.isHanScalar)
        let latin = pair.contains(where: PixelColorSampler.isLatinScalar)
        return han != latin || (currentHan == true && !han && !latin) ? (han, latin) : nil
    }

    public static func mixedSegments(in text: String) -> [TranslationTextSegment] {
        let scalars = text.unicodeScalars
        guard !scalars.isEmpty else { return [] }
        let pairEnds = pairedBracketEnds(in: scalars)
        var result: [TranslationTextSegment] = []
        var segStart = scalars.startIndex
        var currentHan: Bool?
        var currentLatin = false
        var openingRunEnd = scalars.startIndex
        var openingRunFollowsHan = false

        var idx = scalars.startIndex
        while idx < scalars.endIndex {
            let s = scalars[idx]
            let nextIdx = scalars.index(after: idx)
            if !pairEnds.isEmpty, let pairEnd = pairEnds[idx],
               let languages = atomicBracketLanguages(scalars[idx...pairEnd], currentHan: currentHan) {
                let pairHan = languages.han
                let pairLatin = languages.latin
                if pairHan == pairLatin {
                    idx = scalars.index(after: pairEnd)
                    openingRunEnd = idx
                    continue
                }
                if let cur = currentHan {
                    if cur != pairHan {
                        result.append(TranslationTextSegment(
                            text: String(scalars[segStart..<idx]),
                            containsHan: cur,
                            containsLatin: currentLatin
                        ))
                        segStart = idx
                        currentHan = pairHan
                        currentLatin = pairLatin
                    } else {
                        currentLatin = currentLatin || pairLatin
                    }
                } else {
                    currentHan = pairHan
                    currentLatin = pairLatin
                }
                idx = scalars.index(after: pairEnd)
                openingRunEnd = idx
                continue
            }
            if idx == openingRunEnd {
                openingRunFollowsHan = false
                if isOpeningCJKPunctuationScalar(s) {
                    var end = nextIdx
                    while end < scalars.endIndex && isOpeningCJKPunctuationScalar(scalars[end]) {
                        end = scalars.index(after: end)
                    }
                    openingRunEnd = end
                    openingRunFollowsHan = end < scalars.endIndex && PixelColorSampler.isHanScalar(scalars[end])
                } else {
                    openingRunEnd = nextIdx
                }
            }
            let opensBeforeHan = isOpeningCJKPunctuationScalar(s) && openingRunFollowsHan
            let isHan = PixelColorSampler.isHanScalar(s) || opensBeforeHan
            if let cur = currentHan {
                let keepCJKPunctuation = cur && isCJKPunctuationScalar(s)
                    && (!isOpeningCJKPunctuationScalar(s) || opensBeforeHan)
                if cur != isHan && !s.properties.isGraphemeExtend && !keepCJKPunctuation {
                    result.append(TranslationTextSegment(text: String(scalars[segStart..<idx]), containsHan: cur, containsLatin: currentLatin))
                    segStart = idx
                    currentLatin = false
                    currentHan = isHan
                }
            } else {
                currentHan = isHan
            }
            if PixelColorSampler.isLatinScalar(s) { currentLatin = true }
            idx = nextIdx
        }
        if let currentHan, segStart < scalars.endIndex {
            result.append(TranslationTextSegment(text: String(scalars[segStart..<scalars.endIndex]), containsHan: currentHan, containsLatin: currentLatin))
        }
        return result
    }

    private static func fullyCachedMixedTranslation(
        of items: [String],
        mixedIndices: [Int],
        target: Locale.Language,
        domain: TranslationDomain,
        applyTerminology: Bool,
        outputs: [String]
    ) -> [String]? {
        let dstIsEn = target == enUS
        let targetIsChinese = !dstIsEn
        let sourceID = (dstIsEn ? zhHans : enUS).minimalIdentifier
        let targetID = target.minimalIdentifier
        var outputs = outputs

        for index in mixedIndices {
            let segments = mixedSegments(in: items[index])
            var translatedSegments = segments.map(\.text)
            for (segmentIndex, segment) in segments.enumerated() {
                guard !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      (dstIsEn && segment.containsHan) || (!dstIsEn && segment.containsLatin) else {
                    continue
                }
                if applyTerminology {
                    if TranslationTerminology.isEntirelyProtected(segment.text) {
                        continue
                    }
                    if let hit = TranslationTerminology.resolveGlossary(
                        text: segment.text,
                        targetIsChinese: targetIsChinese,
                        domain: domain
                    ) {
                        translatedSegments[segmentIndex] = preserveEdgeWhitespace(original: segment.text, replacement: hit)
                        continue
                    }
                }
                let key = CacheKey(sourceID: sourceID, targetID: targetID, domain: domain, text: segment.text)
                guard let cached = translationCache.value(forKey: key) else {
                    return nil
                }
                translatedSegments[segmentIndex] = cached
            }
            let joined = translatedSegments.joined()
            outputs[index] = applyTerminology
                ? TranslationTerminology.postProcess(
                    translated: joined,
                    source: items[index],
                    targetIsChinese: targetIsChinese,
                    domain: domain
                )
                : joined
        }
        return outputs
    }

    private static func preserveEdgeWhitespace(original: String, replacement: String) -> String {
        let leading = original.prefix(while: { $0.isWhitespace })
        let trailing = String(original.reversed().prefix(while: { $0.isWhitespace }).reversed())
        return "\(leading)\(replacement)\(trailing)"
    }

    private static func translateMixedText(
        _ text: String,
        target: Locale.Language,
        domain: TranslationDomain,
        applyTerminology: Bool,
        preferHighFidelity: Bool,
        override: (@Sendable ([String], Locale.Language, Locale.Language) async throws -> [String])?,
        startGen: UInt64
    ) async throws -> String {
        let segs = mixedSegments(in: text)
        let dstIsEn = target == enUS
        let targetIsChinese = !dstIsEn
        let srcLang = dstIsEn ? zhHans : enUS
        let srcID = srcLang.minimalIdentifier
        let dstID = target.minimalIdentifier
        var outs = segs.map(\.text)
        var reqs: [RequestSpec] = []
        var reqIndices: [Int] = []
        for (i, seg) in segs.enumerated() where !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ((dstIsEn && seg.containsHan) || (!dstIsEn && seg.containsLatin)) {
            if applyTerminology {
                if TranslationTerminology.isEntirelyProtected(seg.text) {
                    continue
                }
                if let hit = TranslationTerminology.resolveGlossary(
                    text: seg.text,
                    targetIsChinese: targetIsChinese,
                    domain: domain
                ) {
                    outs[i] = preserveEdgeWhitespace(original: seg.text, replacement: hit)
                    continue
                }
            }
            let key = CacheKey(sourceID: srcID, targetID: dstID, domain: domain, text: seg.text)
            if let hit = translationCache.value(forKey: key) {
                outs[i] = hit
            } else {
                let attributed: AttributedString? = applyTerminology
                    ? TranslationTerminology.attributedSourceForTranslation(seg.text, targetIsChinese: targetIsChinese)
                    : nil
                reqs.append(RequestSpec(plainText: seg.text, attributedText: attributed, clientID: String(reqs.count)))
                reqIndices.append(i)
            }
        }
        if !reqs.isEmpty {
            if let override {
                let reqTexts = reqs.map(\.plainText)
                let translated: [String]
                if let timeout = translationTimeoutOverride {
                    translated = try await withTranslationTimeout(timeout) {
                        try await override(reqTexts, srcLang, target)
                    }
                } else {
                    translated = try await override(reqTexts, srcLang, target)
                }
                for (offset, segIdx) in reqIndices.enumerated() {
                    let original = segs[segIdx].text
                    let value = translated.indices.contains(offset) ? translated[offset] : original
                    outs[segIdx] = value
                    _ = translationCache.insert(
                        value,
                        forKey: CacheKey(sourceID: srcID, targetID: dstID, domain: domain, text: original),
                        ifGeneration: startGen
                    )
                }
            } else {
                let responses = try await executeTranslations(
                    reqs: reqs,
                    source: srcLang,
                    target: target,
                    preferHighFidelity: preferHighFidelity
                )
                let byID = Dictionary(responses.compactMap { r in r.clientID.map { ($0, r.text) } }, uniquingKeysWith: { $1 })
                for (offset, segIdx) in reqIndices.enumerated() {
                    let original = segs[segIdx].text
                    let translated = byID[String(offset)] ?? (responses.indices.contains(offset) ? responses[offset].text : original)
                    outs[segIdx] = translated
                    _ = translationCache.insert(
                        translated,
                        forKey: CacheKey(sourceID: srcID, targetID: dstID, domain: domain, text: original),
                        ifGeneration: startGen
                    )
                }
            }
        }
        return outs.joined()
    }

    private struct RequestSpec: Sendable {
        let plainText: String
        let attributedText: AttributedString?
        let clientID: String

        func makeRequest() -> TranslationSession.Request {
            if let attributedText {
                return TranslationSession.Request(sourceText: attributedText, clientIdentifier: clientID)
            }
            return TranslationSession.Request(sourceText: plainText, clientIdentifier: clientID)
        }
    }

    private struct TranslatedPair: Sendable {
        let clientID: String?
        let text: String
    }

    private static func makeTranslationSession(
        source: Locale.Language,
        target: Locale.Language,
        preferHighFidelity: Bool
    ) -> TranslationSession {
        if preferHighFidelity {
            return TranslationSession(installedSource: source, target: target, preferredStrategy: .highFidelity)
        }
        return TranslationSession(installedSource: source, target: target)
    }

    internal static func isTransientXPCInterruption(_ error: Error, depth: Int = 0) -> Bool {
        guard depth < 6 else { return false }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && (nsError.code == 4097 || nsError.code == 4099) {
            return true
        }
        let desc = nsError.localizedDescription.lowercased()
        if desc.contains("interrupted")
            || desc.contains("connection to translationd")
            || desc.contains("connection invalidated") {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error,
           isTransientXPCInterruption(underlying, depth: depth + 1) {
            return true
        }
        if let multiple = nsError.userInfo[NSMultipleUnderlyingErrorsKey] as? [Error] {
            for child in multiple where isTransientXPCInterruption(child, depth: depth + 1) {
                return true
            }
        }
        return false
    }

    private static func executeTranslations(
        reqs: [RequestSpec],
        source: Locale.Language,
        target: Locale.Language,
        preferHighFidelity: Bool
    ) async throws -> [TranslatedPair] {
        let timeout = translationTimeoutOverride ?? .seconds(20)
        return try await withTranslationTimeout(timeout) {
            let builtRequests = reqs.map { $0.makeRequest() }
            do {
                let session = makeTranslationSession(source: source, target: target, preferHighFidelity: preferHighFidelity)
                let responses = try await session.translations(from: builtRequests)
                return responses.map { TranslatedPair(clientID: $0.clientIdentifier, text: $0.targetText) }
            } catch {
                guard !Task.isCancelled, isTransientXPCInterruption(error) else {
                    throw error
                }
                try await Task.sleep(for: .milliseconds(180))
                try Task.checkCancellation()
                let retrySession = makeTranslationSession(source: source, target: target, preferHighFidelity: preferHighFidelity)
                let responses = try await retrySession.translations(from: builtRequests)
                return responses.map { TranslatedPair(clientID: $0.clientIdentifier, text: $0.targetText) }
            }
        }
    }

    private final class TimeoutRaceState<T: Sendable>: @unchecked Sendable {
        struct Inner {
            var continuation: CheckedContinuation<T, Error>?
            var pendingResult: Result<T, Error>?
            var finished = false
            var workerTask: Task<Void, Never>?
            var timerTask: Task<Void, Never>?
        }

        private let lock = OSAllocatedUnfairLock(initialState: Inner())

        func install(
            continuation: CheckedContinuation<T, Error>,
            workerTask: Task<Void, Never>,
            timerTask: Task<Void, Never>
        ) {
            let earlyResult = lock.withLock { state -> Result<T, Error>? in
                if state.finished {
                    let resolved = state.pendingResult ?? .failure(CancellationError())
                    state.pendingResult = nil
                    return resolved
                }
                state.continuation = continuation
                state.workerTask = workerTask
                state.timerTask = timerTask
                return nil
            }
            if let earlyResult {
                workerTask.cancel()
                timerTask.cancel()
                continuation.resume(with: earlyResult)
            }
        }

        func finish(with result: Result<T, Error>) {
            let payload = lock.withLock { state -> (CheckedContinuation<T, Error>?, Task<Void, Never>?, Task<Void, Never>?) in
                guard !state.finished else { return (nil, nil, nil) }
                state.finished = true
                guard let cont = state.continuation else {
                    state.pendingResult = result
                    return (nil, nil, nil)
                }
                let worker = state.workerTask
                let timer = state.timerTask
                state.continuation = nil
                state.workerTask = nil
                state.timerTask = nil
                return (cont, worker, timer)
            }
            payload.1?.cancel()
            payload.2?.cancel()
            payload.0?.resume(with: result)
        }
    }

    /// True non-blocking timeout race: even if an underlying Apple XPC call (`translationd`)
    /// ignores Swift cooperative cancellation and hangs indefinitely, the caller resumes
    /// immediately with `TranslationServiceError.timedOut` (or `CancellationError`).
    internal static func withTranslationTimeout<T: Sendable>(
        _ timeout: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let race = TimeoutRaceState<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let worker = Task.detached(priority: .userInitiated) {
                    do {
                        let value = try await operation()
                        race.finish(with: .success(value))
                    } catch {
                        race.finish(with: .failure(error))
                    }
                }
                let timer = Task.detached(priority: .userInitiated) {
                    do {
                        try await Task.sleep(for: timeout)
                        race.finish(with: .failure(TranslationServiceError.timedOut))
                    } catch {
                        // Cancelled because worker completed or parent task cancelled
                    }
                }
                race.install(continuation: continuation, workerTask: worker, timerTask: timer)
                if Task.isCancelled {
                    race.finish(with: .failure(CancellationError()))
                }
            }
        } onCancel: {
            race.finish(with: .failure(CancellationError()))
        }
    }

    private static func resolvedStrategyAndStatus(source: Locale.Language, target: Locale.Language) async throws -> (strategy: TranslationSession.Strategy?, status: LanguageAvailability.Status) {
        if let languageAvailabilityOverride {
            return await languageAvailabilityOverride(source, target)
        }
        let timeout = translationTimeoutOverride ?? .seconds(10)
        let probe: (preferHighFidelity: Bool, status: LanguageAvailability.Status) = try await withTranslationTimeout(timeout) {
            if await LanguageAvailability(preferredStrategy: .highFidelity).status(from: source, to: target) == .installed {
                return (true, .installed)
            }
            return (false, await LanguageAvailability().status(from: source, to: target))
        }
        return (probe.preferHighFidelity ? .highFidelity : nil, probe.status)
    }
}
