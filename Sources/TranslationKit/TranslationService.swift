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
            return PixelColorSampler.containsHan(text)
                ? (Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "en-US"))
                : (Locale.Language(identifier: "en-US"), Locale.Language(identifier: "zh-Hans"))
        }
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
    public var errorDescription: String? {
        switch self {
        case .emptyText:
            return "没有可翻译的文字"
        case .unavailable(let r, _, _):
            return r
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
        let text: String
    }
    private static let enUS = Locale.Language(identifier: "en-US")
    private static let zhHans = Locale.Language(identifier: "zh-Hans")
    private static let translationCache = LRUCache<CacheKey, String>(capacity: 256)
    @TaskLocal internal static var testTranslatorOverride: (@Sendable ([String], Locale.Language, Locale.Language) async throws -> [String])? = nil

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
        var (src, dst) = direction.languages(for: combined)
        if direction == .automatic {
            if dst == enUS && !PixelColorSampler.containsHan(combined) {
                src = enUS
                dst = zhHans
            } else if dst == zhHans && !PixelColorSampler.containsLatin(combined) && PixelColorSampler.containsHan(combined) {
                src = zhHans
                dst = enUS
            }
        }

        let dstIsEn = dst == enUS
        var outputs = Array(repeating: "", count: texts.count)
        var reqs: [TranslationSession.Request] = []
        var meta: [(index: Int, key: CacheKey)] = []
        var mixedIndices: [Int] = []

        for (i, item) in items.enumerated() where !item.isEmpty {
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
            let key = CacheKey(sourceID: src.minimalIdentifier, targetID: dst.minimalIdentifier, text: item)
            if let hit = translationCache.value(forKey: key) {
                outputs[i] = hit
                continue
            }
            reqs.append(TranslationSession.Request(sourceText: item, clientIdentifier: String(reqs.count)))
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

        if let override = testTranslatorOverride {
            if !reqs.isEmpty {
                let translated = try await override(reqs.map(\.sourceText), src, dst)
                for (offset, entry) in meta.enumerated() {
                    let value = translated.indices.contains(offset) ? translated[offset] : entry.key.text
                    outputs[entry.index] = value
                    _ = translationCache.insert(value, forKey: entry.key, ifGeneration: startGen)
                }
            }
            for i in mixedIndices {
                outputs[i] = try await translateMixedText(items[i], target: dst, session: nil, override: override, startGen: startGen)
            }
            return TranslationBatchResult(translatedTexts: outputs, status: "已完成原图分段离线翻译", elapsed: start.duration(to: .now))
        }

        let selection = await resolvedStrategyAndStatus(source: src, target: dst)
        switch selection.status {
        case .installed: break
        case .supported:
            return TranslationBatchResult(translatedTexts: [], status: "系统支持该语言对，但语言包尚未安装，请先下载语言包后重试", elapsed: nil, requiresDownload: true, sourceLanguage: src, targetLanguage: dst)
        case .unsupported:
            throw TranslationServiceError.unavailable("系统不支持该语言对")
        @unknown default:
            throw TranslationServiceError.unavailable("系统返回未知语言可用性状态")
        }

        let session = selection.strategy.map { TranslationSession(installedSource: src, target: dst, preferredStrategy: $0) }
            ?? TranslationSession(installedSource: src, target: dst)

        if !reqs.isEmpty {
            let responses = try await session.translations(from: reqs)
            let byID = Dictionary(responses.compactMap { r in r.clientIdentifier.map { ($0, r.targetText) } }, uniquingKeysWith: { $1 })
            for (offset, entry) in meta.enumerated() {
                let translated = byID[String(offset)] ?? (responses.indices.contains(offset) ? responses[offset].targetText : entry.key.text)
                outputs[entry.index] = translated
                _ = translationCache.insert(translated, forKey: entry.key, ifGeneration: startGen)
            }
        }
        for i in mixedIndices {
            outputs[i] = try await translateMixedText(items[i], target: dst, session: session, override: nil, startGen: startGen)
        }
        return TranslationBatchResult(translatedTexts: outputs, status: "已完成原图分段离线翻译", elapsed: start.duration(to: .now))
    }

    @inline(__always)
    private static func isCJKPunctuationScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F, 0xFF01...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65,
             0x2014, 0x2018, 0x2019, 0x201C, 0x201D, 0x2026, 0x00B7:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isOpeningCJKPunctuationScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x300A, 0x300C, 0x300E, 0x3010, 0x3014, 0xFF08, 0x201C, 0x2018:
            return true
        default:
            return false
        }
    }

    public static func mixedSegments(in text: String) -> [TranslationTextSegment] {
        let scalars = text.unicodeScalars
        guard !scalars.isEmpty else { return [] }
        var result: [TranslationTextSegment] = []
        var segStart = scalars.startIndex
        var currentHan: Bool?
        var currentLatin = false

        var idx = scalars.startIndex
        while idx < scalars.endIndex {
            let s = scalars[idx]
            let nextIdx = scalars.index(after: idx)
            let isOpeningBeforeHan = isOpeningCJKPunctuationScalar(s)
                && nextIdx < scalars.endIndex
                && PixelColorSampler.isHanScalar(scalars[nextIdx])
            let isHan = PixelColorSampler.isHanScalar(s) || isOpeningBeforeHan
            if let cur = currentHan {
                let keepCJKPunctuation = cur && isCJKPunctuationScalar(s)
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

    private static func translateMixedText(
        _ text: String,
        target: Locale.Language,
        session: TranslationSession?,
        override: (@Sendable ([String], Locale.Language, Locale.Language) async throws -> [String])?,
        startGen: UInt64
    ) async throws -> String {
        let segs = mixedSegments(in: text)
        let dstIsEn = target == enUS
        let srcLang = dstIsEn ? zhHans : enUS
        let srcID = srcLang.minimalIdentifier
        let dstID = target.minimalIdentifier
        var outs = segs.map(\.text)
        var reqs: [TranslationSession.Request] = []
        var reqIndices: [Int] = []
        for (i, seg) in segs.enumerated() where !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ((dstIsEn && seg.containsHan) || (!dstIsEn && seg.containsLatin)) {
            let key = CacheKey(sourceID: srcID, targetID: dstID, text: seg.text)
            if let hit = translationCache.value(forKey: key) {
                outs[i] = hit
            } else {
                reqs.append(TranslationSession.Request(sourceText: seg.text, clientIdentifier: String(reqs.count)))
                reqIndices.append(i)
            }
        }
        if !reqs.isEmpty {
            if let override {
                let translated = try await override(reqs.map(\.sourceText), srcLang, target)
                for (offset, segIdx) in reqIndices.enumerated() {
                    let original = segs[segIdx].text
                    let value = translated.indices.contains(offset) ? translated[offset] : original
                    outs[segIdx] = value
                    _ = translationCache.insert(value, forKey: CacheKey(sourceID: srcID, targetID: dstID, text: original), ifGeneration: startGen)
                }
            } else if let session {
                let responses = try await session.translations(from: reqs)
                let byID = Dictionary(responses.compactMap { r in r.clientIdentifier.map { ($0, r.targetText) } }, uniquingKeysWith: { $1 })
                for (offset, segIdx) in reqIndices.enumerated() {
                    let original = segs[segIdx].text
                    let translated = byID[String(offset)] ?? (responses.indices.contains(offset) ? responses[offset].targetText : original)
                    outs[segIdx] = translated
                    _ = translationCache.insert(translated, forKey: CacheKey(sourceID: srcID, targetID: dstID, text: original), ifGeneration: startGen)
                }
            }
        }
        return outs.joined()
    }

    private static func resolvedStrategyAndStatus(source: Locale.Language, target: Locale.Language) async -> (strategy: TranslationSession.Strategy?, status: LanguageAvailability.Status) {
        if await LanguageAvailability(preferredStrategy: .highFidelity).status(from: source, to: target) == .installed {
            return (.highFidelity, .installed)
        }
        return (nil, await LanguageAvailability().status(from: source, to: target))
    }
}
