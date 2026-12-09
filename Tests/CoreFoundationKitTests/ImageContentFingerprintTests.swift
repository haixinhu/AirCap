import CoreGraphics
import Foundation
import os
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

    private func makeImageWithPixel(
        width: Int,
        height: Int,
        baseRed: CGFloat,
        pixelRed: CGFloat,
        pixelGreen: CGFloat,
        pixelBlue: CGFloat
    ) throws -> CGImage {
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
        ctx.setFillColor(CGColor(srgbRed: baseRed, green: 0.2, blue: 0.9, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(srgbRed: pixelRed, green: pixelGreen, blue: pixelBlue, alpha: 1.0))
        ctx.fill(CGRect(x: 1, y: height - 2, width: 1, height: 1))
        return try #require(ctx.makeImage())
    }

    @Test
    func strongFingerprintDistinguishesSameSizeDifferentPixelsForSmallAndLargeImages() throws {
        let smallA1 = try makeSolidImage(width: 128, height: 128, red: 0.9, green: 0.1, blue: 0.1)
        let smallA2 = try makeSolidImage(width: 128, height: 128, red: 0.9, green: 0.1, blue: 0.1)
        let smallB = try makeSolidImage(width: 128, height: 128, red: 0.1, green: 0.8, blue: 0.2)
        let smallA1FP = try #require(CGImageContentFingerprint.strong(smallA1))
        let smallA2FP = try #require(CGImageContentFingerprint.strong(smallA2))
        let smallBFP = try #require(CGImageContentFingerprint.strong(smallB))
        #expect(smallA1FP == smallA2FP)
        #expect(smallA1FP != smallBFP)

        let largeA1 = try makeSolidImage(width: 600, height: 600, red: 0.1, green: 0.2, blue: 0.9)
        let largeA2 = try makeSolidImage(width: 600, height: 600, red: 0.1, green: 0.2, blue: 0.9)
        let largeB = try makeSolidImage(width: 600, height: 600, red: 0.9, green: 0.8, blue: 0.1)
        let largeA1FP = try #require(CGImageContentFingerprint.strong(largeA1))
        let largeA2FP = try #require(CGImageContentFingerprint.strong(largeA2))
        let largeBFP = try #require(CGImageContentFingerprint.strong(largeB))
        #expect(largeA1FP == largeA2FP)
        #expect(largeA1FP != largeBFP)
    }

    @Test
    func sessionTokensAreStablePerImageAndMonotonicAcrossImages() throws {
        let imageA = try makeSolidImage(width: 64, height: 64, red: 0.2, green: 0.3, blue: 0.4)
        let imageB = try makeSolidImage(width: 64, height: 64, red: 0.2, green: 0.3, blue: 0.4)

        let a1 = CGImageContentFingerprint.forSession(imageA)
        let a2 = CGImageContentFingerprint.forSession(imageA)
        let b = CGImageContentFingerprint.forSession(imageB)
        #expect(a1 == a2)
        #expect(a1 != b)

        guard case .session(let tokenA) = a1.identity,
              case .session(let tokenB) = b.identity else {
            Issue.record("Expected session identities")
            return
        }
        #expect(tokenB > tokenA)
    }

    @Test
    func strongFingerprintDetectsChangeOnlyAtNonGridPixel() throws {
        let imageA = try makeImageWithPixel(width: 600, height: 600, baseRed: 0.1, pixelRed: 0.1, pixelGreen: 0.2, pixelBlue: 0.9)
        let imageB = try makeImageWithPixel(width: 600, height: 600, baseRed: 0.1, pixelRed: 0.95, pixelGreen: 0.1, pixelBlue: 0.1)

        let fingerprintA = try #require(CGImageContentFingerprint.strong(imageA))
        let fingerprintB = try #require(CGImageContentFingerprint.strong(imageB))
        #expect(fingerprintA != fingerprintB)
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

    @Test
    func pixelColorSamplerReadsChangedNonGridPixelInsteadOfStaleBuffer() throws {
        PixelColorSampler.clearCache()
        defer { PixelColorSampler.clearCache() }

        let imageA = try makeImageWithPixel(width: 600, height: 600, baseRed: 0.1, pixelRed: 0.1, pixelGreen: 0.2, pixelBlue: 0.9)
        let imageB = try makeImageWithPixel(width: 600, height: 600, baseRed: 0.1, pixelRed: 0.95, pixelGreen: 0.1, pixelBlue: 0.1)
        _ = try #require(PixelColorSampler.sample(from: imageA, pixelX: 1, pixelY: 1))

        let changed = try #require(PixelColorSampler.sample(from: imageB, pixelX: 1, pixelY: 1))
        #expect(changed.red > 200)
        #expect(changed.blue < 60)
    }

    @Test
    func clearCacheDuringDecodeDoesNotRefillLastLock() async throws {
        PixelColorSampler.clearCache()
        defer {
            PixelColorSampler.decodeHookLock.withLock { $0 = nil }
            PixelColorSampler.clearCache()
        }

        let started = OSAllocatedUnfairLock(initialState: false)
        let finish = DispatchSemaphore(value: 0)
        PixelColorSampler.decodeHookLock.withLock {
            $0 = {
                started.withLock { $0 = true }
                finish.wait()
            }
        }

        let image = try makeSolidImage(width: 64, height: 64, red: 0.3, green: 0.4, blue: 0.5)
        let sampleTask = Task {
            PixelColorSampler.sample(from: image, pixelX: 1, pixelY: 1)
        }

        while !started.withLock({ $0 }) {
            await Task.yield()
        }
        #expect(!PixelColorSampler.hasLastLock)
        PixelColorSampler.clearCache()
        finish.signal()
        _ = await sampleTask.value

        #expect(!PixelColorSampler.hasLastLock)
    }

    @Test
    func clearCacheRacingCacheCommitCannotResurrectImage() async throws {
        PixelColorSampler.clearCache()
        defer {
            PixelColorSampler.cacheCommitHookLock.withLock { $0 = nil }
            PixelColorSampler.clearCache()
        }

        let commitStarted = OSAllocatedUnfairLock(initialState: false)
        let allowCommit = DispatchSemaphore(value: 0)
        PixelColorSampler.cacheCommitHookLock.withLock {
            $0 = {
                commitStarted.withLock { $0 = true }
                allowCommit.wait()
            }
        }

        let image = try makeSolidImage(width: 64, height: 64, red: 0.3, green: 0.4, blue: 0.5)
        let sampleTask = Task {
            PixelColorSampler.sample(from: image, pixelX: 1, pixelY: 1)
        }
        while !commitStarted.withLock({ $0 }) {
            await Task.yield()
        }

        let clearTask = Task {
            PixelColorSampler.clearCache()
        }
        await Task.yield()
        allowCommit.signal()
        _ = await sampleTask.value
        await clearTask.value

        #expect(!PixelColorSampler.hasLastLock)
        #expect(PixelColorSampler.cacheEntryCount == 0)
    }

    @Test
    func pixelCacheEnforcesByteBudgetIncludingLastImageAndOversizedBuffers() throws {
        PixelColorSampler.clearCache()
        defer { PixelColorSampler.clearCache() }

        let bufferBytes = 4096 * 4096 * 4
        let imageA = try makeSolidImage(width: 4096, height: 4096, red: 0.9, green: 0.1, blue: 0.1)
        let imageB = try makeSolidImage(width: 4096, height: 4096, red: 0.1, green: 0.9, blue: 0.1)
        let imageC = try makeSolidImage(width: 4096, height: 4096, red: 0.1, green: 0.1, blue: 0.9)
        for image in [imageA, imageB, imageC] {
            _ = PixelColorSampler.sample(from: image, pixelX: 1, pixelY: 1)
        }
        #expect(PixelColorSampler.cacheEntryCount == 2)
        #expect(PixelColorSampler.cacheByteCount == 2 * bufferBytes)

        PixelColorSampler.clearCache()
        let oversizedImage = try makeSolidImage(width: 6000, height: 6000, red: 0.1, green: 0.1, blue: 0.9)
        let oversized = try #require(PixelColorSampler.sample(from: oversizedImage, pixelX: 1, pixelY: 1))
        #expect(oversized.blue > 200)
        #expect(PixelColorSampler.cacheEntryCount == 0)
        #expect(PixelColorSampler.cacheByteCount == 0)
        #expect(!PixelColorSampler.hasLastLock)
    }
}
