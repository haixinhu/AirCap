import AppKit
import Combine
import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import OutputAndCloudKit
@testable import TranslationKit
@testable import VisionIntelKit

private struct Stage52BRandom {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        return value ^ (value >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }
}

private final class Stage52BRetryProbe: @unchecked Sendable {
    let cutoff: Int
    let rotation: Int
    var calls = 0
    var requestedOffsets: [[Int]] = []
    var emittedOffsets: [[Int]] = []

    init(cutoff: Int, rotation: Int) {
        self.cutoff = cutoff
        self.rotation = rotation
    }

    func stream(_ requests: [StreamingTranslationRequest]) -> AsyncThrowingStream<StreamingTranslationEvent, Error> {
        calls += 1
        requestedOffsets.append(requests.map(\.offset))
        let first = calls == 1
        let ordered = requests.sorted {
            ($0.offset + rotation) % max(1, requests.count) < ($1.offset + rotation) % max(1, requests.count)
        }
        return AsyncThrowingStream { continuation in
            let selected = first ? Array(ordered.prefix(cutoff)) : ordered
            emittedOffsets.append(selected.map(\.offset))
            for request in selected {
                continuation.yield(StreamingTranslationEvent(offset: request.offset, text: "译:" + request.text))
            }
            if first {
                continuation.finish(throwing: NSError(domain: NSCocoaErrorDomain, code: 4097))
            } else {
                continuation.finish()
            }
        }
    }
}

private final class Stage52BContinuationProbe: @unchecked Sendable {
    private var continuation: AsyncThrowingStream<StreamingTranslationEvent, Error>.Continuation?

    func stream() -> AsyncThrowingStream<StreamingTranslationEvent, Error> {
        AsyncThrowingStream { continuation in
            self.continuation = continuation
            continuation.onTermination = { _ in self.continuation = nil }
            continuation.yield(StreamingTranslationEvent(offset: 0, text: "译:Hello"))
        }
    }
}

private actor Stage52BProgressRecorder {
    private(set) var snapshots: [[String]] = []
    private(set) var completed: [Set<Int>] = []

    func record(_ outputs: [String], _ completed: Set<Int>) {
        snapshots.append(outputs)
        self.completed.append(completed)
    }

    func waitForCount(_ count: Int) async {
        for _ in 0..<200 {
            if snapshots.count >= count { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private func stage52BBlock(
    id: UUID = UUID(),
    index: Int,
    translated: String,
    pending: Bool,
    rect: CGRect? = nil
) -> TranslatedTextBlock {
    TranslatedTextBlock(
        id: id,
        sourceText: "Source \(index)",
        translatedText: translated,
        normalizedRect: rect ?? CGRect(x: 0.06, y: 0.05 + Double(index) * 0.07, width: 0.4, height: 0.045),
        lineCount: 1,
        backgroundRed: 0.95,
        backgroundGreen: 0.95,
        backgroundBlue: 0.97,
        isDarkBackground: false,
        isPendingTranslation: pending
    )
}

private func stage52BSetPending(_ block: TranslatedTextBlock, _ pending: Bool) -> TranslatedTextBlock {
    TranslatedTextBlock(
        id: block.id, sourceText: block.sourceText,
        translatedText: pending ? block.sourceText : block.translatedText,
        normalizedRect: block.normalizedRect, lineCount: block.lineCount,
        backgroundRed: block.backgroundRed, backgroundGreen: block.backgroundGreen, backgroundBlue: block.backgroundBlue,
        gradientEndRed: block.gradientEndRed, gradientEndGreen: block.gradientEndGreen, gradientEndBlue: block.gradientEndBlue,
        gradientIsHorizontal: block.gradientIsHorizontal, isDarkBackground: block.isDarkBackground,
        isComplexBackground: block.isComplexBackground,
        columnNormalizedMinX: block.columnNormalizedMinX, columnNormalizedMaxX: block.columnNormalizedMaxX,
        freeLeftNormalized: block.freeLeftNormalized, freeRightNormalized: block.freeRightNormalized,
        freeBottomNormalized: block.freeBottomNormalized, hasMeasuredFreeSpace: block.hasMeasuredFreeSpace,
        bottomBlockedByPixelBorder: block.bottomBlockedByPixelBorder, lineRects: block.lineRects,
        foregroundRed: block.foregroundRed, foregroundGreen: block.foregroundGreen, foregroundBlue: block.foregroundBlue,
        isBoldSource: block.isBoldSource, role: block.role, sourceAlignment: block.sourceAlignment,
        tightInkRectNormalized: block.tightInkRectNormalized, isDisplayP3: block.isDisplayP3,
        isPendingTranslation: pending
    )
}

private func stage52BImage() throws -> CGImage {
    let context = try #require(CGContext(
        data: nil,
        width: 320,
        height: 160,
        bitsPerComponent: 8,
        bytesPerRow: 320 * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 320, height: 160))
    return try #require(context.makeImage())
}

@Suite(.serialized)
struct Stage52StreamingTests {
    @Test
    func i4DuplicateFanoutAndRandomXPCResumeAreIdempotent() async throws {
        let texts = [
            "Hello world", "12345", "CaptureStore.shared", "Hello world", "Open Settings", "",
            "Hello world", "Open Sources/AirCapCore/CaptureStore.swift in AirCap", "Open Settings", "Cache me"
        ]
        var random = Stage52BRandom(seed: 0x52B4)
        var failures = 0
        for iteration in 0..<12 {
            let failuresBefore = failures
            TranslationService.clearCache()
            try await TranslationService.$enableTerminologyWithTestOverride.withValue(true) {
                try await TranslationService.$testTranslatorOverride.withValue({ _, _, _ in ["已缓存"] }) {
                    _ = try await TranslationService.translateBlocks(["Cache me"], direction: .englishToChinese)
                }
                let requestCount = 3
                let probe = Stage52BRetryProbe(cutoff: random.int(1...(requestCount - 1)), rotation: random.int(0...20))
                let recorder = Stage52BProgressRecorder()
                let result = try await TranslationService.$streamingTranslatorOverride.withValue({ requests in
                    probe.stream(requests)
                }) {
                    try await TranslationService.translateBlocksStreaming(texts, direction: .englishToChinese) { outputs, completed in
                        await recorder.record(outputs, completed)
                    }
                }
                let firstCompleted = await recorder.completed.first ?? []
                let expectedImmediate: Set<Int> = [1, 2, 5, 9]
                if !expectedImmediate.isSubset(of: firstCompleted) { failures += 1 }
                if result.translatedTexts.count != texts.count || result.translatedTexts[0] != result.translatedTexts[3] || result.translatedTexts[0] != result.translatedTexts[6] || result.translatedTexts[4] != result.translatedTexts[8] {
                    failures += 1
                }
                if !result.translatedTexts[7].contains("Sources/AirCapCore/CaptureStore.swift") || !result.translatedTexts[7].contains("AirCap") {
                    failures += 1
                }
                let finalCompleted = await recorder.completed.last ?? []
                if finalCompleted != Set(texts.indices) { failures += 1 }
                if probe.calls != 2 || probe.requestedOffsets.count != 2 {
                    failures += 1
                } else if !Set(probe.requestedOffsets[1]).isDisjoint(with: Set(probe.emittedOffsets[0])) {
                    failures += 1
                }
                if failures > failuresBefore {
                    print("I4 FAILURE iteration=\(iteration) first=\(firstCompleted) final=\(finalCompleted) calls=\(probe.calls) requested=\(probe.requestedOffsets) emitted=\(probe.emittedOffsets) cacheCount=\(TranslationService.cacheEntryCount) outputs=\(result.translatedTexts)")
                }
            }
        }
        #expect(failures == 0)
    }

    @Test
    func i4CancellationStopsWithoutPublishingAdditionalSnapshots() async throws {
        TranslationService.clearCache()
        let recorder = Stage52BProgressRecorder()
        let continuation = Stage52BContinuationProbe()
        let task = Task {
            try await TranslationService.$streamingTranslatorOverride.withValue({ _ in
                continuation.stream()
            }) {
                try await TranslationService.translateBlocksStreaming(["Hello", "World"], direction: .englishToChinese) { outputs, completed in
                    await recorder.record(outputs, completed)
                }
            }
        }
        await recorder.waitForCount(1)
        task.cancel()
        let result = await task.result
        let count = await recorder.snapshots.count
        #expect(count == 1)
        if case .success = result {
            Issue.record("Cancelled stream unexpectedly completed")
        }
        #expect(TranslationService.cacheEntryCount <= 1)
    }

    @Test @MainActor
    func i5ProgressiveCompletionFreezesGeometryAndPendingPixels() throws {
        var random = Stage52BRandom(seed: 0x52B5)
        var geometryFailures = 0
        for _ in 0..<50 {
            let blocks = (0..<12).map {
                stage52BBlock(index: $0, translated: "Source \($0)", pending: true)
            }
            var order = Array(blocks.indices)
            for index in order.indices.reversed() {
                let other = random.int(0...index)
                order.swapAt(index, other)
            }
            var current = blocks
            var frozen: [RenderedTranslationBlock] = []
            var completed: [Int] = []
            for (step, index) in order.enumerated() {
                current[index] = stage52BBlock(
                    id: blocks[index].id,
                    index: index,
                    translated: "Translated label \(index) with different width",
                    pending: false
                )
                let laidOut = TranslationOverlayRenderer.layoutBlocks(current, in: CGRect(x: 0, y: 0, width: 1440, height: 960))
                if step == 0 {
                    frozen = laidOut
                }
                completed.append(index)
                if step < order.count - 1 {
                    for completedIndex in completed {
                        if laidOut[completedIndex].cardRect != frozen[completedIndex].cardRect {
                            geometryFailures += 1
                        }
                    }
                }
            }
        }
        #expect(geometryFailures == 0)

        let context = try #require(CGContext(
            data: nil,
            width: 200,
            height: 100,
            bitsPerComponent: 8,
            bytesPerRow: 800,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        let image = try #require(context.makeImage())
        let rect = CGRect(x: 0.05, y: 0.1, width: 0.35, height: 0.4)
        let pending = stage52BBlock(index: 0, translated: "Source 0", pending: true, rect: rect)
        let output = try TranslationOverlayRenderer.renderCompositeImage(base: image, blocks: [pending], scale: 1.0)
        let point = (Int(rect.midX * 200), Int(rect.midY * 100))
        #expect(PixelColorSampler.sampleUncached(from: image, pixelX: point.0, pixelY: point.1) == PixelColorSampler.sampleUncached(from: output, pixelX: point.0, pixelY: point.1))
        #expect(TranslationOverlayRenderer.hitTestRendered(
            at: CGPoint(x: point.0, y: point.1), blocks: [pending], in: CGRect(x: 0, y: 0, width: 200, height: 100)
        ) == nil)
    }

    @Test @MainActor
    func i5bTerminalLayoutMatchesDirectBatchAndExpandsTranslation() {
        var random = Stage52BRandom(seed: 0x52B5B)
        var failures = 0
        for iteration in 0..<50 {
            let imageRect = CGRect(x: 0, y: 0, width: 1440, height: 960)
            let final = (0..<12).map { index -> TranslatedTextBlock in
                let column = index % 3, row = index / 3
                let x = 0.04 + Double(column) * 0.31
                return TranslatedTextBlock(
                    sourceText: "Source \(index)",
                    translatedText: index.isMultiple(of: 4) ? "Privacy Protection \(iteration)" : "Translated label \(index)",
                    normalizedRect: CGRect(x: x, y: 0.08 + Double(row) * 0.18, width: 0.22, height: 0.045),
                    lineCount: 1, backgroundRed: 0.95, backgroundGreen: 0.95, backgroundBlue: 0.97,
                    isDarkBackground: false, columnNormalizedMinX: x, columnNormalizedMaxX: x + 0.28,
                    freeLeftNormalized: x, freeRightNormalized: x + 0.28, hasMeasuredFreeSpace: true
                )
            }
            let expected = TranslationOverlayRenderer.layoutBlocks(final, in: imageRect)
            var progressive = final.map { stage52BSetPending($0, true) }
            progressive[0] = stage52BSetPending(final[0], false)
            _ = TranslationOverlayRenderer.layoutBlocks(progressive, in: imageRect)
            let terminal = TranslationOverlayRenderer.layoutBlocks(final, in: imageRect)
            for index in final.indices {
                if terminal[index].cardRect != expected[index].cardRect || terminal[index].font.pointSize != expected[index].font.pointSize {
                    failures += 1
                }
            }
        }
        #expect(failures == 0)

        let expansion = TranslatedTextBlock(
            sourceText: "隐私保护", translatedText: "Privacy Protection",
            normalizedRect: CGRect(x: 0.05, y: 0.1, width: 0.18, height: 0.06), lineCount: 1,
            backgroundRed: 0.95, backgroundGreen: 0.95, backgroundBlue: 0.97, isDarkBackground: false,
            columnNormalizedMinX: 0.05, columnNormalizedMaxX: 0.5,
            freeLeftNormalized: 0.05, freeRightNormalized: 0.5, hasMeasuredFreeSpace: true
        )
        let imageRect = CGRect(x: 0, y: 0, width: 1200, height: 800)
        _ = TranslationOverlayRenderer.layoutBlocks([stage52BSetPending(expansion, true)], in: imageRect)
        let terminal = TranslationOverlayRenderer.layoutBlocks([expansion], in: imageRect)
        TranslationOverlayRenderer.layoutCache.removeAll()
        TranslationOverlayRenderer.streamingLayoutCache.removeAll()
        let batch = TranslationOverlayRenderer.layoutBlocks([expansion], in: imageRect)
        #expect(terminal[0].cardRect == batch[0].cardRect)
        #expect(terminal[0].font.pointSize == batch[0].font.pointSize)
        #expect(terminal[0].cardRect.width > expansion.normalizedRect.width * imageRect.width)
        #expect(!terminal[0].needsTailTruncation)
    }

    @Test @MainActor
    func i6DenseProgressIsThrottledAndFinalFlushConverges() {
        let store = ImageIntelligenceStore()
        var publications: [[TranslatedTextBlock]] = []
        let cancellable = store.$blocks.dropFirst().sink { publications.append($0) }
        let final = (0..<12).map { stage52BBlock(index: $0, translated: "译文 \($0)", pending: false) }
        for count in 1...60 {
            let completedCount = count % 13
            let snapshot = final.indices.map {
                stage52BBlock(
                    id: final[$0].id,
                    index: $0,
                    translated: $0 < completedCount ? "译文 \($0)" : "Source \($0)",
                    pending: $0 >= completedCount
                )
            }
            store.receiveStreamingProgress(snapshot, generation: 0)
        }
        store.finishStreamingProgress(final)
        #expect(publications.count <= 3)
        #expect(publications.last == final)
        #expect(final.allSatisfy { !$0.isPendingTranslation })
        cancellable.cancel()
    }

    @Test @MainActor
    func i6FailureResetsFingerprintAndSameImageRetries() async throws {
        TranslationService.clearCache()
        OCRService.clearCache()
        let image = try stage52BImage()
        let store = ImageIntelligenceStore()
        let observations = [
            OCRTextObservation(text: "Overview", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.1), confidence: 1)
        ]
        enum TestFailure: Error { case injected }
        let attempts = Stage52BRetryProbe(cutoff: 1, rotation: 0)
        try await OCRService.$accurateRecognizeOverride.withValue({ _ in observations }) {
            try await TranslationOverlayRenderer.$surfaceProfilesOverride.withValue({ _, rects in
                Array(repeating: .defaultLight, count: rects.count)
            }) {
                try await TranslationService.$testTranslatorOverride.withValue({ _, _, _ in
                    attempts.calls += 1
                    if attempts.calls == 1 { throw TestFailure.injected }
                    return ["已翻译"]
                }) {
                    await store.translateImage(image)
                    #expect(store.lastTranslatedImageFingerprint == nil)
                    await store.translateImage(image)
                }
            }
        }
        #expect(attempts.calls == 2)
        #expect(store.blocks.count == 1)
        #expect(store.blocks.first?.translatedText == "已翻译")
    }

    @Test @MainActor
    func i7EveryNonemptyBlockProducesVisibleCoreTextCharacters() {
        var random = Stage52BRandom(seed: 0x52B7)
        var failures = 0
        for iteration in 0..<100 {
            let captionHeight = 0.024 + Double(random.int(0...12)) / 1000
            let blocks = [
                TranslatedTextBlock(
                    sourceText: "Summer 2027", translatedText: "2027 夏季",
                    normalizedRect: CGRect(x: 0.08, y: 0.76, width: 0.35, height: captionHeight),
                    lineCount: 1, backgroundRed: 0.1, backgroundGreen: 0.1, backgroundBlue: 0.2,
                    isDarkBackground: true, freeBottomNormalized: 0.76 + captionHeight,
                    bottomBlockedByPixelBorder: true, role: .caption
                ),
                TranslatedTextBlock(
                    sourceText: "Source body", translatedText: "Create something extraordinary",
                    normalizedRect: CGRect(x: 0.08, y: 0.52, width: 0.65, height: 0.05),
                    lineCount: 1, backgroundRed: 0.1, backgroundGreen: 0.1, backgroundBlue: 0.2,
                    isDarkBackground: true
                ),
                TranslatedTextBlock(
                    sourceText: "Source title", translatedText: iteration.isMultiple(of: 2) ? "无拘无束的设计" : "Design without limits",
                    normalizedRect: CGRect(x: 0.08, y: 0.12, width: 0.7, height: 0.085),
                    lineCount: 1, backgroundRed: 0.1, backgroundGreen: 0.1, backgroundBlue: 0.2,
                    isDarkBackground: true, role: .heading
                )
            ]
            let rendered = TranslationOverlayRenderer.layoutBlocks(blocks, in: CGRect(x: 0, y: 0, width: 1440, height: 960))
            for item in rendered where !item.block.translatedText.isEmpty {
                let attributes: [NSAttributedString.Key: Any] = [.font: item.font]
                let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: item.block.translatedText, attributes: attributes))
                let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: item.textRect, transform: nil), nil)
                if CTFrameGetVisibleStringRange(frame).length <= 0 {
                    failures += 1
                }
            }
        }
        #expect(failures == 0)
    }
}
