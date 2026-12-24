import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import OutputAndCloudKit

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
struct Stage51RenderingTests {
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
