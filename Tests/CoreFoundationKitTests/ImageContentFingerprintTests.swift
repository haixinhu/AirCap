import CoreGraphics
import Foundation
import Testing
@testable import CoreFoundationKit

@Suite(.serialized)
struct ImageContentFingerprintTests {
    private func makeSolidImage(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    @Test
    func fingerprintDistinguishesSameSizeDifferentPixelsForSmallAndLargeImages() throws {
        // Small (<= 512x512)
        let smallA1 = try makeSolidImage(width: 128, height: 128, red: 0.9, green: 0.1, blue: 0.1)
        let smallA2 = try makeSolidImage(width: 128, height: 128, red: 0.9, green: 0.1, blue: 0.1)
        let smallB = try makeSolidImage(width: 128, height: 128, red: 0.1, green: 0.8, blue: 0.2)
        #expect(CGImageContentFingerprint.of(smallA1) == CGImageContentFingerprint.of(smallA2))
        #expect(CGImageContentFingerprint.of(smallA1) != CGImageContentFingerprint.of(smallB))

        // Large (> 512x512, uses 9x9 sparse grid)
        let largeA1 = try makeSolidImage(width: 600, height: 600, red: 0.1, green: 0.2, blue: 0.9)
        let largeA2 = try makeSolidImage(width: 600, height: 600, red: 0.1, green: 0.2, blue: 0.9)
        let largeB = try makeSolidImage(width: 600, height: 600, red: 0.9, green: 0.8, blue: 0.1)
        #expect(CGImageContentFingerprint.of(largeA1) == CGImageContentFingerprint.of(largeA2))
        #expect(CGImageContentFingerprint.of(largeA1) != CGImageContentFingerprint.of(largeB))
    }

    @Test
    func lruCacheGenerationBarrierRejectsStaleInsertAfterRemoveAll() {
        let cache = LRUCache<String, Int>(capacity: 4)
        let gen0 = cache.generation
        #expect(cache.insert(10, forKey: "k", ifGeneration: gen0))
        #expect(cache.value(forKey: "k") == 10)

        cache.removeAll()
        #expect(cache.generation != gen0)
        #expect(cache.count == 0)

        // Stale write with old generation must be rejected
        #expect(!cache.insert(99, forKey: "k", ifGeneration: gen0))
        #expect(cache.value(forKey: "k") == nil)
        #expect(cache.count == 0)
    }

    @Test
    func pixelColorSamplerNeverReturnsStaleABAColor() throws {
        let imgA = try makeSolidImage(width: 64, height: 64, red: 0.95, green: 0.10, blue: 0.10)
        let imgB = try makeSolidImage(width: 64, height: 64, red: 0.10, green: 0.20, blue: 0.95)

        let sampledA = try #require(PixelColorSampler.sample(from: imgA, pixelX: 32, pixelY: 32))
        #expect(sampledA.red > 200 && sampledA.blue < 60)

        let sampledB = try #require(PixelColorSampler.sample(from: imgB, pixelX: 32, pixelY: 32))
        #expect(sampledB.blue > 200 && sampledB.red < 60)
    }
}
