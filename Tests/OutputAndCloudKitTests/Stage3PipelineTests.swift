import CoreGraphics
import Foundation
import Testing
@testable import OutputAndCloudKit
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
struct Stage3PipelineTests {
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

    try await OCRService.$accurateRecognizeOverride.withValue({ _ in observations }) {
        try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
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
