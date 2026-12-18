import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import OutputAndCloudKit
@testable import TranslationKit
import VisionIntelKit

private struct Stage0RenderSplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }

    mutating func unit() -> Double {
        Double(next() >> 11) / Double(UInt64(1) << 53)
    }
}

private let stage0BlockID = UUID(uuidString: "00000000-0000-0000-0000-00000000C300")!

private func stage0Block(
    source: String = "Source",
    translated: String = "Translation",
    lineRects: [CGRect] = [CGRect(x: 0.1, y: 0.1, width: 0.35, height: 0.04)],
    columnMin: Double = 0.0,
    columnMax: Double = 1.0,
    fixedFreeSpace: Bool = false
) -> TranslatedTextBlock {
    TranslatedTextBlock(
        id: stage0BlockID,
        sourceText: source,
        translatedText: translated,
        normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.35, height: 0.04),
        lineCount: 1,
        backgroundRed: 0.95,
        backgroundGreen: 0.95,
        backgroundBlue: 0.95,
        isDarkBackground: false,
        columnNormalizedMinX: columnMin,
        columnNormalizedMaxX: columnMax,
        freeLeftNormalized: fixedFreeSpace ? 0.0 : nil,
        freeRightNormalized: fixedFreeSpace ? 1.0 : nil,
        hasMeasuredFreeSpace: fixedFreeSpace,
        lineRects: lineRects
    )
}

private func stage0Image(width: Int, height: Int, start: (UInt8, UInt8, UInt8), end: (UInt8, UInt8, UInt8)) -> CGImage? {
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let t = Double(x) / Double(max(1, width - 1))
            let offset = (y * width + x) * 4
            bytes[offset] = UInt8((Double(start.0) + Double(Int(end.0) - Int(start.0)) * t).rounded())
            bytes[offset + 1] = UInt8((Double(start.1) + Double(Int(end.1) - Int(start.1)) * t).rounded())
            bytes[offset + 2] = UInt8((Double(start.2) + Double(Int(end.2) - Int(start.2)) * t).rounded())
        }
    }
    let data = Data(bytes) as CFData
    guard let provider = CGDataProvider(data: data) else { return nil }
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )
}

@Suite(.serialized)
struct Stage0RenderingPropertyTests {
    @Test @MainActor
    func c3LayoutCacheIncludesSourceLineRectsAndColumnBounds() {
        var rng = Stage0RenderSplitMix64(seed: 0xC300)
        let rect = NSRect(x: 0, y: 0, width: 800, height: 600)
        var failure: String?

        for iteration in 0..<200 {
            TranslationOverlayRenderer.clearLayoutCache()
            let first = stage0Block(source: "Source-A\(iteration)")
            let second = stage0Block(source: "Source-B\(iteration)")
            _ = TranslationOverlayRenderer.layoutBlocks([first], in: rect)
            let cached = TranslationOverlayRenderer.layoutBlocks([second], in: rect)
            if cached.first?.block.sourceText != second.sourceText {
                failure = "sourceText iteration=\(iteration)"

            }
        }
        #expect(failure == nil, "\(failure ?? "")")

        for iteration in 0..<200 {
            let width = 0.2 + rng.unit() * 0.4
            let first = stage0Block()
            let second = stage0Block(lineRects: [CGRect(x: 0.1, y: 0.1, width: width, height: 0.04)])
            TranslationOverlayRenderer.clearLayoutCache()
            _ = TranslationOverlayRenderer.layoutBlocks([first], in: rect)
            let cached = TranslationOverlayRenderer.layoutBlocks([second], in: rect)
            TranslationOverlayRenderer.clearLayoutCache()
            let fresh = TranslationOverlayRenderer.layoutBlocks([second], in: rect)
            if cached.first?.lineAppRects != fresh.first?.lineAppRects {
                failure = "lineRects iteration=\(iteration) width=\(width)"

            }
        }
        #expect(failure == nil, "\(failure ?? "")")

        var columnFailure: String?
        for iteration in 0..<200 {
            let minX = rng.unit() * 0.25
            let maxX = 0.35 + rng.unit() * 0.2
            let translated = String(repeating: "long translation ", count: rng.int(8...20))
            let first = stage0Block(translated: translated, columnMin: minX, columnMax: maxX, fixedFreeSpace: true)
            let second = stage0Block(translated: translated, columnMin: 0, columnMax: 1, fixedFreeSpace: true)
            TranslationOverlayRenderer.clearLayoutCache()
            _ = TranslationOverlayRenderer.layoutBlocks([first], in: rect)
            let cached = TranslationOverlayRenderer.layoutBlocks([second], in: rect)
            TranslationOverlayRenderer.clearLayoutCache()
            let fresh = TranslationOverlayRenderer.layoutBlocks([second], in: rect)
            if cached.first?.cardRect != fresh.first?.cardRect {
                columnFailure = "columns iteration=\(iteration) min=\(minX) max=\(maxX)"

            }
        }
        #expect(columnFailure == nil, "\(columnFailure ?? "")")
    }

    @Test @MainActor
    func c4RandomizedNarrowCanvasesDoNotLeaveCardOverlap() {
        var rng = Stage0RenderSplitMix64(seed: 0xC400)
        var failure: String?
        for iteration in 0..<200 {
            let canvas = NSRect(
                x: 0,
                y: 0,
                width: Double(rng.int(5...80)),
                height: Double(rng.int(5...80))
            )
            let blocks = (0..<rng.int(2...5)).map { index in
                TranslatedTextBlock(
                    sourceText: "Source \(index)",
                    translatedText: "Translated \(index)",
                    normalizedRect: CGRect(
                        x: rng.unit() * 0.5,
                        y: rng.unit() * 0.8,
                        width: 0.15 + rng.unit() * 0.45,
                        height: 0.05 + rng.unit() * 0.2
                    ),
                    lineCount: 1,
                    backgroundRed: 0.95,
                    backgroundGreen: 0.95,
                    backgroundBlue: 0.95,
                    isDarkBackground: false
                )
            }
            let rendered = TranslationOverlayRenderer.layoutBlocks(blocks, in: canvas)
            for i in rendered.indices {
                for j in rendered.indices where j > i {
                    let intersection = rendered[i].cardRect.intersection(rendered[j].cardRect)
                    if !intersection.isNull && intersection.width > 0 && intersection.height > 0 {
                        failure = "iteration=\(iteration) canvas=\(canvas) cards=\(rendered.map(\.cardRect))"

                    }
                }
                if failure != nil {  }
            }
            if failure != nil {  }
        }
        #expect(failure == nil, "\(failure ?? "")")
    }

    @Test
    func c5BatchAndSingleSurfaceClassifiersAgreeOnTwoHundredImages() async {
        var rng = Stage0RenderSplitMix64(seed: 0xC500)
        var failure: String?
        let rect = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.3)
        for iteration in 0..<200 {
            let start = (UInt8(rng.int(0...255)), UInt8(rng.int(0...255)), UInt8(rng.int(0...255)))
            let end = (UInt8(rng.int(0...255)), UInt8(rng.int(0...255)), UInt8(rng.int(0...255)))
            guard let image = stage0Image(width: 96, height: 96, start: start, end: end) else { continue }
            let single = TranslationOverlayRenderer.sampleBlockSurfaceProfile(image: image, normalizedRect: rect)
            let batch = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: [rect])[0]
            if single.isComplex != batch.isComplex || single.isHorizontal != batch.isHorizontal {
                failure = "iteration=\(iteration) start=\(start) end=\(end) single=(complex:\(single.isComplex),horizontal:\(single.isHorizontal)) batch=(complex:\(batch.isComplex),horizontal:\(batch.isHorizontal))"

            }
        }
        #expect(failure == nil, "\(failure ?? "")")
    }

    @Test @MainActor
    func storeConcurrentDownloadsShareOneCoordinatorWindowAndTranslateOnce() async throws {
        let context = CGContext(
            data: nil,
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 128,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        let image = try #require(context?.makeImage())
        let coordinator = TranslationDownloadCoordinator()
        let store = ImageIntelligenceStore(downloadCoordinator: coordinator)
        var windowCount = 0
        var completion: (@Sendable (Bool) -> Void)?
        coordinator.windowFactory = { _, _, onComplete in
            windowCount += 1
            completion = onComplete
            return NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 160, height: 100),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
        }
        store.downloadSource = Locale.Language(identifier: "en-US")
        store.downloadTarget = Locale.Language(identifier: "zh-Hans")

        var translationCount = 0
        store.translationAfterDownloadHandler = { translationCount += 1 }
        let first = Task { @MainActor in await store.prepareTranslationDownload(image: image) }
        await Task.yield()
        let second = Task { @MainActor in await store.prepareTranslationDownload(image: image) }
        await Task.yield()
        let third = Task { @MainActor in await store.prepareTranslationDownload(image: image) }
        await Task.yield()
        #expect(windowCount == 1)
        completion?(true)
        await first.value
        await second.value
        await third.value
        #expect(windowCount == 1)
        #expect(translationCount == 1)
    }
}
