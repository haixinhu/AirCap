import CoreGraphics
import Foundation
import Testing
@testable import OutputAndCloudKit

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
