import AppKit
import CoreGraphics
import Foundation
@testable import OutputAndCloudKit
import Testing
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
struct TranslationOverlayPropertyTests {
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

private func stage51Image(
    width: Int,
    height: Int,
    space: CGColorSpace,
    painter: (CGContext) -> Void
) throws -> CGImage {
    let context = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    painter(context)
    return try #require(context.makeImage())
}

private func stage51Profile(image: CGImage, normalizedRect: CGRect) async -> BlockSurfaceProfile {
    await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: [normalizedRect])[0]
}

private func stage51Block(
    id: UUID = UUID(),
    rect: CGRect,
    profile: BlockSurfaceProfile? = nil,
    p3: Bool,
    complex: Bool = false,
    dark: Bool = false
) -> TranslatedTextBlock {
    TranslatedTextBlock(
        id: id,
        sourceText: "Source",
        translatedText: complex ? "译文" : "",
        normalizedRect: rect,
        lineCount: 1,
        backgroundRed: profile?.startR ?? 0.02,
        backgroundGreen: profile?.startG ?? 0.025,
        backgroundBlue: profile?.startB ?? 0.03,
        gradientEndRed: profile?.endR,
        gradientEndGreen: profile?.endG,
        gradientEndBlue: profile?.endB,
        isDarkBackground: dark,
        isComplexBackground: complex,
        tightInkRectNormalized: complex ? rect : nil,
        isDisplayP3: p3
    )
}

private func stage51RGBA(image: CGImage, x: Int, y: Int) throws -> (UInt8, UInt8, UInt8) {
    let data = try #require(image.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    let offset = y * image.bytesPerRow + x * 4
    let order = image.bitmapInfo.intersection(.byteOrderMask)
    if order == .byteOrder32Little,
       image.alphaInfo == .premultipliedFirst || image.alphaInfo == .first || image.alphaInfo == .noneSkipFirst {
        return (bytes[offset + 2], bytes[offset + 1], bytes[offset])
    }
    return (bytes[offset], bytes[offset + 1], bytes[offset + 2])
}

private func stage51AssertPixelsEqual(_ lhs: CGImage, _ rhs: CGImage, points: [(Int, Int)], tolerance: UInt8 = 3) throws {
    for (x, y) in points {
        let source = try stage51RGBA(image: lhs, x: x, y: y)
        let output = try stage51RGBA(image: rhs, x: x, y: y)
        #expect(abs(Int(source.0) - Int(output.0)) <= Int(tolerance), "red at \(x),\(y): \(source) vs \(output)")
        #expect(abs(Int(source.1) - Int(output.1)) <= Int(tolerance), "green at \(x),\(y): \(source) vs \(output)")
        #expect(abs(Int(source.2) - Int(output.2)) <= Int(tolerance), "blue at \(x),\(y): \(source) vs \(output)")
    }
}

@Suite(.serialized)
struct TranslationOverlaySurfaceTests {
    @Test
    func displayP3SolidSurfacePreservesColorSpaceAndChannels() async throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let color = try #require(CGColor(colorSpace: space, components: [1.0, 0.05, 0.2, 1.0]))
        let image = try stage51Image(width: 128, height: 128, space: space) {
            $0.setFillColor(color)
            $0.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        }
        let rect = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let profile = await stage51Profile(image: image, normalizedRect: rect)
        #expect(profile.isDisplayP3)
        let block = stage51Block(rect: rect, profile: profile, p3: true)
        let output = try TranslationOverlayRenderer.renderCompositeImage(base: image, blocks: [block], scale: 1.0)
        #expect(output.colorSpace?.name == CGColorSpace.displayP3)
        try stage51AssertPixelsEqual(image, output, points: [(32, 32), (64, 64), (96, 96)])
    }

    @Test
    func sRGBSolidSurfaceDoesNotBecomeP3OrOversaturate() async throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let color = try #require(CGColor(colorSpace: space, components: [0.2, 0.6, 0.9, 1.0]))
        let image = try stage51Image(width: 128, height: 128, space: space) {
            $0.setFillColor(color)
            $0.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        }
        let rect = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let profile = await stage51Profile(image: image, normalizedRect: rect)
        #expect(!profile.isDisplayP3)
        let block = stage51Block(rect: rect, profile: profile, p3: false)
        let output = try TranslationOverlayRenderer.renderCompositeImage(base: image, blocks: [block], scale: 1.0)
        #expect(output.colorSpace?.name == CGColorSpace.sRGB)
        try stage51AssertPixelsEqual(image, output, points: [(32, 32), (64, 64), (96, 96)])
    }

    @Test
    func fourKDisplayP3DownsamplingKeepsSourceColorSpace() async throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let image = try stage51Image(width: 2560, height: 1440, space: space) {
            $0.setFillColor(CGColor(colorSpace: space, components: [0.0, 0.95, 0.35, 1.0])!)
            $0.fill(CGRect(x: 0, y: 0, width: 2560, height: 1440))
        }
        let profile = await stage51Profile(
            image: image,
            normalizedRect: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.1)
        )
        #expect(profile.isDisplayP3)
        #expect(abs(profile.startG - 0.95) < 0.03)
        #expect(abs(profile.startB - 0.35) < 0.03)
    }

    @Test
    func lowAlphaShadowIsExcludedFromSurfaceSampling() async throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try stage51Image(width: 100, height: 100, space: space) {
            $0.clear(CGRect(x: 0, y: 0, width: 100, height: 100))
            $0.setFillColor(CGColor(gray: 0, alpha: 0.1))
            $0.fill(CGRect(x: 0, y: 0, width: 20, height: 100))
            $0.setFillColor(CGColor(gray: 1, alpha: 1))
            $0.fill(CGRect(x: 20, y: 0, width: 80, height: 100))
        }
        let profile = await stage51Profile(
            image: image,
            normalizedRect: CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.8)
        )
        #expect(profile.startR > 0.97)
        #expect(profile.startG > 0.97)
        #expect(profile.startB > 0.97)
    }

    @Test
    func noneSkipLastBitmapTreatsSkippedAlphaAsOpaque() async throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: 64 * 64 * 4)
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            bytes[offset] = 20
            bytes[offset + 1] = 30
            bytes[offset + 2] = 40
            bytes[offset + 3] = 0
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let image = try #require(CGImage(
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 64 * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let profile = await stage51Profile(
            image: image,
            normalizedRect: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        )
        #expect(abs(profile.startR - 20.0 / 255.0) < 0.03)
        #expect(abs(profile.startG - 30.0 / 255.0) < 0.03)
        #expect(abs(profile.startB - 40.0 / 255.0) < 0.03)
        #expect(profile.isDark)
    }

    @Test @MainActor
    func complexPatchFallbackReuseDarknessAndCacheCleanup() throws {
        try TranslationOverlayRenderer.$patchCacheOverride.withValue(BoundedPatchCache(maxCount: 256, maxBytes: 4_500_000)) {
            TranslationOverlayRenderer.clearLayoutCache()
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let image = try stage51Image(width: 240, height: 120, space: space) {
                $0.setFillColor(CGColor(gray: 0.025, alpha: 1))
                $0.fill(CGRect(x: 0, y: 0, width: 240, height: 120))
                $0.setFillColor(CGColor(gray: 0.95, alpha: 1))
                for x in stride(from: 8, through: 232, by: 32) {
                    $0.fill(CGRect(x: x, y: 0, width: 4, height: 120))
                }
            }
            let rect = CGRect(x: 0.2, y: 0.25, width: 0.6, height: 0.5)
            let block = stage51Block(rect: rect, p3: false, complex: true, dark: false)
            _ = try TranslationOverlayRenderer.renderCompositeImage(base: image, blocks: [block], scale: 1.0)
            #expect(TranslationOverlayRenderer.surfacePatchCacheEntryCount == 1)
            let first = try #require(TranslationOverlayRenderer.patchCache.value(forKey: block.id))
            #expect(first.isDark)
            #expect(first.normalizedRect.width * 240 <= rect.width * 240 + 12)
            #expect(first.normalizedRect.height * 120 <= rect.height * 120 + 12)
            let laidOut = TranslationOverlayRenderer.layoutBlocks([block], in: CGRect(x: 0, y: 0, width: 240, height: 120))
            #expect(laidOut.first?.textColor.cgColor.components?.first ?? 0 > 0.8)

            _ = try TranslationOverlayRenderer.renderCompositeImage(base: image, blocks: [block], scale: 1.0)
            let second = try #require(TranslationOverlayRenderer.patchCache.value(forKey: block.id))
            #expect(first.image === second.image)
            #expect(TranslationOverlayRenderer.surfacePatchCacheRetainedBytes(for: [block]) == first.retainedBytes)

            let store = ImageIntelligenceStore()
            store.reset()
            #expect(TranslationOverlayRenderer.surfacePatchCacheEntryCount == 0)
        }
    }

    @Test @MainActor
    func switchingStoreImageClearsPreviousPatch() async throws {
        try await TranslationOverlayRenderer.$patchCacheOverride.withValue(BoundedPatchCache(maxCount: 256, maxBytes: 4_500_000)) {
            TranslationOverlayRenderer.clearLayoutCache()
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let firstImage = try stage51Image(width: 32, height: 32, space: space) {
                $0.setFillColor(CGColor(gray: 0.2, alpha: 1))
                $0.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            }
            let secondImage = try stage51Image(width: 32, height: 32, space: space) {
                $0.setFillColor(CGColor(gray: 0.8, alpha: 1))
                $0.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            }
            let store = ImageIntelligenceStore()
            await store.translateImage(firstImage, force: true)

            let rect = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
            let block = stage51Block(rect: rect, p3: false, complex: true)
            TranslationOverlayRenderer.prewarmSurfacePatches(image: firstImage, blocks: [block], scale: 1.0)
            #expect(TranslationOverlayRenderer.surfacePatchCacheEntryCount == 1)
            await store.translateImage(secondImage, force: true)
            #expect(TranslationOverlayRenderer.surfacePatchCacheEntryCount == 0)
        }
    }

    @Test
    func patchCacheByteBudgetDropsOversizedContentsBeforeInsertion() throws {
        try TranslationOverlayRenderer.$patchCacheOverride.withValue(BoundedPatchCache(maxCount: 256, maxBytes: 4_500_000)) {
            TranslationOverlayRenderer.clearLayoutCache()
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let image = try stage51Image(width: 2048, height: 2048, space: space) {
                $0.setFillColor(CGColor(gray: 0.45, alpha: 1))
                $0.fill(CGRect(x: 0, y: 0, width: 2048, height: 2048))
            }
            let rect = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
            let blocks = (0..<2).map { _ in stage51Block(rect: rect, p3: false, complex: true) }
            TranslationOverlayRenderer.prewarmSurfacePatches(image: image, blocks: blocks, scale: 1.0)
            #expect(TranslationOverlayRenderer.surfacePatchCacheEntryCount == 1)
            #expect(TranslationOverlayRenderer.surfacePatchCacheRetainedBytes(for: blocks) <= 4_500_000)
            TranslationOverlayRenderer.clearLayoutCache()
        }
    }

    @Test
    func patchCacheCapacityAndSmallPatchMemoryStayBounded() throws {
        try TranslationOverlayRenderer.$patchCacheOverride.withValue(BoundedPatchCache(maxCount: 256, maxBytes: 4_500_000)) {
            TranslationOverlayRenderer.clearLayoutCache()
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let image = try stage51Image(width: 32, height: 32, space: space) {
                $0.setFillColor(CGColor(gray: 0.5, alpha: 1))
                $0.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            }
            let rect = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
            let blocks = (0..<257).map { _ in stage51Block(rect: rect, p3: false, complex: true) }
            TranslationOverlayRenderer.prewarmSurfacePatches(image: image, blocks: blocks, scale: 1.0)
            #expect(TranslationOverlayRenderer.surfacePatchCacheEntryCount == 256)
            #expect(TranslationOverlayRenderer.surfacePatchCacheRetainedBytes(for: blocks) < 5_000_000)
            TranslationOverlayRenderer.clearLayoutCache()
            #expect(TranslationOverlayRenderer.surfacePatchCacheEntryCount == 0)
        }
    }
}

@Test
func surfaceFallbackHandlesEmptyAndExtremeInputsWithoutRecursion() async throws {
    let size = 4096
    let context = try #require(CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: CGColorSpace(name: CGColorSpace.displayP3),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    ))
    context.setFillColor(CGColor(srgbRed: 0.98, green: 0.98, blue: 0.98, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: size, height: size))
    let image = try #require(context.makeImage())

    let empty = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: [])
    #expect(empty.isEmpty)

    let rect = CGRect(x: 0.2, y: 0.2, width: 0, height: 0)
    let single = TranslationOverlayRenderer.sampleBlockSurfaceProfile(image: image, normalizedRect: rect)
    let quantizedLight = 250.0 / 255.0
    #expect(single.startR == quantizedLight)
    #expect(single.startG == quantizedLight)
    #expect(single.startB == quantizedLight)
    #expect(single.isComplex == BlockSurfaceProfile.defaultLight.isComplex)

    let batch = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: [rect])
    #expect(batch.count == 1)
    #expect(batch[0].startR == quantizedLight)
    #expect(batch[0].isComplex == BlockSurfaceProfile.defaultLight.isComplex)
}
