import Foundation
import Translation

public enum TranslationDirection: Sendable, Hashable {
    case automatic
    case englishToChinese
    case chineseToEnglish

    public func languages(for text: String) -> (source: Locale.Language, target: Locale.Language) {
        switch self {
        case .englishToChinese:
            return (Locale.Language(identifier: "en-US"), Locale.Language(identifier: "zh-Hans"))
        case .chineseToEnglish:
            return (Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "en-US"))
        case .automatic:
            return text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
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
    public let sourceLanguage: Locale.Language?
    public let targetLanguage: Locale.Language?

    public init(
        status: String,
        translatedText: String?,
        elapsed: Duration?,
        requiresDownload: Bool = false,
        sourceLanguage: Locale.Language? = nil,
        targetLanguage: Locale.Language? = nil
    ) {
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
        case .emptyText: "没有可翻译的文字"
        case .unavailable(let reason, _, _): reason
        }
    }
}

private struct TranslationTextSegment {
    let text: String
    let containsHan: Bool
    let containsLatin: Bool
}

public enum TranslationService {
    @concurrent
    public static func translate(
        _ text: String,
        direction: TranslationDirection = .automatic
    ) async throws -> TranslationPOCResult {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranslationServiceError.emptyText
        }
        let languages = direction.languages(for: text)
        let containsHan = text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        let containsLatin = text.range(of: #"\p{Latin}"#, options: .regularExpression) != nil
        guard containsHan && containsLatin else {
            return try await translateUniform(
                text,
                source: languages.source,
                target: languages.target
            )
        }

        let start = ContinuousClock.now
        var output = ""
        for segment in mixedSegments(in: text) {
            if segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                output += segment.text
            } else if languages.target == Locale.Language(identifier: "en-US"), segment.containsHan {
                output += try await translatedSegment(
                    segment.text,
                    source: Locale.Language(identifier: "zh-Hans"),
                    target: languages.target
                )
            } else if languages.target == Locale.Language(identifier: "zh-Hans"), segment.containsLatin {
                output += try await translatedSegment(
                    segment.text,
                    source: Locale.Language(identifier: "en-US"),
                    target: languages.target
                )
            } else {
                output += segment.text
            }
        }
        return TranslationPOCResult(
            status: "已按原始语言分段翻译中英混排文本，并保留标识符与数字",
            translatedText: output,
            elapsed: start.duration(to: .now)
        )
    }

    @concurrent
    public static func translateEnglishToSimplifiedChinese(
        _ text: String
    ) async throws -> TranslationPOCResult {
        try await translate(text, direction: .englishToChinese)
    }

    @concurrent
    private static func translatedSegment(
        _ text: String,
        source: Locale.Language,
        target: Locale.Language
    ) async throws -> String {
        let result = try await translateUniform(text, source: source, target: target)
        guard let translated = result.translatedText else {
            throw TranslationServiceError.unavailable(
                result.status,
                source: source,
                target: target
            )
        }
        return translated
    }

    @concurrent
    private static func translateUniform(
        _ text: String,
        source: Locale.Language,
        target: Locale.Language
    ) async throws -> TranslationPOCResult {
        let availability = await LanguageAvailability().status(from: source, to: target)
        switch availability {
        case .installed:
            let start = ContinuousClock.now
            let session = TranslationSession(installedSource: source, target: target)
            let response = try await session.translate(text)
            return TranslationPOCResult(
                status: "已调用本地语言包完成翻译",
                translatedText: response.targetText,
                elapsed: start.duration(to: .now)
            )
        case .supported:
            return TranslationPOCResult(
                status: "系统支持该语言对，但语言包尚未安装，请先下载语言包后重试",
                translatedText: nil,
                elapsed: nil,
                requiresDownload: true,
                sourceLanguage: source,
                targetLanguage: target
            )
        case .unsupported:
            return TranslationPOCResult(
                status: "系统不支持该语言对",
                translatedText: nil,
                elapsed: nil
            )
        @unknown default:
            return TranslationPOCResult(
                status: "系统返回未知语言可用性状态",
                translatedText: nil,
                elapsed: nil
            )
        }
    }

    private static func mixedSegments(in text: String) -> [TranslationTextSegment] {
        var result: [TranslationTextSegment] = []
        var current = ""
        var currentIsHan: Bool?
        for character in text {
            let value = String(character)
            let isHan = value.range(of: #"\p{Han}"#, options: .regularExpression) != nil
            if let currentIsHan, currentIsHan != isHan {
                result.append(TranslationTextSegment(
                    text: current,
                    containsHan: currentIsHan,
                    containsLatin: current.range(of: #"\p{Latin}"#, options: .regularExpression) != nil
                ))
                current = ""
            }
            current.append(character)
            currentIsHan = isHan
        }
        if !current.isEmpty, let currentIsHan {
            result.append(TranslationTextSegment(
                text: current,
                containsHan: currentIsHan,
                containsLatin: current.range(of: #"\p{Latin}"#, options: .regularExpression) != nil
            ))
        }
        return result
    }
}
