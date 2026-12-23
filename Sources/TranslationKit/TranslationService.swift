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

public enum TranslationStrategyOverride: Sendable {
    case highFidelity, lowLatency

    fileprivate var sessionStrategy: TranslationSession.Strategy {
        self == .highFidelity ? .highFidelity : .lowLatency
    }
}

struct StreamingTranslationRequest: Sendable {
    let offset: Int
    let text: String
}

struct StreamingTranslationEvent: Sendable {
    let offset: Int
    let text: String
}

public enum TranslationService {
    private struct CacheKey: Hashable, Sendable {
        let sourceID: String
        let targetID: String
        let text: String
    }
    private static let enUS = Locale.Language(identifier: "en-US")
    private static let translationCache = LRUCache<CacheKey, String>(capacity: 256)
    @TaskLocal internal static var testTranslatorOverride: (@Sendable ([String], Locale.Language, Locale.Language) async throws -> [String])? = nil
    @TaskLocal internal static var languageAvailabilityOverride: (@Sendable (Locale.Language, Locale.Language) async -> (strategy: TranslationSession.Strategy?, status: LanguageAvailability.Status))? = nil
    @TaskLocal internal static var translationTimeoutOverride: Duration? = nil
    @TaskLocal internal static var enableTerminologyWithTestOverride: Bool = false
    @TaskLocal internal static var streamingTranslatorOverride: (@Sendable ([StreamingTranslationRequest]) -> AsyncThrowingStream<StreamingTranslationEvent, Error>)? = nil
    @TaskLocal public static var backendOverride: (any TranslationBackend)? = nil
    @TaskLocal private static var translationStrategyOverride: TranslationStrategyOverride? = nil

    nonisolated(nonsending) public static func withTranslationStrategyOverride<T: Sendable>(
        _ strategy: TranslationStrategyOverride,
        operation: nonisolated(nonsending) () async throws -> T
    ) async rethrows -> T {
        try await $translationStrategyOverride.withValue(strategy) {
            try await operation()
        }
    }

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
            ? "已整句翻译中英混排文本，并通过系统属性保留受保护内容"
            : "已调用本地语言包完成翻译"
        return TranslationPOCResult(status: status, translatedText: batch.translatedTexts.first ?? text, elapsed: batch.elapsed)
    }

    @concurrent
    public static func translateBlocks(_ texts: [String], direction: TranslationDirection = .automatic) async throws -> TranslationBatchResult {
        if backendOverride != nil || FeatureFlags.shared.isEnabled(.translationUnifiedStreaming) {
            return try await translateBlocksStreaming(texts, direction: direction, onProgress: { _, _ in })
        }
        let start = ContinuousClock.now
        let startGeneration = translationCache.generation
        let prepared = try prepareBatch(texts, direction: direction)
        var outputs = prepared.items.indices.map { prepared.available[$0] ?? prepared.items[$0] }

        if !prepared.requests.isEmpty {
            if let override = testTranslatorOverride {
                let requestTexts = prepared.requests.map(\.plainText)
                let translated: [String]
                if let timeout = translationTimeoutOverride {
                    translated = try await withTranslationTimeout(timeout) {
                        try await override(requestTexts, prepared.source, prepared.target)
                    }
                } else {
                    translated = try await override(requestTexts, prepared.source, prepared.target)
                }
                for offset in prepared.requests.indices {
                    let value = translated.indices.contains(offset) ? translated[offset] : prepared.requestKeys[offset].text
                    applyTranslation(
                        value, offset: offset, prepared: prepared, outputs: &outputs, startGeneration: startGeneration
                    )
                }
            } else {
                let selection = try await resolvedStrategyAndStatus(source: prepared.source, target: prepared.target)
                switch selection.status {
                case .installed: break
                case .supported:
                    return TranslationBatchResult(translatedTexts: [], status: "系统支持该语言对，但语言包尚未安装，请先下载语言包后重试", elapsed: nil, requiresDownload: true, sourceLanguage: prepared.source, targetLanguage: prepared.target)
                case .unsupported:
                    throw TranslationServiceError.unavailable("系统不支持该语言对")
                @unknown default:
                    throw TranslationServiceError.unavailable("系统返回未知语言可用性状态")
                }
                let responses = try await executeTranslations(
                    reqs: prepared.requests,
                    source: prepared.source,
                    target: prepared.target,
                    preferHighFidelity: selection.strategy == .highFidelity
                )
                let byID = Dictionary(responses.compactMap { response in
                    response.clientID.map { ($0, response.text) }
                }, uniquingKeysWith: { $1 })
                for offset in prepared.requests.indices {
                    let value = byID[String(offset)] ?? (responses.indices.contains(offset) ? responses[offset].text : prepared.requestKeys[offset].text)
                    applyTranslation(
                        value, offset: offset, prepared: prepared, outputs: &outputs, startGeneration: startGeneration
                    )
                }
            }
        }
        return batchResult(prepared: prepared, outputs: outputs, start: start)
    }

    @concurrent
    public static func translateBlocksStreaming(
        _ texts: [String],
        direction: TranslationDirection = .automatic,
        onProgress: @Sendable @escaping ([String], Set<Int>) async -> Void
    ) async throws -> TranslationBatchResult {
        let start = ContinuousClock.now
        let startGeneration = translationCache.generation
        let prepared = try prepareBatch(texts, direction: direction)
        var outputs = prepared.items
        var completedIndices = Set<Int>()
        for index in prepared.items.indices {
            if let value = prepared.available[index] {
                outputs[index] = value
                completedIndices.insert(index)
            }
        }
        if !completedIndices.isEmpty {
            await onProgress(outputs, completedIndices)
        }
        if prepared.requests.isEmpty {
            return batchResult(prepared: prepared, outputs: outputs, start: start)
        }

        let useUnifiedBackend = backendOverride != nil || FeatureFlags.shared.isEnabled(.translationUnifiedStreaming)
        let activeBackend: (any TranslationBackend)? = (useUnifiedBackend && testTranslatorOverride == nil && streamingTranslatorOverride == nil)
            ? (backendOverride ?? AppleTranslationBackend())
            : nil

        let selection: (strategy: TranslationSession.Strategy?, status: LanguageAvailability.Status)?
        if let activeBackend, languageAvailabilityOverride == nil {
            let timeout = translationTimeoutOverride ?? .seconds(10)
            let avail = try await withTranslationTimeout(timeout) {
                try await activeBackend.availability(from: prepared.source, to: prepared.target)
            }
            switch avail {
            case .installed(let preferHighFidelity):
                selection = (preferHighFidelity ? .highFidelity : nil, .installed)
            case .supported:
                return TranslationBatchResult(translatedTexts: [], status: "系统支持该语言对，但语言包尚未安装，请先下载语言包后重试", elapsed: nil, requiresDownload: true, sourceLanguage: prepared.source, targetLanguage: prepared.target)
            case .unsupported:
                throw TranslationServiceError.unavailable("系统不支持该语言对")
            }
        } else if testTranslatorOverride == nil && streamingTranslatorOverride == nil {
            let resolved = try await resolvedStrategyAndStatus(source: prepared.source, target: prepared.target)
            switch resolved.status {
            case .installed: break
            case .supported:
                return TranslationBatchResult(translatedTexts: [], status: "系统支持该语言对，但语言包尚未安装，请先下载语言包后重试", elapsed: nil, requiresDownload: true, sourceLanguage: prepared.source, targetLanguage: prepared.target)
            case .unsupported:
                throw TranslationServiceError.unavailable("系统不支持该语言对")
            @unknown default:
                throw TranslationServiceError.unavailable("系统返回未知语言可用性状态")
            }
            selection = resolved
        } else {
            selection = nil
        }

        let state = StreamingProgressState(
            outputs: outputs,
            completedIndices: completedIndices,
            pendingOffsets: Set(prepared.requests.indices)
        )

        @Sendable func receive(offset: Int, translated: String) async {
            guard prepared.requests.indices.contains(offset), state.pendingOffsets.contains(offset) else { return }
            applyTranslation(
                translated, offset: offset, prepared: prepared, outputs: &state.outputs, startGeneration: startGeneration
            )
            state.pendingOffsets.remove(offset)
            let key = prepared.requestKeys[offset]
            for index in prepared.indicesByKey[key] ?? [] {
                state.completedIndices.insert(index)
            }
            await onProgress(state.outputs, state.completedIndices)
        }

        let activeStreamingOverride = streamingTranslatorOverride
        let activeTestOverride = testTranslatorOverride
        return try await withTranslationTimeout(translationTimeoutOverride ?? .seconds(20)) {
            while !state.pendingOffsets.isEmpty {
                let offsets = state.pendingOffsets.sorted()
                let requests = offsets.map { prepared.requests[$0].makeRequest() }
                do {
                    if let override = activeStreamingOverride {
                        let events = override(offsets.map { StreamingTranslationRequest(offset: $0, text: prepared.requests[$0].plainText) })
                        for try await event in events {
                            try Task.checkCancellation()
                            await receive(offset: event.offset, translated: event.text)
                        }
                    } else if let override = activeTestOverride {
                        let translated = try await override(offsets.map { prepared.requests[$0].plainText }, prepared.source, prepared.target)
                        for (position, offset) in offsets.enumerated() {
                            try Task.checkCancellation()
                            let value = translated.indices.contains(position) ? translated[position] : prepared.requestKeys[offset].text
                            await receive(offset: offset, translated: value)
                        }
                    } else if let activeBackend {
                        let backendRequests = offsets.map { offset in
                            let req = prepared.requests[offset]
                            return TranslationBackendRequest(
                                offset: offset,
                                plainText: req.plainText,
                                attributedText: req.attributedText,
                                clientID: req.clientID
                            )
                        }
                        let preferHF = (translationStrategyOverride?.sessionStrategy ?? selection?.strategy) == .highFidelity
                        let stream = activeBackend.translateStreaming(
                            requests: backendRequests,
                            source: prepared.source,
                            target: prepared.target,
                            preferHighFidelity: preferHF
                        )
                        for try await event in stream {
                            try Task.checkCancellation()
                            await receive(offset: event.offset, translated: event.text)
                        }
                    } else {
                        let session = makeTranslationSession(
                            source: prepared.source,
                            target: prepared.target,
                            strategy: selection?.strategy == .highFidelity ? .highFidelity : nil
                        )
                        try await withTaskCancellationHandler {
                            for try await response in session.translate(batch: requests) {
                                try Task.checkCancellation()
                                guard let clientID = response.clientIdentifier, let offset = Int(clientID) else { continue }
                                await receive(offset: offset, translated: response.targetText)
                            }
                        } onCancel: {
                            session.cancel()
                        }
                    }
                } catch {
                    guard !Task.isCancelled, !state.hasRetried, isTransientXPCInterruption(error) else { throw error }
                    state.hasRetried = true
                    try await Task.sleep(for: .milliseconds(180))
                    try Task.checkCancellation()
                    continue
                }
                try Task.checkCancellation()
                if !state.pendingOffsets.isEmpty {
                    for offset in state.pendingOffsets.sorted() {
                        await receive(offset: offset, translated: prepared.requestKeys[offset].text)
                    }
                }
            }
            return batchResult(prepared: prepared, outputs: state.outputs, start: start)
        }
    }

    private struct PreparedBatch: Sendable {
        let items: [String]
        let source: Locale.Language
        let target: Locale.Language
        let applyTerminology: Bool
        let available: [String?]
        let requests: [RequestSpec]
        let requestKeys: [CacheKey]
        let indicesByKey: [CacheKey: [Int]]
    }

    private final class StreamingProgressState: @unchecked Sendable {
        var outputs: [String]
        var completedIndices: Set<Int>
        var pendingOffsets: Set<Int>
        var hasRetried = false

        init(outputs: [String], completedIndices: Set<Int>, pendingOffsets: Set<Int>) {
            self.outputs = outputs
            self.completedIndices = completedIndices
            self.pendingOffsets = pendingOffsets
        }
    }

    private static func prepareBatch(_ texts: [String], direction: TranslationDirection) throws -> PreparedBatch {
        let items = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let combined = items.filter { !$0.isEmpty }.joined(separator: "\n")
        guard !combined.isEmpty else { throw TranslationServiceError.emptyText }
        let (source, target) = direction.languages(for: combined)
        let targetIsChinese = target != enUS
        let applyTerminology = (testTranslatorOverride == nil && streamingTranslatorOverride == nil) || enableTerminologyWithTestOverride
        var available = [String?](repeating: nil, count: items.count)
        var requests: [RequestSpec] = []
        var requestKeys: [CacheKey] = []
        var indicesByKey: [CacheKey: [Int]] = [:]
        var requestedKeys: Set<CacheKey> = []

        for (index, item) in items.enumerated() {
            guard !item.isEmpty else {
                available[index] = item
                continue
            }
            let encodedText: String
            let attributed: AttributedString?
            let placeholders: [ProtectedPlaceholder]
            if applyTerminology {
                switch TranslationTerminology.prepareTranslationSource(item, targetIsChinese: targetIsChinese) {
                case .skip:
                    available[index] = item
                    continue
                case .plain:
                    encodedText = item
                    attributed = nil
                    placeholders = []
                case .attributed(let source):
                    encodedText = source.encodedText
                    attributed = source.attributedText
                    placeholders = source.placeholders
                }
            } else {
                guard targetIsChinese ? PixelColorSampler.containsLatin(item) : PixelColorSampler.containsHan(item) else {
                    available[index] = item
                    continue
                }
                encodedText = item
                attributed = nil
                placeholders = []
            }
            let key = CacheKey(sourceID: source.minimalIdentifier, targetID: target.minimalIdentifier, text: item)
            indicesByKey[key, default: []].append(index)
            if let cached = translationCache.value(forKey: key) {
                available[index] = applyTerminology
                    ? TranslationTerminology.postProcess(translated: cached, source: item, targetIsChinese: targetIsChinese)
                    : cached
            } else if requestedKeys.insert(key).inserted {
                requestKeys.append(key)
                requests.append(RequestSpec(
                    plainText: encodedText,
                    attributedText: attributed,
                    placeholders: placeholders,
                    clientID: String(requests.count)
                ))
            }
        }
        return PreparedBatch(
            items: items, source: source, target: target, applyTerminology: applyTerminology,
            available: available, requests: requests, requestKeys: requestKeys, indicesByKey: indicesByKey
        )
    }

    private struct RequestSpec: Sendable {
        let plainText: String
        let attributedText: AttributedString?
        let placeholders: [ProtectedPlaceholder]
        let clientID: String

        func makeRequest() -> TranslationSession.Request {
            if let attributedText {
                return TranslationSession.Request(sourceText: attributedText, clientIdentifier: clientID)
            }
            return TranslationSession.Request(sourceText: plainText, clientIdentifier: clientID)
        }
    }

    private static func restoreAndCache(
        _ translated: String,
        request: RequestSpec,
        key: CacheKey,
        startGeneration: UInt64
    ) -> String? {
        let restored = request.placeholders.isEmpty
            ? translated
            : TranslationTerminology.restoreProtectedPlaceholders(in: translated, placeholders: request.placeholders)
        guard let restored else { return nil }
        _ = translationCache.insert(restored, forKey: key, ifGeneration: startGeneration)
        return restored
    }

    private static func applyTranslation(
        _ translated: String,
        offset: Int,
        prepared: PreparedBatch,
        outputs: inout [String],
        startGeneration: UInt64
    ) {
        let key = prepared.requestKeys[offset]
        let restored = restoreAndCache(
            translated, request: prepared.requests[offset], key: key, startGeneration: startGeneration
        )
        for index in prepared.indicesByKey[key] ?? [] {
            guard let restored else {
                outputs[index] = prepared.items[index]
                continue
            }
            outputs[index] = prepared.applyTerminology
                ? TranslationTerminology.postProcess(
                    translated: restored, source: prepared.items[index], targetIsChinese: prepared.target != enUS
                )
                : restored
        }
    }

    private static func batchResult(
        prepared: PreparedBatch,
        outputs: [String],
        start: ContinuousClock.Instant
    ) -> TranslationBatchResult {
        TranslationBatchResult(
            translatedTexts: outputs,
            status: "已完成原图整句离线翻译",
            elapsed: start.duration(to: .now)
        )
    }

    private static func makeTranslationSession(
        source: Locale.Language,
        target: Locale.Language,
        strategy: TranslationSession.Strategy?
    ) -> TranslationSession {
        if let strategy = translationStrategyOverride?.sessionStrategy ?? strategy {
            return TranslationSession(installedSource: source, target: target, preferredStrategy: strategy)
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
    ) async throws -> [(clientID: String?, text: String)] {
        let timeout = translationTimeoutOverride ?? .seconds(20)
        return try await withTranslationTimeout(timeout) {
            let builtRequests = reqs.map { $0.makeRequest() }
            do {
                let session = makeTranslationSession(
                    source: source,
                    target: target,
                    strategy: preferHighFidelity ? .highFidelity : nil
                )
                let responses = try await translateCancellably(session: session, requests: builtRequests)
                return responses.map { (clientID: $0.clientIdentifier, text: $0.targetText) }
            } catch {
                guard !Task.isCancelled, isTransientXPCInterruption(error) else {
                    throw error
                }
                try await Task.sleep(for: .milliseconds(180))
                try Task.checkCancellation()
                let retrySession = makeTranslationSession(
                    source: source,
                    target: target,
                    strategy: preferHighFidelity ? .highFidelity : nil
                )
                let responses = try await translateCancellably(session: retrySession, requests: builtRequests)
                return responses.map { (clientID: $0.clientIdentifier, text: $0.targetText) }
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
