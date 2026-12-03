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
