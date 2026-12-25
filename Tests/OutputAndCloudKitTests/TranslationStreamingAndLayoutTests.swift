import AppKit
import Combine
import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
@testable import IntelligenceOverlayKit
import Testing
@testable import TranslationKit
@testable import VisionIntelKit

private actor Stage3Rendezvous {
    private let expected: Int
    private var arrivals = 0
    private var released = false
    private var overlapped = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(expected: Int) {
        self.expected = expected
    }

    var didOverlap: Bool { overlapped }

    func arriveAndWait() async {
        arrivals += 1
        if arrivals == expected { release() }
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitForReleaseOrTimeout() async {
        for _ in 0..<200 {
            if released { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        release()
    }

    func release() {
        if arrivals == expected { overlapped = true }
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor Stage3ManualGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor Stage3CancellationRecorder {
    private(set) var started = 0
    private(set) var cancelled = 0

    func markStarted() { started += 1 }
    func markCancelled() { cancelled += 1 }

    func waitForCancellationCount(_ expected: Int) async {
        for _ in 0..<200 {
            if cancelled >= expected { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private func stage3PipelineImage(p3: Bool = false) throws -> CGImage {
    let context = try #require(CGContext(
        data: nil,
        width: 320,
        height: 160,
        bitsPerComponent: 8,
        bytesPerRow: 320 * 4,
        space: CGColorSpace(name: p3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    ))
    context.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 320, height: 160))
    return try #require(context.makeImage())
}

private func stage3PipelineObservations() -> [OCRTextObservation] {
    [
        OCRTextObservation(
            text: "Overview",
            normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.08),
            confidence: 0.99
        ),
        OCRTextObservation(
            text: "Files",
            normalizedRect: CGRect(x: 0.1, y: 0.3, width: 0.3, height: 0.08),
            confidence: 0.99
        )
    ]
}

private func stage3Profile(index: Int) -> BlockSurfaceProfile {
    let value = 0.1 + Double(index) * 0.2
    return BlockSurfaceProfile(
        startR: value, startG: value, startB: value,
        endR: value, endG: value, endB: value,
        isHorizontal: true, isDark: false, isComplex: false,
        fgR: nil, fgG: nil, fgB: nil, isBoldSource: false,
        freeLeftNormalized: 0, freeRightNormalized: 1, freeBottomNormalized: 1,
        hasMeasuredFreeSpace: false, bottomBlockedByPixelBorder: false,
        sourceAlignment: .left,
        tightInkRectNormalized: nil
    )
}

private func stage3WaitForCancellation(
    recorder: Stage3CancellationRecorder,
    rendezvous: Stage3Rendezvous
) async {
    await rendezvous.arriveAndWait()
    await recorder.markStarted()
    while !Task.isCancelled { await Task.yield() }
    await recorder.markCancelled()
}

@Suite(.serialized)
struct TranslationPipelineConcurrencyTests {
@Test
func translationPipelineStartsTranslationAndSamplingTogetherAndPreservesOrder() async throws {
    let image = try stage3PipelineImage()
    let observations = stage3PipelineObservations()
    let rendezvous = Stage3Rendezvous(expected: 2)
    TranslationService.clearCache()
    OCRService.clearCache()
    defer {
        TranslationService.clearCache()
        OCRService.clearCache()
    }

    let output = try await OCRService.$accurateRecognizeOverride.withValue({ _ in observations }) {
        try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
            await rendezvous.arriveAndWait()
            return texts.map { "译:\($0)" }
        }) {
            try await TranslationOverlayRenderer.$surfaceProfilesOverride.withValue({ _, rects in
                await rendezvous.arriveAndWait()
                return rects.indices.map(stage3Profile)
            }) {
                let task = Task {
                    try await TranslationOverlayRenderer.translateImageBlocks(
                        image: image,
                        direction: .englishToChinese
                    )
                }
                await rendezvous.waitForReleaseOrTimeout()
                return try await task.value
            }
        }
    }

    #expect(await rendezvous.didOverlap)
    #expect(output.blocks.map(\.sourceText) == ["Overview", "Files"])
    #expect(output.blocks.map(\.translatedText) == ["译:Overview", "译:Files"])
    #expect(output.blocks.count == 2)
    #expect(abs(output.blocks[0].backgroundRed - 0.1) < 0.000_001)
    #expect(abs(output.blocks[1].backgroundRed - 0.3) < 0.000_001)
    #expect(output.recognizedText == "Overview\n\nFiles")
}

@Test
func translationPipelineCancellationReachesBothConcurrentBranches() async throws {
    let image = try stage3PipelineImage()
    let observations = stage3PipelineObservations()
    let rendezvous = Stage3Rendezvous(expected: 2)
    let recorder = Stage3CancellationRecorder()
    TranslationService.clearCache()
    OCRService.clearCache()
    defer {
        TranslationService.clearCache()
        OCRService.clearCache()
    }

    await OCRService.$accurateRecognizeOverride.withValue({ _ in observations }) {
        await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
            await stage3WaitForCancellation(recorder: recorder, rendezvous: rendezvous)
            throw CancellationError()
        }) {
            await TranslationOverlayRenderer.$surfaceProfilesOverride.withValue({ _, rects in
                await stage3WaitForCancellation(recorder: recorder, rendezvous: rendezvous)
                return Array(repeating: .defaultLight, count: rects.count)
            }) {
                let task = Task {
                    try await TranslationOverlayRenderer.translateImageBlocks(
                        image: image,
                        direction: .englishToChinese
                    )
                }
                await rendezvous.waitForReleaseOrTimeout()
                task.cancel()
                do {
                    _ = try await task.value
                    Issue.record("Expected pipeline cancellation")
                } catch is CancellationError {
                } catch {
                    Issue.record("Unexpected pipeline error: \(error)")
                }
                await recorder.waitForCancellationCount(2)
            }
        }
    }

    #expect(await rendezvous.didOverlap)
    #expect(await recorder.started == 2)
    #expect(await recorder.cancelled == 2)
}

@Test
func translationPipelineDownloadRequirementCancelsSamplingWithoutHanging() async throws {
    let image = try stage3PipelineImage()
    let observations = [stage3PipelineObservations()[0]]
    let recorder = Stage3CancellationRecorder()
    TranslationService.clearCache()
    OCRService.clearCache()
    defer {
        TranslationService.clearCache()
        OCRService.clearCache()
    }

    let output = try await OCRService.$accurateRecognizeOverride.withValue({ _ in observations }) {
        try await TranslationService.$languageAvailabilityOverride.withValue({ _, _ in
            (nil, .supported)
        }) {
            try await TranslationOverlayRenderer.$surfaceProfilesOverride.withValue({ _, rects in
                await recorder.markStarted()
                while !Task.isCancelled { await Task.yield() }
                await recorder.markCancelled()
                return Array(repeating: .defaultLight, count: rects.count)
            }) {
                try await TranslationOverlayRenderer.translateImageBlocks(
                    image: image,
                    direction: .englishToChinese
                )
            }
        }
    }

    await recorder.waitForCancellationCount(1)
    #expect(output.requiresDownload)
    #expect(output.blocks.isEmpty)
    #expect(output.recognizedText == "Overview")
    #expect(output.downloadStatus.contains("语言包"))
    #expect(await recorder.started == 1)
    #expect(await recorder.cancelled == 1)
}

@Test
func preCancelledSurfaceSamplingReturnsDefaultsOnBothPixelPaths() async throws {
    let rects = (0..<200).map { index in
        CGRect(
            x: 0.05 + Double(index % 10) * 0.02,
            y: 0.05 + Double(index / 10) * 0.04,
            width: 0.01,
            height: 0.01
        )
    }
    for p3 in [false, true] {
        let image = try stage3PipelineImage(p3: p3)
        let gate = Stage3ManualGate()
        let task = Task {
            await gate.wait()
            return await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: rects)
        }
        task.cancel()
        await gate.open()
        let profiles = await task.value
        #expect(profiles.count == rects.count)
        #expect(profiles.allSatisfy {
            $0.startR == BlockSurfaceProfile.defaultLight.startR
                && $0.startG == BlockSurfaceProfile.defaultLight.startG
                && $0.startB == BlockSurfaceProfile.defaultLight.startB
                && $0.endR == BlockSurfaceProfile.defaultLight.endR
                && $0.isComplex == false
                && $0.hasMeasuredFreeSpace == false
                && $0.tightInkRectNormalized == nil
        }, "p3=\(p3)")
    }
}
}

private struct Stage52Random {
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

    mutating func unit() -> Double {
        Double(next() >> 11) / Double(UInt64(1) << 53)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }
}

private func stage52Block(background: (Double, Double, Double), foreground: (Double, Double, Double), p3: Bool) -> TranslatedTextBlock {
    TranslatedTextBlock(
        sourceText: "Source",
        translatedText: "Translation",
        normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.2),
        lineCount: 1,
        backgroundRed: background.0,
        backgroundGreen: background.1,
        backgroundBlue: background.2,
        isDarkBackground: false,
        foregroundRed: foreground.0,
        foregroundGreen: foreground.1,
        foregroundBlue: foreground.2,
        isDisplayP3: p3
    )
}

private func stage52RGB(_ color: NSColor) -> (Double, Double, Double) {
    let components = color.cgColor.components ?? []
    return components.count >= 3 ? (components[0], components[1], components[2]) : (0, 0, 0)
}

private func stage52Near(_ lhs: (Double, Double, Double), _ rhs: (Double, Double, Double)) -> Bool {
    abs(lhs.0 - rhs.0) < 0.002 && abs(lhs.1 - rhs.1) < 0.002 && abs(lhs.2 - rhs.2) < 0.002
}

private func stage52ComplexBlock(id: UUID, gray: Double) -> TranslatedTextBlock {
    TranslatedTextBlock(
        id: id,
        sourceText: "Source",
        translatedText: "译文",
        normalizedRect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
        lineCount: 1,
        backgroundRed: gray,
        backgroundGreen: gray,
        backgroundBlue: gray,
        isDarkBackground: false,
        isComplexBackground: true
    )
}

@Suite(.serialized)
struct TranslationLayoutCacheTests {
    @Test
    func i1APCAPolarityAndForegroundMixingHaveZeroCounterexamples() {
        var random = Stage52Random(seed: 0x52A1)
        var polarityFailures = 0
        for iteration in 0..<500 {
            let background = (random.unit(), random.unit(), random.unit())
            let p3 = iteration.isMultiple(of: 2)
            let dark = abs(PixelColorSampler.apcaContrast(text: (0.04, 0.04, 0.05), background: background, isDisplayP3: p3))
            let light = abs(PixelColorSampler.apcaContrast(text: (0.99, 0.99, 0.99), background: background, isDisplayP3: p3))
            let actual = PixelColorSampler.prefersDarkForegroundAPCA(red: background.0, green: background.1, blue: background.2, isDisplayP3: p3)
            if actual != (dark >= light) || (actual ? dark < light : light < dark) {
                polarityFailures += 1
            }
        }
        #expect(polarityFailures == 0)

        let red = (1.0, 0.05, 0.2)
        let redBlock = stage52Block(background: red, foreground: (0.99, 0.99, 0.99), p3: true)
        let redRendered = TranslationOverlayRenderer.layoutBlocks([redBlock], in: CGRect(x: 0, y: 0, width: 400, height: 200))
        #expect(redRendered.first?.isFrosted == false)
        let redInk = redRendered.first.map { stage52RGB($0.textColor) } ?? (0, 0, 0)
        #expect(redInk.0 > 0.9 && redInk.1 > 0.9 && redInk.2 > 0.9)

        var foregroundFailures = 0
        for iteration in 0..<200 {
            let background = (random.unit(), random.unit(), random.unit())
            let foreground = (random.unit(), random.unit(), random.unit())
            let p3 = iteration.isMultiple(of: 2)
            let block = stage52Block(background: background, foreground: foreground, p3: p3)
            let rendered = TranslationOverlayRenderer.layoutBlocks([block], in: CGRect(x: 0, y: 0, width: 400, height: 200))[0]
            let text = stage52RGB(rendered.textColor)
            let start = stage52RGB(rendered.startColor), end = stage52RGB(rendered.endColor)
            let surface = ((start.0 + end.0) * 0.5, (start.1 + end.1) * 0.5, (start.2 + end.2) * 0.5)
            let contrast = abs(PixelColorSampler.apcaContrast(text: text, background: surface, isDisplayP3: p3))
            let isDefault = stage52Near(text, (0.114, 0.114, 0.122)) || stage52Near(text, (0.96, 0.96, 0.97))
            if contrast < 45.0 && !isDefault {
                foregroundFailures += 1
            }
        }
        #expect(foregroundFailures == 0)
    }

    @Test
    func i2FontSolverStaysBoundedAndConvergesWithinSevenSteps() {
        var random = Stage52Random(seed: 0x52A2)
        let phrases = [
            "Network", "Notifications", "https://example.com/a/very/long/path",
            "保存 document0 到 folder0", "A longer phrase that wraps normally", "RenderLayerMask"
        ]
        var failures = 0
        for iteration in 0..<200 {
            let text = phrases[iteration % phrases.count]
            let raw = random.unit() * 22 + 10
            let minimum = text.contains(where: \.isWhitespace) ? 7.0 : max(9.0, raw * 0.72)
            let width = random.unit() * 240 + 24
            let height = random.unit() * 160 + 16
            let singleLine = !text.contains(where: \.isWhitespace)
            let fitted = TranslationOverlayRenderer.fitFontSize(
                text: text,
                rawStartSize: raw,
                minSize: minimum,
                weight: iteration.isMultiple(of: 3) ? .semibold : .regular,
                maxWidth: width,
                maxHeight: height,
                singleLineOnly: singleLine
            )
            if fitted.font.pointSize < minimum || fitted.font.pointSize > raw || fitted.iterations > 7 {
                failures += 1
            }
        }
        #expect(failures == 0)
    }

    @Test
    func i3PatchCacheConservesBytesAcrossFiveHundredDeterministicOperations() throws {
        let context = try #require(CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let cache = BoundedPatchCache(maxCount: 256, maxBytes: 4_500_000)
        var random = Stage52Random(seed: 0x52A3)
        var expected: [UUID: Int] = [:]
        var order: [UUID] = []
        var failures = 0
        var countEvictions = 0, byteEvictions = 0, oversizedRejections = 0

        for iteration in 0..<500 {
            if iteration >= 280, iteration.isMultiple(of: 47) {
                cache.removeAll()
                expected.removeAll()
                order.removeAll()
            } else if iteration.isMultiple(of: 13), !order.isEmpty {
                let key = order[random.int(0...(order.count - 1))]
                #expect(cache.value(forKey: key)?.retainedBytes == expected[key])
                order.removeAll { $0 == key }
                order.append(key)
            } else {
                let key = UUID()
                let bytes: Int
                if iteration < 270 {
                    bytes = 1_024
                } else if iteration.isMultiple(of: 23) {
                    bytes = 5_000_000
                } else if iteration.isMultiple(of: 7) {
                    bytes = 2_000_000
                } else {
                    bytes = random.int(1_024...160_000)
                }
                let patch = SurfaceBackdropPatch(
                    image: image,
                    normalizedRect: .zero,
                    isDark: false,
                    retainedBytes: bytes
                )
                let inserted = cache.insert(patch, forKey: key)
                if bytes > 4_500_000 {
                    oversizedRejections += 1
                    #expect(!inserted)
                } else {
                    expected[key] = bytes
                    order.append(key)
                    while expected.count > 256 || expected.values.reduce(0, +) > 4_500_000 {
                        let oldest = order.removeFirst()
                        let wasCountEviction = expected.count > 256
                        expected.removeValue(forKey: oldest)
                        if wasCountEviction { countEvictions += 1 } else { byteEvictions += 1 }
                    }
                }
            }
            let activeBytes = expected.values.reduce(0, +)
            if cache.count != expected.count || cache.totalBytes != activeBytes || cache.count > 256 || cache.totalBytes > 4_500_000 {
                failures += 1
            }
        }
        #expect(countEvictions > 0)
        #expect(byteEvictions > 0)
        #expect(oversizedRejections > 0)
        #expect(failures == 0)
    }

    @Test
    func i3GrayscaleAndCMYKPatchFallbackUsesActualDisplayP3RenderSpace() throws {
        let graySpace = CGColorSpaceCreateDeviceGray()
        let grayContext = try #require(CGContext(
            data: nil,
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bytesPerRow: 64,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        grayContext.setFillColor(gray: 0.65, alpha: 1)
        grayContext.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let grayImage = try #require(grayContext.makeImage())

        var cmykBytes = [UInt8](repeating: 0, count: 64 * 64 * 4)
        for offset in stride(from: 0, to: cmykBytes.count, by: 4) {
            cmykBytes[offset] = 0
            cmykBytes[offset + 1] = 0
            cmykBytes[offset + 2] = 0
            cmykBytes[offset + 3] = 89
        }
        let provider = try #require(CGDataProvider(data: Data(cmykBytes) as CFData))
        let cmykImage = try #require(CGImage(
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 64 * 4,
            space: CGColorSpaceCreateDeviceCMYK(),
            bitmapInfo: CGBitmapInfo(),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))

        try TranslationOverlayRenderer.$patchCacheOverride.withValue(BoundedPatchCache(maxCount: 256, maxBytes: 4_500_000)) {
            for image in [grayImage, cmykImage] {
                TranslationOverlayRenderer.clearLayoutCache()
                let block = stage52ComplexBlock(id: UUID(), gray: 0.65)
                TranslationOverlayRenderer.prewarmSurfacePatches(image: image, blocks: [block], scale: 1.0)
                let patch = try #require(TranslationOverlayRenderer.patchCache.value(forKey: block.id))
                #expect(patch.image.colorSpace?.name == CGColorSpace.displayP3)
                #expect(patch.isDark == false)
            }
            TranslationOverlayRenderer.clearLayoutCache()
        }
    }
}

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
struct TranslationStreamingConvergenceTests {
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
        await OCRService.$accurateRecognizeOverride.withValue({ _ in observations }) {
            await TranslationOverlayRenderer.$surfaceProfilesOverride.withValue({ _, rects in
                Array(repeating: .defaultLight, count: rects.count)
            }) {
                await TranslationService.$testTranslatorOverride.withValue({ _, _, _ in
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
