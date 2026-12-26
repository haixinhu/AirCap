import CoreFoundationKit
import CoreGraphics
import CoreML
import CoreText
import Foundation
import os
import Vision

public struct OCRTextToken: Sendable, Equatable {
    public let text: String
    /// Top-left normalized coordinates in image space (0...1)
    public let normalizedRect: CGRect

    public init(text: String, normalizedRect: CGRect) {
        self.text = text
        self.normalizedRect = normalizedRect
    }
}

public enum OCRTextBlockRole: String, Sendable, Equatable {
    case heading
    case body
    case caption
}

public struct OCRTextObservation: Sendable, Equatable {
    public let text: String
    /// Top-left normalized coordinates in image space (0...1)
    public let normalizedRect: CGRect
    public let tokens: [OCRTextToken]
    public let confidence: Float
    internal var mergedSourceCount = 1

    public init(text: String, normalizedRect: CGRect, tokens: [OCRTextToken] = [], confidence: Float = 1.0) {
        self.text = text
        self.normalizedRect = normalizedRect
        self.tokens = tokens
        self.confidence = confidence
    }

    public static func == (lhs: OCRTextObservation, rhs: OCRTextObservation) -> Bool {
        lhs.text == rhs.text
            && lhs.normalizedRect == rhs.normalizedRect
            && lhs.tokens == rhs.tokens
            && lhs.confidence == rhs.confidence
    }
}

public struct OCRTextBlock: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let sourceText: String
    public let normalizedRect: CGRect
    public let lineCount: Int
    public let sourceObservationCount: Int
    public let columnNormalizedMinX: Double
    public let columnNormalizedMaxX: Double
    public let lineRects: [CGRect]
    public let role: OCRTextBlockRole

    public init(
        id: UUID = UUID(),
        sourceText: String,
        normalizedRect: CGRect,
        lineCount: Int,
        sourceObservationCount: Int? = nil,
        columnNormalizedMinX: Double = 0.0,
        columnNormalizedMaxX: Double = 1.0,
        lineRects: [CGRect] = [],
        role: OCRTextBlockRole = .body
    ) {
        self.id = id
        self.sourceText = sourceText
        self.normalizedRect = normalizedRect
        self.lineCount = lineCount
        self.sourceObservationCount = sourceObservationCount ?? lineCount
        self.columnNormalizedMinX = columnNormalizedMinX
        self.columnNormalizedMaxX = columnNormalizedMaxX
        self.lineRects = lineRects
        self.role = role
    }
}

public enum OCRTextFormatter {
    public static func mergeNewlines(_ text: String) -> String {
        var paragraphs: [String] = [], current = ""
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if !current.isEmpty { paragraphs.append(current); current = "" }
                continue
            }
            if isListItemStart(line) {
                if !current.isEmpty { paragraphs.append(current) }
                current = line; continue
            }
            if current.isEmpty {
                current = line
            } else {
                let lastHan = current.unicodeScalars.last.map(PixelColorSampler.isHanScalar) ?? false
                let nextHan = line.unicodeScalars.first.map(PixelColorSampler.isHanScalar) ?? false
                current += (lastHan && nextHan) ? line : " " + line
            }
        }
        if !current.isEmpty { paragraphs.append(current) }
        return paragraphs.joined(separator: "\n\n")
    }

    public static func isListItemStart(_ line: String) -> Bool {
        if ["•", "·", "●", "◦", "▪", "- ", "* "].contains(where: line.hasPrefix) { return true }
        let scalars = line.unicodeScalars
        var i = scalars.startIndex
        var digits = 0
        while i < scalars.endIndex, ("0"..."9").contains(scalars[i]) {
            digits += 1
            i = scalars.index(after: i)
        }
        guard digits > 0, i < scalars.endIndex, [".", "、", ")"].contains(scalars[i]) else {
            return false
        }
        let after = scalars.index(after: i)
        return after == scalars.endIndex || !("0"..."9").contains(scalars[after])
    }

    public static func containsTranslatableText(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) })
    }
}

public struct OCRPOCResult: Sendable {
    public let lines: [String]
    public let observations: [OCRTextObservation]
    public let blocks: [OCRTextBlock]
    public let layout: DocumentTextLayout
    public let elapsed: Duration
    public let usedFallback: Bool
    public let accurateTimedOut: Bool
    public let usedDocumentEngine: Bool

    public init(
        lines: [String],
        observations: [OCRTextObservation] = [],
        blocks: [OCRTextBlock] = [],
        layout: DocumentTextLayout? = nil,
        elapsed: Duration,
        usedFallback: Bool,
        accurateTimedOut: Bool,
        usedDocumentEngine: Bool = false
    ) {
        let resolvedLayout = layout ?? TextLayoutAnalyzer.analyze(observations: observations)
        self.lines = lines
        self.observations = observations
        self.blocks = blocks.isEmpty ? resolvedLayout.blocks : blocks
        self.layout = resolvedLayout
        self.elapsed = elapsed
        self.usedFallback = usedFallback
        self.accurateTimedOut = accurateTimedOut
        self.usedDocumentEngine = usedDocumentEngine
    }
}

private enum OCRPOCError: Error { case timedOut }

public actor OCRService {
    private static let shared = OCRService()
    private static let storeNamespace = "ocr.result"
    @TaskLocal internal static var accurateRecognizeOverride: (@Sendable (CGImage) async throws -> [OCRTextObservation])? = nil
    @TaskLocal internal static var fingerprintOverride: (@Sendable (CGImage) -> CGImageContentFingerprint?)? = nil

    private struct FingerprintBridgeState {
        var image: CGImage?
        var continuation: CheckedContinuation<CGImageContentFingerprint?, Error>?
        var isFinished = false
    }

    private let ocrQueue = DispatchQueue(label: "com.aircap.ocr")
    private var prewarmTask: Task<Void, Never>?

    private static func activeStore() -> LRUCache<CGImageContentFingerprint, OCRPOCResult> {
        SessionCacheScope.lru(namespace: storeNamespace, capacity: 12)
    }

    public static var cacheEntryCount: Int {
        SessionCacheScope.existingStore(
            namespace: storeNamespace,
            as: LRUCache<CGImageContentFingerprint, OCRPOCResult>.self
        )?.count ?? 0
    }
    public static var cacheGeneration: UInt64 { activeStore().generation }

    public static func clearCache() { SessionCacheScope.clearNamespace(storeNamespace) }

    public static func prewarm() async {
        await shared.performPrewarm()
    }

    public static func prewarmDocumentEngine() async {
        await DocumentOCREngine.prewarmAndWait()
    }

    private func performPrewarm() async {
        if let existing = prewarmTask {
            await existing.value
            return
        }
        let task = Task {
            let start = ContinuousClock.now
            if let warmImage = Self.makeWarmupImage() {
                _ = try? await performAccurate(image: warmImage)
            }
            DocumentOCREngine.prewarmInBackground()
            PerfMetrics.record("ocr.prewarm", elapsed: start.duration(to: .now))
        }
        prewarmTask = task
        await task.value
    }

    public static func recognize(image: CGImage, timeoutSeconds: Double = 25) async throws -> OCRPOCResult {
        try await shared.performRecognition(image: image, timeoutSeconds: timeoutSeconds)
    }

    private func performRecognition(image: CGImage, timeoutSeconds: Double) async throws -> OCRPOCResult {
        let start = ContinuousClock.now
        let activeStore = Self.activeStore()
        let startGen = activeStore.generation
        let key = try await fingerprint(for: image)
        try Task.checkCancellation()
        if let key, let cached = activeStore.value(forKey: key) {
            let result = OCRPOCResult(
                lines: cached.lines,
                observations: cached.observations,
                blocks: cached.blocks,
                layout: cached.layout,
                elapsed: start.duration(to: .now),
                usedFallback: cached.usedFallback,
                accurateTimedOut: cached.accurateTimedOut,
                usedDocumentEngine: cached.usedDocumentEngine
            )
            PerfMetrics.record("ocr.recognize", elapsed: result.elapsed)
            return result
        }
        defer { PerfMetrics.record("ocr.recognize", elapsed: start.duration(to: .now)) }

        var timedOut = false
        let accurateOverride = Self.accurateRecognizeOverride
        if accurateOverride == nil,
           let docResult = try await DocumentOCREngine.recognizeDocumentLayout(
               image: image,
               timeoutSeconds: timeoutSeconds
           ),
           !docResult.observations.isEmpty {
            let res = OCRPOCResult(
                lines: docResult.observations.map(\.text),
                observations: docResult.observations,
                blocks: docResult.layout.blocks,
                layout: docResult.layout,
                elapsed: start.duration(to: .now),
                usedFallback: false,
                accurateTimedOut: false,
                usedDocumentEngine: true
            )
            if let key {
                _ = activeStore.insert(res, forKey: key, ifGeneration: startGen)
            }
            return res
        }
        do {
            let obs = try await withHardTimeout(.seconds(timeoutSeconds), timeoutError: OCRPOCError.timedOut) {
                if let accurateOverride {
                    return try await accurateOverride(image)
                }
                return try await self.performAccurate(image: image)
            }
            if !obs.isEmpty {
                let layout = TextLayoutAnalyzer.analyze(observations: obs)
                let res = OCRPOCResult(
                    lines: obs.map(\.text),
                    observations: obs,
                    blocks: layout.blocks,
                    layout: layout,
                    elapsed: start.duration(to: .now),
                    usedFallback: false,
                    accurateTimedOut: false
                )
                if let key {
                    _ = activeStore.insert(res, forKey: key, ifGeneration: startGen)
                }
                return res
            }
        } catch OCRPOCError.timedOut { timedOut = true }

        let langs = [Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "en-US")]
        var request = RecognizeTextRequest()
        request.recognitionLevel = .fast
        guard langs.allSatisfy({ request.supportedRecognitionLanguages.contains($0) }) else {
            return OCRPOCResult(lines: [], observations: [], blocks: [], layout: DocumentTextLayout(columns: [], blocks: []), elapsed: start.duration(to: .now), usedFallback: false, accurateTimedOut: timedOut)
        }
        request.recognitionLanguages = langs
        let mapped = Self.mapObservations(try await request.perform(on: image))
        let layout = TextLayoutAnalyzer.analyze(observations: mapped)
        let res = OCRPOCResult(
            lines: mapped.map(\.text),
            observations: mapped,
            blocks: layout.blocks,
            layout: layout,
            elapsed: start.duration(to: .now),
            usedFallback: true,
            accurateTimedOut: timedOut
        )
        if let key {
            _ = activeStore.insert(res, forKey: key, ifGeneration: startGen)
        }
        return res
    }

    private func fingerprint(for image: CGImage) async throws -> CGImageContentFingerprint? {
        let override = Self.fingerprintOverride
        let box = OSAllocatedUnfairLock(initialState: FingerprintBridgeState(image: image))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldEnqueue = box.withLock { state -> Bool in
                    guard !state.isFinished else { return false }
                    state.continuation = continuation
                    return true
                }
                guard shouldEnqueue else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                ocrQueue.async {
                    guard let image = box.withLock({ $0.isFinished ? nil : $0.image }) else { return }
                    let fingerprint = override?(image) ?? CGImageContentFingerprint.strong(image)
                    let continuation = box.withLock { state -> CheckedContinuation<CGImageContentFingerprint?, Error>? in
                        guard !state.isFinished else { return nil }
                        state.isFinished = true
                        state.image = nil
                        let continuation = state.continuation
                        state.continuation = nil
                        return continuation
                    }
                    continuation?.resume(returning: fingerprint)
                }
            }
        } onCancel: {
            let continuation = box.withLock { state -> CheckedContinuation<CGImageContentFingerprint?, Error>? in
                guard !state.isFinished else { return nil }
                state.isFinished = true
                state.image = nil
                let continuation = state.continuation
                state.continuation = nil
                return continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    public static func clusterParagraphBlocks(from observations: [OCRTextObservation]) -> [OCRTextBlock] {
        TextLayoutAnalyzer.clusterParagraphBlocks(from: observations)
    }

    public static func tokenSubranges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { sub, range, _, _ in
            guard let sub, !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let hasHan = sub.unicodeScalars.contains(where: PixelColorSampler.isHanScalar)
            if hasHan && sub.count > 2 {
                var idx = range.lowerBound
                while idx < range.upperBound {
                    let next = text.index(after: idx)
                    ranges.append(idx..<next)
                    idx = next
                }
            } else if let split = splitGluedTrailingBadge(in: text, range: range) {
                ranges.append(split.wordRange)
                ranges.append(split.digitsRange)
            } else {
                ranges.append(range)
            }
        }
        return ranges
    }

    private static func splitGluedTrailingBadge(
        in text: String,
        range: Range<String.Index>
    ) -> (wordRange: Range<String.Index>, digitsRange: Range<String.Index>)? {
        let slice = text[range]
        var digitStart = slice.endIndex
        var digitCount = 0
        while digitStart > slice.startIndex {
            let prev = slice.index(before: digitStart)
            let ch = slice[prev]
            guard ch.isASCII, ch.isNumber else { break }
            digitStart = prev
            digitCount += 1
        }
        guard (1...3).contains(digitCount), digitStart > slice.startIndex else {
            return nil
        }
        let prefix = slice[..<digitStart]
        guard prefix.count >= 2,
              let lastChar = prefix.last,
              lastChar.isASCII,
              ("a"..."z").contains(lastChar),
              prefix.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return nil
        }
        return (range.lowerBound..<digitStart, digitStart..<range.upperBound)
    }

    private static func mapObservations(_ raw: [RecognizedTextObservation]) -> [OCRTextObservation] {
        raw.compactMap { item in
            guard let candidate = item.topCandidates(1).first,
                  !candidate.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let box = item.boundingBox.cgRect
            let lineRect = CGRect(
                x: max(0, min(1, box.minX)),
                y: max(0, min(1, 1.0 - box.maxY)),
                width: max(0.001, min(1, box.width)),
                height: max(0.001, min(1, box.height))
            )
            let tokens: [OCRTextToken] = tokenSubranges(in: candidate.string).compactMap { range in
                let tokenText = String(candidate.string[range])
                guard let tokenRect = candidate.boundingBox(for: range)?.boundingBox.cgRect else { return nil }
                let normalized = CGRect(
                    x: max(0, min(1, tokenRect.minX)),
                    y: max(0, min(1, 1.0 - tokenRect.maxY)),
                    width: max(0.001, min(1, tokenRect.width)),
                    height: max(0.001, min(1, tokenRect.height))
                )
                return OCRTextToken(text: tokenText, normalizedRect: normalized)
            }
            return OCRTextObservation(
                text: candidate.string,
                normalizedRect: lineRect,
                tokens: tokens,
                confidence: candidate.confidence
            )
        }
    }

    private func performAccurate(image: CGImage) async throws -> [OCRTextObservation] {
        if let override = Self.accurateRecognizeOverride {
            return try await override(image)
        }
        var req = RecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = [Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "en-US")]
        if let ane = req.supportedComputeStageDevices[.main]?.first(where: {
            if case .neuralEngine = $0 { return true }
            return false
        }) {
            req.setComputeDevice(ane, for: .main)
        }
        let obs = try await req.perform(on: image)
        try Task.checkCancellation()
        return Self.mapObservations(obs)
    }

    private static func makeWarmupImage() -> CGImage? {
        guard let ctx = CGContext(data: nil, width: 160, height: 48, bitsPerComponent: 8, bytesPerRow: 640, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 48))
        let attr = CFAttributedStringCreate(nil, "AirCap 轻截 123" as CFString, [kCTFontAttributeName: CTFontCreateWithName("Helvetica" as CFString, 18, nil), kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)] as CFDictionary)!
        ctx.textPosition = CGPoint(x: 10, y: 16)
        CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
        return ctx.makeImage()
    }
}
