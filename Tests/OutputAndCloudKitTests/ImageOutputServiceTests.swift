import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import OutputAndCloudKit

@Test
func retinaPNGContainsExpectedDPI() throws {
    let context = CGContext(
        data: nil,
        width: 4,
        height: 4,
        bitsPerComponent: 8,
        bytesPerRow: 16,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let image = try #require(context?.makeImage())
    let data = try ImageOutputService.pngData(image: image, scale: 2)
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let properties = try #require(
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
    )
    let dpiX = try #require(properties[kCGImagePropertyDPIWidth as String] as? NSNumber)
    let dpiY = try #require(properties[kCGImagePropertyDPIHeight as String] as? NSNumber)
    #expect(abs(dpiX.doubleValue - 144) < 0.01)
    #expect(abs(dpiY.doubleValue - 144) < 0.01)
}

@Test
func exportRoutingPolicyGuardsTallScrollingImagesAgainstWebPHEICAndPasteboardTIFF() throws {
    let normal = ImageExportRoutingPolicy.resolve(pixelWidth: 1600, pixelHeight: 1200, scale: 2.0, requestedFormat: .webp)
    #expect(normal.effectiveFormat == .webp)
    #expect(!normal.shouldDownscaleTo1x)
    #expect(normal.includeTIFFInPasteboard)
    #expect(normal.warningMessage == nil)

    let overWebp = ImageExportRoutingPolicy.resolve(pixelWidth: 1200, pixelHeight: 16_400, scale: 2.0, requestedFormat: .webp)
    #expect(overWebp.effectiveFormat == .png)
    #expect(!overWebp.includeTIFFInPasteboard)
    #expect(overWebp.warningMessage != nil)

    let overHeic = ImageExportRoutingPolicy.resolve(pixelWidth: 1200, pixelHeight: 18_000, scale: 2.0, requestedFormat: .heic)
    #expect(overHeic.effectiveFormat == .png)
    #expect(!overHeic.includeTIFFInPasteboard)

    let extremePng = ImageExportRoutingPolicy.resolve(pixelWidth: 1200, pixelHeight: 26_000, scale: 2.0, requestedFormat: .png)
    #expect(extremePng.effectiveFormat == .png)
    #expect(extremePng.shouldDownscaleTo1x)
    #expect(!extremePng.includeTIFFInPasteboard)

    let ctx = try #require(CGContext(
        data: nil, width: 200, height: 400, bitsPerComponent: 8, bytesPerRow: 800,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let img = try #require(ctx.makeImage())
    let scaled = ImageOutputService.downscaleTo1xIfNeeded(image: img, scale: 2.0)
    #expect(scaled.image.width == 100 && scaled.image.height == 200 && scaled.scale == 1.0)
}
