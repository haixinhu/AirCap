import CoreFoundationKit
import Foundation
@preconcurrency import Translation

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

private struct TranslationSegmentLocation: Hashable {
    let block: Int
    let segment: Int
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

        var outputs = items
        var segmentsByBlock: [Int: [TranslationTextSegment]] = [:]
        var directSegmentOutputs: [TranslationSegmentLocation: String] = [:]
        var translatedByKey: [CacheKey: String] = [:]
        var blocksToRefine: Set<Int> = []
        var reqs: [RequestSpec] = []
        var requestKeys: [CacheKey] = []
        var requestedKeys: Set<CacheKey> = []

        for (index, item) in items.enumerated() where !item.isEmpty {
            if applyTerminology,
               let glossaryHit = TranslationTerminology.resolveGlossary(
                   text: item,
                   targetIsChinese: targetIsChinese,
                   domain: domain
               ) {
                outputs[index] = glossaryHit
                continue
            }

            let hasHan = PixelColorSampler.containsHan(item)
            let hasLatin = PixelColorSampler.containsLatin(item)
            let segments = hasHan && hasLatin
                ? mixedSegments(in: item)
                : [TranslationTextSegment(text: item, containsHan: hasHan, containsLatin: hasLatin)]
            segmentsByBlock[index] = segments

            for (segmentIndex, segment) in segments.enumerated() {
                let canonical = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !canonical.isEmpty else { continue }
                let needsTranslation = dstIsEn ? segment.containsHan : segment.containsLatin
                guard needsTranslation else { continue }
                blocksToRefine.insert(index)
                let location = TranslationSegmentLocation(block: index, segment: segmentIndex)

                if applyTerminology && TranslationTerminology.isEntirelyProtected(segment.text) {
                    continue
                }
                if applyTerminology,
                   let hit = TranslationTerminology.resolveGlossary(
                       text: segment.text,
                       targetIsChinese: targetIsChinese,
                       domain: domain
                   ) {
                    directSegmentOutputs[location] = hit
                    continue
                }

                let key = CacheKey(sourceID: src.minimalIdentifier, targetID: dst.minimalIdentifier, domain: domain, text: canonical)
                if let cached = translationCache.value(forKey: key) {
                    translatedByKey[key] = cached
                    continue
                }
                if requestedKeys.insert(key).inserted {
                    let attributed = applyTerminology
                        ? TranslationTerminology.attributedSourceForTranslation(canonical, targetIsChinese: targetIsChinese)
                        : nil
                    requestKeys.append(key)
                    reqs.append(RequestSpec(plainText: canonical, attributedText: attributed, clientID: String(reqs.count)))
                }
            }
        }

        if reqs.isEmpty {
            return finishTranslationBlocks(
                outputs: outputs,
                items: items,
                segmentsByBlock: segmentsByBlock,
                directSegmentOutputs: directSegmentOutputs,
                translatedByKey: translatedByKey,
                blocksToRefine: blocksToRefine,
                applyTerminology: applyTerminology,
                targetIsChinese: targetIsChinese,
                domain: domain,
                start: start
            )
        }

        if let override = testTranslatorOverride {
            let reqTexts = reqs.map(\.plainText)
            let translated: [String]
            if let timeout = translationTimeoutOverride {
                translated = try await withTranslationTimeout(timeout) {
                    try await override(reqTexts, src, dst)
                }
            } else {
                translated = try await override(reqTexts, src, dst)
            }
            for (offset, key) in requestKeys.enumerated() {
                let value = translated.indices.contains(offset) ? translated[offset] : key.text
                translatedByKey[key] = value
                _ = translationCache.insert(value, forKey: key, ifGeneration: startGen)
            }
            return finishTranslationBlocks(
                outputs: outputs,
                items: items,
                segmentsByBlock: segmentsByBlock,
                directSegmentOutputs: directSegmentOutputs,
                translatedByKey: translatedByKey,
                blocksToRefine: blocksToRefine,
                applyTerminology: applyTerminology,
                targetIsChinese: targetIsChinese,
                domain: domain,
                start: start
            )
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

        let responses = try await executeTranslations(
            reqs: reqs,
            source: src,
            target: dst,
            preferHighFidelity: selection.strategy == .highFidelity
        )
        let byID = Dictionary(responses.compactMap { response in
            response.clientID.map { ($0, response.text) }
        }, uniquingKeysWith: { $1 })
        for (offset, key) in requestKeys.enumerated() {
            let value = byID[String(offset)] ?? (responses.indices.contains(offset) ? responses[offset].text : key.text)
            translatedByKey[key] = value
            _ = translationCache.insert(value, forKey: key, ifGeneration: startGen)
        }
        return finishTranslationBlocks(
            outputs: outputs,
            items: items,
            segmentsByBlock: segmentsByBlock,
            directSegmentOutputs: directSegmentOutputs,
            translatedByKey: translatedByKey,
            blocksToRefine: blocksToRefine,
            applyTerminology: applyTerminology,
            targetIsChinese: targetIsChinese,
            domain: domain,
            start: start
        )
    }

    private static func finishTranslationBlocks(
        outputs: [String],
        items: [String],
        segmentsByBlock: [Int: [TranslationTextSegment]],
        directSegmentOutputs: [TranslationSegmentLocation: String],
        translatedByKey: [CacheKey: String],
        blocksToRefine: Set<Int>,
        applyTerminology: Bool,
        targetIsChinese: Bool,
        domain: TranslationDomain,
        start: ContinuousClock.Instant
    ) -> TranslationBatchResult {
        let targetIsEnglish = !targetIsChinese
        let sourceID = (targetIsEnglish ? zhHans : enUS).minimalIdentifier
        let targetID = (targetIsEnglish ? enUS : zhHans).minimalIdentifier
        var outputs = outputs
        for (blockIndex, segments) in segmentsByBlock {
            var joined = ""
            for (segmentIndex, segment) in segments.enumerated() {
                let location = TranslationSegmentLocation(block: blockIndex, segment: segmentIndex)
                let canonical = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let needsTranslation = targetIsEnglish ? segment.containsHan : segment.containsLatin
                var translated: String?
                if !canonical.isEmpty && needsTranslation {
                    if applyTerminology && TranslationTerminology.isEntirelyProtected(segment.text) {
                        translated = nil
                    } else if let direct = directSegmentOutputs[location] {
                        translated = direct
                    } else {
                        let key = CacheKey(sourceID: sourceID, targetID: targetID, domain: domain, text: canonical)
                        translated = translatedByKey[key]
                    }
                }
                if let translated {
                    joined += preserveEdgeWhitespace(original: segment.text, replacement: translated)
                } else {
                    joined += segment.text
                }
            }
            outputs[blockIndex] = applyTerminology && blocksToRefine.contains(blockIndex)
                ? TranslationTerminology.postProcess(
                    translated: joined,
                    source: items[blockIndex],
                    targetIsChinese: targetIsChinese,
                    domain: domain
                )
                : joined
        }
        return TranslationBatchResult(
            translatedTexts: outputs,
            status: "已完成原图分段离线翻译",
            elapsed: start.duration(to: .now)
        )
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

    private static func preserveEdgeWhitespace(original: String, replacement: String) -> String {
        let leading = original.prefix(while: { $0.isWhitespace })
        let trailing = String(original.reversed().prefix(while: { $0.isWhitespace }).reversed())
        return "\(leading)\(replacement)\(trailing)"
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

    private static func translateCancellably(
        session: TranslationSession,
        requests: [TranslationSession.Request]
    ) async throws -> [TranslationSession.Response] {
        try await withTaskCancellationHandler {
            try await session.translations(from: requests)
        } onCancel: {
            session.cancel()
        }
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
                let responses = try await translateCancellably(session: session, requests: builtRequests)
                return responses.map { TranslatedPair(clientID: $0.clientIdentifier, text: $0.targetText) }
            } catch {
                guard !Task.isCancelled, isTransientXPCInterruption(error) else {
                    throw error
                }
                try await Task.sleep(for: .milliseconds(180))
                try Task.checkCancellation()
                let retrySession = makeTranslationSession(source: source, target: target, preferHighFidelity: preferHighFidelity)
                let responses = try await translateCancellably(session: retrySession, requests: builtRequests)
                return responses.map { TranslatedPair(clientID: $0.clientIdentifier, text: $0.targetText) }
            }
        }
    }

    internal static func withTranslationTimeout<T: Sendable>(
        _ timeout: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withHardTimeout(timeout, timeoutError: TranslationServiceError.timedOut, operation: operation)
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
